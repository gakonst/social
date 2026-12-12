const std = @import("std");
const api = @import("api.zig");
const Str = api.Str;
const eq = api.eq;
const fmt = api.fmt;
const max_items = 4096;
const MiB = 1024 * 1024;
var raw_queue: [4 * MiB + 1]u8 = undefined;
var raw_state: [4 * MiB + 1]u8 = undefined;
var parse_space: [24 * MiB]u8 = undefined;
var history: [max_items]Post = undefined;
var container_buf: [256]u8 = undefined;
var media_buf: [32]u8 = undefined;

const Item = struct {
    key: Str,
    topic: Str,
    caption: Str = "",
    image: ?Str = null,
    reel: ?Str = null,
    cover_url: ?Str = null,
    share_to_feed: ?bool = null,

    fn hasReelOptions(i: Item) bool {
        return i.cover_url != null or i.share_to_feed != null;
    }
    // Keep the original plan fields (including null image/reel). Both plans
    // and create requests omit unset Reel options, but preserve explicit false.
    pub fn jsonStringify(i: Item, w: *std.json.Stringify) !void {
        try w.beginObject();
        inline for (.{ "key", "topic", "caption", "image", "reel" }) |name| {
            try w.objectField(name);
            try w.write(@field(i, name));
        }
        try i.writeOptions(w);
        try w.endObject();
    }
    fn writeOptions(i: Item, w: *std.json.Stringify) !void {
        inline for (.{ "cover_url", "share_to_feed" }) |name| {
            if (@field(i, name)) |value| {
                try w.objectField(name);
                try w.write(value);
            }
        }
    }
};
const Reel = struct {
    item: Item,
    pub fn jsonStringify(r: Reel, w: *std.json.Stringify) !void {
        try w.beginObject();
        try w.objectField("video_url");
        try w.write(r.item.reel.?);
        try w.objectField("media_type");
        try w.write("REELS");
        try w.objectField("caption");
        try w.write(r.item.caption);
        try r.item.writeOptions(w);
        try w.endObject();
    }
};
fn validateAsset(url: Str) !void {
    for (url) |c| if (c <= ' ' or c == 127) return error.ExpectedHttpsAsset;
    const u = std.Uri.parse(url) catch return error.ExpectedHttpsAsset;
    if (!eq(u.scheme, "https") or u.host == null or u.host.?.isEmpty() or u.user != null) return error.ExpectedHttpsAsset;
}
const Queue = struct {
    hour_utc: u8,
    items: []const Item,
    fn validate(q: Queue) !void {
        if (q.hour_utc >= 24 or q.items.len > max_items) return error.InvalidQueue;
        for (q.items, 0..) |i, j| {
            if (!label(i.key) or !label(i.topic) or (i.image == null) == (i.reel == null)) return error.InvalidItem;
            if (try std.unicode.utf8CountCodepoints(i.caption) > 2200) return error.CaptionTooLong;
            if (i.reel == null and i.hasReelOptions()) return error.InstagramReelRequired;
            try validateAsset(i.image orelse i.reel.?);
            if (i.cover_url) |url| try validateAsset(url);
            for (q.items[0..j]) |prev| if (eq(i.key, prev.key)) return error.DuplicateKey;
        }
    }
};
fn label(s: Str) bool {
    return s.len > 0 and s.len <= 64 and api.validPath(s) and std.mem.indexOfScalar(u8, s, '/') == null;
}
const Sample = struct { likes: u64, comments: u64 };
const Phase = enum { creating, processing, publishing, failed, published };
const Post = struct {
    day: u32,
    key: Str,
    topic: Str,
    phase: Phase = .creating,
    container: Str = "",
    media: Str = "",
    sample: ?Sample = null,
};
const State = struct {
    account: Str,
    platform: api.Platform = .ig,
    posts: []Post,
    fn validate(s: State, id: Str) !void {
        if (!eq(s.account, id) or s.posts.len > max_items) return error.InvalidState;
        for (s.posts, 0..) |p, i| {
            if (!label(p.key) or !label(p.topic)) return error.InvalidLabel;
            if (i > 0 and p.day <= s.posts[i - 1].day) return error.InvalidOrder;
            for (s.posts[0..i]) |prev| if (eq(prev.key, p.key)) return error.RepeatedKey;
            if (p.phase == .published) {
                if (!api.numeric(p.media)) return error.BadMedia;
            } else {
                if (i + 1 != s.posts.len or p.sample != null or p.media.len != 0) return error.InvalidPending;
                if (p.phase != .creating and !validContainer(s.platform, p.container)) return error.BadContainer;
            }
            if (p.sample) |x| if (x.likes > 100_000_000_000 or x.comments > 100_000_000_000) return error.BadReaction;
        }
    }
};
// Fixed-point ranking is independent of wall clock, hash iteration and CPU.
// Every fifth decision explores the least sampled topic. Queue order breaks ties.
fn choose(items: []const Item, posts: []const Post) ?Item {
    var best: ?Item = null;
    var high: i64 = std.math.minInt(i64);
    outer: for (items) |i| {
        var points: i64 = 0;
        var count: i64 = 0;
        for (posts) |p| {
            if (eq(i.key, p.key)) continue :outer;
            if (!eq(i.topic, p.topic)) continue;
            if (p.sample) |x| {
                points += @intCast(x.likes + 3 * x.comments);
                count += 1;
            }
        }
        const score = if (posts.len % 5 == 0) -count else @divTrunc(points * 1000, count + 2);
        if (score > high) {
            best = i;
            high = score;
        }
    }
    return best;
}
const Disk = struct {
    dir: std.fs.Dir,
    name: Str,
    fn save(d: Disk, s: State) !void {
        try s.validate(s.account);
        const bytes = try api.json(s);
        if (bytes.len >= raw_state.len) return error.JournalFull;
        var buf: [4096]u8 = undefined;
        var af = try d.dir.atomicFile(d.name, .{ .mode = 0o600, .write_buffer = &buf });
        defer af.deinit();
        try af.file_writer.interface.writeAll(bytes);
        try af.flush();
        try af.file_writer.file.sync();
        try af.renameIntoPlace();
        try std.posix.fsync(d.dir.fd);
    }
};
fn load(comptime T: type, dir: std.fs.Dir, name: Str, buf: []u8, a: std.mem.Allocator) !T {
    const bytes = try dir.readFile(name, buf);
    if (bytes.len == buf.len) return error.FileTooLarge;
    return std.json.parseFromSliceLeaky(T, a, bytes, .{});
}
pub fn handles(op: Str) bool {
    return eq(op, "plan") or eq(op, "tick") or eq(op, "history") or eq(op, "resolve");
}
pub fn run(platform: api.Platform, op: Str, args: []const Str) !void {
    const inspect = eq(op, "history");
    const resolve = eq(op, "resolve");
    const commit = args.len > 0 and eq(args[args.len - 1], "--commit");
    if (inspect) {
        if (args.len != 2 or commit) return error.ExpectedAccountAndDirectory;
    } else if (resolve) {
        if (args.len != 5 or !commit) return error.ExpectedResolutionAndCommit;
    } else if ((args.len != 3 or commit) and !(args.len == 4 and commit and eq(op, "tick"))) return error.ExpectedAccountQueueAndDirectory;
    const id = args[0];
    if (platform == .tt) {
        if (!label(id)) return error.InvalidBusinessId;
    } else if (!api.numeric(id)) return error.ExpectedNumericAccount;
    const prefix: Str = if (platform == .tt) "tt-" else "";
    const folder = args[if (inspect or resolve) @as(usize, 1) else 2];
    var dir = try std.fs.cwd().openDir(folder, .{ .iterate = true });
    defer dir.close();
    var name: [80]u8 = undefined;
    var lock_name: [80]u8 = undefined;
    const d = Disk{ .dir = dir, .name = try fmt(&name, "{s}{s}.json", .{ prefix, id }) };
    const lock = if (commit) try dir.createFile(try fmt(&lock_name, "{s}{s}.lock", .{ prefix, id }), .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true, .mode = 0o600 }) else null;
    defer if (lock) |f| f.close();
    var fba = std.heap.FixedBufferAllocator.init(&parse_space);
    var s = load(State, dir, d.name, &raw_state, fba.allocator()) catch |err| switch (err) {
        error.FileNotFound => State{ .platform = platform, .account = id, .posts = history[0..0] },
        else => return err,
    };
    if (s.platform != platform) return error.WrongPlatform;
    try s.validate(id);
    if (inspect) return api.emit(s);
    const entry = @import("root");
    const now = if (@hasDecl(entry, "fixtureTime")) try entry.fixtureTime() else std.time.timestamp();
    if (now < 0) return error.BadClock;
    const day: u32 = @intCast(@divFloor(now, 86400));
    if (resolve) {
        try reconcile(&s, try std.fmt.parseInt(u32, args[2], 10), args[3], day);
        try d.save(s);
        return api.emit(s);
    }
    const q = try load(Queue, std.fs.cwd(), args[1], &raw_queue, fba.allocator());
    try q.validate();
    if (platform == .tt) for (q.items) |item| {
        if (item.reel == null) return error.TikTokRequiresVideo;
        if (item.hasReelOptions()) return error.InstagramReelRequired;
    };
    if (commit) _ = try api.Api.init(platform);
    var peer = Live{ .platform = platform, .account = id };
    const result = try step(&s, q, day, @intCast(@mod(@divFloor(now, 3600), 24)), commit, d, &peer);
    try api.emit(.{ .status = result.status, .next = result.next, .state = s });
}
fn reconcile(s: *State, when: u32, id: Str, day: u32) !void {
    if (s.posts.len == 0) return error.NoPendingItem;
    const p = &s.posts[s.posts.len - 1];
    if (p.phase == .published or p.day != when or day < when) return error.WrongPendingDay;
    if (eq(id, "not-published")) {
        s.posts = s.posts[0 .. s.posts.len - 1];
        return;
    }
    if (!api.numeric(id)) return error.InvalidMediaId;
    p.phase = .published;
    p.media = id;
    p.day = day;
}
const Result = struct { status: Str, next: ?Item = null };
fn step(s: *State, q: Queue, day: u32, hour: u8, commit: bool, d: anytype, peer: anytype) !Result {
    if (s.posts.len > 0) {
        const last = &s.posts[s.posts.len - 1];
        if (last.day > day) return error.ClockMovedBackwards;
        if (last.phase != .published) {
            if (!commit) return .{ .status = @tagName(last.phase) };
            return advance(s, last, day, d, peer);
        }
        if (last.day == day) return .{ .status = "already_published" };
    }
    if (hour < q.hour_utc) return .{ .status = "not_due" };
    var sampled = false;
    for (s.posts) |*p| {
        if (p.sample == null) {
            p.sample = try peer.sample(p.media);
            sampled = true;
        }
    }
    try s.validate(s.account);
    const item = choose(q.items, s.posts) orelse {
        // Retain the final sample even when there is no next asset.
        if (commit and sampled) try d.save(s.*);
        return .{ .status = "empty" };
    };
    if (!commit) return .{ .status = "planned", .next = item };
    const n = s.posts.len;
    if (n == history.len) return error.JournalFull;
    if (s.posts.ptr != history[0..].ptr) @memcpy(history[0..n], s.posts);
    history[n] = .{ .key = item.key, .topic = item.topic, .day = day };
    s.posts = history[0 .. n + 1];
    // Commit intent first. A lost response must never trigger a blind retry.
    try d.save(s.*);
    const id = try peer.create(s.account, item);
    if (!validContainer(s.platform, id)) return error.BadContainer;
    history[n].container = try fmt(&container_buf, "{s}", .{id});
    history[n].phase = .processing;
    try d.save(s.*);
    return .{ .status = "processing" };
}
fn validContainer(platform: api.Platform, id: Str) bool {
    if (platform == .ig) return api.numeric(id);
    if (id.len == 0 or id.len > container_buf.len) return false;
    for (id) |c| if (c < 33 or c > 126) return false;
    return true;
}
const Processing = union(enum) { waiting, ready, failed, published: Str, already_published, inbox };
fn advance(s: *State, p: *Post, day: u32, d: anytype, peer: anytype) !Result {
    if (p.phase != .processing) return error.ReconciliationRequired;
    switch (try peer.status(p.container)) {
        .waiting => return .{ .status = "processing" },
        .failed => {
            p.phase = .failed;
            try d.save(s.*);
            return error.ContainerFailed;
        },
        .inbox => return .{ .status = "awaiting_creator" },
        .published => |media| {
            if (s.platform != .tt) return error.UnexpectedStatus;
            return record(s, p, day, d, media);
        },
        .already_published => {
            // Instagram reports the container ID, not the published media ID.
            // Require a verified resolution instead of ever publishing again.
            p.phase = .publishing;
            try d.save(s.*);
            return error.ReconciliationRequired;
        },
        .ready => if (s.platform != .ig) return error.UnexpectedStatus,
    }
    p.phase = .publishing;
    try d.save(s.*);
    const id = try peer.publish(s.account, p.container);
    return record(s, p, day, d, id);
}
fn record(s: *State, p: *Post, day: u32, d: anytype, id: Str) !Result {
    if (!api.numeric(id)) return error.BadMedia;
    p.media = try fmt(&media_buf, "{s}", .{id});
    p.phase = .published;
    p.day = day;
    try d.save(s.*);
    return .{ .status = "published" };
}
const Live = struct {
    platform: api.Platform,
    account: Str,
    fn ttGet(self: Live, edge: Str, params: api.Params) !api.Value {
        var p = params;
        try p.set("business_id", self.account);
        const doc = try (try api.Api.init(.tt)).request(.GET, edge, p, null);
        return api.field(doc, "data");
    }
    fn ttSample(self: Live, id: Str) !Sample {
        var params = api.Params{};
        try params.set("fields", "[\"item_id\",\"likes\",\"comments\"]");
        try params.set("filters", try api.json(.{ .video_ids = .{id} }));
        const data = try self.ttGet("business/video/list", params);
        const rows = api.field(data, "videos");
        if (rows != .array or rows.array.items.len != 1) return error.MissingReaction;
        const row = rows.array.items[0];
        if (!eq(api.string(api.field(row, "item_id")), id)) return error.WrongVideo;
        return counts(api.field(row, "likes"), api.field(row, "comments"));
    }
    fn ttStatus(self: Live, id: Str) !Processing {
        var params = api.Params{};
        try params.set("publish_id", id);
        const data = try self.ttGet("business/publish/status", params);
        const status_code = api.string(api.field(data, "status"));
        if (eq(status_code, "PROCESSING_DOWNLOAD")) return .waiting;
        if (eq(status_code, "SEND_TO_USER_INBOX")) return .inbox;
        if (eq(status_code, "FAILED")) return .failed;
        if (!eq(status_code, "PUBLISH_COMPLETE")) return error.UnknownContainerStatus;
        const posts = api.field(data, "post_ids");
        if (posts == .null or (posts == .array and posts.array.items.len == 0)) return .waiting;
        if (posts != .array or posts.array.items.len != 1) return error.AmbiguousPost;
        return .{ .published = api.string(posts.array.items[0]) };
    }
    fn get(id: Str, fields: Str) !api.Value {
        var params = api.Params{};
        try params.set("fields", fields);
        return (try api.Api.init(.ig)).request(.GET, id, params, null);
    }
    fn send(id: Str, edge: Str, body: Str) !Str {
        var path: [64]u8 = undefined;
        const doc = try (try api.Api.init(.ig)).request(.POST, try fmt(&path, "{s}/{s}", .{ id, edge }), .{}, body);
        return api.string(api.field(doc, "id"));
    }
    fn sample(self: Live, id: Str) !Sample {
        if (self.platform == .tt) return self.ttSample(id);
        const v = try get(id, "like_count,comments_count");
        return counts(api.field(v, "like_count"), api.field(v, "comments_count"));
    }
    fn counts(likes: api.Value, comments: api.Value) !Sample {
        if (likes != .integer or comments != .integer or likes.integer < 0 or comments.integer < 0) return error.MissingReaction;
        return .{ .likes = @intCast(likes.integer), .comments = @intCast(comments.integer) };
    }
    fn create(self: Live, id: Str, item: Item) !Str {
        if (self.platform == .tt) {
            const body = try api.json(.{ .business_id = id, .video_url = item.reel orelse return error.TikTokRequiresVideo, .post_info = .{ .caption = item.caption } });
            const doc = try (try api.Api.init(.tt)).request(.POST, "business/video/publish", .{}, body);
            return api.string(api.field(api.field(doc, "data"), "share_id"));
        }
        const payload = if (item.image) |url|
            try api.json(.{ .image_url = url, .caption = item.caption })
        else
            try api.json(Reel{ .item = item });
        return send(id, "media", payload);
    }
    fn status(self: Live, id: Str) !Processing {
        if (self.platform == .tt) return self.ttStatus(id);
        const v = try get(id, "status_code");
        const code = api.string(api.field(v, "status_code"));
        if (eq(code, "FINISHED")) return .ready;
        if (eq(code, "PUBLISHED")) return .already_published;
        if (eq(code, "IN_PROGRESS")) return .waiting;
        if (eq(code, "ERROR") or eq(code, "EXPIRED")) return .failed;
        return error.UnknownContainerStatus;
    }
    fn publish(_: Live, id: Str, container: Str) !Str {
        return send(id, "media_publish", try api.json(.{ .creation_id = container }));
    }
};

