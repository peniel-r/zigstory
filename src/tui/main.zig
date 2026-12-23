const std = @import("std");
const vaxis = @import("vaxis");
const sqlite = @import("sqlite");
const scrolling = @import("scrolling.zig");
const search_logic = @import("search.zig");
const render = @import("render.zig");
const navigation = @import("navigation.zig");
const directory_filter = @import("directory_filter.zig");
const timing = @import("timing.zig");
const catalog = @import("zigstory").catalog;

/// Where the search was started from. Strings must outlive the search.
pub const Context = struct {
    current_dir: ?[]const u8 = null,
    repository: ?[]const u8 = null,
    session: ?[]const u8 = null,
    hostname: ?[]const u8 = null,
    initial_query: ?[]const u8 = null,
};

const TimeRange = enum {
    any,
    day,
    week,
    month,

    fn label(self: TimeRange) []const u8 {
        return switch (self) {
            .any => "",
            .day => ", Last 24h",
            .week => ", Last 7d",
            .month => ", Last 30d",
        };
    }

    fn since(self: TimeRange, now: i64) ?i64 {
        const days: i64 = switch (self) {
            .any => return null,
            .day => 1,
            .week => 7,
            .month => 30,
        };
        return now - days * 86400;
    }
};

const Preview = struct {
    arena: std.heap.ArenaAllocator,
    details: catalog.EventDetails,
    scroll: usize = 0,
    /// The next key answers the delete prompt.
    confirming: bool = false,
    /// Opened by the delete key, so cancelling returns to the results.
    delete_only: bool = false,
};

/// Custom panic handler for proper terminal cleanup
pub const panic = vaxis.panic_handler;

/// Event types for the TUI
const Event = union(enum) {
    key_press: vaxis.Key,
    key_release: vaxis.Key,
    mouse: vaxis.Mouse,
    focus_in,
    focus_out,
    paste_start,
    paste_end,
    paste: []const u8,
    color_report: vaxis.Color.Report,
    color_scheme: vaxis.Color.Scheme,
    winsize: vaxis.Winsize,
};

