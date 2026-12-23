const std = @import("std");
const sqlite = @import("sqlite");
const scrolling = @import("scrolling.zig");
const directory_filter = @import("directory_filter.zig");
const catalog = @import("zigstory").catalog;

const Latest = extern struct { timestamp: i64, id: i64, initialized: bool };

fn latestStep(context: ?*sqlite.c.sqlite3_context, _: c_int, args: [*c]?*sqlite.c.sqlite3_value) callconv(.c) void {
    const memory = sqlite.c.sqlite3_aggregate_context(context, @sizeOf(Latest)) orelse {
        sqlite.c.sqlite3_result_error_nomem(context);
        return;
    };
    const latest: *Latest = @ptrCast(@alignCast(memory));
    const id = sqlite.c.sqlite3_value_int64(args[0]);
    const timestamp = sqlite.c.sqlite3_value_int64(args[1]);
    if (!latest.initialized or timestamp > latest.timestamp or
        (timestamp == latest.timestamp and id > latest.id))
    {
        latest.* = .{ .timestamp = timestamp, .id = id, .initialized = true };
    }
}

fn latestFinal(context: ?*sqlite.c.sqlite3_context) callconv(.c) void {
    if (sqlite.c.sqlite3_aggregate_context(context, 0)) |memory| {
        const latest: *Latest = @ptrCast(@alignCast(memory));
        sqlite.c.sqlite3_result_int64(context, latest.id);
    } else {
        sqlite.c.sqlite3_result_null(context);
    }
}

