//! Read-only sorted dictionary.
//!
//! The dictionary never changes between reloads, so instead of a B-tree it is
//! stored as one packed byte buffer plus a sorted array of u32 offsets into it.
//! Lookup is a binary search (same O(log n) as the B-tree), completion is a
//! lower-bound search followed by a forward scan.
//!
//! Each record in `blob` is: [key_len u16][cand_len u16][key][candidate].
const std = @import("std");

const Table = @This();

pub const max_len = std.math.maxInt(u16);
const header_len = 4;

blob: []u8 = &.{},
/// Offsets of records in `blob`, sorted by key.
index: []u32 = &.{},

pub const empty: Table = .{};

pub fn deinit(self: *Table, gpa: std.mem.Allocator) void {
    gpa.free(self.blob);
    gpa.free(self.index);
    self.* = .empty;
}

pub fn count(self: Table) usize {
    return self.index.len;
}

pub fn get(self: Table, key: []const u8) ?[]const u8 {
    const i = self.lowerBound(key);
    if (i < self.index.len and std.mem.eql(u8, self.keyAt(i), key)) return self.candidateAt(i);
    return null;
}

/// Iterates keys starting with `prefix`, in sorted order.
pub fn prefixIterator(self: *const Table, prefix: []const u8) PrefixIterator {
    return .{ .table = self, .prefix = prefix, .i = self.lowerBound(prefix) };
}

pub const PrefixIterator = struct {
    table: *const Table,
    prefix: []const u8,
    i: usize,

    pub fn next(it: *PrefixIterator) ?[]const u8 {
        if (it.i >= it.table.index.len) return null;
        const k = it.table.keyAt(it.i);
        if (!std.mem.startsWith(u8, k, it.prefix)) return null;
        it.i += 1;
        return k;
    }
};

pub fn keyAt(self: Table, i: usize) []const u8 {
    return recordKey(self.blob, self.index[i]);
}

pub fn candidateAt(self: Table, i: usize) []const u8 {
    return recordCandidate(self.blob, self.index[i]);
}

/// First position whose key is >= `key`.
fn lowerBound(self: Table, key: []const u8) usize {
    var lo: usize = 0;
    var hi: usize = self.index.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (std.mem.order(u8, self.keyAt(mid), key) == .lt) lo = mid + 1 else hi = mid;
    }
    return lo;
}

fn readLen(bytes: []const u8, off: usize) usize {
    return std.mem.readInt(u16, bytes[off..][0..2], .little);
}

fn recordKey(bytes: []const u8, off: usize) []const u8 {
    const start = off + header_len;
    return bytes[start..][0..readLen(bytes, off)];
}

fn recordCandidate(bytes: []const u8, off: usize) []const u8 {
    const start = off + header_len + readLen(bytes, off);
    return bytes[start..][0..readLen(bytes, off + 2)];
}

fn writeRecord(bytes: []u8, off: usize, key: []const u8, parts: []const []const u8, cand_len: usize) usize {
    std.mem.writeInt(u16, bytes[off..][0..2], @intCast(key.len), .little);
    std.mem.writeInt(u16, bytes[off + 2 ..][0..2], @intCast(cand_len), .little);
    var pos = off + header_len;
    @memcpy(bytes[pos..][0..key.len], key);
    pos += key.len;
    for (parts) |p| {
        @memcpy(bytes[pos..][0..p.len], p);
        pos += p.len;
    }
    return pos;
}

