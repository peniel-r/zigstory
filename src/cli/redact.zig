const std = @import("std");
const sqlite = @import("sqlite");
const zigstory = @import("zigstory");
const output = @import("output.zig");
const catalog = zigstory.catalog;

/// Lists stored commands with recognizable secrets, showing only their redacted
/// form; rewrites the selected ones when `confirmed`.
pub fn run(db: *sqlite.Db, params: zigstory.cli.RedactParams, allocator: std.mem.Allocator, io: std.Io) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    // Asking for redaction explicitly overrides ZIGSTORY_REDACTION=Off.
    var options = zigstory.redact.Options.fromEnvironment();
    options.enabled = true;
    const selected: ?[]const i64 = if (params.ids.len > 0) params.ids else null;

    var buffer: [4096]u8 = undefined;
    var report = output.Report.init(io, &buffer);
    errdefer report.restoreCodePage();
    const w = report.writer();

    if (params.confirmed) {
        const result = try catalog.redactHistory(db, options, selected, allocator);
        try w.print("Redacted {d} command(s), covering {d} execution(s).\n", .{ result.commands, result.executions });
        if (!result.scrubbed) try w.writeAll("Another program is using the database, so old text may remain in its unused space.\n" ++
            "Close other shells and searches, then run 'zigstory redact --all --yes' to finish.\n");
        try w.writeAll("Copies elsewhere are not touched: PSReadLine's history file, failed recordings in\n" ++
            ".zigstory\\pending, and upgrade backups. Replace secrets that were exposed.\n");
        return report.finish();
    }

    const matches = try catalog.findSecrets(db, options, selected, arena.allocator());
    if (matches.len == 0) {
        try w.writeAll("No recognizable secrets found.\n");
        return report.finish();
    }
    var executions: i64 = 0;
    for (matches) |match| {
        executions += match.executions;
        try w.print("ID {d} | {d} execution(s)\n   ", .{ match.event_id, match.executions });
        try writeExcerpt(w, match.redacted);
        try w.writeByte('\n');
    }
    try w.print("\nDry run: {d} command(s), {d} execution(s) contain recognizable secrets, shown above as they would be stored.\n", .{ matches.len, executions });
    try w.writeAll("Add '--id <ID> --yes' to redact one command (repeat --id for more), or '--all --yes' for all. There is no undo.\n");
    try report.finish();
}

/// One line around the first redaction, with control characters blanked.
pub fn writeExcerpt(w: *std.Io.Writer, text: []const u8) !void {
    const context = 60;
    const at = std.mem.indexOf(u8, text, zigstory.redact.marker) orelse 0;
    var start = at -| context;
    while (start > 0 and (text[start] & 0xC0) == 0x80) start -= 1;
    var end = @min(text.len, at + zigstory.redact.marker.len + context);
    while (end < text.len and (text[end] & 0xC0) == 0x80) end += 1;
    if (start > 0) try w.writeAll("...");
    for (text[start..end]) |byte| try w.writeByte(if (std.ascii.isControl(byte)) ' ' else byte);
    if (end < text.len) try w.writeAll("...");
}
