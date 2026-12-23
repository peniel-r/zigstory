const std = @import("std");
const vaxis = @import("vaxis");
const scrolling = @import("scrolling.zig");
const catalog = @import("zigstory").catalog;

// ─────────────────────────────────────────────────────────────────────────────
// Color Palette (Dracula-inspired theme)
// ─────────────────────────────────────────────────────────────────────────────
pub const colors = struct {
    // Background colors
    pub const bg_primary: vaxis.Color = .{ .rgb = .{ 40, 42, 54 } }; // Dark bg
    pub const bg_selected: vaxis.Color = .{ .rgb = .{ 68, 71, 90 } }; // Selected row
    pub const bg_title: vaxis.Color = .{ .rgb = .{ 98, 114, 164 } }; // Title bar

    // Foreground colors
    pub const fg_primary: vaxis.Color = .{ .rgb = .{ 248, 248, 242 } }; // Default text
    pub const fg_dimmed: vaxis.Color = .{ .rgb = .{ 98, 114, 164 } }; // Dimmed (timestamps)
    pub const fg_highlight: vaxis.Color = .{ .rgb = .{ 255, 184, 108 } }; // Orange (matches)
    pub const fg_success: vaxis.Color = .{ .rgb = .{ 80, 250, 123 } }; // Green (success)
    pub const fg_error: vaxis.Color = .{ .rgb = .{ 255, 85, 85 } }; // Red (failed commands)
    pub const fg_duration: vaxis.Color = .{ .rgb = .{ 189, 147, 249 } }; // Purple (duration)
    pub const fg_directory: vaxis.Color = .{ .rgb = .{ 139, 233, 253 } }; // Cyan (directory)
    pub const fg_title: vaxis.Color = .{ .rgb = .{ 0, 0, 0 } }; // Black for title
};

// ─────────────────────────────────────────────────────────────────────────────
// Column Widths
// ─────────────────────────────────────────────────────────────────────────────
pub const ColumnConfig = struct {
    timestamp_width: u16 = 10,
    duration_width: u16 = 9,
    directory_width: u16 = 18,
    indicator_width: u16 = 6,
    padding: u16 = 2,

    pub fn commandWidth(self: ColumnConfig, term_width: u16) u16 {
        const fixed_width = self.indicator_width + self.timestamp_width + self.duration_width + self.directory_width + self.padding;
        if (term_width <= fixed_width) return 10;
        return term_width - fixed_width;
    }
};

pub const default_config = ColumnConfig{};

// ─────────────────────────────────────────────────────────────────────────────
// Time Formatting
// ─────────────────────────────────────────────────────────────────────────────

pub fn formatRelativeTime(timestamp: i64, buf: []u8, now: i64) []const u8 {
    const diff = now -| timestamp;

    if (diff < 0) return std.fmt.bufPrint(buf, "future", .{}) catch "?";
    if (diff < 60) return std.fmt.bufPrint(buf, "{d}s ago", .{diff}) catch "now";
    if (diff < 3600) {
        const mins = @divFloor(diff, 60);
        return std.fmt.bufPrint(buf, "{d}m ago", .{mins}) catch "?m";
    }
    if (diff < 86400) {
        const hours = @divFloor(diff, 3600);
        return std.fmt.bufPrint(buf, "{d}h ago", .{hours}) catch "?h";
    }
    if (diff < 604800) {
        const days = @divFloor(diff, 86400);
        return std.fmt.bufPrint(buf, "{d}d ago", .{days}) catch "?d";
    }
    if (diff < 2592000) {
        const weeks = @divFloor(diff, 604800);
        return std.fmt.bufPrint(buf, "{d}w ago", .{weeks}) catch "?w";
    }
    const months = @divFloor(diff, 2592000);
    if (months < 12) return std.fmt.bufPrint(buf, "{d}mo ago", .{months}) catch "?mo";
    const years = @divFloor(diff, 31536000);
    return std.fmt.bufPrint(buf, "{d}y ago", .{years}) catch "?y";
}