/// Collects entries, then sorts and packs them into a Table.
pub const Builder = struct {
    gpa: std.mem.Allocator,
    /// Records in insertion order, same layout as the final blob.
    staged: std.ArrayList(u8) = .empty,
    offsets: std.ArrayList(u32) = .empty,

    pub fn init(gpa: std.mem.Allocator) Builder {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Builder) void {
        self.staged.deinit(self.gpa);
        self.offsets.deinit(self.gpa);
    }

    pub fn add(self: *Builder, key: []const u8, candidate: []const u8) !void {
        if (key.len > max_len or candidate.len > max_len) return error.EntryTooLong;
        const off = self.staged.items.len;
        const len = header_len + key.len + candidate.len;
        if (off + len > std.math.maxInt(u32)) return error.DictionaryTooLarge;

        try self.offsets.ensureUnusedCapacity(self.gpa, 1);
        const dest = try self.staged.addManyAsSlice(self.gpa, len);
        _ = writeRecord(dest, 0, key, &.{candidate}, candidate.len);
        self.offsets.appendAssumeCapacity(@intCast(off));
    }

    /// Entries with the same key are merged in insertion order: the candidates
    /// of later entries ("/a/" + "/b/" -> "/a/b/") are appended to the first one.
    /// A part that would make the candidate longer than `max_len` is dropped.
    /// Resets the builder.
    pub fn finish(self: *Builder) !Table {
        defer {
            self.deinit();
            self.* = .init(self.gpa);
        }
        const staged = self.staged.items;
        const order = self.offsets.items;

        // Offsets grow with insertion order, so breaking ties on the offset
        // keeps entries with the same key in insertion order.
        std.sort.pdq(u32, order, staged, struct {
            fn lessThan(bytes: []const u8, a: u32, b: u32) bool {
                return switch (std.mem.order(u8, recordKey(bytes, a), recordKey(bytes, b))) {
                    .lt => true,
                    .gt => false,
                    .eq => a < b,
                };
            }
        }.lessThan);

        // Pass 1: size the output.
        var unique: usize = 0;
        var total: usize = 0;
        {
            var it = groups(staged, order);
            while (it.next()) |g| {
                unique += 1;
                total += header_len + g.key.len + mergedLen(staged, g.members);
            }
        }

        const blob = try self.gpa.alloc(u8, total);
        errdefer self.gpa.free(blob);
        const index = try self.gpa.alloc(u32, unique);
        errdefer self.gpa.free(index);

        // Pass 2: write merged records in sorted order.
        var pos: usize = 0;
        var n: usize = 0;
        var it = groups(staged, order);
        while (it.next()) |g| : (n += 1) {
            index[n] = @intCast(pos);
            const cand_len = mergedLen(staged, g.members);
            std.mem.writeInt(u16, blob[pos..][0..2], @intCast(g.key.len), .little);
            std.mem.writeInt(u16, blob[pos + 2 ..][0..2], @intCast(cand_len), .little);
            pos += header_len;
            @memcpy(blob[pos..][0..g.key.len], g.key);
            pos += g.key.len;

            var len: usize = 0;
            for (g.members, 0..) |m, i| {
                const part = mergePart(staged, m, i);
                if (len + part.len > max_len) continue;
                @memcpy(blob[pos..][0..part.len], part);
                pos += part.len;
                len += part.len;
            }
        }
        std.debug.assert(pos == total);

        return .{ .blob = blob, .index = index };
    }

    /// The bytes entry `i` of a group contributes: the first one whole, later
    /// ones without their leading '/'.
    fn mergePart(staged: []const u8, off: u32, i: usize) []const u8 {
        const c = recordCandidate(staged, off);
        return if (i == 0) c else c[@min(1, c.len)..];
    }

    fn mergedLen(staged: []const u8, members: []const u32) usize {
        var len: usize = 0;
        for (members, 0..) |m, i| {
            const part = mergePart(staged, m, i);
            if (len + part.len <= max_len) len += part.len;
        }
        return len;
    }

    const Group = struct { key: []const u8, members: []const u32 };

    const GroupIterator = struct {
        staged: []const u8,
        order: []const u32,
        i: usize = 0,

        fn next(it: *GroupIterator) ?Group {
            if (it.i >= it.order.len) return null;
            const start = it.i;
            const key = recordKey(it.staged, it.order[start]);
            it.i += 1;
            while (it.i < it.order.len and std.mem.eql(u8, recordKey(it.staged, it.order[it.i]), key)) it.i += 1;
            return .{ .key = key, .members = it.order[start..it.i] };
        }
    };

    fn groups(staged: []const u8, order: []const u32) GroupIterator {
        return .{ .staged = staged, .order = order };
    }
};

test "Table get and merge" {
    const gpa = std.testing.allocator;
    var b = Builder.init(gpa);
    defer b.deinit();

    try b.add("test", "/abc/");
    try b.add("test2", "/123/");
    try b.add("a", "/x/");
    try b.add("test", "/def/");

    var t = try b.finish();
    defer t.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 3), t.count());
    try std.testing.expectEqualStrings("/abc/def/", t.get("test").?);
    try std.testing.expectEqualStrings("/123/", t.get("test2").?);
    try std.testing.expectEqualStrings("/x/", t.get("a").?);
    try std.testing.expect(t.get("tes") == null);
    try std.testing.expect(t.get("") == null);
    try std.testing.expect(t.get("zzz") == null);
}

test "Table prefixIterator" {
    const gpa = std.testing.allocator;
    var b = Builder.init(gpa);
    defer b.deinit();

    for ([_][]const u8{ "1seg", "2", "1024", "10", "0" }) |k| try b.add(k, "/x/");

    var t = try b.finish();
    defer t.deinit(gpa);

    var it = t.prefixIterator("1");
    try std.testing.expectEqualStrings("10", it.next().?);
    try std.testing.expectEqualStrings("1024", it.next().?);
    try std.testing.expectEqualStrings("1seg", it.next().?);
    try std.testing.expect(it.next() == null);

    var none = t.prefixIterator("3");
    try std.testing.expect(none.next() == null);
}

test "Table empty" {
    const gpa = std.testing.allocator;
    var b = Builder.init(gpa);
    defer b.deinit();

    var t = try b.finish();
    defer t.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 0), t.count());
    try std.testing.expect(t.get("a") == null);
}

test "Table merge drops parts over max_len" {
    const gpa = std.testing.allocator;
    var b = Builder.init(gpa);
    defer b.deinit();

    const buf = try gpa.alloc(u8, max_len + 1);
    defer gpa.free(buf);
    @memset(buf, 'a');
    buf[0] = '/';
    const long = buf[0..max_len];

    try b.add("k", long);
    try b.add("k", "/b/");
    try std.testing.expectError(error.EntryTooLong, b.add("k", buf));

    var t = try b.finish();
    defer t.deinit(gpa);
    try std.testing.expectEqual(@as(usize, max_len), t.get("k").?.len);
}
