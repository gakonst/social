// Test-only entry point. No runtime endpoint override in the installed binary.
const std = @import("std");
pub const main = @import("main.zig").main;

pub fn fixtureRoot(buf: []u8, platform: @import("api.zig").Platform) ![]const u8 {
    const port = try std.fmt.parseInt(u16, std.posix.getenv("FIXTURE_PORT") orelse return error.MissingPort, 10);
    return std.fmt.bufPrint(buf, "http://127.0.0.1:{d}/{s}", .{ port, @tagName(platform) });
}

pub fn fixtureTime() !i64 {
    return std.fmt.parseInt(i64, std.posix.getenv("FIXTURE_TIME") orelse return error.MissingTime, 10);
}