/// TUI application state
const TuiApp = struct {
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    io: std.Io,
    buffer: [1024]u8,
    tty: vaxis.Tty,
    vx: vaxis.Vaxis,
    loop: vaxis.Loop(Event),
    should_quit: bool = false,
    selected_command: ?[]const u8 = null,

    // Database and scrolling state
    db: *sqlite.Db,
    scroll_state: scrolling.ScrollingState,

    // Search state (replaces current_entries)
    search_state: search_logic.SearchState,
    selections: std.ArrayListUnmanaged(scrolling.HistoryEntry) = .empty,

    selected_index: usize = 0,
    search_dirty: bool = false,
    draw_dirty: bool = true,
    metrics: ?*timing.Metrics = null,

    context: Context = .{},
    time_range: TimeRange = .any,
    preview: ?Preview = null,
    /// One-off message on the status row, shown until the next key.
    notice_buffer: [96]u8 = undefined,
    notice_len: usize = 0,

    // Vim-like command mode
    command_mode: bool = false,
    command_buffer: std.ArrayListUnmanaged(u8) = .empty,

    /// Initialize TUI application
    pub fn init(self: *TuiApp, allocator: std.mem.Allocator, db: *sqlite.Db, context: Context, io: std.Io, environ_map: *std.process.Environ.Map) !void {
        // The writer borrows buffer; the input loop borrows tty and vx.
        // Initialize in place and do not move the app after this point.
        self.* = .{
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .io = io,
            .buffer = undefined,
            .tty = undefined,
            .vx = undefined,
            .loop = undefined,
            .db = db,
            .scroll_state = .{},
            .search_state = search_logic.SearchState.init(allocator),
            .context = context,
        };
        errdefer self.arena.deinit();
        errdefer self.search_state.deinit(allocator);

        self.tty = try vaxis.Tty.init(io, &self.buffer);
        errdefer self.tty.deinit();

        self.vx = try vaxis.init(io, allocator, environ_map, .{
            .kitty_keyboard_flags = .{ .report_events = true },
        });
        errdefer self.vx.deinit(allocator, self.tty.writer());

        self.loop = vaxis.Loop(Event).init(io, &self.tty, &self.vx);

        // Initialize scroll state
        self.scroll_state = scrolling.ScrollingState{
            .scroll_position = 0,
            .visible_rows = 20, // Will be updated on first draw
            .page_size = 100,
        };

        // Set current directory for filtering
        self.search_state.filter_state = directory_filter.DirectoryFilterState.init(context.current_dir);
        self.search_state.filter_state.repository = context.repository;

        if (context.initial_query) |query| try self.search_state.query.appendSlice(allocator, query);

        self.search_dirty = true;
        try self.flushSearch();
    }

    /// Run the TUI main loop
    pub fn run(self: *TuiApp) !void {
        try self.loop.start();
        defer self.loop.stop();

        try self.vx.enterAltScreen(self.tty.writer());
        const negotiation_start = if (self.metrics != null) std.Io.Timestamp.now(self.io, .awake) else undefined;
        // queryTerminal now takes std.Io.Duration instead of nanosecond integer
        try self.vx.queryTerminal(self.tty.writer(), .{ .nanoseconds = std.time.ns_per_s });
        if (self.metrics) |metrics| metrics.negotiation_ms = metrics.elapsed(negotiation_start);

        try self.drawInitialFrame();

        // Main event loop
        while (!self.should_quit) {
            // pollEvent and tryEvent now return error unions in vaxis 0.6
            try self.loop.pollEvent();
            const input_start = if (self.metrics != null) std.Io.Timestamp.now(self.io, .awake) else undefined;

            while (try self.loop.tryEvent()) |event| {
                try self.handleEvent(event);
                if (self.should_quit) break;
            }

            if (self.should_quit) break;
            try self.flushSearch();
            if (self.draw_dirty) {
                _ = self.arena.reset(.retain_capacity);
                try self.draw(self.arena.allocator());
                const write_start = if (self.metrics != null) std.Io.Timestamp.now(self.io, .awake) else undefined;
                try self.vx.render(self.tty.writer());
                try self.tty.writer().flush();
                if (self.metrics) |metrics| metrics.frame(write_start, input_start);
                self.draw_dirty = false;
            }
        }
    }

    fn drawInitialFrame(self: *TuiApp) !void {
        // Windows does not guarantee a resize event when entering the alt screen.
        try self.handleEvent(.{ .winsize = try self.tty.getWinsize() });
        try self.draw(self.arena.allocator());
        const write_start = if (self.metrics != null) std.Io.Timestamp.now(self.io, .awake) else undefined;
        try self.vx.render(self.tty.writer());
        try self.tty.writer().flush();
        if (self.metrics) |metrics| {
            metrics.cols = self.vx.window().width;
            metrics.rows = self.vx.window().height;
            metrics.frame(write_start, null);
            try metrics.save();
        }
        self.draw_dirty = false;
    }

    fn isSearching(self: *TuiApp) bool {
        return self.search_state.query.items.len > 0;
    }

    fn flushSearch(self: *TuiApp) !void {
        if (!self.search_dirty) return;
        self.scroll_state.scroll_position = 0;
        self.selected_index = 0;
        self.search_state.event_filter.since = self.time_range.since(std.Io.Timestamp.now(self.io, .real).toSeconds());
        try self.search_state.loadPage(self.db, self.pageSize(), 0, true);
        self.scroll_state.total_count = self.search_state.total_count;
        self.search_dirty = false;
        self.draw_dirty = true;
    }

    fn notify(self: *TuiApp, comptime format: []const u8, args: anytype) void {
        const text = std.fmt.bufPrint(&self.notice_buffer, format, args) catch return;
        self.notice_len = text.len;
        self.draw_dirty = true;
    }

    fn selectedEntry(self: *TuiApp) !?scrolling.HistoryEntry {
        try self.flushSearch();
        return navigation.getSelectedCommandEntry(self.search_state.results, self.selected_index, self.search_state.results_offset);
    }

    fn openPreview(self: *TuiApp, for_delete: bool) !void {
        const entry = (try self.selectedEntry()) orelse return;
        if (!self.search_state.catalog_mode) return;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();
        const details = (try catalog.eventDetails(self.db, entry.id, arena.allocator())) orelse {
            arena.deinit();
            self.notify("This entry no longer exists", .{});
            return self.reload();
        };
        self.preview = .{ .arena = arena, .details = details, .confirming = for_delete, .delete_only = for_delete };
        self.draw_dirty = true;
    }

    fn closePreview(self: *TuiApp) void {
        if (self.preview) |*preview| preview.arena.deinit();
        self.preview = null;
        self.draw_dirty = true;
    }

    /// Returns whether the key was consumed; Enter and Ctrl+C keep their usual meaning.
    fn handlePreviewKey(self: *TuiApp, key: vaxis.Key) !bool {
        const preview = &self.preview.?;
        self.draw_dirty = true;
        if (key.matches('c', .{ .ctrl = true })) return false;
        if (preview.confirming) {
            if (key.matches('e', .{})) {
                try self.deletePreviewed(.execution);
            } else if (key.matches('a', .{})) {
                try self.deletePreviewed(.command);
            } else if (preview.delete_only) {
                self.closePreview();
            } else preview.confirming = false;
            return true;
        }
        if (key.matches(vaxis.Key.enter, .{})) {
            self.closePreview();
            return false;
        }
        if (key.matches(vaxis.Key.tab, .{}) or key.matches(vaxis.Key.escape, .{})) {
            self.closePreview();
        } else if (key.matches('d', .{ .ctrl = true })) {
            preview.confirming = true;
        } else if (key.matches(vaxis.Key.up, .{})) {
            preview.scroll -|= 1;
        } else if (key.matches(vaxis.Key.down, .{})) {
            preview.scroll += 1; // Clamped to the content when drawn.
        } else if (key.matches(vaxis.Key.page_up, .{})) {
            preview.scroll -|= self.scroll_state.visible_rows;
        } else if (key.matches(vaxis.Key.page_down, .{})) {
            preview.scroll += self.scroll_state.visible_rows;
        }
        return true;
    }

    fn deletePreviewed(self: *TuiApp, target: catalog.DeleteTarget) !void {
        const id = self.preview.?.details.id;
        // Compare against the complete command; preview text may be truncated.
        const cmd = if (try self.selectedEntry()) |entry| try self.allocator.dupe(u8, entry.cmd) else null;
        defer if (cmd) |text| self.allocator.free(text);
        self.closePreview();
        const deleted = catalog.deleteHistory(self.db, id, target) catch |err| {
            self.notify("Nothing deleted: {s}", .{@errorName(err)});
            return;
        };
        var i: usize = self.selections.items.len;
        while (i > 0) {
            i -= 1;
            const selected = self.selections.items[i];
            const same = selected.id == id or (target == .command and cmd != null and std.mem.eql(u8, selected.cmd, cmd.?));
            if (!same) continue;
            self.allocator.free(selected.cmd);
            self.allocator.free(selected.cwd);
            _ = self.selections.orderedRemove(i);
        }
        self.notify("Deleted {d} execution(s) permanently", .{deleted orelse 0});
        try self.reload();
    }

    /// Refresh results in place, keeping the cursor near its current position.
    fn reload(self: *TuiApp) !void {
        try self.search_state.loadPage(self.db, self.pageSize(), self.scroll_state.scroll_position, true);
        self.scroll_state.total_count = self.search_state.total_count;
        self.selected_index = @min(self.selected_index, self.scroll_state.total_count -| 1);
        if (self.selected_index < self.scroll_state.scroll_position or self.search_state.results.len == 0) {
            self.scroll_state.scroll_position = self.selected_index -| (self.scroll_state.visible_rows -| 1);
            try self.search_state.loadPage(self.db, self.pageSize(), self.scroll_state.scroll_position, false);
        }
        self.draw_dirty = true;
    }

    /// Handles keys that change metadata filters. Returns whether the key was consumed.
    fn handleFilterKey(self: *TuiApp, key: vaxis.Key) bool {
        const filter = &self.search_state.event_filter;
        if (key.matches('s', .{ .ctrl = true })) {
            filter.status = switch (filter.status) {
                .any => .success,
                .success => .failure,
                .failure => .any,
            };
        } else if (key.matches('t', .{ .ctrl = true })) {
            self.time_range = switch (self.time_range) {
                .any => .day,
                .day => .week,
                .week => .month,
                .month => .any,
            };
        } else if (key.matches('e', .{ .ctrl = true })) {
            if (self.context.session == null) {
                self.notify("Session filter needs a search started with Ctrl+R or zs", .{});
                return true;
            }
            filter.session = if (filter.session == null) self.context.session else null;
        } else if (key.matches('o', .{ .ctrl = true })) {
            filter.hostname = if (filter.hostname == null) self.context.hostname else null;
        } else return false;
        self.search_dirty = true;
        return true;
    }

    fn filterLabel(self: *const TuiApp, allocator: std.mem.Allocator) ![]const u8 {
        const filter = self.search_state.event_filter;
        return std.fmt.allocPrint(allocator, "{s}{s}{s}{s}{s}", .{
            self.search_state.filter_state.mode.toString(),
            switch (filter.status) {
                .any => "",
                .success => ", Succeeded",
                .failure => ", Failed",
            },
            self.time_range.label(),
            if (filter.session != null) ", This session" else "",
            if (filter.hostname != null) ", This host" else "",
        });
    }

    fn pageSize(self: *TuiApp) usize {
        return @max(self.scroll_state.page_size, self.scroll_state.visible_rows);
    }

    /// Toggle selection of an entry
    fn toggleSelection(self: *TuiApp, entry: scrolling.HistoryEntry) !void {
        // Check if already selected (by ID)
        for (self.selections.items, 0..) |s, i| {
            if (s.id == entry.id) {
                // Remove selection
                self.allocator.free(s.cmd);
                self.allocator.free(s.cwd);
                _ = self.selections.orderedRemove(i);
                return;
            }
        }

        // Add selection if not full
        if (self.selections.items.len < 5) {
            const cmd = try self.allocator.dupe(u8, entry.cmd);
            errdefer self.allocator.free(cmd);
            const cwd = try self.allocator.dupe(u8, entry.cwd);
            errdefer self.allocator.free(cwd);
            const new_entry = scrolling.HistoryEntry{
                .id = entry.id,
                .cmd = cmd,
                .cwd = cwd,
                .exit_code = entry.exit_code,
                .duration_ms = entry.duration_ms,
                .timestamp = entry.timestamp,
            };
            try self.selections.append(self.allocator, new_entry);
        } else {
            self.notify("Selection limit reached (5)", .{});
        }
    }

    /// Handle keyboard and terminal events
    fn handleEvent(self: *TuiApp, event: Event) !void {
        const before = self.visibleState();
        defer if (!std.meta.eql(before, self.visibleState())) {
            self.draw_dirty = true;
        };
        switch (event) {
            .key_press => |key| {
                if (self.notice_len > 0) {
                    self.notice_len = 0;
                    self.draw_dirty = true;
                }
                if (self.preview != null and try self.handlePreviewKey(key)) return;

                // Handle command mode (vim-like ':q')
                if (!self.command_mode and self.search_state.query.items.len == 0 and key.matches(':', .{})) {
                    self.command_mode = true;
                    self.command_buffer.clearRetainingCapacity();
                    return;
                }

                // If in command mode, handle command input
                if (self.command_mode) {
                    // Escape: Exit command mode
                    if (key.matches(vaxis.Key.escape, .{})) {
                        self.command_mode = false;
                        self.command_buffer.clearRetainingCapacity();
                        return;
                    }

                    // Enter: Execute command
                    if (key.matches(vaxis.Key.enter, .{})) {
                        if (std.mem.eql(u8, self.command_buffer.items, "q")) {
                            self.should_quit = true;
                        }
                        self.command_mode = false;
                        self.command_buffer.clearRetainingCapacity();
                        return;
                    }

                    // Backspace: Remove last character
                    if (key.matches(vaxis.Key.backspace, .{})) {
                        if (self.command_buffer.items.len > 0) {
                            deleteLastGrapheme(&self.command_buffer);
                        }
                        return;
                    }

                    // Add character to command buffer
                    if (key.text) |text| {
                        try self.command_buffer.appendSlice(self.allocator, text);
                        return;
                    }

                    return; // Don't process other keys in command mode
                }

                // Toggles selection with Shift + Space
                if (key.matches(' ', .{}) and key.mods.shift) {
                    try self.flushSearch();
                    const entry = try navigation.getSelectedCommandEntry(
                        self.search_state.results,
                        self.selected_index,
                        self.search_state.results_offset,
                    );

                    if (entry) |e| {
                        try self.toggleSelection(e);
                    }
                    return;
                }

                // Handle backspace for search first (before navigation)
                if (key.matches(vaxis.Key.backspace, .{})) {
                    if (self.search_state.query.items.len > 0) {
                        deleteLastGrapheme(&self.search_state.query);
                        self.search_dirty = true;
                    }
                    return;
                }

                // Handle Ctrl+F to toggle directory filter
                if (key.matches('f', .{ .ctrl = true })) {
                    self.search_state.filter_state.toggleMode();
                    self.search_dirty = true;
                    return;
                }

                if (self.handleFilterKey(key)) return;

                // Tab: Preview the full command; Ctrl+D: Delete it after confirmation
                if (key.matches(vaxis.Key.tab, .{})) return self.openPreview(false);
                if (key.matches('d', .{ .ctrl = true })) return self.openPreview(true);

                // Handle text input for search
                if (key.text) |text| {
                    try self.search_state.query.appendSlice(self.allocator, text);
                    self.search_dirty = true;
                    return;
                }

                // Navigation and selection must see all preceding queued edits.
                try self.flushSearch();
                // Create navigation state
                const old_scroll_pos = self.scroll_state.scroll_position;
                var nav_state = navigation.NavigationState{
                    .selected_index = self.selected_index,
                    .scroll_position = self.scroll_state.scroll_position,
                    .total_count = self.scroll_state.total_count,
                    .visible_rows = self.scroll_state.visible_rows,
                    .is_searching = self.isSearching(),
                };

                // Handle navigation keys
                const action = nav_state.handleKey(key);

                // Update state from navigation
                self.selected_index = nav_state.selected_index;
                self.scroll_state.scroll_position = nav_state.scroll_position;

                // Handle navigation actions
                switch (action) {
                    .quit => {
                        self.should_quit = true;
                    },
                    .select => {
                        if (self.selections.items.len > 0) {
                            // Construct piped command from selections
                            var piped_cmd: std.ArrayListUnmanaged(u8) = .empty;
                            defer piped_cmd.deinit(self.allocator);

                            for (self.selections.items, 0..) |sel, i| {
                                if (i > 0) try piped_cmd.appendSlice(self.allocator, " | ");
                                try piped_cmd.appendSlice(self.allocator, sel.cmd);
                            }
                            self.selected_command = try piped_cmd.toOwnedSlice(self.allocator);
                        } else {
                            // Single selection fallback
                            self.selected_command = try navigation.getSelectedCommand(
                                self.allocator,
                                self.search_state.results,
                                self.selected_index,
                                self.search_state.results_offset,
                            );
                        }
                        self.should_quit = true;
                    },
                    .refresh => {
                        self.search_dirty = true;
                    },
                    .clear_search => {
                        // Clear search query (Ctrl+U)
                        self.search_state.query.clearRetainingCapacity();
                        self.search_dirty = true;
                    },
                    .exit_search_mode => {
                        // Exit search mode and return to browser
                        self.search_state.query.clearRetainingCapacity();
                        self.search_dirty = true;
                    },
                    .none => {
                        // Check if we need to refresh due to scroll position change
                        if (nav_state.needsRefresh(old_scroll_pos)) {
                            try self.refreshEntries();
                        }
                    },
                }
            },
            .winsize => |ws| {
                self.draw_dirty = true;
                // Handle terminal resize
                try self.vx.resize(self.allocator, self.tty.writer(), ws);
                self.scroll_state.visible_rows = scrolling.ScrollingState.calculateViewport(ws.rows);
                try self.refreshEntries();
            },
            else => {},
        }
    }

    fn visibleState(self: *const TuiApp) struct {
        selected: usize,
        scroll: usize,
        query_length: usize,
        command_length: usize,
        command_mode: bool,
        selections: usize,
        filter: directory_filter.FilterMode,
    } {
        return .{
            .selected = self.selected_index,
            .scroll = self.scroll_state.scroll_position,
            .query_length = self.search_state.query.items.len,
            .command_length = self.command_buffer.items.len,
            .command_mode = self.command_mode,
            .selections = self.selections.items.len,
            .filter = self.search_state.filter_state.mode,
        };
    }

    fn refreshEntries(self: *TuiApp) !void {
        const start = self.scroll_state.scroll_position;
        const end = @min(start + self.scroll_state.visible_rows, self.scroll_state.total_count);
        const cached_end = self.search_state.results_offset + self.search_state.results.len;
        if (start >= self.search_state.results_offset and end <= cached_end) {
            return;
        }
        try self.search_state.loadPage(
            self.db,
            self.pageSize(),
            start,
            false,
        );
        self.draw_dirty = true;
        self.scroll_state.total_count = self.search_state.total_count;
        if (self.selected_index >= self.scroll_state.total_count) {
            self.selected_index = self.scroll_state.total_count -| 1;
            self.scroll_state.scroll_position = @min(self.scroll_state.scroll_position, self.selected_index);
            if (self.scroll_state.scroll_position < self.search_state.results_offset) {
                try self.search_state.loadPage(self.db, self.pageSize(), self.scroll_state.scroll_position, false);
            }
        }
    }

    /// Draw the TUI interface
    fn draw(self: *TuiApp, allocator: std.mem.Allocator) !void {
        const win = self.vx.window();
        // Compute current time once per frame for relative timestamps.
        const now: i64 = std.Io.Timestamp.now(self.io, .real).toSeconds();

        // IMPORTANT: Fill entire screen with background color FIRST
        // This ensures no transparency shows through
        render.fillScreen(win);

        // Update visible rows
        self.scroll_state.visible_rows = scrolling.ScrollingState.calculateViewport(win.height);

        // Render title bar (row 0)
        render.renderTitleBar(win);

        // Render status/search bar (row 1)
        const search_query = self.search_state.query.items;
        const filter_mode_str = try self.filterLabel(allocator);
        const command_buf = self.command_buffer.items;
        try render.renderStatusBar(
            win,
            allocator,
            self.isSearching(),
            search_query,
            self.scroll_state.total_count,
            self.selected_index,
            self.search_state.total_count,
            self.selections.items.len,
            filter_mode_str,
            self.command_mode,
            command_buf,
        );

        if (self.preview) |*preview| {
            preview.scroll = try render.renderPreview(win, allocator, preview.details, preview.scroll);
            if (preview.confirming) {
                render.renderMessage(win, try std.fmt.allocPrint(
                    allocator,
                    " DELETE permanently?  [e] this execution  [a] all {d} of this command  [any other key] cancel",
                    .{preview.details.executions},
                ));
            }
            return;
        }
        if (self.notice_len > 0) {
            render.renderMessage(win, try std.fmt.allocPrint(allocator, " {s}", .{self.notice_buffer[0..self.notice_len]}));
        }

        // Draw entries starting at row 2
        const start_row: u16 = 2;

        // Determine entries to display
        const start_index = self.scroll_state.scroll_position;
        const local_start = @min(start_index -| self.search_state.results_offset, self.search_state.results.len);
        const display_slice = self.search_state.results[local_start..];

        const visible_count = @min(display_slice.len, self.scroll_state.visible_rows);

        // Render each entry row
        for (0..visible_count) |i| {
            const entry = display_slice[i];
            const global_index = start_index + i;
            const is_selected = global_index == self.selected_index;
            const row: u16 = start_row + @as(u16, @intCast(i));

            // Get search query for highlighting (only if searching)
            const query_for_highlight: ?[]const u8 = if (self.isSearching()) self.search_state.query.items else null;

            // Check if selected
            var is_in_selection_set = false;
            for (self.selections.items) |s| {
                if (s.id == entry.id) {
                    is_in_selection_set = true;
                    break;
                }
            }

            // Render the entry using the render module
            try render.renderEntry(
                win,
                allocator,
                entry,
                row,
                is_selected,
                is_in_selection_set,
                query_for_highlight,
                render.default_config,
                now,
            );
        }

        // Render help bar at bottom
        render.renderHelpBar(win);
    }

    /// Clean up resources
    pub fn deinit(self: *TuiApp) void {
        self.closePreview();
        self.arena.deinit();
        self.search_state.deinit(self.allocator);
        for (self.selections.items) |item| {
            self.allocator.free(item.cmd);
            self.allocator.free(item.cwd);
        }
        self.selections.deinit(self.allocator);
        self.command_buffer.deinit(self.allocator);
        self.vx.deinit(self.allocator, self.tty.writer());
        discardPendingInput(&self.tty);
        self.tty.deinit();
        self.* = undefined;
    }
};

