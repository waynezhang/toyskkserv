const std = @import("std");
const log = @import("../utils/utils.zig").log;
const Location = @import("location.zig");
const skk = @import("../skk/skk.zig");
const Table = @import("table.zig");

const Self = @This();

allocator: std.mem.Allocator,
io: std.Io,
table: Table = .empty,

pub fn init(io: std.Io, allocator: std.mem.Allocator) !Self {
    return .{ .allocator = allocator, .io = io };
}

pub fn deinit(self: *Self) void {
    self.table.deinit(self.allocator);
}

pub fn reloadLocations(self: *Self, locations: []const Location, dictionary_path: []const u8) !void {
    // Free the old table first so a reload doesn't hold two tables at once.
    self.table.deinit(self.allocator);

    const files = try Location.fileList(self.io, self.allocator, locations, dictionary_path);
    defer {
        for (files) |f| {
            self.allocator.free(f);
        }
        self.allocator.free(files);
    }

    self.table = try self.loadFiles(files);
}

pub fn findCandidate(self: *const Self, key: []const u8) []const u8 {
    return self.table.get(key) orelse "";
}

/// Returns up to `limit` + 1 keys starting with `key`, as "/k1/k2/".
pub fn findCompletion(self: *const Self, alloc: std.mem.Allocator, key: []const u8, limit: u16) ![]const u8 {
    if (key.len == 0) {
        return alloc.dupe(u8, key);
    }

    var allocating = std.Io.Writer.Allocating.init(alloc);
    defer allocating.deinit();

    var count: usize = 0;
    var it = self.table.prefixIterator(key);
    while (it.next()) |k| {
        try allocating.writer.writeByte('/');
        try allocating.writer.writeAll(k);
        count += 1;
        if (count > limit) break;
    }
    if (count > 0) {
        try allocating.writer.writeByte('/');
    }

    return try allocating.toOwnedSlice();
}

test "DictManager" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const url = try std.Io.Dir.cwd().realPathFileAlloc(io, "testdata/jisyo.utf8", alloc);
    defer alloc.free(url);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(path);

    var mgr = try init(io, alloc);
    defer mgr.deinit();

    const locations: []const Location = &.{
        .{
            .url = url,
            .files = &.{},
        },
    };
    try mgr.reloadLocations(locations, path);

    try std.testing.expectEqualStrings("", mgr.findCandidate(""));
    try std.testing.expectEqualStrings("/キロ/", mgr.findCandidate("1024"));
    try std.testing.expectEqualStrings("", mgr.findCandidate("1000000"));

    {
        const comp = try mgr.findCompletion(alloc, "", 100);
        defer alloc.free(comp);
        try std.testing.expectEqualStrings("", comp);
    }
    {
        const comp = try mgr.findCompletion(alloc, "1", 100);
        defer alloc.free(comp);
        try std.testing.expectEqualStrings("/1024/1seg/", comp);
    }

    // reload
    try mgr.reloadLocations(&[_]Location{}, path);
    try std.testing.expectEqualStrings("", mgr.findCandidate("1024"));

    try mgr.reloadLocations(locations, path);
    try std.testing.expectEqualStrings("/キロ/", mgr.findCandidate("1024"));
}

fn loadFiles(self: *Self, filenames: []const []const u8) !Table {
    log.info("Start loading dictionaries", .{});

    var builder = Table.Builder.init(self.allocator);
    defer builder.deinit();

    var loaded: i16 = 0;
    for (filenames) |filename| {
        loadFile(self.io, &builder, filename) catch |err| {
            log.err("Failed to open file {s} due to {}", .{ filename, err });
            continue;
        };

        loaded += 1;
    }

    const table = try builder.finish();
    log.info("Loaded {d}/{d} dictionaries, {d} entries", .{ loaded, filenames.len, table.count() });
    return table;
}

fn loadFile(io: std.Io, builder: *Table.Builder, filename: []const u8) !void {
    log.debug("Processing file {s}", .{std.fs.path.basename(filename)});

    var line_buf: [4096]u8 = @splat(0);
    var conv_buf: [4096]u8 = @splat(0);

    var ite = try skk.open(io, filename, &line_buf);
    defer ite.deinit();

    while (try ite.next(&conv_buf)) |pair| {
        builder.add(pair.key, pair.candidate) catch |err| {
            log.err("Failed to process line {s} due to {}", .{ pair.key, err });
        };
    }
}
