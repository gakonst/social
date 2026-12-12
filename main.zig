const std = @import("std");
const api = @import("api.zig");
const loop = @import("loop.zig");
const web = @import("web.zig");
const eq = api.eq;
const Str = api.Str;
const catalog = @embedFile("queries.txt");
const help =
    \\social list [filter]
    \\social ig web profile HANDLE | insights MEDIA_ID < view.json
    \\social ig web options|insights-link|remove-grid HANDLE CODE [--commit] < view.json
    \\social ig web compose HANDLE STEP < view.json
    \\social ig web picker FOLDER FILE select|open < view.json
    \\social ig|meta|tt get PATH [key=value ...] [--all]
    \\social ig|meta|tt ALIAS [ID] [key=value ...] [--all]
    \\social ig|meta|tt post-json|delete-json PATH --commit < body.json
    \\social ig|tt plan|tick ACCOUNT QUEUE.json STATE_DIR [--commit]
    \\social ig|tt history ACCOUNT STATE_DIR
    \\social ig|tt resolve ACCOUNT STATE_DIR UTC_DAY MEDIA_ID|not-published --commit
    \\
    \\Set SOCIAL_IG_TOKEN, SOCIAL_META_TOKEN or SOCIAL_TT_TOKEN.
    \\--all streams one JSON document per page. Use list for fields and defaults.
    \\tick advances one step; without --commit it only plans.
    \\
;
pub fn main() void {
    run() catch |err| {
        std.debug.print("{{\"error\":\"{s}\"}}\n", .{@errorName(err)});
        std.process.exit(1);
    };
}
fn run() !void {
    var args: [80]Str = undefined;
    var it = std.process.args();
    _ = it.skip();
    var n: usize = 0;
    while (it.next()) |arg| {
        if (n == args.len) return error.TooManyArguments;
        args[n] = arg;
        n += 1;
    }
    const out = std.fs.File.stdout();
    if (n == 0 or eq(args[0], "--help") or eq(args[0], "help")) return out.writeAll(help);
    if (eq(args[0], "list")) {
        var lines = std.mem.tokenizeScalar(u8, catalog, '\n');
        while (lines.next()) |line| {
            if (n == 1 or std.mem.indexOf(u8, line, args[1]) != null) {
                try out.writeAll(line);
                try out.writeAll("\n");
            }
        }
        return;
    }
    if (n < 2) return error.MissingCommand;
    const platform = std.meta.stringToEnum(api.Platform, args[0]) orelse return error.InvalidPlatform;
    const op = args[1];
    if (platform == .ig and eq(op, "web")) return web.run(args[2..n]);
    if (platform != .meta and loop.handles(op)) return loop.run(platform, op, args[2..n]);
    if (eq(op, "post-json") or eq(op, "delete-json")) {
        if (n != 4 or !eq(args[3], "--commit")) return error.CommitRequired;
        return mutate(try api.Api.init(platform), op, args[2]);
    }
    var q = Query{};
    try q.parse(platform, op, args[2..n]);
    try q.execute(try api.Api.init(platform));
}
var input: [1024 * 1024 + 1]u8 = undefined;
var validation: [8 * 1024 * 1024]u8 = undefined;
fn mutate(a: api.Api, op: Str, path: Str) !void {
    const n = try std.fs.File.stdin().readAll(&input);
    if (n == input.len) return error.BodyTooLarge;
    var fba = std.heap.FixedBufferAllocator.init(&validation);
    const doc = try std.json.parseFromSliceLeaky(api.Value, fba.allocator(), input[0..n], .{});
    if (doc != .object) return error.ExpectedObject;
    var result = if (eq(op, "post-json"))
        try a.request(.POST, path, .{}, input[0..n])
    else
        try delete(a, path, doc);
    try api.scrub(&result, 0);
    try api.emit(result);
}
// Zig 0.15 HTTP sends DELETE without a body. Keep structured parameters
// as compact JSON and pass scalar strings without JSON quoting.
fn delete(a: api.Api, path: Str, doc: api.Value) !api.Value {
    var params = api.Params{};
    var values: [32768]u8 = undefined;
    var w = std.Io.Writer.fixed(&values);
    for (doc.object.keys(), doc.object.values()) |key, value| {
        const start = w.end;
        if (value == .string) try w.writeAll(value.string) else try std.json.Stringify.value(value, .{}, &w);
        try params.set(key, w.buffered()[start..]);
    }
    return a.request(.DELETE, path, params, null);
}