/// On Windows, keys are queued as escape sequences while the TUI runs. Any left at
/// exit, such as the release of Enter, would be typed into the shell's prompt.
fn discardPendingInput(tty: *vaxis.Tty) void {
    if (comptime @import("builtin").os.tag != .windows or !@hasField(vaxis.Tty, "initial_input_mode")) return;
    // Stop encoding first, so that keys arriving after the flush are ordinary ones.
    tty.writer().writeAll("\x1b[?9001l") catch {};
    tty.writer().flush() catch {};
    vaxis.Tty.setConsoleMode(tty.stdin, tty.initial_input_mode) catch {};
    _ = FlushConsoleInputBuffer(tty.stdin);
}

extern "kernel32" fn FlushConsoleInputBuffer(hConsoleInput: std.os.windows.HANDLE) callconv(.winapi) std.os.windows.BOOL;

/// Entry point for TUI search interface
pub fn search(allocator: std.mem.Allocator, db: *sqlite.Db, context: Context, io: std.Io, environ_map: *std.process.Environ.Map, metrics: ?*timing.Metrics) !?[]const u8 {
    // The CLI's command-scoped arena cannot reclaim repeated search allocations.
    const app_allocator = std.heap.smp_allocator;
    var app: TuiApp = undefined;
    const init_start = if (metrics != null) std.Io.Timestamp.now(io, .awake) else undefined;
    try app.init(app_allocator, db, context, io, environ_map);
    defer app.deinit();
    app.metrics = metrics;
    if (metrics) |value| value.terminal_init_ms = value.elapsed(init_start);
    defer if (app.selected_command) |cmd| app_allocator.free(cmd);
    try app.run();

    return if (app.selected_command) |cmd| try allocator.dupe(u8, cmd) else null;
}