pub fn formatDuration(duration_ms: i64, buf: []u8) ?[]const u8 {
    if (duration_ms <= 1000) return null;

    const seconds = @divFloor(duration_ms, 1000);
    const ms_remainder = @mod(duration_ms, 1000);

    if (seconds < 60) {
        if (ms_remainder >= 100) {
            return std.fmt.bufPrint(buf, "[{d}.{d}s]", .{ seconds, @divFloor(ms_remainder, 100) }) catch "[?s]";
        }
        return std.fmt.bufPrint(buf, "[{d}s]", .{seconds}) catch "[?s]";
    }
    if (seconds < 3600) {
        const mins = @divFloor(seconds, 60);
        const secs = @mod(seconds, 60);
        if (secs > 0) return std.fmt.bufPrint(buf, "[{d}m{d}s]", .{ mins, secs }) catch "[?m]";
        return std.fmt.bufPrint(buf, "[{d}m]", .{mins}) catch "[?m]";
    }
    const hours = @divFloor(seconds, 3600);
    const mins = @mod(@divFloor(seconds, 60), 60);
    if (mins > 0) return std.fmt.bufPrint(buf, "[{d}h{d}m]", .{ hours, mins }) catch "[?h]";
    return std.fmt.bufPrint(buf, "[{d}h]", .{hours}) catch "[?h]";
}

pub fn prefixByCells(win: vaxis.Window, text: []const u8, max_cells: usize) []const u8 {
    var iter = vaxis.unicode.graphemeIterator(text);
    var cells: usize = 0;
    var end: usize = 0;
    while (iter.next()) |grapheme| {
        const bytes = grapheme.bytes(text);
        if (std.mem.indexOfAny(u8, bytes, "\r\n") != null) break;
        const width = win.gwidth(bytes);
        if (cells + width > max_cells) break;
        cells += width;
        end = grapheme.start + bytes.len;
    }
    return text[0..end];
}

pub fn truncateDirectory(win: vaxis.Window, path: []const u8, max_cells: usize, buf: []u8) []const u8 {
    if (win.gwidth(path) <= max_cells and path.len <= buf.len) {
        @memcpy(buf[0..path.len], path);
        return buf[0..path.len];
    }
    if (max_cells <= 2 or buf.len <= 2) return ".."[0..@min(max_cells, @min(buf.len, 2))];
    var iter = vaxis.unicode.graphemeIterator(path);
    var remaining_cells: usize = win.gwidth(path);
    var start: usize = path.len;
    while (iter.next()) |grapheme| {
        const suffix = path[grapheme.start..];
        if (remaining_cells <= max_cells - 2 and suffix.len <= buf.len - 2) {
            start = grapheme.start;
            break;
        }
        remaining_cells -|= win.gwidth(grapheme.bytes(path));
    }
    buf[0] = '.';
    buf[1] = '.';
    @memcpy(buf[2 .. 2 + path.len - start], path[start..]);
    return buf[0 .. 2 + path.len - start];
}

// ─────────────────────────────────────────────────────────────────────────────
// Entry Rendering
// ─────────────────────────────────────────────────────────────────────────────

fn fillRowBackground(win: vaxis.Window, row: u16, style: vaxis.Style) void {
    if (row >= win.height) return;
    win.child(.{ .y_off = row, .height = 1 }).fill(.{ .style = style });
}

pub fn fillScreen(win: vaxis.Window) void {
    win.fill(.{ .style = .{ .bg = colors.bg_primary } });
}

