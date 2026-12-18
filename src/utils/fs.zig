const std = @import("std");
const builtin = @import("builtin");

/// Home directory, set once at startup from the HOME environment variable.
pub var home_dir: ?[]const u8 = null;

fn homeDir() ![]const u8 {
    if (home_dir) |home| return home;
    if (builtin.is_test) {
        if (std.testing.environ.getPosix("HOME")) |home| return home;
    }
    return error.EnvironmentVariableMissing;
}

/// A scratch file in its own temporary directory. The directory is created
/// inside `parent_dir`, so files can later be renamed next to it (a rename
/// can't cross filesystems, e.g. from a tmpfs /tmp).
pub const TmpFile = struct {
    path: []const u8,
    dirPath: []const u8,

    pub fn deinit(self: *TmpFile, io: std.Io, alloc: std.mem.Allocator) void {
        std.Io.Dir.cwd().deleteTree(io, self.dirPath) catch {};
        alloc.free(self.path);
        alloc.free(self.dirPath);
    }
};

/// `parent_dir` must be an absolute path to an existing directory.
pub fn GetTmpFile(io: std.Io, alloc: std.mem.Allocator, parent_dir: []const u8) !TmpFile {
    const dir_path = while (true) {
        var bytes: [8]u8 = undefined;
        io.random(&bytes);
        const name = try std.fmt.allocPrint(alloc, ".toyskkserv-tmp-{x}", .{&bytes});
        defer alloc.free(name);

        const candidate = try std.fs.path.join(alloc, &.{ parent_dir, name });
        std.Io.Dir.cwd().createDir(io, candidate, .default_dir) catch |err| {
            alloc.free(candidate);
            if (err == error.PathAlreadyExists) continue;
            return err;
        };
        break candidate;
    };
    errdefer {
        std.Io.Dir.cwd().deleteTree(io, dir_path) catch {};
        alloc.free(dir_path);
    }

    const path = try std.fs.path.join(alloc, &.{ dir_path, "tmp-file" });
    return .{ .path = path, .dirPath = dir_path };
}

test "GetTmpFile" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const parent = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(parent);

    var a = try GetTmpFile(io, alloc, parent);
    var b = try GetTmpFile(io, alloc, parent);
    defer b.deinit(io, alloc);

    try std.testing.expectEqualStrings(parent, std.fs.path.dirname(a.dirPath).?);
    try std.testing.expect(!std.mem.eql(u8, a.dirPath, b.dirPath));
    try std.testing.expect(isExisting(io, a.dirPath));

    // The file itself is not created, only its directory.
    var f = try std.Io.Dir.cwd().createFile(io, a.path, .{});
    f.close(io);

    const dir_path = try alloc.dupe(u8, a.dirPath);
    defer alloc.free(dir_path);
    a.deinit(io, alloc);
    try std.testing.expect(!isExisting(io, dir_path));
}

/// Check if a file or directory is existing or not.
pub fn isExisting(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch {
        return false;
    };
    return true;
}

test "isFileExisting" {
    const io = std.testing.io;
    try std.testing.expect(isExisting(io, "testdata/test_file"));
    try std.testing.expect(!isExisting(io, "testdata/non_existing_file"));
}

/// Expand tidle to home directory
pub fn expandTildeAlloc(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    if (!std.mem.startsWith(u8, path, "~")) {
        return try allocator.dupe(u8, path);
    }

    return try std.fs.path.join(allocator, &[_][]const u8{
        try homeDir(), path[1..],
    });
}

test "expandTildeAlloc" {
    const alloc = std.testing.allocator;
    {
        const path = try expandTildeAlloc(alloc, "/test.txt");
        defer alloc.free(path);
        try std.testing.expectEqualStrings("/test.txt", path);
    }

    {
        const path = try expandTildeAlloc(alloc, "~/test.txt");
        defer alloc.free(path);

        const home = try homeDir();

        const expected = try std.fs.path.join(alloc, &[_][]const u8{
            home, "test.txt",
        });
        defer alloc.free(expected);

        try std.testing.expectEqualStrings(expected, path);
    }
}