test "TUI initialization retains pointers to app-owned storage" {
    const allocator = std.testing.allocator;
    var environ_map: std.process.Environ.Map = .init(allocator);
    defer environ_map.deinit();
    var db = try sqlite.Db.init(.{
        .mode = .Memory,
        .open_flags = .{ .write = true, .create = true },
    });
    defer db.deinit();
    try db.exec(
        \\CREATE TABLE history (
        \\  id INTEGER PRIMARY KEY, cmd TEXT, cwd TEXT, exit_code INTEGER,
        \\  duration_ms INTEGER, timestamp INTEGER
        \\)
    , .{}, .{});

    var app: TuiApp = undefined;
    try app.init(allocator, &db, .{}, std.testing.io, &environ_map);
    defer app.deinit();

    try std.testing.expect(app.loop.tty == &app.tty);
    try std.testing.expect(app.loop.vaxis == &app.vx);
    if (@import("builtin").os.tag == .windows) {
        try std.testing.expect(app.tty.writer().buffer.ptr == &app.buffer);
    }
}

test "TUI renders the initial frame without input or resize events" {
    const allocator = std.testing.allocator;
    var environ_map: std.process.Environ.Map = .init(allocator);
    defer environ_map.deinit();
    var db = try sqlite.Db.init(.{
        .mode = .Memory,
        .open_flags = .{ .write = true, .create = true },
    });
    defer db.deinit();
    try db.exec(
        \\CREATE TABLE history (
        \\  id INTEGER PRIMARY KEY, cmd TEXT, cwd TEXT, exit_code INTEGER,
        \\  duration_ms INTEGER, timestamp INTEGER
        \\)
    , .{}, .{});
    try db.exec("INSERT INTO history VALUES (1, 'echo startup', 'C:\\', 0, 0, 0)", .{}, .{});

    var app: TuiApp = undefined;
    try app.init(allocator, &db, .{}, std.testing.io, &environ_map);
    defer app.deinit();

    try std.testing.expectEqual(@as(u16, 0), app.vx.window().height);
    try std.testing.expect(try app.loop.tryEvent() == null);
    try app.drawInitialFrame();
    const size = try app.tty.getWinsize();
    try std.testing.expectEqual(size.cols, app.vx.window().width);
    try std.testing.expectEqual(size.rows, app.vx.window().height);
    try std.testing.expectEqual(
        scrolling.ScrollingState.calculateViewport(size.rows),
        app.scroll_state.visible_rows,
    );
    try std.testing.expect(try app.loop.tryEvent() == null);
    try std.testing.expectEqual(@as(usize, 1), app.search_state.results.len);
    try std.testing.expectEqualStrings("echo startup", app.search_state.results[0].cmd);
    try std.testing.expectEqualStrings("e", app.vx.screen.readCell(25, 2).?.char.grapheme);
    if (@import("builtin").os.tag == .windows) {
        try std.testing.expectEqual(@as(usize, 0), app.tty.writer().end);
    }
}