pub fn renderEntry(
    win: vaxis.Window,
    allocator: std.mem.Allocator,
    entry: scrolling.HistoryEntry,
    row: u16,
    is_cursor_on_row: bool,
    is_in_selection_set: bool,
    search_query: ?[]const u8,
    _: ColumnConfig,
    now: i64,
) !void {
    const term_width = win.width;
    const is_failed = entry.exit_code != 0;

    const base_fg: vaxis.Color = if (is_failed) colors.fg_error else colors.fg_primary;
    const base_bg: vaxis.Color = if (is_cursor_on_row) colors.bg_selected else colors.bg_primary;

    const base_style = vaxis.Style{
        .fg = base_fg,
        .bg = base_bg,
        .bold = is_cursor_on_row,
    };

    const dimmed_style = vaxis.Style{
        .fg = colors.fg_dimmed,
        .bg = base_bg,
    };

    const duration_style = vaxis.Style{
        .fg = colors.fg_duration,
        .bg = base_bg,
    };

    // Fill row with background
    if (is_cursor_on_row) fillRowBackground(win, row, base_style);

    // Column 0-1: Selection indicator
    const indicator_style = vaxis.Style{
        .fg = colors.fg_highlight,
        .bg = base_bg,
        .bold = true,
    };
    const cursor_ind = if (is_cursor_on_row) ">" else " ";
    const select_ind = if (is_in_selection_set) "[x]" else "   ";

    var ind_buf: [32]u8 = undefined;
    const ind_raw = std.fmt.bufPrint(&ind_buf, "{s}{s} ", .{ cursor_ind, select_ind }) catch "> [x] ";
    const indicator = try allocator.dupe(u8, ind_raw);

    _ = win.printSegment(.{ .text = indicator, .style = indicator_style }, .{ .row_offset = row, .col_offset = 0, .wrap = .none });

    var time_buf: [32]u8 = undefined;
    const time_raw = formatRelativeTime(entry.timestamp, &time_buf, now);
    const time_text = try allocator.dupe(u8, time_raw);
    _ = win.printSegment(.{ .text = time_text, .style = dimmed_style }, .{ .row_offset = row, .col_offset = 6, .wrap = .none });

    // Column 16-25: Duration (9 chars, only if > 1s)
    var dur_buf: [32]u8 = undefined;
    if (formatDuration(entry.duration_ms, &dur_buf)) |dur_raw| {
        const dur_text = try allocator.dupe(u8, dur_raw);
        _ = win.printSegment(.{ .text = dur_text, .style = duration_style }, .{ .row_offset = row, .col_offset = 16, .wrap = .none });
    }

    // Column 25+: Command (rest of line)
    const cmd_start: u16 = 25;
    const max_cmd_len: usize = term_width -| (cmd_start + 2);
    const display_cmd = prefixByCells(win, entry.cmd, max_cmd_len);

    if (search_query) |query| {
        if (query.len > 0) {
            renderHighlightedText(win, display_cmd, query, row, cmd_start, base_style, is_cursor_on_row, base_bg);
        } else {
            _ = win.printSegment(.{ .text = display_cmd, .style = base_style }, .{ .row_offset = row, .col_offset = cmd_start });
        }
    } else {
        _ = win.printSegment(.{ .text = display_cmd, .style = base_style }, .{ .row_offset = row, .col_offset = cmd_start });
    }
}

