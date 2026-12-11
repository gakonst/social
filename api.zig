const std = @import("std");
pub const Str = []const u8;
pub const Value = std.json.Value;
pub const eq = struct {
    fn eql(a: Str, b: Str) bool {
        return std.mem.eql(u8, a, b);
    }
}.eql;
pub const fmt = std.fmt.bufPrint;
const MiB = 1024 * 1024;
// One synchronous exchange. No pointers into this region survive the next call.
var scratch: [32 * MiB]u8 = undefined;
var response: [4 * MiB]u8 = undefined;
var encoded: [8 * MiB]u8 = undefined;
var target: [32768]u8 = undefined;
pub fn json(v: anytype) !Str {
    var w = std.Io.Writer.fixed(&encoded);
    try std.json.Stringify.value(v, .{}, &w);
    return w.buffered();
}
pub fn emit(v: anytype) !void {
    const out = std.fs.File.stdout();
    try out.writeAll(try json(v));
    try out.writeAll("\n");
}
pub fn field(v: Value, k: Str) Value {
    return if (v == .object) v.object.get(k) orelse .null else .null;
}
pub fn string(v: Value) Str {
    return if (v == .string) v.string else "";
}
pub fn numeric(id: Str) bool {
    if (id.len == 0 or id.len > 32) return false;
    for (id) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}
fn safe(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.';
}
pub fn validPath(s: Str) bool {
    var it = std.mem.splitScalar(u8, s, '/');
    while (it.next()) |part| {
        if (part.len == 0 or eq(part, ".") or eq(part, "..")) return false;
        for (part) |c| if (!safe(c)) return false;
    }
    return true;
}
pub const Params = struct {
    pairs: [64]struct { k: Str, v: Str } = undefined,
    n: usize = 0,
    pub fn set(p: *Params, k: Str, v: Str) !void {
        if (k.len == 0 or std.ascii.eqlIgnoreCase(k, "method") or std.ascii.eqlIgnoreCase(k, "access_token")) return error.InvalidParameter;
        for (k) |c| if (!safe(c)) return error.InvalidParameter;
        for (p.pairs[0..p.n]) |*pair| if (eq(k, pair.k)) {
            pair.v = v;
            return;
        };
        if (p.n == p.pairs.len) return error.TooManyParameters;
        p.pairs[p.n] = .{ .k = k, .v = v };
        p.n += 1;
    }
    pub fn add(p: *Params, arg: Str) !void {
        const i = std.mem.indexOfScalar(u8, arg, '=') orelse return error.ExpectedKeyEqualsValue;
        try p.set(arg[0..i], arg[i + 1 ..]);
    }
    pub fn url(p: *const Params, root: Str, version: Str, path: Str, tt: bool) !Str {
        if (!validPath(path)) return error.InvalidPath;
        var w = std.Io.Writer.fixed(&target);
        try w.print("{s}/{s}/{s}", .{ root, version, path });
        if (tt) try w.writeByte('/');
        for (p.pairs[0..p.n], 0..) |pair, i| {
            try w.writeByte(if (i == 0) '?' else '&');
            try w.writeAll(pair.k);
            try w.writeByte('=');
            try std.Uri.Component.percentEncode(&w, pair.v, safe);
        }
        return w.buffered();
    }
};
pub const Platform = enum { ig, meta, tt };
pub const Api = struct {
    platform: Platform,
    version: Str,
    token: Str,
    pub fn init(platform: Platform) !Api {
        const token = std.posix.getenv(switch (platform) {
            .ig => "SOCIAL_IG_TOKEN",
            .meta => "SOCIAL_META_TOKEN",
            .tt => "SOCIAL_TT_TOKEN",
        }) orelse return error.MissingToken;
        if (token.len == 0 or token.len > 8192) return error.InvalidToken;
        for (token) |c| if (c < 33 or c > 126) return error.InvalidToken;
        const v: Str = std.posix.getenv(switch (platform) {
            .ig => "SOCIAL_IG_VERSION",
            .meta => "SOCIAL_META_VERSION",
            .tt => "SOCIAL_TT_VERSION",
        }) orelse if (platform == .tt) @as(Str, "v1.3") else "v27.0";
        if (v.len < 2 or v[0] != 'v') return error.InvalidVersion;
        for (v[1..]) |c| if (c != '.' and !std.ascii.isDigit(c)) return error.InvalidVersion;
        return .{ .platform = platform, .version = v, .token = token };
    }
    pub fn request(a: Api, method: std.http.Method, path: Str, p: Params, body: ?Str) !Value {
        const entry = @import("root");
        var buf: [64]u8 = undefined;
        const root: Str = if (@hasDecl(entry, "fixtureRoot"))
            try entry.fixtureRoot(&buf, a.platform)
        else switch (a.platform) {
            .ig => "https://graph.instagram.com",
            .meta => "https://graph.facebook.com",
            .tt => "https://business-api.tiktok.com/open_api",
        };
        const tt = a.platform == .tt;
        const url = try p.url(root, a.version, path, tt);
        return a.exchange(method, url, body);
    }
    fn exchange(a: Api, method: std.http.Method, url: Str, body: ?Str) !Value {
        const tt = a.platform == .tt;
        var fba = std.heap.FixedBufferAllocator.init(&scratch);
        var client = std.http.Client{ .allocator = fba.allocator() };
        defer client.deinit();
        var bearer: [8200]u8 = undefined;
        const auth = std.http.Header{ .name = if (tt) "Access-Token" else "Authorization", .value = if (tt) a.token else try fmt(&bearer, "Bearer {s}", .{a.token}) };
        var w = std.Io.Writer.fixed(&response);
        const res = try client.fetch(.{
            .location = .{ .url = url },
            .method = method,
            .payload = body,
            .response_writer = &w,
            .redirect_behavior = .unhandled,
            .keep_alive = false,
            .extra_headers = &.{auth},
            .headers = .{ .content_type = if (body != null) .{ .override = "application/json" } else .omit },
        });
        const bytes = w.buffered();
        const doc = std.json.parseFromSliceLeaky(Value, fba.allocator(), bytes, .{}) catch |err| {
            std.debug.print("HTTP {d}: invalid or oversized JSON response\n", .{@intFromEnum(res.status)});
            return err;
        };
        const code = if (tt) field(doc, "code") else field(field(doc, "error"), "code");
        if (res.status.class() != .success or doc != .object or field(doc, "error") != .null or (tt and (code != .integer or code.integer != 0))) {
            std.debug.print("HTTP {d}, API code {d}\n", .{ @intFromEnum(res.status), if (code == .integer) code.integer else -1 });
            return error.PlatformRejected;
        }
        return doc;
    }
};
pub fn scrub(v: *Value, depth: usize) !void {
    if (depth > 64) return error.TooDeep;
    switch (v.*) {
        .object => {
            _ = v.object.orderedRemove("access_token");
            if (v.object.getPtr("paging")) |p| if (p.* == .object) {
                _ = p.object.orderedRemove("next");
                _ = p.object.orderedRemove("previous");
            };
            for (v.object.values()) |*child| try scrub(child, depth + 1);
        },
        .array => for (v.array.items) |*child| try scrub(child, depth + 1),
        else => {},
    }
}