fn deleteLastGrapheme(buffer: *std.ArrayListUnmanaged(u8)) void {
    var iter = vaxis.unicode.graphemeIterator(buffer.items);
    var last_start: usize = 0;
    while (iter.next()) |grapheme| last_start = grapheme.start;
    buffer.shrinkRetainingCapacity(last_start);
}

fn createNavigationTestDb(count: usize) !sqlite.Db {
    var db = try sqlite.Db.init(.{
        .mode = .Memory,
        .open_flags = .{ .write = true, .create = true },
    });
    errdefer db.deinit();
    try db.exec(
        \\CREATE TABLE history (
        \\  id INTEGER PRIMARY KEY, cmd TEXT, cwd TEXT, exit_code INTEGER,
        \\  duration_ms INTEGER, timestamp INTEGER
        \\)
    , .{}, .{});
    try db.exec(
        \\WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i < ?)
        \\INSERT INTO history SELECT i, printf('cmd %06d',i),
        \\  CASE WHEN i % 2 = 0 THEN 'local' ELSE 'other' END, 0, 0, i FROM n
    , .{}, .{@as(i64, @intCast(count))});
    return db;
}

test "search pages retain full counts beyond the former 50000 result limit" {
    const allocator = std.testing.allocator;
    var db = try createNavigationTestDb(50100);
    defer db.deinit();
    var state = search_logic.SearchState.init(allocator);
    defer state.deinit(allocator);
    try state.query.appendSlice(allocator, "cmd ");
    try state.loadPage(&db, 100, 0, true);
    try std.testing.expectEqual(@as(usize, 50100), state.total_count);
    try std.testing.expectEqual(@as(usize, 100), state.results.len);
    try state.loadPage(&db, 100, 50099, false);
    try std.testing.expectEqual(@as(usize, 50100), state.total_count);
    try std.testing.expectEqual(@as(usize, 1), state.results.len);
    try std.testing.expectEqualStrings("cmd 000001", state.results[0].cmd);
    try std.testing.expectEqual(@as(i64, 1), (try navigation.getSelectedCommandEntry(state.results, 50099, state.results_offset)).?.id);
    try std.testing.expect(try navigation.getSelectedCommandEntry(state.results, 50098, state.results_offset) == null);
}

test "directory filtering survives query clearing and updates the complete browsing count" {
    const allocator = std.testing.allocator;
    var environ_map: std.process.Environ.Map = .init(allocator);
    defer environ_map.deinit();
    var db = try createNavigationTestDb(600);
    defer db.deinit();
    var app: TuiApp = undefined;
    try app.init(allocator, &db, .{ .current_dir = "local" }, std.testing.io, &environ_map);
    defer app.deinit();
    try app.handleEvent(.{ .key_press = .{ .codepoint = 'f', .mods = .{ .ctrl = true } } });
    try app.flushSearch();
    try std.testing.expectEqual(@as(usize, 300), app.scroll_state.total_count);
    for (app.search_state.results) |row| try std.testing.expectEqualStrings("local", row.cwd);
    try app.handleEvent(.{ .key_press = .{ .codepoint = 'c', .text = "cmd" } });
    try app.flushSearch();
    try app.handleEvent(.{ .key_press = .{ .codepoint = 'u', .mods = .{ .ctrl = true } } });
    try app.flushSearch();
    try std.testing.expect(!app.isSearching());
    try std.testing.expectEqual(@as(usize, 300), app.scroll_state.total_count);
    try app.handleEvent(.{ .key_press = .{ .codepoint = vaxis.Key.end } });
    try std.testing.expectEqual(@as(usize, 299), app.selected_index);
    try std.testing.expectEqual(@as(i64, 2), (try navigation.getSelectedCommandEntry(app.search_state.results, app.selected_index, app.search_state.results_offset)).?.id);
    try app.handleEvent(.{ .key_press = .{ .codepoint = 'f', .mods = .{ .ctrl = true } } });
    try app.flushSearch();
    try std.testing.expectEqual(@as(usize, 600), app.scroll_state.total_count);
}

