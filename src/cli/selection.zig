const std = @import("std");

/// Longer lines would exceed SQLite's LIKE pattern limits and are not useful queries.
const max_query_bytes = 4096;

/// Reads the initial search text supplied by a shell integration. Text that cannot
/// be a useful query (blank, oversized or not UTF-8) starts an unfiltered search.
pub fn readQuery(io: std.Io, path: []const u8, allocator: std.mem.Allocator) !?[]const u8 {
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_query_bytes + 1)) catch |err| switch (err) {
        error.StreamTooLong => return null,
        else => return err,
    };
    if (text.len > max_query_bytes or !std.unicode.utf8ValidateSlice(text) or
        std.mem.trim(u8, text, " \t\r\n").len == 0)
    {
        allocator.free(text);
        return null;
    }
    return text;
}

/// Writes the selected command for a shell integration. The file is written even
/// when the selection is cancelled, leaving it empty, so a reused path can never
/// return a stale command.
pub fn writeOutput(io: std.Io, path: []const u8, selected: ?[]const u8) !void {
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = selected orelse "" });
}
