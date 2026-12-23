const std = @import("std");
const sqlite = @import("sqlite");
const zigstory = @import("zigstory");
const search = @import("tui/search.zig");
const allocator = std.testing.allocator;
const io = std.testing.io;

fn add(db: *sqlite.Db, cmd: []const u8, cwd: []const u8, timestamp: i64, event: ?[]const u8) !void {
    _ = try zigstory.catalog.record(db, .{ .cmd = cmd, .cwd = cwd, .timestamp = timestamp, .event_id = event, .exit_code = 0, .duration_ms = 1, .session_id = "s", .hostname = "h" });
}

fn scalar(db: *sqlite.Db, comptime sql: []const u8) !i64 {
    var statement = try db.prepare(sql);
    defer statement.deinit();
    var rows = try statement.iterator(i64, .{});
    return (try rows.next(.{})).?;
}

test "schema 3 production search preserves browse counts, deduplication and cache invalidation" {
    var db = try zigstory.db.initDb(":memory:");
    defer db.deinit();
    try add(&db, "duplicate", "local", 10, "a");
    try add(&db, "duplicate", "other", 20, "b");
    try add(&db, "duplicate", "local", 20, "c");
    try add(&db, "literal %_\\", "local", 30, "d");
    var state = search.SearchState.init(allocator);
    defer state.deinit(allocator);
    try state.loadPage(&db, 100, 0, true);
    try std.testing.expect(state.catalog_mode);
    try std.testing.expectEqual(@as(usize, 4), state.total_count); // Browsing retains executions.
    try state.query.appendSlice(allocator, "duplicate");
    try state.loadPage(&db, 100, 0, true);
    try std.testing.expectEqual(@as(usize, 1), state.total_count);
    try std.testing.expectEqual(@as(i64, 3), state.results[0].id);
    state.filter_state = .{ .mode = .current_dir, .current_dir = "other" };
    try state.loadPage(&db, 100, 0, true);
    try std.testing.expectEqual(@as(i64, 2), state.results[0].id);
    try add(&db, "duplicate", "other", 40, "e");
    try state.loadPage(&db, 100, 0, false);
    try std.testing.expectEqual(@as(i64, 5), state.results[0].id);
    state.query.clearRetainingCapacity();
    try state.loadPage(&db, 100, 0, true);
    try std.testing.expectEqual(@as(usize, 2), state.total_count);
    try std.testing.expect(state.cache_table == null);
    state.filter_state = .{};
    try state.query.appendSlice(allocator, "%_\\");
    try state.loadPage(&db, 100, 0, true);
    try std.testing.expectEqual(@as(usize, 1), state.total_count);
    try std.testing.expectEqualStrings("literal %_\\", state.results[0].cmd);
}

test "schema 3 search states stay independent and readonly caches detect external commits" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "history.db", .data = "" });
    const path = try tmp.dir.realPathFileAlloc(io, "history.db", allocator);
    defer allocator.free(path);
    var writer = try zigstory.db.initDb(path);
    defer writer.deinit();
    try add(&writer, "match first", "local", 1, "first");
    try add(&writer, "other command", "local", 2, "other");
    var reader = try sqlite.Db.init(.{ .mode = .{ .File = path }, .open_flags = .{} });
    defer reader.deinit();
    var one = search.SearchState.init(allocator);
    defer one.deinit(allocator);
    var two = search.SearchState.init(allocator);
    defer two.deinit(allocator);
    try one.query.appendSlice(allocator, "match");
    try two.query.appendSlice(allocator, "other");
    try one.loadPage(&reader, 1, 0, true);
    try two.loadPage(&reader, 1, 0, true);
    try one.loadPage(&reader, 1, 0, false);
    try std.testing.expectEqualStrings("match first", one.results[0].cmd);
    try add(&writer, "match latest", "local", 3, "latest");
    try one.loadPage(&reader, 1, 0, false);
    try std.testing.expectEqual(@as(usize, 2), one.total_count);
    try std.testing.expectEqualStrings("match latest", one.results[0].cmd);
    try one.loadPage(&reader, 1, 1, false);
    try std.testing.expectEqualStrings("match first", one.results[0].cmd);
}

