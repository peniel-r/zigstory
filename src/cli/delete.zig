const std = @import("std");
const sqlite = @import("sqlite");
const zigstory = @import("zigstory");
const output = @import("output.zig");

/// Shows what would be deleted; deletes only when `confirmed`.
pub fn run(db: *sqlite.Db, params: zigstory.cli.DeleteParams, allocator: std.mem.Allocator, io: std.Io) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const details = (try zigstory.catalog.eventDetails(db, params.id, arena.allocator())) orelse return error.HistoryEntryNotFound;
    const count = if (params.all) details.executions else 1;

    var buffer: [4096]u8 = undefined;
    var report = output.Report.init(io, &buffer);
    errdefer report.restoreCodePage();
    const w = report.writer();
    var command_buffer: [60]u8 = undefined;
    try w.print("Command:   {s}\n", .{output.ellipsize(&command_buffer, details.cmd, command_buffer.len)});
    try w.print("Execution: {d} | {s} | {s}\n", .{ details.id, details.time, details.cwd });
    if (!params.confirmed) {
        try w.print("Dry run: would delete {d} of {d} execution(s) of this command. Add --yes to delete permanently.\n", .{ count, details.executions });
        return report.finish();
    }
    const deleted = (try zigstory.catalog.deleteHistory(db, params.id, if (params.all) .command else .execution)) orelse
        return error.HistoryEntryNotFound;
    try w.print("Deleted {d} execution(s) permanently.\n", .{deleted});
    try w.writeAll("Copies elsewhere are not touched: PSReadLine's history file (which 'zigstory import' reads),\n" ++
        "failed recordings in .zigstory\\pending, and upgrade backups.\n");
    try report.finish();
}