fn renderHighlightedText(
    win: vaxis.Window,
    text: []const u8,
    query: []const u8,
    row: u16,
    start_col: u16,
    base_style: vaxis.Style,
    is_selected: bool,
    base_bg: vaxis.Color,
) void {
    const match_idx = findCaseInsensitive(text, query);

    if (match_idx) |byte_idx| {
        // A substring can start inside a combining/ZWJ cluster. Highlight the
        // complete cluster so rendering never receives a partial grapheme.
        var idx = byte_idx;
        var match_end = byte_idx + query.len;
        var iter = vaxis.unicode.graphemeIterator(text);
        while (iter.next()) |grapheme| {
            const end = grapheme.start + grapheme.bytes(text).len;
            if (grapheme.start <= byte_idx and end > byte_idx) idx = grapheme.start;
            if (grapheme.start < match_end and end >= match_end) {
                match_end = end;
                break;
            }
        }
        var col = start_col;

        // Pre-match
        if (idx > 0) {
            _ = win.printSegment(.{ .text = text[0..idx], .style = base_style }, .{ .row_offset = row, .col_offset = col });
            col += win.gwidth(text[0..idx]);
        }

        // Match
        const highlight_style = vaxis.Style{
            .fg = if (is_selected) colors.fg_title else colors.fg_highlight,
            .bg = if (is_selected) colors.fg_highlight else base_bg,
            .bold = true,
        };
        _ = win.printSegment(.{ .text = text[idx..match_end], .style = highlight_style }, .{ .row_offset = row, .col_offset = col });
        col += win.gwidth(text[idx..match_end]);

        // Post-match
        if (match_end < text.len) {
            _ = win.printSegment(.{ .text = text[match_end..], .style = base_style }, .{ .row_offset = row, .col_offset = col });
        }
    } else {
        _ = win.printSegment(.{ .text = text, .style = base_style }, .{ .row_offset = row, .col_offset = start_col });
    }
}

fn findCaseInsensitive(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0 or needle.len > haystack.len) return null;
    var i: usize = 0;
    while (i <= haystack.len - needle.len) : (i += 1) {
        var match = true;
        for (0..needle.len) |j| {
            if (toLower(haystack[i + j]) != toLower(needle[j])) {
                match = false;
                break;
            }
        }
        if (match) return i;
    }
    return null;
}

fn toLower(c: u8) u8 {
    if (c >= 'A' and c <= 'Z') return c + 32;
    return c;
}

pub fn renderTitleBar(win: vaxis.Window) void {
    const title = " zigstory - Command History Search ";
    const title_style = vaxis.Style{
        .fg = colors.fg_title,
        .bg = colors.bg_title,
        .bold = true,
    };
    fillRowBackground(win, 0, title_style);
    const title_len: u16 = @intCast(title.len);
    const title_start: u16 = if (win.width > title_len) (win.width - title_len) / 2 else 0;
    _ = win.printSegment(.{ .text = title, .style = title_style }, .{ .col_offset = title_start, .row_offset = 0, .wrap = .none });
}

pub fn renderStatusBar(
    win: vaxis.Window,
    allocator: std.mem.Allocator,
    is_searching: bool,
    query: []const u8,
    total_count: usize,
    selected_index: usize,
    result_count: usize,
    selections_count: usize,
    filter_mode: ?[]const u8,
    command_mode: bool,
    command_buffer: []const u8,
) !void {
    const bar_style = vaxis.Style{
        .fg = colors.fg_dimmed,
        .bg = colors.bg_primary,
    };
    fillRowBackground(win, 1, bar_style);

    const search_style = vaxis.Style{
        .fg = colors.fg_success,
        .bg = colors.bg_primary,
        .bold = true,
    };

    const command_style = vaxis.Style{
        .fg = colors.fg_highlight,
        .bg = colors.bg_primary,
        .bold = true,
    };

    // Allocated from the frame arena so it survives until the frame is rendered.
    const status_text = try statusText(allocator, is_searching, query, total_count, selected_index, result_count, selections_count, filter_mode, command_mode, command_buffer);
    const style = if (command_mode) command_style else search_style;
    _ = win.printSegment(.{ .text = prefixByCells(win, status_text, win.width), .style = style }, .{ .row_offset = 1, .col_offset = 0, .wrap = .none });
}

