// A one-step transport for an already signed-in browser. The host owns browser
// access, native file selection and the durable journal. We never read cookies.
const std = @import("std");
const api = @import("api.zig");
const Str = api.Str;
const eq = api.eq;
const starts = std.mem.startsWith;
const Snapshot = struct {
    url: Str,
    snapshot: Str,
    caption: ?Str = null,
};
var raw: [256 * 1024 + 1]u8 = undefined;
var storage: [1024 * 1024]u8 = undefined;
const base = "https://www.instagram.com/";

pub fn run(args: []const Str) !void {
    if (args.len < 2) return error.MissingCommand;
    const n = try std.fs.File.stdin().readAll(&raw);
    if (n == raw.len) return error.SnapshotTooLarge;
    var alloc = std.heap.FixedBufferAllocator.init(&storage);
    const s = try std.json.parseFromSliceLeaky(Snapshot, alloc.allocator(), raw[0..n], .{});
    if (!starts(u8, s.url, base)) return error.WrongOrigin;
    const op = args[0];
    if (eq(op, "picker")) return @import("picker.zig").run(s.snapshot, args);
    const id = args[1];
    var buf: [256]u8 = undefined;
    const path = s.url[base.len..];
    if (eq(op, "insights")) {
        if (args.len != 2 or !api.numeric(id) or !eq(path, try api.fmt(&buf, "insights/media/{s}/", .{id}))) return error.WrongMedia;
        const m = try metrics(s.snapshot);
        return api.emit(.{ .media = id, .metrics = m });
    }
    if (!handle(id)) return error.BadUsername;
    if (eq(op, "upload-photo")) {
        if (args.len != 3 or !eq(args[2], "--commit")) return error.CommitRequired;
        if (!eq(path, "accounts/edit/") or !has(s.snapshot, "- heading \"Change profile photo\"") or !has(s.snapshot, "- dialog\n")) return error.WrongView;
        return click(s.snapshot, "button", "Upload photo", true);
    }
    if (eq(op, "bio") or eq(op, "save-bio") or eq(op, "photo")) {
        if (!eq(path, "accounts/edit/") or !has(s.snapshot, "- heading \"Edit profile\"")) return error.WrongView;
        _ = try ref(s.snapshot, "link", try api.fmt(&buf, "{s}'s profile picture", .{id}));
        if (!has(s.snapshot, try api.fmt(&buf, "- text: \"{s}\"\n", .{id}))) return error.WrongAccount;
        if (eq(op, "photo") and args.len == 3 and eq(args[2], "--commit")) return click(s.snapshot, "button", "Change photo", true);
        const bio = s.caption orelse return error.MissingBio;
        if ((try std.unicode.utf8CountCodepoints(bio)) > 150 or std.mem.trim(u8, bio, " \t\n\r").len == 0) return error.InvalidBio;
        const box = try ref(s.snapshot, "textbox", "Bio");
        if (eq(op, "bio") and args.len == 2) return api.emit(.{ .action = "type", .ref = box, .text = bio, .label = "Bio", .external = false });
        if (!eq(op, "save-bio") or args.len != 3 or !eq(args[2], "--commit")) return error.CommitRequired;
        var normal: [600]u8 = undefined;
        const flat = try flatten(bio, &normal);
        var expect: [750]u8 = undefined;
        if (!has(s.snapshot, try api.fmt(&expect, "- textbox \"Bio\" [ref={s}]: \"{s}\"\n", .{ box, flat }))) return error.VerifyBio;
        return click(s.snapshot, "button", "Submit", true);
    }
    if (eq(op, "profile") or eq(op, "compose")) {
        if (!eq(path, try api.fmt(&buf, "{s}/", .{id}))) return error.WrongAccount;
        if (eq(op, "profile")) {
            const p = try profile(s.snapshot, id);
            if (args.len != 2) return error.InvalidArguments;
            return api.emit(p);
        }
        if (args.len < 3) return error.MissingCommand;
        const step = args[2];
        if (eq(step, "new") or eq(step, "post")) {
            _ = try profile(s.snapshot, id);
        } else {
            // An open create dialog hides the surrounding page from the
            // accessibility tree. Require the verified profile URL throughout.
            if (!has(s.snapshot, "- dialog ") or !has(s.snapshot, "- button \"Close\"")) return error.NoComposer;
        }
        if (eq(step, "new") and args.len == 3) return click(s.snapshot, "link", if (has(s.snapshot, "- link \"New post Create\" [ref=")) "New post Create" else "New post", false);
        if (eq(step, "post") and args.len == 3) return click(s.snapshot, "link", if (has(s.snapshot, "- link \"Post Post\" [ref=")) "Post Post" else "Post", false);
        if (eq(step, "media") and args.len == 3 and has(s.snapshot, "- dialog \"Create new post\"")) return click(s.snapshot, "button", "Select from computer", false);
        if (eq(step, "cover") and args.len == 3 and has(s.snapshot, "Cover photo")) return click(s.snapshot, "button", "Select from computer", false);
        if (eq(step, "crop") and args.len == 3) return click(s.snapshot, "button", "Select crop", false);
        if (eq(step, "original") and args.len == 3) return click(s.snapshot, "button", if (has(s.snapshot, "Original Photo outline icon")) "Original Photo outline icon" else "Original", false);
        if (eq(step, "portrait") and args.len == 3 and has(s.snapshot, "- dialog \"Crop\"")) return click(s.snapshot, "button", "9:16 Crop portrait icon", false);
        if (eq(step, "next") and args.len == 3) return click(s.snapshot, "button", "Next", false);
        if (eq(step, "sound") and args.len == 3) {
            if (!has(s.snapshot, "- dialog \"Edit\"") or !has(s.snapshot, "- text: \"Sound on\"\n  - switch [checked] [ref=")) return error.UnverifiedSound;
            return api.emit(.{ .sound = true });
        }
        if (eq(step, "caption") or eq(step, "share") or eq(step, "verify")) {
            _ = try composer(s.snapshot, id);
            const caption = s.caption orelse return error.MissingCaption;
            const char_count = try std.unicode.utf8CountCodepoints(caption);
            if (std.mem.trim(u8, caption, " \r\n\t").len == 0 or char_count > 2200) return error.InvalidCaption;
            const field_ref = try ref(s.snapshot, "textbox", "Add a caption...");
            if (eq(step, "caption") and args.len == 3) {
                _ = try ref(s.snapshot, "button", "0/2,200");
                return api.emit(.{ .action = "type", .ref = field_ref, .text = caption, .label = "Caption", .external = false });
            }
            if (eq(step, "verify") and args.len == 3) {
                try checkCaption(s.snapshot, caption, field_ref);
                return api.emit(.{ .verified = true });
            }
            if (!eq(step, "share") or args.len != 4 or !eq(args[3], "--commit")) return error.CommitRequired;
            try checkCaption(s.snapshot, caption, field_ref);
            return click(s.snapshot, "button", "Share", true);
        }
        return error.UnexpectedStage;
    }
    if (args.len < 3 or !code(args[2])) return error.BadShortcode;
    const shortcode = args[2];
    if (!eq(path, try api.fmt(&buf, "p/{s}/", .{shortcode})) and
        !eq(path, try api.fmt(&buf, "reel/{s}/", .{shortcode}))) return error.WrongMedia;
    if (eq(op, "edit-caption") or eq(op, "save-caption")) {
        if (!has(s.snapshot, "- dialog \"Edit info\"") or !has(s.snapshot, "- heading \"Edit info\"")) return error.NoComposer;
        _ = try ref(s.snapshot, "link", try api.fmt(&buf, "{s}'s profile picture", .{id}));
        if (!has(s.snapshot, try api.fmt(&buf, "- text: \"{s}\"\n", .{id}))) return error.WrongAccount;
        const field_ref = try ref(s.snapshot, "textbox", "Add a caption...");
        const caption = s.caption orelse return error.MissingCaption;
        if ((try std.unicode.utf8CountCodepoints(caption)) > 2200 or std.mem.trim(u8, caption, " \t\n\r").len == 0) return error.InvalidCaption;
        if (eq(op, "edit-caption") and args.len == 3) return api.emit(.{ .action = "type", .ref = field_ref, .text = caption, .label = "Edit caption", .external = false });
        if (!eq(op, "save-caption") or args.len != 4 or !eq(args[3], "--commit")) return error.CommitRequired;
        try checkCaption(s.snapshot, caption, field_ref);
        return click(s.snapshot, "button", "Done", true);
    }
    try ownPost(s.snapshot, id);
    if (eq(op, "insights-link") and args.len == 3) return click(s.snapshot, "button", "View insights", false);
    if (eq(op, "options") and args.len == 3) return click(s.snapshot, "button", "More options", false);
    if (eq(op, "edit") and args.len == 3) {
        const menu = std.mem.indexOf(u8, s.snapshot, "\n- dialog \"More options\"\n") orelse return error.NoMenu;
        return click(s.snapshot[menu..], "button", "Edit", false);
    }
    if (eq(op, "remove-grid")) {
        if (args.len != 4 or !eq(args[3], "--commit")) return error.CommitRequired;
        const menu = std.mem.indexOf(u8, s.snapshot, "\n- dialog \"More options\"\n") orelse return error.NoMenu;
        return click(s.snapshot[menu..], "button", "Remove from profile grid", true);
    }
    return error.InvalidQuery;
}
fn code(s: Str) bool {
    if (s.len == 0 or s.len > 32) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    return true;
}
fn handle(s: Str) bool {
    if (s.len == 0 or s.len > 30 or s[0] == '.' or s[s.len - 1] == '.' or std.mem.indexOf(u8, s, "..") != null) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_') return false;
    return true;
}
fn has(s: Str, token: Str) bool {
    return std.mem.indexOf(u8, s, token) != null;
}
fn ref(s: Str, role: Str, name: Str) !Str {
    var want: [256]u8 = undefined;
    const prefix = try api.fmt(&want, "- {s} \"{s}\" [ref=", .{ role, name });
    var lines = std.mem.tokenizeScalar(u8, s, '\n');
    var result: ?Str = null;
    while (lines.next()) |line| {
        const row = std.mem.trim(u8, line, " \r");
        if (!starts(u8, row, prefix)) continue;
        const end = std.mem.indexOfScalarPos(u8, row, prefix.len, ']') orelse return error.BadReference;
        const tagref = row[prefix.len..end];
        if (tagref.len < 2 or tagref[0] != 'e' or !api.numeric(tagref[1..])) return error.BadReference;
        if (result != null) return error.AmbiguousControl;
        result = tagref;
    }
    return result orelse error.MissingControl;
}
fn click(s: Str, role: Str, name: Str, effect: bool) !void {
    return api.emit(.{ .action = "click", .ref = try ref(s, role, name), .label = name, .external = effect });
}
fn ownPost(s: Str, name: Str) !void {
    var buf: [128]u8 = undefined;
    const marker = try api.fmt(&buf, "- link \"{s}'s profile picture\" [ref=", .{name});
    const main = std.mem.indexOf(u8, s, "\n- main\n") orelse return error.WrongAccount;
    if (!has(s[0..main], marker)) return error.WrongAccount;
    const end = std.mem.indexOfPos(u8, s, main, "\n  - separator") orelse return error.WrongMedia;
    _ = try ref(s[main..end], "link", name);
    _ = try ref(s[main..], "button", "View insights");
}
fn number(v: Str) ?u64 {
    if (v.len == 0 or v.len > 26) return null;
    var a: u64 = 0;
    var group: usize = 0;
    var grouped = false;
    for (v) |c| {
        if (c == ',') {
            if (group == 0 or group > 3 or (grouped and group != 3)) return null;
            group = 0;
            grouped = true;
            continue;
        }
        if (!std.ascii.isDigit(c)) return null;
        a = std.math.mul(u64, a, 10) catch return null;
        a = std.math.add(u64, a, c - '0') catch return null;
        group += 1;
    }
    if (grouped and group != 3) return null;
    return a;
}
fn value(row: Str, prefix: Str) ?Str {
    const s = std.mem.trim(u8, row, " \r");
    if (!starts(u8, s, prefix)) return null;
    const k = std.mem.indexOfScalarPos(u8, s, prefix.len, '"') orelse return null;
    return s[prefix.len..k];
}
const Profile = struct { username: Str, posts: ?u64 = null, followers: ?u64 = null, following: ?u64 = null, photo: bool = false };
fn profile(s: Str, name: Str) !Profile {
    var buf: [128]u8 = undefined;
    if (!has(s, try api.fmt(&buf, "- link \"{s}'s profile picture\" [ref=", .{name})) and !has(s, try api.fmt(&buf, "- link \"{s}'s profile picture Profile\" [ref=", .{name}))) return error.WrongAccount;
    const header = std.mem.indexOf(u8, s, "- sectionheader\n") orelse return error.WrongAccount;
    const end = std.mem.indexOfPos(u8, s, header, "- tablist") orelse return error.WrongAccount;
    const section = s[header..end];
    _ = try ref(section, "link", name);
    _ = try ref(section, "link", "Edit profile");
    var p = Profile{ .username = name, .photo = has(section, "- button \"Change profile photo\"") };
    var it = std.mem.tokenizeScalar(u8, section, '\n');
    var prev: Str = "";
    while (it.next()) |line| {
        if (value(line, "- text: \"")) |v| {
            if (eq(v, "posts") or eq(v, "post")) p.posts = number(prev);
            prev = v;
        }
        if (value(line, "- link \"")) |v| {
            const i = std.mem.indexOfScalar(u8, v, ' ') orelse continue;
            if (eq(v[i..], " followers") or eq(v[i..], " follower")) p.followers = number(v[0..i]);
            if (eq(v[i..], " following")) p.following = number(v[0..i]);
        }
    }
    return p;
}
const Metrics = struct { views: ?u64 = null, viewers: ?u64 = null, reach: ?u64 = null, interactions: ?u64 = null, likes: ?u64 = null, comments: ?u64 = null, saves: ?u64 = null, shares: ?u64 = null, follows: ?u64 = null, profile_visits: ?u64 = null, accounts_engaged: ?u64 = null };
fn metrics(s: Str) !Metrics {
    if (!has(s, "- heading \"Views\"")) return error.InsightsUnavailable;
    var m = Metrics{};
    var it = std.mem.tokenizeScalar(u8, s, '\n');
    var prev: Str = "";
    while (it.next()) |line| {
        const v = value(line, "- text: \"") orelse {
            prev = "";
            continue;
        };
        inline for (.{ "Views", "Viewers", "Accounts reached", "Interactions", "Likes", "Comments", "Saves", "Shares", "Follows", "Profile visits", "Accounts engaged" }, std.meta.fields(Metrics)) |label, field| {
            if (eq(prev, label)) {
                if (@field(m, field.name) != null) return error.AmbiguousMetric;
                @field(m, field.name) = number(v);
            }
        }
        prev = v;
    }
    if (m.views == null and m.viewers == null and m.likes == null) return error.InsightsUnavailable;
    return m;
}
test "do not substitute viewers for reach or treat missing values as zero" {
    const m = try metrics("- heading \"Views\" [level=3]\n- text: \"Views\"\n- text: \"1,203\"\n- text: \"Viewers\"\n- text: \"703\"\n- text: \"Saves\"\n- text: \"0\"");
    try std.testing.expect(m.views.? == 1203 and m.viewers.? == 703 and m.saves.? == 0 and m.shares == null and m.reach == null);
    try std.testing.expect(number("5.1K") == null and number("1,02") == null and number("18446744073709551616") == null);
}
test "exact controls, not post text or partial matches" {
    const s = "- text: \"button Remove from profile grid\"\n- button \"Delete\" [ref=e1]\n- button \"Remove from profile grid\" [ref=e22]";
    try std.testing.expectEqualStrings("e22", try ref(s, "button", "Remove from profile grid"));
    try std.testing.expectError(error.MissingControl, ref(s, "button", "Remove"));
    try std.testing.expectError(error.AmbiguousControl, ref(s ++ "\n- button \"Delete\" [ref=e2]", "button", "Delete"));
}