test "version zero migration rollback preserves all original columns when normalization fails" {
    var db = try sqlite.Db.init(.{ .mode = .Memory, .open_flags = .{ .write = true, .create = true } });
    defer db.deinit();
    try db.exec("CREATE TABLE history(id INTEGER PRIMARY KEY,cmd TEXT,cwd TEXT,exit_code INTEGER,duration_ms INTEGER,timestamp INTEGER)", .{}, .{});
    try db.exec("INSERT INTO history VALUES(1,'original','local',0,7,'invalid timestamp')", .{}, .{});
    try std.testing.expectError(error.InvalidLegacyTimestamp, zigstory.db.ensureSchema(&db));
    try std.testing.expectEqual(@as(i64, 0), try scalar(&db, "PRAGMA user_version"));
    try std.testing.expectEqual(@as(i64, 6), try scalar(&db, "SELECT COUNT(*) FROM pragma_table_info('history')"));
    try std.testing.expectEqual(@as(i64, 1), try scalar(&db, "SELECT COUNT(*) FROM history WHERE timestamp='invalid timestamp'"));
    try std.testing.expectEqual(@as(i64, 0), try scalar(&db, "SELECT COUNT(*) FROM sqlite_schema WHERE name='commands'"));
}

test "production prepared writer requires a transaction and repairs preserve stable command IDs" {
    var db = try zigstory.db.initDb(":memory:");
    defer db.deinit();
    var writer = try zigstory.record.Writer.init(&db);
    defer writer.deinit();
    const entry = zigstory.record.Entry{ .cmd = "stable", .cwd = "local", .timestamp = 1, .exit_code = 0, .duration_ms = 0, .session_id = "s", .hostname = "h", .event_id = "stable" };
    try std.testing.expectError(error.RecordingTransactionRequired, writer.record(entry, allocator, 1));
    try add(&db, "stable", "local", 1, "stable");
    const id = try scalar(&db, "SELECT id FROM commands WHERE cmd='stable'");
    try zigstory.db.maintain(&db);
    try std.testing.expectEqual(id, try scalar(&db, "SELECT id FROM commands WHERE cmd='stable'"));
    try std.testing.expectEqual(@as(i64, 1), try scalar(&db, "PRAGMA foreign_keys"));
}

test "schema 3 search keeps more than 50000 accessible matches with bounded rows" {
    var db = try zigstory.db.initSchema2Fixture(":memory:");
    defer db.deinit();
    try db.exec(
        \\WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<50100)
        \\INSERT INTO history(id,cmd,cwd,exit_code,duration_ms,timestamp)
        \\ SELECT i,printf('normalized %06d',i),'local',0,1,i FROM n
    , .{}, .{});
    try zigstory.db.ensureSchema(&db);
    var state = search.SearchState.init(allocator);
    defer state.deinit(allocator);
    try state.query.appendSlice(allocator, "normalized");
    try state.loadPage(&db, 100, 0, true);
    try std.testing.expectEqual(@as(usize, 50100), state.total_count);
    try std.testing.expectEqual(@as(usize, 100), state.results.len);
    try state.loadPage(&db, 100, 50099, false);
    try std.testing.expectEqual(@as(usize, 1), state.results.len);
    try std.testing.expectEqual(@as(i64, 1), state.results[0].id);
    const capacity = state.results_arena.queryCapacity();
    for (0..12) |i| {
        try state.loadPage(&db, 100, if (i % 2 == 0) 0 else 50000, false);
        try std.testing.expect(state.results.len <= 100);
        try std.testing.expect(state.results_arena.queryCapacity() <= @max(capacity, 1024 * 1024));
    }
}

const Event = struct { cmd: []const u8, cwd: []const u8 = "local", timestamp: i64, exit_code: i32 = 0, session: []const u8 = "s", host: []const u8 = "h" };

fn addEvent(db: *sqlite.Db, event: Event) !void {
    _ = try zigstory.catalog.record(db, .{ .cmd = event.cmd, .cwd = event.cwd, .timestamp = event.timestamp, .exit_code = event.exit_code, .duration_ms = 1, .session_id = event.session, .hostname = event.host });
}