const test_items = [_]Item{
    .{ .key = "a", .topic = "x", .image = "https://example.org/a.jpg" },
    .{ .key = "b", .topic = "y", .reel = "https://example.org/b.mp4" },
    .{ .key = "c", .topic = "x", .image = "https://example.org/c.jpg" },
    .{ .key = "d", .topic = "y", .image = "https://example.org/d.jpg" },
    .{ .key = "e", .topic = "x", .image = "https://example.org/e.jpg" },
    .{ .key = "f", .topic = "y", .image = "https://example.org/f.jpg" },
};
const test_queue = Queue{ .items = &test_items, .hour_utc = 6 };
test "policy follows reactions and never reuses a key" {
    try test_queue.validate();
    const posts = [_]Post{.{ .day = 1, .key = "old", .topic = "y", .phase = .published, .media = "1", .sample = .{ .likes = 0, .comments = 4 } }};
    try std.testing.expectEqualStrings("b", choose(&test_items, &posts).?.key);
    try std.testing.expectEqualStrings("a", choose(&test_items, &(posts ** 5)).?.key);
    try std.testing.expectError(error.DuplicateKey, (Queue{ .hour_utc = 0, .items = &.{ test_items[0], test_items[0] } }).validate());
}
// Simulated durable storage serializes on every successful write. Each tick
// reloads from bytes, discarding all process state, even on success.
const Sim = struct {
    prng: std.Random.DefaultPrng,
    bytes: [8192]u8 = undefined,
    n: usize = 0,
    writes: usize = 0,
    publishes: usize = 0,
    creates: usize = 0,
    last_key: Str = "",
    digest: std.hash.Wyhash = std.hash.Wyhash.init(0),
    fn fault(m: *Sim) bool {
        return m.prng.random().uintLessThan(u8, 8) == 0;
    }
    fn save(m: *Sim, s: State) !void {
        try s.validate("7");
        if (m.fault()) return error.StorageLost;
        const b = try api.json(s);
        @memcpy(m.bytes[0..b.len], b);
        m.n = b.len;
        m.digest.update(b);
    }
    fn restore(m: *Sim) !State {
        if (m.n == 0) return .{ .account = "7", .posts = history[0..0] };
        @memcpy(raw_state[0..m.n], m.bytes[0..m.n]);
        var fba = std.heap.FixedBufferAllocator.init(&parse_space);
        return std.json.parseFromSliceLeaky(State, fba.allocator(), raw_state[0..m.n], .{});
    }
    fn sample(m: *Sim, _: Str) !Sample {
        if (m.fault()) return error.Offline;
        return .{ .likes = m.prng.random().int(u8), .comments = m.prng.random().int(u8) };
    }
    fn create(m: *Sim, _: Str, item: Item) !Str {
        try std.testing.expect(m.creates == m.publishes);
        m.last_key = item.key;
        m.creates += 1;
        m.writes += 1;
        if (m.fault()) return error.LostReply;
        return "42";
    }
    fn status(m: *Sim, _: Str) !Processing {
        if (m.fault()) return error.Offline;
        return if (m.fault()) .waiting else .ready;
    }
    fn publish(m: *Sim, _: Str, c: Str) !Str {
        try std.testing.expectEqualStrings("42", c);
        try std.testing.expect(m.publishes + 1 == m.creates);
        m.publishes += 1;
        m.writes += 1;
        if (m.fault()) return error.LostReply;
        return "101";
    }
};
fn simulation(seed: u64) !u64 {
    var m = Sim{ .prng = std.Random.DefaultPrng.init(seed) };
    for (0..128) |tick| {
        var s = try m.restore();
        try s.validate("7");
        const day: u32 = @intCast(1 + tick / 8);
        const hour: u8 = @intCast((tick % 8) * 3);
        _ = step(&s, test_queue, day, hour, true, &m, &m) catch |err| switch (err) {
            error.StorageLost, error.Offline, error.LostReply => continue,
            error.ReconciliationRequired => {
                const p = &s.posts[s.posts.len - 1];
                try std.testing.expectEqualStrings(m.last_key, p.key);
                if (p.phase == .creating) {
                    p.container = "42";
                    p.phase = .processing;
                } else {
                    try std.testing.expectEqual(Phase.publishing, p.phase);
                    try reconcile(&s, p.day, "101", day);
                }
                m.save(s) catch |e| if (e != error.StorageLost) return e;
                continue;
            },
            else => return err,
        };
    }
    const final = try m.restore();
    try final.validate("7");
    try std.testing.expectEqual(test_items.len, m.publishes);
    try std.testing.expectEqual(test_items.len * 2, m.writes);
    try std.testing.expectEqual(Phase.published, final.posts[final.posts.len - 1].phase);
    return m.digest.final();
}
test "DST: dropped responses, failed commits, delayed processing and restarts" {
    for (0..64) |seed| {
        const first = try simulation(seed);
        try std.testing.expectEqual(first, try simulation(seed));
    }
}
test "atomic journal round trip" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const d = Disk{ .dir = tmp.dir, .name = "7.json" };
    var posts = [_]Post{.{ .key = "test", .topic = "x", .day = 33 }};
    try d.save(.{ .account = "7", .posts = &posts });
    var fba = std.heap.FixedBufferAllocator.init(&parse_space);
    const s = try load(State, tmp.dir, d.name, &raw_state, fba.allocator());
    try s.validate("7");
    try std.testing.expectEqualStrings("test", s.posts[0].key);
}