/// Resolve a file path to absolute path
pub fn toAbsolutePathAlloc(io: std.Io, alloc: std.mem.Allocator, path: []const u8, base_path: ?[]const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(path)) {
        return alloc.dupe(u8, path);
    }

    const expanded_path = try expandTildeAlloc(alloc, path);
    defer alloc.free(expanded_path);

    const expanded_base = try expandTildeAlloc(alloc, base_path orelse "./");
    defer alloc.free(expanded_base);

    const absolute_dir = try std.Io.Dir.cwd().realPathFileAlloc(io, expanded_base, alloc);
    defer alloc.free(absolute_dir);

    return try std.fs.path.resolveAlloc(alloc, &[_][]const u8{
        absolute_dir,
        expanded_path,
    });
}

test "toAbsolutePathAlloc" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const cwd = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", alloc);
    defer alloc.free(cwd);

    const home = try homeDir();

    {
        const p = try toAbsolutePathAlloc(io, alloc, "/tmp/test.txt", cwd);
        defer alloc.free(p);

        try std.testing.expectEqualStrings("/tmp/test.txt", p);
    }
    {
        const p = try toAbsolutePathAlloc(io, alloc, "test.txt", cwd);
        defer alloc.free(p);

        const expected = try std.fs.path.join(alloc, &[_][]const u8{
            cwd,
            "test.txt",
        });
        defer alloc.free(expected);

        try std.testing.expectEqualStrings(expected, p);
    }
    {
        const p = try toAbsolutePathAlloc(io, alloc, "~/test.txt", cwd);
        defer alloc.free(p);

        const expected = try std.fs.path.join(alloc, &[_][]const u8{
            home,
            "test.txt",
        });
        defer alloc.free(expected);

        try std.testing.expectEqualStrings(expected, p);
    }
    {
        const p = try toAbsolutePathAlloc(io, alloc, "test.txt", "~");
        defer alloc.free(p);

        const expected = try std.fs.path.join(alloc, &[_][]const u8{
            home,
            "test.txt",
        });
        defer alloc.free(expected);

        try std.testing.expectEqualStrings(expected, p);
    }
}

/// Calculate sha256 sum of a file. The caller owns the memory.
pub fn sha256Alloc(io: std.Io, alloc: std.mem.Allocator, path: []const u8) ![]const u8 {
    const fullpath = try toAbsolutePathAlloc(io, alloc, path, ".");
    defer alloc.free(fullpath);

    const file = try std.Io.Dir.cwd().openFile(io, fullpath, .{});
    defer file.close(io);

    var hash = std.crypto.hash.sha2.Sha256.init(.{});

    var reader_buffer: [8192]u8 = undefined;
    var reader = file.reader(io, &reader_buffer);

    var buffer: [8192]u8 = undefined;
    while (true) {
        const len = try reader.interface.readSliceShort(&buffer);
        if (len == 0) {
            break;
        }
        hash.update(buffer[0..len]);
    }

    var digest = hash.finalResult();
    return try std.fmt.allocPrint(
        alloc,
        "{x}",
        .{&digest},
    );
}

test "sha256Alloc" {
    const expected = "bff459dcf3b39fbd2e38a9b9e80b1ad87ed47331941ac86d9770db307ba4b282";

    const sha256sum = try sha256Alloc(std.testing.io, std.testing.allocator, "testdata/test_file");
    defer std.testing.allocator.free(sha256sum);

    try std.testing.expectEqualStrings(expected, sha256sum);
}

/// Compare two files
pub fn isDifferent(io: std.Io, alloc: std.mem.Allocator, path_a: []const u8, path_b: []const u8) bool {
    const checksum_a = sha256Alloc(io, alloc, path_a) catch "";
    defer alloc.free(checksum_a);

    const checksum_b = sha256Alloc(io, alloc, path_b) catch "";
    defer alloc.free(checksum_b);

    return !std.mem.eql(u8, checksum_a, checksum_b);
}

test "isDifferent" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    try std.testing.expect(!isDifferent(io, alloc, "testdata/test_file", "testdata/test_file"));
    try std.testing.expect(!isDifferent(io, alloc, "", ""));
    try std.testing.expect(isDifferent(io, alloc, "testdata/test_file", ""));
    try std.testing.expect(isDifferent(io, alloc, "testdata/test_file", "testdata/test_file2"));
}