pub fn statusText(
    allocator: std.mem.Allocator,
    is_searching: bool,
    query: []const u8,
    total_count: usize,
    selected_index: usize,
    result_count: usize,
    selections_count: usize,
    filter_mode: ?[]const u8,
    command_mode: bool,
    command_buffer: []const u8,
) ![]const u8 {
    if (command_mode) return std.fmt.allocPrint(allocator, " :{s}", .{command_buffer});

    var selected_buf: [32]u8 = undefined;
    const selected = if (selections_count > 0)
        std.fmt.bufPrint(&selected_buf, "| {d} selected", .{selections_count}) catch unreachable
    else
        "";
    const filter = filter_mode orelse "Global";
    if (is_searching) {
        // A multiline prompt can supply the query; keep it on the status row.
        const shown = try allocator.dupe(u8, query);
        defer allocator.free(shown);
        for (shown) |*byte| if (std.ascii.isControl(byte.*)) {
            byte.* = ' ';
        };
        return std.fmt.allocPrint(allocator, " Search: {s}| ({d} results) {s} | [FILTER: {s}]", .{ shown, result_count, selected, filter });
    }
    return std.fmt.allocPrint(allocator, " {d} commands | {d}/{d} | Type to search {s} | [FILTER: {s}]", .{
        total_count,
        if (total_count > 0) selected_index + 1 else 0,
        total_count,
        selected,
        filter,
    });
}

/// Replaces the status row with a prompt or notice. Text must outlive the frame.
pub fn renderMessage(win: vaxis.Window, text: []const u8) void {
    const style = vaxis.Style{ .fg = colors.fg_highlight, .bg = colors.bg_primary, .bold = true };
    fillRowBackground(win, 1, style);
    _ = win.printSegment(.{ .text = prefixByCells(win, text, win.width), .style = style }, .{ .row_offset = 1, .wrap = .none });
}

/// Returns text that is safe to draw: control characters become visible symbols,
/// and characters that reorder text (which can disguise a command) are replaced.
/// Newlines are kept.
fn visibleText(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    var result: std.ArrayListUnmanaged(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 0;
        const codepoint = if (len == 0 or i + len > text.len) null else std.unicode.utf8Decode(text[i..][0..len]) catch null;
        const bytes = if (codepoint == null) text[i..][0..1] else text[i..][0..len];
        i += bytes.len;
        const c = codepoint orelse 0xFFFD;
        const shown: u21 = switch (c) {
            '\n' => '\n',
            '\r' => if (i < text.len and text[i] == '\n') continue else 0x240D,
            '\t' => {
                try result.appendSlice(allocator, "    ");
                continue;
            },
            0...8, 11, 12, 14...0x1F => 0x2400 + c,
            0x7F => 0x2421,
            0x80...0x9F, 0x202A...0x202E, 0x2066...0x2069 => 0xFFFD,
            else => c,
        };
        var buffer: [4]u8 = undefined;
        const encoded = std.unicode.utf8Encode(shown, &buffer) catch unreachable;
        try result.appendSlice(allocator, buffer[0..encoded]);
    }
    return result.items;
}

fn appendWrapped(allocator: std.mem.Allocator, win: vaxis.Window, lines: *std.ArrayListUnmanaged([]const u8), text: []const u8) !void {
    const width = @max(win.width -| 2, 1);
    var iter = vaxis.unicode.graphemeIterator(text);
    var start: usize = 0;
    var cells: usize = 0;
    while (iter.next()) |grapheme| {
        const bytes = grapheme.bytes(text);
        if (std.mem.eql(u8, bytes, "\n")) {
            try lines.append(allocator, text[start..grapheme.start]);
            start = grapheme.start + bytes.len;
            cells = 0;
            continue;
        }
        const grapheme_cells = win.gwidth(bytes);
        if (cells + grapheme_cells > width and grapheme.start > start) {
            try lines.append(allocator, text[start..grapheme.start]);
            start = grapheme.start;
            cells = 0;
        }
        cells += grapheme_cells;
    }
    try lines.append(allocator, text[start..]);
}