pub const SearchState = struct {
    query: std.ArrayListUnmanaged(u8) = .empty,
    results: []scrolling.HistoryEntry = &.{},
    results_arena: std.heap.ArenaAllocator,
    results_offset: usize = 0,
    total_count: usize = 0,
    filter_state: directory_filter.DirectoryFilterState = .{},
    /// Session, host, status and time filters; directory scope is in filter_state
    event_filter: catalog.EventFilter = .{},
    cache_db: ?*sqlite.Db = null,
    cache_table: ?[:0]u8 = null,
    cache_valid: bool = false,
    cache_version: i64 = 0,
    cache_changes: c_int = 0,
    cache_count: usize = 0,
    catalog_mode: bool = false,

    pub fn init(allocator: std.mem.Allocator) SearchState {
        return .{ .results_arena = .init(allocator) };
    }

    pub fn deinit(self: *SearchState, allocator: std.mem.Allocator) void {
        self.dropCache(allocator);
        self.query.deinit(allocator);
        self.results_arena.deinit();
    }

    fn dropCache(self: *SearchState, allocator: std.mem.Allocator) void {
        if (self.cache_table) |table| {
            var buffer: [128]u8 = undefined;
            const sql = std.fmt.bufPrintSentinel(&buffer, "DROP TABLE IF EXISTS temp.{s}", .{table}, 0) catch unreachable;
            self.cache_db.?.execDynamic(sql, .{}, .{}) catch |err| {
                std.log.err("Failed to release search cache: {}", .{err});
            };
            allocator.free(table);
        }
        self.cache_table = null;
        self.cache_db = null;
        self.cache_valid = false;
    }

    /// Null when the query can use the catalog-only paths.
    fn activeEventFilter(self: *const SearchState) ?catalog.EventFilter {
        var filter = self.event_filter;
        if (self.filter_state.isActive()) filter.directory = self.filter_state.current_dir;
        if (self.filter_state.mode == .repository) filter.repository = self.filter_state.repository;
        return if (filter.needsEvents()) filter else null;
    }

    fn browseFiltered(self: *SearchState, db: *sqlite.Db, filter: catalog.EventFilter, limit: usize, offset: usize, recount: bool) !void {
        if (recount) {
            var count_stmt = try db.prepareDynamic("SELECT COUNT(*) FROM history_events e WHERE " ++ catalog.event_filter_sql);
            defer count_stmt.deinit();
            var counts = try count_stmt.iterator(i64, filter.values());
            self.total_count = @intCast((try counts.next(.{})).?);
        }
        var stmt = try db.prepareDynamic("SELECT e.id,c.cmd,d.cwd,e.exit_code,e.duration_ms,e.timestamp FROM history_events e " ++
            "CROSS JOIN commands c ON c.id=e.command_id CROSS JOIN directories d ON d.id=e.directory_id WHERE " ++
            catalog.event_filter_sql ++ " ORDER BY e.timestamp DESC,e.id DESC LIMIT ?7 OFFSET ?8");
        defer stmt.deinit();
        var rows = try stmt.iterator(scrolling.HistoryEntry, filter.values() ++ .{ @as(i64, @intCast(limit)), @as(i64, @intCast(offset)) });
        const allocator = self.results_arena.allocator();
        var results: std.ArrayListUnmanaged(scrolling.HistoryEntry) = .empty;
        while (try rows.nextAlloc(allocator, .{})) |row| try results.append(allocator, row);
        self.results = try results.toOwnedSlice(allocator);
        self.results_offset = offset;
    }

    /// Materializes the latest execution of each matching command that passes the filter.
    fn insertFiltered(self: *SearchState, db: *sqlite.Db, filter: catalog.EventFilter) !void {
        const scratch = self.results_arena.allocator();
        const selection = try catalog.selectionSql(self.query.items, null, scratch);
        const sql = try std.fmt.allocPrintSentinel(scratch, "INSERT INTO temp.{s}(history_id) " ++
            "SELECT zigstory_latest_id(e.id,e.timestamp) AS latest_id FROM commands c {s} JOIN history_events e ON e.command_id=c.id " ++
            "WHERE c.cmd LIKE ?7 ESCAPE '\\' {s} AND {s} GROUP BY e.command_id ORDER BY MAX(e.timestamp) DESC,latest_id DESC", .{
            self.cache_table.?,
            if (selection.use_fts) "JOIN commands_fts f ON f.rowid=c.id" else "",
            if (selection.use_fts) "AND commands_fts MATCH ?8" else "",
            catalog.event_filter_sql,
        }, 0);
        var insert = try db.prepareDynamic(sql);
        defer insert.deinit();
        if (selection.use_fts)
            try insert.exec(.{}, filter.values() ++ .{ @as([]const u8, selection.pattern), @as([]const u8, selection.phrase) })
        else
            try insert.exec(.{}, filter.values() ++ .{@as([]const u8, selection.pattern)});
    }

    pub fn loadPage(self: *SearchState, db: *sqlite.Db, limit: usize, offset: usize, recount: bool) !void {
        self.results = &.{};
        _ = self.results_arena.reset(.retain_capacity);
        const allocator = self.results_arena.allocator();
        const schema = blk: {
            var schema_stmt = try db.prepare("PRAGMA user_version");
            defer schema_stmt.deinit();
            var schema_rows = try schema_stmt.iterator(i64, .{});
            break :blk (try schema_rows.next(.{})).?;
        };
        if (schema > catalog.version) return error.UnsupportedSchemaVersion;
        const mode = schema == catalog.version;
        if (mode != self.catalog_mode) self.cache_valid = false;
        self.catalog_mode = mode;

        const event_filter = self.activeEventFilter();
        if (event_filter != null and !mode) return error.FilterRequiresCatalog;
        if (self.query.items.len == 0) {
            self.dropCache(self.results_arena.child_allocator);
            if (event_filter) |filter| return self.browseFiltered(db, filter, limit, offset, recount);
            if (self.filter_state.isActive()) {
                try self.fetch(db, " WHERE cwd = ?", .{self.filter_state.current_dir.?}, limit, offset, recount);
            } else {
                try self.fetch(db, "", .{}, limit, offset, recount);
            }
            return;
        }

        var pattern: std.ArrayListUnmanaged(u8) = .empty;
        try pattern.append(allocator, '%');
        for (self.query.items) |c| {
            if (c == '%' or c == '_' or c == '\\') try pattern.append(allocator, '\\');
            try pattern.append(allocator, c);
        }
        try pattern.append(allocator, '%');

        if (self.filter_state.isActive()) {
            try self.fetch(db, " WHERE cmd LIKE ? ESCAPE '\\' AND cwd = ?", .{ pattern.items, self.filter_state.current_dir.? }, limit, offset, recount);
        } else {
            try self.fetch(db, " WHERE cmd LIKE ? ESCAPE '\\'", .{pattern.items}, limit, offset, recount);
        }
    }

    fn fetch(self: *SearchState, db: *sqlite.Db, comptime where: []const u8, values: anytype, limit: usize, offset: usize, recount: bool) !void {
        const searching = self.query.items.len > 0;
        if (searching) return self.fetchSearch(db, where, values, limit, offset, recount);
        if (self.catalog_mode) {
            const directory_where = if (where.len > 0) " WHERE e.directory_id=(SELECT id FROM directories WHERE cwd=?)" else "";
            if (recount) {
                var count_stmt = try db.prepareDynamic("SELECT COUNT(*) FROM history_events e" ++ directory_where);
                defer count_stmt.deinit();
                var counts = try count_stmt.iterator(i64, values);
                self.total_count = @intCast((try counts.next(.{})).?);
            }
            var stmt = try db.prepareDynamic("SELECT e.id,c.cmd,d.cwd,e.exit_code,e.duration_ms,e.timestamp FROM history_events e " ++
                "CROSS JOIN commands c ON c.id=e.command_id CROSS JOIN directories d ON d.id=e.directory_id" ++ directory_where ++
                " ORDER BY e.timestamp DESC,e.id DESC LIMIT ? OFFSET ?");
            defer stmt.deinit();
            var rows = try stmt.iterator(scrolling.HistoryEntry, values ++ .{ @as(i64, @intCast(limit)), @as(i64, @intCast(offset)) });
            const allocator = self.results_arena.allocator();
            var results: std.ArrayListUnmanaged(scrolling.HistoryEntry) = .empty;
            while (try rows.nextAlloc(allocator, .{})) |row| try results.append(allocator, row);
            self.results = try results.toOwnedSlice(allocator);
            self.results_offset = offset;
            return;
        }
        if (recount) {
            const count_sql = "SELECT COUNT(*) AS count FROM history" ++ where;
            var count_stmt = try db.prepareDynamic(count_sql);
            defer count_stmt.deinit();
            var counts = try count_stmt.iterator(struct { count: i64 }, values);
            self.total_count = @intCast((try counts.next(.{})).?.count);
        }

        const page_sql = "SELECT id, cmd, cwd, exit_code, duration_ms, timestamp FROM history" ++ where ++
            " ORDER BY timestamp DESC, id DESC LIMIT ? OFFSET ?";
        var stmt = try db.prepareDynamic(page_sql);
        defer stmt.deinit();
        var rows = try stmt.iterator(scrolling.HistoryEntry, values ++ .{ @as(i64, @intCast(limit)), @as(i64, @intCast(offset)) });
        const allocator = self.results_arena.allocator();
        var results: std.ArrayListUnmanaged(scrolling.HistoryEntry) = .empty;
        while (try rows.nextAlloc(allocator, .{})) |row| {
            try results.append(allocator, row);
        }
        self.results = try results.toOwnedSlice(allocator);
        self.results_offset = offset;
    }

    fn fetchSearch(self: *SearchState, db: *sqlite.Db, comptime where: []const u8, values: anytype, limit: usize, offset: usize, recount: bool) !void {
        const allocator = self.results_arena.child_allocator;
        if (self.cache_db != db) self.dropCache(allocator);
        if (self.cache_table == null) {
            // Return the ID at max(timestamp, id) without window-function sorting.
            if (sqlite.c.sqlite3_create_function_v2(db.db, "zigstory_latest_id", 2, sqlite.c.SQLITE_UTF8 | sqlite.c.SQLITE_DETERMINISTIC, null, null, latestStep, latestFinal, null) != sqlite.c.SQLITE_OK)
                return error.SearchAggregateRegistrationFailed;
            const table = try std.fmt.allocPrintSentinel(allocator, "zigstory_search_{x}", .{@intFromPtr(self)}, 0);
            errdefer allocator.free(table);
            const ddl = try std.fmt.allocPrintSentinel(allocator, "CREATE TEMP TABLE {s}(position INTEGER PRIMARY KEY, history_id INTEGER NOT NULL)", .{table}, 0);
            defer allocator.free(ddl);
            try db.execDynamic(ddl, .{}, .{});
            self.cache_table = table;
            self.cache_db = db;
        }
        var version_stmt = try db.prepare("PRAGMA data_version");
        defer version_stmt.deinit();
        var versions = try version_stmt.iterator(i64, .{});
        const version = (try versions.next(.{})).?;
        if (recount or !self.cache_valid or self.cache_version != version or
            self.cache_changes != sqlite.c.sqlite3_total_changes(db.db))
        {
            self.cache_valid = false;
            const delete_sql = try std.fmt.allocPrintSentinel(allocator, "DELETE FROM temp.{s}", .{self.cache_table.?}, 0);
            defer allocator.free(delete_sql);
            try db.execDynamic(delete_sql, .{}, .{});
            // Materialize only IDs once, not command strings on every page. The
            // integer primary key supports indexed absolute paging without OFFSET.
            if (self.activeEventFilter()) |filter| {
                try self.insertFiltered(db, filter);
            } else if (self.catalog_mode) {
                const selection = try catalog.selectionSql(self.query.items, if (self.filter_state.isActive()) self.filter_state.current_dir else null, self.results_arena.allocator());
                const sql = try std.fmt.allocPrintSentinel(allocator, "INSERT INTO temp.{s}(history_id) {s}", .{ self.cache_table.?, selection.sql }, 0);
                defer allocator.free(sql);
                var insert = try db.prepareDynamic(sql);
                defer insert.deinit();
                if (selection.use_fts) {
                    if (self.filter_state.isActive()) try insert.exec(.{}, .{ selection.pattern, selection.phrase, self.filter_state.current_dir.? }) else try insert.exec(.{}, .{ selection.pattern, selection.phrase });
                } else if (self.filter_state.isActive()) try insert.exec(.{}, .{ selection.pattern, self.filter_state.current_dir.? }) else try insert.exec(.{}, .{selection.pattern});
            } else {
                const sql = try std.fmt.allocPrintSentinel(allocator, "INSERT INTO temp.{s}(history_id) " ++
                    "SELECT zigstory_latest_id(id,timestamp) AS latest_id FROM history" ++ where ++
                    " GROUP BY cmd ORDER BY MAX(timestamp) DESC,latest_id DESC", .{self.cache_table.?}, 0);
                defer allocator.free(sql);
                var insert = try db.prepareDynamic(sql);
                defer insert.deinit();
                try insert.exec(.{}, values);
            }
            self.cache_count = @intCast(sqlite.c.sqlite3_changes(db.db));
            self.cache_changes = sqlite.c.sqlite3_total_changes(db.db);
            self.cache_version = version;
            self.cache_valid = true;
        }
        self.total_count = self.cache_count;
        const page_sql = try std.fmt.allocPrintSentinel(allocator, "SELECT h.id,h.cmd,h.cwd,h.exit_code,h.duration_ms,h.timestamp FROM temp.{s} AS p " ++
            "CROSS JOIN history AS h ON h.id=p.history_id " ++
            "WHERE p.position > ? AND p.position <= ? ORDER BY p.position", .{self.cache_table.?}, 0);
        defer allocator.free(page_sql);
        var stmt = try db.prepareDynamic(page_sql);
        defer stmt.deinit();
        var rows = try stmt.iterator(scrolling.HistoryEntry, .{ @as(i64, @intCast(offset)), @as(i64, @intCast(offset +| limit)) });
        const result_allocator = self.results_arena.allocator();
        var results: std.ArrayListUnmanaged(scrolling.HistoryEntry) = .empty;
        while (try rows.nextAlloc(result_allocator, .{})) |row| try results.append(result_allocator, row);
        self.results = try results.toOwnedSlice(result_allocator);
        self.results_offset = offset;
    }
};