const Query = struct {
    buf: [1024]u8 = undefined,
    path: Str = "",
    params: api.Params = .{},
    all: bool = false,
    fn parse(q: *Query, platform: api.Platform, op: Str, args: []const Str) !void {
        var rest = args;
        if (eq(op, "get")) {
            if (rest.len == 0) return error.MissingPath;
            q.path = rest[0];
            rest = rest[1..];
        } else {
            var lines = std.mem.tokenizeScalar(u8, catalog, '\n');
            while (lines.next()) |line| {
                var f = std.mem.tokenizeScalar(u8, line, ' ');
                const name = f.next().?;
                if (!eq(name, @tagName(platform)) and !(platform == .meta and eq(name, "ig"))) continue;
                if (!eq(f.next().?, op)) continue;
                q.path = f.next().?;
                if (std.mem.startsWith(u8, q.path, ":id")) {
                    if (rest.len == 0 or !api.validPath(rest[0]) or std.mem.indexOfAny(u8, rest[0], "/=") != null or rest[0][0] == '-') return error.ExpectedId;
                    q.path = try api.fmt(&q.buf, "{s}{s}", .{ rest[0], q.path[3..] });
                    rest = rest[1..];
                }
                while (f.next()) |arg| try q.params.add(arg);
                break;
            }
        }
        if (!api.validPath(q.path)) return error.InvalidQuery;
        for (rest) |arg| {
            if (eq(arg, "--all")) q.all = true else try q.params.add(arg);
        }
    }
    fn execute(q: *Query, a: api.Api) !void {
        var cursor: [8192]u8 = undefined;
        var seen: [100]u64 = undefined;
        for (0..seen.len) |i| {
            var doc = try a.request(.GET, q.path, q.params, null);
            const more = if (q.all) try next(doc, a.platform == .tt, &cursor) else null;
            try api.scrub(&doc, 0);
            try api.emit(doc);
            const pair = more orelse return;
            const hash = std.hash.Wyhash.hash(0, pair.v);
            if (std.mem.indexOfScalar(u64, seen[0..i], hash) != null) return error.CursorCycle;
            seen[i] = hash;
            try q.params.set(pair.k, pair.v);
        }
        return error.PageLimit;
    }
};
const Pair = struct { k: Str, v: Str };
fn next(doc: api.Value, tt: bool, buf: []u8) !?Pair {
    const f = api.field;
    if (tt) {
        const data = f(doc, "data");
        const info = f(data, "page_info");
        if (info != .null) {
            const page = f(info, "page");
            const total = f(info, "total_page");
            if (page != .integer or total != .integer or page.integer < 1 or total.integer < 0) return error.BadPage;
            if (page.integer >= total.integer) return null;
            return .{ .k = "page", .v = try api.fmt(buf, "{d}", .{page.integer + 1}) };
        }
        const more = f(data, "has_more");
        if (more != .bool or !more.bool) return null;
        const c = f(data, "cursor");
        if (c == .integer) return .{ .k = "cursor", .v = try api.fmt(buf, "{d}", .{c.integer}) };
        if (api.string(c).len == 0) return error.BadCursor;
        return .{ .k = "cursor", .v = try api.fmt(buf, "{s}", .{c.string}) };
    }
    const p = f(doc, "paging");
    if (api.string(f(p, "next")).len == 0) return null;
    const after = api.string(f(f(p, "cursors"), "after"));
    if (after.len == 0) return error.NonCursorPagination;
    return .{ .k = "after", .v = try api.fmt(buf, "{s}", .{after}) };
}
test "catalog and overrides" {
    var lines = std.mem.tokenizeScalar(u8, catalog, '\n');
    while (lines.next()) |line| {
        var f = std.mem.tokenizeScalar(u8, line, ' ');
        const platform = std.meta.stringToEnum(api.Platform, f.next().?).?;
        const op = f.next().?;
        const id = std.mem.startsWith(u8, f.next().?, ":id");
        var q = Query{};
        try q.parse(platform, op, if (id) &.{ "123", "fields=x", "--all" } else &.{ "fields=x", "--all" });
        try std.testing.expect(q.all);
        const url = try q.params.url("https://example.org", "v1", q.path, platform == .tt);
        try std.testing.expect(std.mem.indexOf(u8, url, "fields=x") != null);
    }
}
test "paging and credentials" {
    var fba = std.heap.FixedBufferAllocator.init(&validation);
    var doc = try std.json.parseFromSliceLeaky(api.Value, fba.allocator(),
        \\{"paging":{"next":"https://example.org","cursors":{"after":"x+"}},"data":[{"access_token":"hidden"}]}
    , .{});
    var buf: [20]u8 = undefined;
    try std.testing.expectEqualStrings("x+", (try next(doc, false, &buf)).?.v);
    try api.scrub(&doc, 0);
    try std.testing.expect(std.mem.indexOf(u8, try api.json(doc), "hidden") == null);
    try std.testing.expect(!api.validPath("../x"));
}
test {
    _ = loop;
    _ = web;
    _ = @import("picker.zig");
}