test "search deduplicates commands using the newest matching directory entry" {
    const allocator = std.testing.allocator;
    var db = try createNavigationTestDb(1);
    defer db.deinit();
    try db.exec("INSERT INTO history VALUES(2,'duplicate','local',0,0,20)", .{}, .{});
    try db.exec("INSERT INTO history VALUES(3,'duplicate','other',1,0,30)", .{}, .{});
    var state = search_logic.SearchState.init(allocator);
    defer state.deinit(allocator);
    try state.query.appendSlice(allocator, "duplicate");
    try state.loadPage(&db, 100, 0, true);
    try std.testing.expectEqual(@as(usize, 1), state.total_count);
    try std.testing.expectEqual(@as(i64, 3), state.results[0].id);
    state.filter_state = directory_filter.DirectoryFilterState.init("local");
    state.filter_state.toggleMode();
    try state.loadPage(&db, 100, 0, true);
    try std.testing.expectEqual(@as(usize, 1), state.total_count);
    try std.testing.expectEqual(@as(i64, 2), state.results[0].id);
    try state.query.appendSlice(allocator, " no match");
    try state.loadPage(&db, 100, 0, true);
    try std.testing.expectEqual(@as(usize, 0), state.total_count);
    try std.testing.expectEqual(@as(usize, 0), state.results.len);
}

test "backspace deletes complete Unicode graphemes without corrupting UTF-8" {
    for ([_][]const u8{
        "A",
        "A\u{e9}",
        "A\u{4e2d}",
        "Ae\u{301}",
        "A\u{1f44d}\u{1f3fd}",
        "A\u{1f469}\u{200d}\u{1f680}",
        "A\u{1f1fa}\u{1f1f8}",
    }) |text| {
        var buffer: std.ArrayListUnmanaged(u8) = .empty;
        defer buffer.deinit(std.testing.allocator);
        try buffer.appendSlice(std.testing.allocator, text);
        deleteLastGrapheme(&buffer);
        try std.testing.expectEqualStrings(if (text.len == 1) "" else "A", buffer.items);
        try std.testing.expect(std.unicode.utf8ValidateSlice(buffer.items));
        deleteLastGrapheme(&buffer);
        deleteLastGrapheme(&buffer);
        try std.testing.expectEqual(@as(usize, 0), buffer.items.len);
    }
}

test "Windows path colons remain searchable and empty-query command mode still quits" {
    const allocator = std.testing.allocator;
    var environ_map: std.process.Environ.Map = .init(allocator);
    defer environ_map.deinit();
    var db = try createNavigationTestDb(1);
    defer db.deinit();
    try db.exec("INSERT INTO history VALUES(2,'C:\\tools\\run','local',0,0,2)", .{}, .{});
    var app: TuiApp = undefined;
    try app.init(allocator, &db, .{}, std.testing.io, &environ_map);
    defer app.deinit();
    try app.handleEvent(.{ .key_press = .{ .codepoint = 'C', .text = "C" } });
    try app.handleEvent(.{ .key_press = .{ .codepoint = ':', .text = ":" } });
    try app.handleEvent(.{ .key_press = .{ .codepoint = '\\', .text = "\\tools" } });
    try app.flushSearch();
    try std.testing.expect(!app.command_mode);
    try std.testing.expectEqualStrings("C:\\tools", app.search_state.query.items);
    try std.testing.expectEqual(@as(usize, 1), app.scroll_state.total_count);
    try app.handleEvent(.{ .key_press = .{ .codepoint = 'u', .mods = .{ .ctrl = true } } });
    try app.handleEvent(.{ .key_press = .{ .codepoint = ':', .text = ":" } });
    try std.testing.expect(app.command_mode);
    try app.handleEvent(.{ .key_press = .{ .codepoint = 'q', .text = "q" } });
    try app.handleEvent(.{ .key_press = .{ .codepoint = vaxis.Key.enter } });
    try std.testing.expect(app.should_quit);
}

test "large viewports and page navigation load complete pages" {
    const allocator = std.testing.allocator;
    var environ_map: std.process.Environ.Map = .init(allocator);
    defer environ_map.deinit();
    var db = try createNavigationTestDb(1000);
    defer db.deinit();
    var app: TuiApp = undefined;
    try app.init(allocator, &db, .{}, std.testing.io, &environ_map);
    defer app.deinit();
    var size = try app.tty.getWinsize();
    size.cols = 80;
    size.rows = 240;
    try app.handleEvent(.{ .winsize = size });
    try std.testing.expectEqual(@as(usize, 237), app.search_state.results.len);
    try app.handleEvent(.{ .key_press = .{ .codepoint = vaxis.Key.page_down } });
    try std.testing.expectEqual(@as(i64, 763), (try navigation.getSelectedCommandEntry(app.search_state.results, app.selected_index, app.search_state.results_offset)).?.id);
    try app.handleEvent(.{ .key_press = .{ .codepoint = vaxis.Key.end } });
    try std.testing.expectEqual(@as(i64, 1), (try navigation.getSelectedCommandEntry(app.search_state.results, app.selected_index, app.search_state.results_offset)).?.id);
    try app.handleEvent(.{ .key_press = .{ .codepoint = vaxis.Key.page_up } });
    try std.testing.expectEqual(@as(i64, 238), (try navigation.getSelectedCommandEntry(app.search_state.results, app.selected_index, app.search_state.results_offset)).?.id);
    try app.handleEvent(.{ .key_press = .{ .codepoint = vaxis.Key.home } });
    try std.testing.expectEqual(@as(i64, 1000), (try navigation.getSelectedCommandEntry(app.search_state.results, app.selected_index, app.search_state.results_offset)).?.id);
}

test "queued edits coalesce but Enter selects from the updated query" {
    const allocator = std.testing.allocator;
    var environ_map: std.process.Environ.Map = .init(allocator);
    defer environ_map.deinit();
    var db = try createNavigationTestDb(300);
    defer db.deinit();
    var app: TuiApp = undefined;
    try app.init(allocator, &db, .{}, std.testing.io, &environ_map);
    defer app.deinit();
    defer if (app.selected_command) |cmd| allocator.free(cmd);
    try app.handleEvent(.{ .key_press = .{ .codepoint = '0', .text = "000" } });
    try app.handleEvent(.{ .key_press = .{ .codepoint = '0', .text = "001" } });
    try std.testing.expect(app.search_dirty);
    try std.testing.expectEqual(@as(usize, 300), app.scroll_state.total_count);
    try app.handleEvent(.{ .key_press = .{ .codepoint = vaxis.Key.enter } });
    try std.testing.expect(app.should_quit);
    try std.testing.expectEqualStrings("cmd 000001", app.selected_command.?);
}

test "repeated result pages reuse bounded memory and preserve literal LIKE characters" {
    const allocator = std.testing.allocator;
    var db = try createNavigationTestDb(300);
    defer db.deinit();
    try db.exec("INSERT INTO history VALUES(301,'literal %_\\','local',0,0,301)", .{}, .{});
    var state = search_logic.SearchState.init(allocator);
    defer state.deinit(allocator);
    try state.query.appendSlice(allocator, "%_\\");
    try state.loadPage(&db, 100, 0, true);
    try std.testing.expectEqual(@as(usize, 1), state.total_count);
    state.query.clearRetainingCapacity();
    try state.query.appendSlice(allocator, "cmd");
    try state.loadPage(&db, 100, 0, true);
    // Warm up the retained arena; repeated pages must not accumulate old results.
    try state.loadPage(&db, 100, 0, true);
    const capacity = state.results_arena.queryCapacity();
    for (0..20) |i| {
        try state.loadPage(&db, 100, (i % 3) * 100, true);
        try std.testing.expect(state.results_arena.queryCapacity() <= capacity);
        try std.testing.expectEqual(@as(usize, 300), state.total_count);
    }
}