/// Draws the full command and its metadata below the status row. Returns the
/// scroll position clamped to the content.
pub fn renderPreview(win: vaxis.Window, allocator: std.mem.Allocator, details: catalog.EventDetails, requested_scroll: usize) !usize {
    const title_style = vaxis.Style{ .fg = colors.fg_directory, .bg = colors.bg_primary };
    const text_style = vaxis.Style{ .fg = colors.fg_primary, .bg = colors.bg_primary };
    var metadata: std.Io.Writer.Allocating = .init(allocator);
    const w = &metadata.writer;
    try w.print("Execution:  {d} (this command ran {d} time(s))\n", .{ details.id, details.executions });
    try w.print("Time:       {s}\n", .{if (details.time.len > 0) details.time else "unknown"});
    try w.print("Directory:  {s}\n", .{try visibleLine(allocator, details.cwd)});
    if (details.exit_code) |code| try w.print("Exit code:  {d}\n", .{code}) else try w.writeAll("Exit code:  unknown\n");
    if (details.duration_ms) |ms| try w.print("Duration:   {d} ms\n", .{ms}) else try w.writeAll("Duration:   unknown\n");
    try w.print("Host:       {s}\n", .{try visibleLine(allocator, details.hostname)});
    try w.print("Session:    {s}\n", .{try visibleLine(allocator, details.session_id)});

    var lines: std.ArrayListUnmanaged([]const u8) = .empty;
    try appendWrapped(allocator, win, &lines, metadata.written());
    const command_start = lines.items.len;
    try appendWrapped(allocator, win, &lines, try visibleText(allocator, details.cmd));
    if (details.truncated()) try lines.append(allocator, "[... command truncated in this preview]");

    const rows: usize = win.height -| 3;
    const scroll = @min(requested_scroll, lines.items.len -| rows);
    for (lines.items[scroll..][0..@min(rows, lines.items.len - scroll)], 0..) |line, i| {
        const style = if (scroll + i < command_start) title_style else text_style;
        _ = win.printSegment(.{ .text = line, .style = style }, .{ .row_offset = @intCast(2 + i), .col_offset = 1, .wrap = .none });
    }
    const help = " Tab/Esc Close   Up/Down Scroll   Enter Select   Ctrl+D Delete   Ctrl+C Exit";
    const help_row: u16 = win.height -| 1;
    fillRowBackground(win, help_row, .{ .bg = colors.bg_primary });
    _ = win.printSegment(.{ .text = prefixByCells(win, help, win.width), .style = .{ .fg = colors.fg_highlight, .bg = colors.bg_primary } }, .{ .row_offset = help_row, .wrap = .none });
    return scroll;
}

fn visibleLine(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    const line = try visibleText(allocator, text);
    return std.mem.replaceOwned(u8, allocator, line, "\n", " ");
}

pub fn renderHelpBar(win: vaxis.Window) void {
    const help_row: u16 = @intCast(win.height -| 1);
    const help_style = vaxis.Style{
        .fg = colors.fg_dimmed,
        .bg = colors.bg_primary,
    };
    fillRowBackground(win, help_row, help_style);

    const keybind_style = vaxis.Style{
        .fg = colors.fg_highlight,
        .bg = colors.bg_primary,
        .bold = true,
    };
    const desc_style = vaxis.Style{
        .fg = colors.fg_dimmed,
        .bg = colors.bg_primary,
    };

    var col: u16 = 1;
    const keybinds = [_]struct { key: []const u8, desc: []const u8 }{
        .{ .key = "↑/↓", .desc = " Nav  " },
        .{ .key = "Enter", .desc = " Select&Copy  " },
        .{ .key = "S+Space", .desc = " Toggle Sel " },
        .{ .key = "Tab", .desc = " Preview  " },
        .{ .key = "Ctrl+C", .desc = " Exit  " },
        .{ .key = "^F ^S ^T ^E ^O", .desc = " Dir/Status/Time/Session/Host  " },
        .{ .key = "^D", .desc = " Delete  " },
        .{ .key = "PgUp/Dn", .desc = " Page  " },
        .{ .key = "Home/End", .desc = " Jump  " },
        .{ .key = "Ctrl+U", .desc = " Clear  " },
        .{ .key = "", .desc = "Type to search" },
    };

    for (keybinds) |kb| {
        if (col >= win.width -| 5) break;
        if (kb.key.len > 0) {
            _ = win.printSegment(.{ .text = kb.key, .style = keybind_style }, .{ .row_offset = help_row, .col_offset = col, .wrap = .none });
            col += win.gwidth(kb.key);
        }

        _ = win.printSegment(.{ .text = kb.desc, .style = desc_style }, .{ .row_offset = help_row, .col_offset = col, .wrap = .none });
        col += win.gwidth(kb.desc);
    }
}