const Fixture = struct {
    server: std.net.Server,
    request_buf: [4096]u8 = undefined,
    n: usize = 0,
    fn serve(f: *Fixture) void {
        const conn = f.server.accept() catch return;
        defer conn.stream.close();
        while (f.n < f.request_buf.len) {
            const n = conn.stream.read(f.request_buf[f.n..]) catch return;
            if (n == 0) return;
            f.n += n;
            if (std.mem.indexOf(u8, f.request_buf[0..f.n], "\r\n\r\n") != null) break;
        }
        const body = "{\"id\":\"123456789012345678\",\"code\":0}";
        var buf: [512]u8 = undefined;
        const reply = fmt(&buf, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body }) catch unreachable;
        conn.stream.writeAll(reply) catch return;
    }
};
test "HTTP wire format, headers and exact identifiers" {
    const address = std.net.Address.initIp4(.{ 127, 0, 0, 1 }, 0);
    for ([_]Platform{ .ig, .tt }) |platform| {
        var f = Fixture{ .server = try address.listen(.{}) };
        defer f.server.deinit();
        var buf: [80]u8 = undefined;
        const root = try fmt(&buf, "http://127.0.0.1:{d}", .{f.server.listen_address.getPort()});
        var p = Params{};
        try p.set("fields", "a,b+");
        const a = Api{ .platform = platform, .token = "fixture", .version = "v1" };
        const url = try p.url(root, a.version, "me", platform == .tt);
        const thread = try std.Thread.spawn(.{}, Fixture.serve, .{&f});
        const result = a.exchange(.GET, url, null);
        thread.join();
        const doc = try result;
        try std.testing.expectEqualStrings("123456789012345678", string(field(doc, "id")));
        const request = f.request_buf[0..f.n];
        const expected: Str = if (platform == .tt) "Access-Token: fixture" else "Authorization: Bearer fixture";
        try std.testing.expect(std.mem.indexOf(u8, request, expected) != null);
        try std.testing.expect(std.mem.indexOf(u8, request, "fields=a%2Cb%2B") != null);
    }
}
