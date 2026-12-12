// Translate a native Open sheet into exactly one file-selection action.
// No shell, process access or session material. The host binds the window.
const std = @import("std");
const api = @import("api.zig");
const Str = api.Str;

fn safe(name: Str) bool {
    if (name.len == 0 or name.len > 180 or name[0] == '.') return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, " ._-", c) == null) return false;
    return true;
}
fn index(row: Str) !u32 {
    if (row.len < 4 or row[0] != '[') return error.MissingIndex;
    const end = std.mem.indexOfScalar(u8, row, ']') orelse return error.MissingIndex;
    const id = row[1..end];
    if (!api.numeric(id)) return error.BadReference;
    return std.fmt.parseInt(u32, id, 10);
}
const Decision = struct { action: Str = "click", element_index: u32, stage: Str };
fn decide(snapshot: Str, folder: Str, file: Str, confirm: bool) !Decision {
    if (!safe(folder) or !safe(file) or !(std.mem.endsWith(u8, file, ".mp4") or std.mem.endsWith(u8, file, ".jpg"))) return error.InvalidFile;
    var buf: [256]u8 = undefined;
    const dir = try api.fmt(&buf, "PopUpButton \"Where:\" value=\"{s}\"", .{folder});
    var target: [256]u8 = undefined;
    const name = try api.fmt(&target, "TextField value=\"{s}\"", .{file});
    var sheet = false;
    var origin = false;
    var location = false;
    var row: ?u32 = null;
    var chosen: ?u32 = null;
    var hit: ?u32 = null;
    var open: ?u32 = null;
    var it = std.mem.tokenizeScalar(u8, snapshot, '\n');
    while (it.next()) |line| {
        const l = std.mem.trim(u8, line, " \r");
        if (std.mem.startsWith(u8, l, "Sheet ")) {
            if (sheet or !api.eq(l, "Sheet \"open\"")) return error.WrongSheet;
            sheet = true;
            continue;
        }
        if (!sheet or l.len == 0 or l[0] != '[') continue;
        const end = std.mem.indexOfScalar(u8, l, ']') orelse continue;
        const desc = std.mem.trimStart(u8, l[end + 1 ..], " ");
        if (api.eq(desc, "StaticText value=\"www.instagram.com wants to open\"")) origin = true;
        if (api.eq(desc, dir)) location = true;
        if (api.eq(desc, "Row") or api.eq(desc, "Row (selected)")) {
            row = try index(l);
            if (api.eq(desc, "Row (selected)")) {
                if (chosen != null) return error.AmbiguousSelection;
                chosen = row;
            }
        }
        if (api.eq(std.mem.trimEnd(u8, desc, " "), name) or (std.mem.startsWith(u8, desc, name) and api.eq(desc[name.len..], " (selected)"))) {
            if (hit != null) return error.AmbiguousFile;
            hit = row orelse return error.MissingRow;
        }
        if (api.eq(desc, "Button \"Open\"")) {
            if (open != null) return error.AmbiguousControl;
            open = try index(l);
        }
    }
    if (!sheet or !origin or !location) return error.WrongSheet;
    const match = hit orelse return error.MissingFile;
    if (!confirm) return .{ .stage = "select", .element_index = match };
    if (chosen != match) return error.WrongSelection;
    return .{ .stage = "open", .element_index = open orelse return error.DisabledOpen };
}
pub fn run(snapshot: Str, args: []const Str) !void {
    if (args.len != 4 or (!api.eq(args[3], "select") and !api.eq(args[3], "open"))) return error.InvalidArguments;
    try api.emit(try decide(snapshot, args[1], args[2], api.eq(args[3], "open")));
}
test "exact name, folder, origin and single selection" {
    const view = "Sheet \"open\"\n[1] StaticText value=\"www.instagram.com wants to open\"\n[2] PopUpButton \"Where:\" value=\"demo\"\n[3] Row (selected)\n[4] TextField value=\"clip.mp4\" (selected)\n[5] Row\n[6] TextField value=\"clip.jpg\"\n[7] Button \"Open\"";
    try std.testing.expectEqual(@as(u32, 5), (try decide(view, "demo", "clip.jpg", false)).element_index);
    try std.testing.expectEqual(@as(u32, 7), (try decide(view, "demo", "clip.mp4", true)).element_index);
    try std.testing.expectError(error.WrongSelection, decide(view, "demo", "clip.jpg", true));
    try std.testing.expectError(error.WrongSheet, decide(view, "elsewhere", "clip.mp4", true));
    try std.testing.expectError(error.WrongSheet, decide(view[75..], "demo", "clip.mp4", true));
    try std.testing.expectError(error.InvalidFile, decide(view, "demo", "../clip.mp4", true));
    try std.testing.expectError(error.AmbiguousSelection, decide(view ++ "\n[9] Row (selected)", "demo", "clip.mp4", true));
    try std.testing.expectError(error.DisabledOpen, decide(view ++ " (disabled)", "demo", "clip.mp4", true));
}