test "ignored events and boundary navigation do not schedule redraws" {
    const allocator = std.testing.allocator;
    var env: std.process.Environ.Map = .init(allocator);
    defer env.deinit();
    var db = try createNavigationTestDb(3);
    defer db.deinit();
    var app: TuiApp = undefined;
    try app.init(allocator, &db, .{}, std.testing.io, &env);
    defer app.deinit();
    app.draw_dirty = false;
    try app.handleEvent(.focus_in);
    try app.handleEvent(.{ .key_release = .{ .codepoint = 'a' } });
    try app.handleEvent(.{ .key_press = .{ .codepoint = vaxis.Key.up } });
    try std.testing.expect(!app.draw_dirty);
    try app.handleEvent(.{ .key_press = .{ .codepoint = vaxis.Key.down } });
    try std.testing.expect(app.draw_dirty);
    app.draw_dirty = false;
    try app.handleEvent(.{ .key_press = .{ .codepoint = 'x', .text = "x" } });
    try std.testing.expect(app.draw_dirty);
    try app.flushSearch();
    app.draw_dirty = false;
    try app.handleEvent(.{ .key_release = .{ .codepoint = 'x' } });
    try std.testing.expect(!app.draw_dirty);
}

test "cached substring pages preserve ties, independent states and local writes" {
    const allocator = std.testing.allocator;
    var db = try createNavigationTestDb(300);
    defer db.deinit();
    try db.exec("INSERT INTO history VALUES(301,'duplicate','local',0,1,1000),(302,'duplicate','other',7,2,1000),(303,'duplicate','other',3,3,5)", .{}, .{});
    var state = search_logic.SearchState.init(allocator);
    defer state.deinit(allocator);
    try state.query.appendSlice(allocator, "duplicate");
    try state.loadPage(&db, 1, 0, true);
    try std.testing.expectEqual(@as(i64, 302), state.results[0].id);
    try std.testing.expectEqual(@as(i32, 7), state.results[0].exit_code);
    const changes = sqlite.c.sqlite3_total_changes(db.db);
    try state.loadPage(&db, 1, 0, false);
    try std.testing.expectEqual(changes, sqlite.c.sqlite3_total_changes(db.db));
    var other = search_logic.SearchState.init(allocator);
    defer other.deinit(allocator);
    try other.query.appendSlice(allocator, "cmd");
    try other.loadPage(&db, 1, 0, true);
    try state.loadPage(&db, 1, 0, false);
    try std.testing.expectEqual(@as(i64, 302), state.results[0].id);
    try db.exec("UPDATE history SET timestamp=2000 WHERE id=303", .{}, .{});
    try state.loadPage(&db, 1, 0, false);
    try std.testing.expectEqual(@as(i64, 303), state.results[0].id);
    try db.exec("DELETE FROM history WHERE cmd='duplicate'", .{}, .{});
    try state.loadPage(&db, 1, 0, false);
    try std.testing.expectEqual(@as(usize, 0), state.total_count);
    try std.testing.expectEqual(@as(usize, 0), state.results.len);
    state.query.clearRetainingCapacity();
    try state.loadPage(&db, 1, 0, true);
    try std.testing.expect(state.cache_table == null);
    try std.testing.expectEqual(@as(usize, 300), state.total_count);
}

test "read-only substring caches refresh after writes from another connection" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "history.db", .data = "" });
    const path = try tmp.dir.realPathFileAlloc(io, "history.db", allocator);
    defer allocator.free(path);
    var writer = try sqlite.Db.init(.{ .mode = .{ .File = path }, .open_flags = .{ .write = true } });
    defer writer.deinit();
    try writer.exec("CREATE TABLE history(id INTEGER PRIMARY KEY,cmd TEXT,cwd TEXT,exit_code INTEGER,duration_ms INTEGER,timestamp INTEGER)", .{}, .{});
    try writer.exec("INSERT INTO history VALUES(1,'match first','local',0,0,1)", .{}, .{});
    var reader = try sqlite.Db.init(.{ .mode = .{ .File = path }, .open_flags = .{} });
    defer reader.deinit();
    var state = search_logic.SearchState.init(allocator);
    defer state.deinit(allocator);
    try state.query.appendSlice(allocator, "match");
    try state.loadPage(&reader, 10, 0, true);
    try writer.exec("INSERT INTO history VALUES(2,'match second','local',0,0,2)", .{}, .{});
    try state.loadPage(&reader, 10, 0, false);
    try std.testing.expectEqual(@as(usize, 2), state.total_count);
    try std.testing.expectEqual(@as(i64, 2), state.results[0].id);
}

test "search aggregate matches window ordering across filters, ties and negative timestamps" {
    const allocator = std.testing.allocator;
    var db = try createNavigationTestDb(1);
    defer db.deinit();
    try db.exec("DELETE FROM history", .{}, .{});
    try db.exec(
        \\WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i < 2000)
        \\INSERT INTO history SELECT i,printf('match %03d',i % 97),
        \\ CASE WHEN i % 2=0 THEN 'local' ELSE 'other' END,0,0,(i*17) % 137-70 FROM n
    , .{}, .{});
    try db.exec("INSERT INTO history VALUES(2001,'match extreme','local',0,0,-9223372036854775808),(2002,'match extreme','other',0,0,9223372036854775807),(2003,'match extreme','other',0,0,9223372036854775807)", .{}, .{});
    var state = search_logic.SearchState.init(allocator);
    defer state.deinit(allocator);
    try state.query.appendSlice(allocator, "match");
    for ([_]bool{ false, true }) |local| {
        state.filter_state = .{ .mode = if (local) .current_dir else .global, .current_dir = "local" };
        try state.loadPage(&db, 17, 0, true);
        var expected: std.ArrayListUnmanaged(i64) = .empty;
        defer expected.deinit(allocator);
        {
            var stmt = try db.prepare(
                \\SELECT id FROM (SELECT id,timestamp,ROW_NUMBER() OVER
                \\ (PARTITION BY cmd ORDER BY timestamp DESC,id DESC) AS newest FROM history
                \\ WHERE (?=0 OR cwd='local')) WHERE newest=1 ORDER BY timestamp DESC,id DESC
            );
            defer stmt.deinit();
            var rows = try stmt.iterator(i64, .{@as(i64, if (local) 1 else 0)});
            while (try rows.next(.{})) |id| try expected.append(allocator, id);
        }
        try std.testing.expectEqual(expected.items.len, state.total_count);
        var offset: usize = 0;
        while (offset < expected.items.len) : (offset += 17) {
            try state.loadPage(&db, 17, offset, false);
            for (state.results, 0..) |row, i| try std.testing.expectEqual(expected.items[offset + i], row.id);
        }
    }
}