fn expectIds(state: *search.SearchState, db: *sqlite.Db, expected: []const i64) !void {
    try state.loadPage(db, 100, 0, true);
    try std.testing.expectEqual(expected.len, state.total_count);
    for (expected, state.results) |id, row| try std.testing.expectEqual(id, row.id);
}

test "metadata filters combine with browsing and search using the latest matching execution" {
    var db = try zigstory.db.initDb(":memory:");
    defer db.deinit();
    const root = "C:\\work\\repo";
    try addEvent(&db, .{ .cmd = "zig build", .cwd = root, .timestamp = 10 });
    try addEvent(&db, .{ .cmd = "zig build", .cwd = root ++ "\\src", .timestamp = 20, .exit_code = 1, .session = "other" });
    try addEvent(&db, .{ .cmd = "zig build", .cwd = "C:\\work\\repo2", .timestamp = 30, .host = "remote" });
    try addEvent(&db, .{ .cmd = "zi", .cwd = root ++ "/docs", .timestamp = 40, .exit_code = 2 });
    var state = search.SearchState.init(allocator);
    defer state.deinit(allocator);
    // A sibling directory sharing the root's prefix is not part of the repository.
    state.filter_state = .{ .mode = .repository, .current_dir = root, .repository = root };
    try expectIds(&state, &db, &.{ 4, 2, 1 });
    state.event_filter.status = .failure;
    try expectIds(&state, &db, &.{ 4, 2 });
    state.event_filter.status = .success;
    try expectIds(&state, &db, &.{1});
    // Trigram and short queries both report the latest execution that passes.
    for ([_][]const u8{ "zig b", "zi" }) |query| {
        state.query.clearRetainingCapacity();
        try state.query.appendSlice(allocator, query);
        try expectIds(&state, &db, &.{1});
    }
    state.filter_state = .{};
    state.event_filter = .{ .session = "other" };
    try expectIds(&state, &db, &.{2});
    state.event_filter = .{ .hostname = "remote" };
    try expectIds(&state, &db, &.{3});
    state.event_filter = .{ .since = 20, .status = .failure };
    try expectIds(&state, &db, &.{ 4, 2 });
    state.event_filter = .{};
    state.query.clearRetainingCapacity();
    // Directory scope still combines with the other filters.
    state.filter_state = .{ .mode = .current_dir, .current_dir = root };
    state.event_filter.status = .failure;
    try expectIds(&state, &db, &.{});
    state.event_filter = .{};
    state.filter_state = .{ .mode = .repository, .current_dir = root, .repository = "C:\\work\\" };
    try expectIds(&state, &db, &.{ 4, 3, 2, 1 });
}

test "deleting an execution or command repairs summaries and leaves other identities alone" {
    var db = try zigstory.db.initDb(":memory:");
    defer db.deinit();
    try addEvent(&db, .{ .cmd = "keep", .timestamp = 5 });
    try addEvent(&db, .{ .cmd = "secret token", .cwd = "a", .timestamp = 10 });
    try addEvent(&db, .{ .cmd = "secret token", .cwd = "b", .timestamp = 20, .exit_code = 1 });
    try std.testing.expect(try zigstory.catalog.deleteHistory(&db, 99, .command) == null);
    try std.testing.expectEqual(@as(?i64, 1), try zigstory.catalog.deleteHistory(&db, 3, .execution));
    try std.testing.expectEqual(@as(i64, 1), try scalar(&db, "SELECT COUNT(*) FROM commands WHERE cmd='secret token' AND frequency=1 AND success_count=1 AND last_used=10 AND latest_history_id=2"));
    try std.testing.expectEqual(@as(i64, 0), try scalar(&db, "SELECT COUNT(*) FROM directories WHERE cwd='b'"));
    try std.testing.expectEqual(@as(i64, 1), try scalar(&db, "SELECT COUNT(*) FROM command_locations WHERE latest_history_id=2"));
    // Incremental repair must agree with a full repair, including decayed scores.
    var before = try db.prepare("SELECT score_key FROM commands WHERE cmd='secret token'");
    defer before.deinit();
    var rows = try before.iterator(f64, .{});
    const key = (try rows.next(.{})).?;
    try std.testing.expectApproxEqAbs(zigstory.catalog.addScore(zigstory.catalog.unknown_score_key, 10), key, 1e-12);
    _ = try rows.next(.{});
    try addEvent(&db, .{ .cmd = "secret token", .cwd = "c", .timestamp = 30 });
    try std.testing.expectEqual(@as(?i64, 2), try zigstory.catalog.deleteHistory(&db, 2, .command));
    try std.testing.expectEqual(@as(i64, 0), try scalar(&db, "SELECT COUNT(*) FROM commands_fts WHERE commands_fts MATCH '\"secret\"'"));
    try std.testing.expectEqual(@as(i64, 1), try scalar(&db, "SELECT COUNT(*) FROM history WHERE id=1 AND cmd='keep'"));
    try std.testing.expectEqual(@as(i64, 1), try scalar(&db, "SELECT COUNT(*) FROM commands"));
    try addEvent(&db, .{ .cmd = "later", .timestamp = 40 });
    try std.testing.expectEqual(@as(i64, 5), try scalar(&db, "SELECT MAX(id) FROM history_events"));
    try std.testing.expectEqual(@as(i64, 0), try scalar(&db, "SELECT COUNT(*) FROM pragma_foreign_key_check"));
}