fn composer(s: Str, id: Str) !void {
    var buf: [150]u8 = undefined;
    if (!has(s, "- dialog \"Create new post\"") or !has(s, "- heading \"New reel\" [level=1]")) return error.NoComposer;
    _ = try ref(s, "link", try api.fmt(&buf, "{s}'s profile picture", .{id}));
    if (!has(s, try api.fmt(&buf, "- text: \"{s}\"\n", .{id}))) return error.WrongAccount;
    _ = try ref(s, "button", "Share");
}

// Accessibility snapshots can shorten a textbox to its leading 200
// characters. In that case require a long exact prefix AND the editor's
// independent character counter. The bridge must retain the original input.
fn checkCaption(view: Str, caption: Str, field_ref: Str) !void {
    var buf: [128]u8 = undefined;
    const needle = try api.fmt(&buf, "- textbox \"Add a caption...\" [ref={s}]: \"", .{field_ref});
    const start = (std.mem.indexOf(u8, view, needle) orelse return error.VerifyCaption) + needle.len;
    const end = std.mem.indexOfScalarPos(u8, view, start, '\n') orelse return error.VerifyCaption;
    const shown = std.mem.trimEnd(u8, view[start..end], " \r");
    if (shown.len < 2 or shown[shown.len - 1] != '"') return error.VerifyCaption;
    const label = shown[0 .. shown.len - 1];
    var normalized: [4 * 2200]u8 = undefined;
    const expected = try flatten(caption, &normalized);
    if (!eq(expected, label)) {
        if (label.len < 128 or !std.mem.endsWith(u8, label, "…") or !starts(u8, expected, label[0 .. label.len - "…".len])) return error.VerifyCaption;
    }
    const count = try std.unicode.utf8CountCodepoints(caption);
    const limit = if (count < 1000) try api.fmt(&buf, "{d}/2,200", .{count}) else try api.fmt(&buf, "{d},{d:0>3}/2,200", .{ count / 1000, count % 1000 });
    _ = ref(view, "button", limit) catch return error.VerifyCaption;
}
test "caption must match the current composer and count" {
    const s = "- textbox \"Add a caption...\" [ref=e2]: \"A B\"\n- button \"4/2,200\" [ref=e3]";
    try checkCaption(s, "A\n\nB", "e2");
    try std.testing.expectError(error.VerifyCaption, checkCaption(s, "A\n\nC", "e2"));
    try std.testing.expectError(error.VerifyCaption, checkCaption(s, "A B", "e2"));
    try std.testing.expectError(error.VerifyCaption, checkCaption(s, "A\n\nB", "e9"));
}

fn flatten(caption: Str, normalized: []u8) !Str {
    var w = std.Io.Writer.fixed(normalized);
    var it = std.mem.tokenizeAny(u8, caption, " \t\n\r");
    while (it.next()) |word| {
        if (w.end != 0) try w.writeByte(' ');
        try w.writeAll(word);
    }
    return w.buffered();
}
