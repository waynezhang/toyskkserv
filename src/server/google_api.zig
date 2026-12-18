const std = @import("std");
const utils = @import("../utils/utils.zig");

/// Upper bound for a Google request. It must stay below the SKK client's read
/// timeout, otherwise the client gives up on the connection before we answer.
pub const request_timeout: std.Io.Duration = .fromMilliseconds(1000);

/// Caller owns the memory
pub fn transliterateRequest(io: std.Io, allocator: std.mem.Allocator, key: []const u8) ![]const u8 {
    return transliterateRequestTimeout(io, allocator, key, request_timeout);
}

fn transliterateRequestTimeout(io: std.Io, allocator: std.mem.Allocator, key: []const u8, timeout: std.Io.Duration) ![]const u8 {
    // std.http.Client has no working timeout, so race the request against a timer.
    const Result = union(enum) {
        fetched: @typeInfo(@TypeOf(fetchCandidates)).@"fn".return_type.?,
        timed_out: std.Io.Cancelable!void,
    };
    var buf: [2]Result = undefined;
    var select = std.Io.Select(Result).init(io, &buf);
    defer while (select.cancel()) |r| switch (r) {
        .fetched => |res| if (res) |s| allocator.free(s) else |_| {},
        .timed_out => {},
    };

    try select.concurrent(.fetched, fetchCandidates, .{ io, allocator, key });
    try select.concurrent(.timed_out, std.Io.sleep, .{ io, timeout, .awake });

    return switch (try select.await()) {
        .fetched => |res| res,
        .timed_out => {
            utils.log.info("Google request timed out after {f}", .{timeout});
            return error.Timeout;
        },
    };
}

fn fetchCandidates(io: std.Io, allocator: std.mem.Allocator, key: []const u8) ![]const u8 {
    const encoded = try utils.net.encodeQueryComponentAlloc(allocator, key);
    defer allocator.free(encoded);

    const base_url = "http://www.google.com/transliterate?langpair=ja-Hira|ja&text=";
    const url = try std.fmt.allocPrint(allocator, "{s}{s}", .{ base_url, encoded });
    defer allocator.free(url);

    var client = std.http.Client{ .allocator = allocator, .io = io };
    defer client.deinit();

    const uri = try std.Uri.parse(url);
    utils.log.debug("Request to google {f}", .{uri});

    var redirect_buffer: [8 * 1024]u8 = undefined;

    var response_writer = std.Io.Writer.Allocating.init(allocator);
    defer response_writer.deinit();

    const response = try client.fetch(.{
        .location = .{ .uri = uri },
        .method = .GET,
        .redirect_buffer = &redirect_buffer,
        .response_writer = &response_writer.writer,
    });

    if (response.status != .ok) {
        return error.NotFound;
    }

    const body = try response_writer.toOwnedSlice();
    defer allocator.free(body);

    return try parseResponse(allocator, body, key);
}

fn parseResponse(allocator: std.mem.Allocator, resp: []const u8, key: []const u8) ![]const u8 {
    var parsed = try std.json.parseFromSlice([]std.json.Value, allocator, resp, .{});
    defer parsed.deinit();

    if (parsed.value.len == 0) {
        return error.NotFound;
    }

    const first = parsed.value[0];
    const nested = switch (first) {
        .array => |v| v,
        else => return error.NotFound,
    };

    if (nested.items.len != 2) {
        return error.NotFound;
    }

    const k = switch (nested.items[0]) {
        .string => |v| v,
        else => return error.NotFound,
    };
    if (!std.mem.eql(u8, k, key)) {
        return error.NotFound;
    }

    const array = switch (nested.items[1]) {
        .array => |v| v,
        else => return error.NotFound,
    };
    if (array.items.len == 0) {
        return error.NotFound;
    }

    var allocating = std.Io.Writer.Allocating.init(allocator);
    defer allocating.deinit();

    var writer = &allocating.writer;
    for (array.items) |item| {
        const s = switch (item) {
            .string => |v| v,
            else => return error.NotFound,
        };
        // skip the key itself
        if (std.mem.eql(u8, key, s)) {
            continue;
        }
        try writer.writeByte('/');
        _ = try writer.write(s);
    }
    if (allocating.written().len > 0) {
        try writer.writeByte('/');
    }

    return allocating.toOwnedSlice();
}

