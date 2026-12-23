const std = @import("std");

/// Returns the closest directory at or above `start` that contains `.git` (a
/// directory, or a file in worktrees and submodules). The result borrows `start`.
pub fn findRoot(io: std.Io, start: []const u8) ?[]const u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    var directory = start;
    while (true) {
        const marker = std.fmt.bufPrint(&buffer, "{s}{c}.git", .{ directory, std.fs.path.sep }) catch return null;
        if (std.Io.Dir.cwd().access(io, marker, .{})) |_| return directory else |_| {}
        directory = std.fs.path.dirname(directory) orelse return null;
    }
}
