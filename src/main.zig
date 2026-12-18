const std = @import("std");
const builtin = @import("builtin");
const log = @import("utils/utils.zig").log;
const version = @import("version.zig");
const cmd = @import("cmd/cmd.zig");
const fs = @import("utils/utils.zig").fs;

pub fn main(init: std.process.Init) !void {
    // init.gpa does leak checking in safe builds.
    const alloc = switch (builtin.mode) {
        .debug, .safe => init.gpa,
        .fast, .small => std.heap.smp_allocator,
    };
    const io = init.io;

    log.init(io);
    fs.home_dir = init.environ_map.get("HOME");

    var args = try init.minimal.args.iterateAllocator(init.gpa);
    defer args.deinit();
    _ = args.skip(); // skip executable name
    const parsed = parseArgs(&args);

    if (parsed.verbose) log.setLevel(.debug);

    const fallback = parsed.cmd orelse "help";
    runCmd(fallback, io, alloc) catch |err| {
        log.err("Failed to {s} due to {s}", .{ fallback, @errorName(err) });
    };
}

const Args = struct {
    cmd: ?[]const u8 = null,
    verbose: bool = false,
};

/// Takes the first non-flag argument as the command. `-v`/`--verbose` turns on
/// debug logging; `-h`/`--help` or any unknown flag shows the help.
fn parseArgs(it: anytype) Args {
    var args: Args = .{};
    var help = false;
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "-v") or std.mem.eql(u8, arg, "--verbose")) {
            args.verbose = true;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            help = true;
        } else if (args.cmd == null) {
            args.cmd = arg;
        }
    }
    if (help) args.cmd = "help";
    return args;
}

test "parseArgs" {
    const SliceIterator = struct {
        items: []const []const u8,
        i: usize = 0,
        fn next(self: *@This()) ?[]const u8 {
            if (self.i >= self.items.len) return null;
            defer self.i += 1;
            return self.items[self.i];
        }
    };
    const cases = [_]struct { in: []const []const u8, cmd: ?[]const u8, verbose: bool }{
        .{ .in = &.{}, .cmd = null, .verbose = false },
        .{ .in = &.{"serve"}, .cmd = "serve", .verbose = false },
        .{ .in = &.{ "serve", "-v" }, .cmd = "serve", .verbose = true },
        .{ .in = &.{ "--verbose", "update", "extra" }, .cmd = "update", .verbose = true },
        .{ .in = &.{ "serve", "--help" }, .cmd = "help", .verbose = false },
        .{ .in = &.{"-h"}, .cmd = "help", .verbose = false },
        .{ .in = &.{ "serve", "-x" }, .cmd = "help", .verbose = false },
    };
    for (cases) |c| {
        var it: SliceIterator = .{ .items = c.in };
        const got = parseArgs(&it);
        if (c.cmd) |want| try std.testing.expectEqualStrings(want, got.cmd.?) else try std.testing.expect(got.cmd == null);
        try std.testing.expectEqual(c.verbose, got.verbose);
    }
}

fn runCmd(c: []const u8, io: std.Io, alloc: std.mem.Allocator) !void {
    if (std.mem.eql(u8, c, "serve")) {
        try cmd.serve(io, alloc);
    } else if (std.mem.eql(u8, c, "update")) {
        try cmd.update(io, alloc);
    } else if (std.mem.eql(u8, c, "reload")) {
        try cmd.reload(io, alloc);
    } else if (std.mem.eql(u8, c, "version")) {
        showVersion();
    } else {
        showHelp();
    }
}

fn showHelp() void {
    const help =
        \\usage: toyskkserv command [flags]
        \\
        \\commands:
        \\  serve    Start skkserv
        \\  update   Force re-download all dictionaires
        \\  reload   Tell skkserv to reload dictionaries
        \\  version  Show version information
        \\
        \\flags:
        \\  -h, --help            Show this help output
        \\  -v, --verbose         Verbose mode
    ;
    log.info("{s}", .{help});
    std.process.exit(0);
}

fn showVersion() void {
    log.info("{s}", .{version.FullDescription});
    std.process.exit(0);
}