test "test 1+1" {
    const resp = try transliterateRequest(std.testing.io, std.testing.allocator, "=1+1");
    defer std.testing.allocator.free(resp);
    try std.testing.expectEqualStrings("/2/2=1+1/＝１＋１/", resp);
}

test "test ちば" {
    const resp = try transliterateRequest(std.testing.io, std.testing.allocator, "ちば");
    defer std.testing.allocator.free(resp);
    // Google may reorder candidates, so only check the set.
    try std.testing.expect(std.mem.startsWith(u8, resp, "/"));
    try std.testing.expect(std.mem.endsWith(u8, resp, "/"));
    const expected = [_][]const u8{ "千葉", "チバ", "千羽", "千波", "千馬" };
    var count: usize = 0;
    var it = std.mem.tokenizeScalar(u8, resp, '/');
    while (it.next()) |c| : (count += 1) {
        var found = false;
        for (expected) |e| {
            if (std.mem.eql(u8, c, e)) found = true;
        }
        try std.testing.expect(found);
    }
    try std.testing.expectEqual(expected.len, count);
}

test "test timeout" {
    const err = transliterateRequestTimeout(std.testing.io, std.testing.allocator, "ちば", .fromNanoseconds(1));
    try std.testing.expectError(error.Timeout, err);
}

test "test empty" {
    const err = transliterateRequest(std.testing.io, std.testing.allocator, "aaaaaaaaaaaaaaaaaaaaaaaaaaaa");
    try std.testing.expectError(error.NotFound, err);
}

test "test parseResponse =1+1" {
    const json_str =
        \\[
        \\  [
        \\    "=1+1",
        \\    [
        \\      "2",
        \\      "2=1+1",
        \\      "＝１＋１",
        \\      "=1+1"
        \\    ]
        \\  ]
        \\]
    ;

    const resp = try parseResponse(std.testing.allocator, json_str, "=1+1");
    defer std.testing.allocator.free(resp);
    try std.testing.expectEqualStrings("/2/2=1+1/＝１＋１/", resp);
}

test "test parseResponse unmatch 1" {
    const json_str =
        \\[
        \\  [
        \\    "=1+1",
        \\    [
        \\      "2",
        \\      "2=1+1",
        \\      "＝１＋１",
        \\      "=1+1"
        \\    ]
        \\  ]
        \\]
    ;

    if (parseResponse(std.testing.allocator, json_str, "1+1")) |_| {
        try std.testing.expect(false);
    } else |_| {}
}

test "test parseResponse unmatch 2" {
    const json_str =
        \\[
        \\  [
        \\    "=1+1",
        \\    [
        \\    ]
        \\  ]
        \\]
    ;

    if (parseResponse(std.testing.allocator, json_str, "1+1")) |_| {
        try std.testing.expect(false);
    } else |_| {}
}

test "test parseResponse unmatch 3" {
    const json_str =
        \\[
        \\  [
        \\    1,
        \\    [
        \\      "2",
        \\      "2=1+1",
        \\      "＝１＋１",
        \\      "=1+1"
        \\    ]
        \\  ]
        \\]
    ;

    if (parseResponse(std.testing.allocator, json_str, "1+1")) |_| {
        try std.testing.expect(false);
    } else |_| {}
}

test "test parseResponse unmatch 4" {
    const json_str =
        \\[
        \\  [
        \\    "=1+1",
        \\    "abc",
        \\  ]
        \\]
    ;

    if (parseResponse(std.testing.allocator, json_str, "1+1")) |_| {
        try std.testing.expect(false);
    } else |_| {}
}

test "test parseResponse unstructured 2" {
    const json_str =
        \\{
        \\  {
        \\    "=1+1",
        \\    -
        \\      "2",
        \\      "2=1+1",
        \\      "＝１＋１",
        \\      "=1+1"
        \\    ]
        \\  ]
        \\}
    ;

    if (parseResponse(std.testing.allocator, json_str, "1+1")) |_| {
        try std.testing.expect(false);
    } else |_| {}
}