test "rendering truncates whole graphemes and highlights by terminal columns" {
    const allocator = std.testing.allocator;
    var env: std.process.Environ.Map = .init(allocator);
    defer env.deinit();
    var discard_buffer: [1024]u8 = undefined;
    var sink = std.Io.Writer.Discarding.init(&discard_buffer);
    var vx = try vaxis.init(std.testing.io, allocator, &env, .{});
    defer vx.deinit(allocator, &sink.writer);
    vx.caps.unicode = .unicode;
    try vx.resize(allocator, &sink.writer, .{ .cols = 40, .rows = 5, .x_pixel = 0, .y_pixel = 0 });
    const win = vx.window();
    const sample = "\u{4e2d}e\u{301}\u{1f469}\u{200d}\u{1f680}tail";
    try std.testing.expectEqualStrings("", prefixByCells(win, sample, 1));
    try std.testing.expectEqualStrings("\u{4e2d}", prefixByCells(win, sample, 2));
    try std.testing.expectEqualStrings("\u{4e2d}e\u{301}", prefixByCells(win, sample, 4));
    try std.testing.expectEqualStrings("\u{4e2d}e\u{301}\u{1f469}\u{200d}\u{1f680}", prefixByCells(win, sample, 5));
    try std.testing.expectEqualStrings("first", prefixByCells(win, "first\nsecond", 40));
    fillScreen(win);
    renderHighlightedText(win, "\u{4e2d}e\u{301}tail", "\u{301}", 2, 0, .{ .fg = colors.fg_primary }, false, colors.bg_primary);
    try std.testing.expectEqualStrings("\u{4e2d}", vx.screen.readCell(0, 2).?.char.grapheme);
    try std.testing.expectEqualStrings("e\u{301}", vx.screen.readCell(2, 2).?.char.grapheme);
    try std.testing.expectEqual(colors.fg_highlight, vx.screen.readCell(2, 2).?.style.fg);
    try std.testing.expectEqualStrings("t", vx.screen.readCell(3, 2).?.char.grapheme);
    var path_buf: [64]u8 = undefined;
    const truncated = truncateDirectory(win, "C:\\\u{4e2d}\u{1f469}\u{200d}\u{1f680}", 4, &path_buf);
    try std.testing.expectEqualStrings("..\u{1f469}\u{200d}\u{1f680}", truncated);
    try std.testing.expect(win.gwidth(truncated) <= 4);
    try std.testing.expect(std.unicode.utf8ValidateSlice(truncated));
    renderHelpBar(win);
    try std.testing.expectEqualStrings("N", vx.screen.readCell(5, 4).?.char.grapheme);
}

test "status text keeps long queries and selection counts intact" {
    const allocator = std.testing.allocator;
    const query: []const u8 = &@as([600]u8, @splat('q'));
    const searching = try statusText(allocator, true, query, 0, 0, 3, 2, "Current Dir", false, "");
    defer allocator.free(searching);
    try std.testing.expect(std.mem.indexOf(u8, searching, query) != null);
    try std.testing.expect(std.mem.endsWith(u8, searching, "| (3 results) | 2 selected | [FILTER: Current Dir]"));
    const browsing = try statusText(allocator, false, "", 10, 4, 0, 0, null, false, "");
    defer allocator.free(browsing);
    try std.testing.expectEqualStrings(" 10 commands | 5/10 | Type to search  | [FILTER: Global]", browsing);
}