test "deleted command text is gone from the database and WAL files" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "history.db", .data = "" });
    const path = try tmp.dir.realPathFileAlloc(io, "history.db", allocator);
    defer allocator.free(path);
    var db = try zigstory.db.initDb(path);
    defer db.deinit();
    const secret = "ZSSECRETVALUE";
    try addEvent(&db, .{ .cmd = "login " ++ secret, .timestamp = 1 });
    try addEvent(&db, .{ .cmd = "keep", .timestamp = 2 });
    try std.testing.expectEqual(@as(?i64, 1), try zigstory.catalog.deleteHistory(&db, 1, .command));
    for ([_][]const u8{ "history.db", "history.db-wal" }) |name| {
        const bytes = try tmp.dir.readFileAlloc(io, name, allocator, .unlimited);
        defer allocator.free(bytes);
        try std.testing.expect(std.mem.indexOf(u8, bytes, secret) == null);
    }
}

test "event details keep full command text and bound very long commands" {
    var db = try zigstory.db.initDb(":memory:");
    defer db.deinit();
    const long: [70000]u8 = @splat('x');
    try addEvent(&db, .{ .cmd = "first\nsecond \u{e9}", .timestamp = 0, .exit_code = 3 });
    try addEvent(&db, .{ .cmd = "first\nsecond \u{e9}", .timestamp = 1 });
    try addEvent(&db, .{ .cmd = &long, .timestamp = 2 });
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const details = (try zigstory.catalog.eventDetails(&db, 1, arena.allocator())).?;
    try std.testing.expectEqualStrings("first\nsecond \u{e9}", details.cmd);
    try std.testing.expectEqual(@as(i64, 2), details.executions);
    try std.testing.expectEqual(@as(?i64, 3), details.exit_code);
    try std.testing.expectEqual(@as(usize, 19), details.time.len);
    try std.testing.expect(!details.truncated());
    const bounded = (try zigstory.catalog.eventDetails(&db, 3, arena.allocator())).?;
    try std.testing.expect(bounded.truncated() and bounded.cmd.len == 65536);
    try std.testing.expect(try zigstory.catalog.eventDetails(&db, 99, arena.allocator()) == null);
}

test "repository roots are found from nested directories, including worktree files" {
    const repository = @import("repository.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo/a/b");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.git", .data = "gitdir: elsewhere" });
    const root = try tmp.dir.realPathFileAlloc(io, "repo", allocator);
    defer allocator.free(root);
    const nested = try tmp.dir.realPathFileAlloc(io, "repo/a/b", allocator);
    defer allocator.free(nested);
    try std.testing.expectEqualStrings(root, repository.findRoot(io, nested).?);
    try std.testing.expectEqualStrings(root, repository.findRoot(io, root).?);
}