fn createCatalogTestDb() !sqlite.Db {
    var db = try @import("zigstory").db.initDb(":memory:");
    errdefer db.deinit();
    for ([_][]const u8{ "alpha\nsecond \x1b[2Jline", "beta", "beta" }, 1..) |cmd, i| {
        _ = try catalog.record(&db, .{ .cmd = cmd, .cwd = "local", .exit_code = @intCast(i % 2), .duration_ms = 5, .session_id = "current", .hostname = "h", .timestamp = @intCast(i) });
    }
    return db;
}

fn rowText(app: *TuiApp, row: u16, buffer: []u8) []const u8 {
    var len: usize = 0;
    for (0..app.vx.window().width) |col| {
        const grapheme = (app.vx.screen.readCell(@intCast(col), row) orelse break).char.grapheme;
        if (len + grapheme.len > buffer.len) break;
        @memcpy(buffer[len..][0..grapheme.len], grapheme);
        len += grapheme.len;
    }
    return buffer[0..len];
}

fn screenContains(app: *TuiApp, text: []const u8) bool {
    var buffer: [4096]u8 = undefined;
    for (0..app.vx.window().height) |row| {
        if (std.mem.indexOf(u8, rowText(app, @intCast(row), &buffer), text) != null) return true;
    }
    return false;
}

test "an initial query filters the first page and can be cleared" {
    const allocator = std.testing.allocator;
    var environ_map: std.process.Environ.Map = .init(allocator);
    defer environ_map.deinit();
    var db = try createCatalogTestDb();
    defer db.deinit();
    var app: TuiApp = undefined;
    try app.init(allocator, &db, .{ .initial_query = "alpha\nsec" }, std.testing.io, &environ_map);
    defer app.deinit();
    try std.testing.expectEqual(@as(usize, 1), app.scroll_state.total_count);
    try app.handleEvent(.{ .key_press = .{ .codepoint = 'u', .mods = .{ .ctrl = true } } });
    try app.flushSearch();
    try std.testing.expectEqual(@as(usize, 3), app.scroll_state.total_count);
}

test "filter keys restrict results and unavailable sessions are explained" {
    const allocator = std.testing.allocator;
    var environ_map: std.process.Environ.Map = .init(allocator);
    defer environ_map.deinit();
    var db = try createCatalogTestDb();
    defer db.deinit();
    var app: TuiApp = undefined;
    try app.init(allocator, &db, .{}, std.testing.io, &environ_map);
    defer app.deinit();
    const status: vaxis.Key = .{ .codepoint = 's', .mods = .{ .ctrl = true } };
    for ([_]usize{ 1, 2, 3 }) |expected| { // Succeeded, failed, any.
        try app.handleEvent(.{ .key_press = status });
        try app.flushSearch();
        try std.testing.expectEqual(expected, app.scroll_state.total_count);
    }
    // The fixture's 1970 timestamps are outside every recent range.
    try app.handleEvent(.{ .key_press = .{ .codepoint = 't', .mods = .{ .ctrl = true } } });
    try app.flushSearch();
    try std.testing.expectEqual(@as(usize, 0), app.scroll_state.total_count);
    const session: vaxis.Key = .{ .codepoint = 'e', .mods = .{ .ctrl = true } };
    try app.handleEvent(.{ .key_press = session });
    try std.testing.expect(app.notice_len > 0 and app.search_state.event_filter.session == null);
    app.context.session = "current";
    try app.handleEvent(.{ .key_press = session });
    try std.testing.expect(app.notice_len == 0);
    try std.testing.expectEqualStrings("current", app.search_state.event_filter.session.?);
}

test "preview shows multiline text without raw control characters and deletion needs confirmation" {
    const allocator = std.testing.allocator;
    var environ_map: std.process.Environ.Map = .init(allocator);
    defer environ_map.deinit();
    var db = try createCatalogTestDb();
    defer db.deinit();
    var app: TuiApp = undefined;
    try app.init(allocator, &db, .{}, std.testing.io, &environ_map);
    defer app.deinit();
    try app.handleEvent(.{ .winsize = .{ .cols = 100, .rows = 30, .x_pixel = 0, .y_pixel = 0 } });
    const down: vaxis.Key = .{ .codepoint = vaxis.Key.down };
    try app.handleEvent(.{ .key_press = down });
    try app.handleEvent(.{ .key_press = down });
    try app.handleEvent(.{ .key_press = .{ .codepoint = vaxis.Key.tab } });
    try app.draw(app.arena.allocator());
    try std.testing.expect(screenContains(&app, "Exit code:  1"));
    try std.testing.expect(screenContains(&app, "second \u{241b}[2Jline"));
    // Scrolling past the end is clamped, and typing does not edit the query.
    try app.handleEvent(.{ .key_press = .{ .codepoint = vaxis.Key.page_down } });
    try app.handleEvent(.{ .key_press = .{ .codepoint = 'x', .text = "x" } });
    try app.draw(app.arena.allocator());
    try std.testing.expectEqual(@as(usize, 0), app.preview.?.scroll);
    try std.testing.expectEqual(@as(usize, 0), app.search_state.query.items.len);
    try app.handleEvent(.{ .key_press = .{ .codepoint = vaxis.Key.escape } });
    try std.testing.expect(app.preview == null and !app.should_quit);

    try app.handleEvent(.{ .key_press = .{ .codepoint = vaxis.Key.up } });
    try app.toggleSelection((try app.selectedEntry()).?);
    const delete: vaxis.Key = .{ .codepoint = 'd', .mods = .{ .ctrl = true } };
    try app.handleEvent(.{ .key_press = delete });
    try app.draw(app.arena.allocator());
    try std.testing.expect(screenContains(&app, "all 2 of this command"));
    try app.handleEvent(.{ .key_press = .{ .codepoint = 'n', .text = "n" } });
    try std.testing.expect(app.preview == null);
    try std.testing.expectEqual(@as(usize, 3), app.scroll_state.total_count);
    try app.handleEvent(.{ .key_press = delete });
    try app.handleEvent(.{ .key_press = .{ .codepoint = 'a', .text = "a" } });
    try std.testing.expectEqual(@as(usize, 1), app.scroll_state.total_count);
    try std.testing.expectEqual(@as(usize, 0), app.selected_index);
    try std.testing.expectEqual(@as(usize, 0), app.selections.items.len);
    try app.draw(app.arena.allocator());
    try std.testing.expect(screenContains(&app, "Deleted 2 execution(s)"));
    try app.handleEvent(.{ .key_press = delete });
    try app.handleEvent(.{ .key_press = .{ .codepoint = 'e', .text = "e" } });
    try std.testing.expectEqual(@as(usize, 0), app.scroll_state.total_count);
    try app.handleEvent(.{ .key_press = delete }); // Nothing left to delete.
    try std.testing.expect(app.preview == null);
}
