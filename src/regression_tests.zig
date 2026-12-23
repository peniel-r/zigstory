const std = @import("std");
const sqlite = @import("sqlite");
const zigstory = @import("zigstory");
const add = @import("cli/add.zig");
const import_history = @import("cli/import.zig");
const recalc = @import("cli/recalc.zig");
const selection = @import("cli/selection.zig");
const output = @import("cli/output.zig");
const redact_history = @import("cli/redact.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;

test {
    _ = @import("catalog_tests.zig");
    _ = @import("schema3_tests.zig");
}

test "user database opening creates directories and sets WAL connection options" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(home);
    var db = try zigstory.db.openUserDb(home, allocator, io);
    defer db.deinit();
    try std.testing.expectEqual(@as(i64, 1), try scalar(&db, "PRAGMA synchronous"));
    try std.testing.expectEqual(@as(i64, 1000), try scalar(&db, "PRAGMA busy_timeout"));
    var statement = try db.prepare("PRAGMA journal_mode");
    defer statement.deinit();
    var rows = try statement.iterator([]const u8, .{});
    const mode = (try rows.nextAlloc(allocator, .{})).?;
    defer allocator.free(mode);
    try std.testing.expectEqualStrings("wal", mode);
}

test "a WAL read snapshot does not block a recording on another connection" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(home);
    var reader = try zigstory.db.openUserDb(home, allocator, io);
    defer reader.deinit();
    var writer = try zigstory.db.openUserDb(home, allocator, io);
    defer writer.deinit();
    try reader.exec("BEGIN", .{}, .{});
    errdefer zigstory.record.rollback(&reader);
    try std.testing.expectEqual(@as(i64, 0), try scalar(&reader, "SELECT COUNT(*) FROM history"));
    try add.addCommand(&writer, .{ .cmd = "echo writer", .cwd = "local", .exit_code = 0, .duration_ms = 12 }, allocator, io);
    try std.testing.expectEqual(@as(i64, 0), try scalar(&reader, "SELECT COUNT(*) FROM history"));
    try reader.exec("COMMIT", .{}, .{});
    try std.testing.expectEqual(@as(i64, 1), try scalar(&reader, "SELECT COUNT(*) FROM history"));
}

test "add validates paths and preserves supplied or generated session metadata" {
    var db = try zigstory.db.initDb(":memory:");
    defer db.deinit();
    try std.testing.expectError(error.EmptyCommand, add.addCommand(&db, .{ .cmd = "", .cwd = "local", .exit_code = 0, .duration_ms = 0 }, allocator, io));
    try std.testing.expectError(error.EmptyPath, add.addCommand(&db, .{ .cmd = "echo", .cwd = "", .exit_code = 0, .duration_ms = 0 }, allocator, io));
    try add.addCommand(&db, .{ .cmd = "generated", .cwd = "local", .exit_code = 0, .duration_ms = 0 }, allocator, io);
    try std.testing.expectEqual(@as(i64, 1), try scalar(&db, "SELECT COUNT(*) FROM history WHERE length(session_id)=36 AND length(hostname)>0"));
    try add.addCommand(&db, .{ .cmd = "supplied", .cwd = "local", .exit_code = 7, .duration_ms = 23, .session_id = "custom-session", .hostname = "custom-host" }, allocator, io);
    try std.testing.expectEqual(@as(i64, 1), try scalar(&db, "SELECT COUNT(*) FROM history WHERE cmd='supplied' AND session_id='custom-session' AND hostname='custom-host' AND exit_code=7 AND duration_ms=23"));
}

test "PSReadLine parsing handles empty files and quoted commands" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "", " \t\r\n\r\n", "echo \"quoted\"\nls | grep test\n" }, 0..) |contents, i| {
        try tmp.dir.writeFile(io, .{ .sub_path = "history.txt", .data = contents });
        const file = try tmp.dir.openFile(io, "history.txt", .{});
        defer file.close(io);
        const parsed = try import_history.parseHistoryFile(allocator, io, file);
        defer {
            for (parsed.entries) |entry| allocator.free(entry.cmd);
            allocator.free(parsed.entries);
        }
        try std.testing.expectEqual(@as(usize, if (i == 2) 2 else 0), parsed.count);
        if (i == 2) {
            try std.testing.expectEqualStrings("echo \"quoted\"", parsed.entries[0].cmd);
            try std.testing.expectEqualStrings("ls | grep test", parsed.entries[1].cmd);
        }
    }
}

test "PSReadLine imports assign increasing timestamps in file order" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "history.txt", .data = "oldest\r\n\r\n middle \r\nnewest" });
    const file = try tmp.dir.openFile(io, "history.txt", .{});
    defer file.close(io);
    const parsed = try import_history.parseHistoryFile(allocator, io, file);
    defer {
        for (parsed.entries) |entry| allocator.free(entry.cmd);
        allocator.free(parsed.entries);
    }
    try std.testing.expectEqual(@as(usize, 3), parsed.count);
    try std.testing.expectEqualStrings("oldest", parsed.entries[0].cmd);
    try std.testing.expectEqualStrings("middle", parsed.entries[1].cmd);
    try std.testing.expectEqualStrings("newest", parsed.entries[2].cmd);
    try std.testing.expectEqual(@as(i64, 60), parsed.entries[1].timestamp - parsed.entries[0].timestamp);
    try std.testing.expectEqual(@as(i64, 60), parsed.entries[2].timestamp - parsed.entries[1].timestamp);
    try std.testing.expect(@abs(parsed.entries[2].timestamp - std.Io.Timestamp.now(io, .real).toSeconds()) < 2);
}

test "PSReadLine imports rebuild multi-line entries the way PSReadLine reads them" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // UTF-8 BOM, CRLF endings, an indented three-line entry, an inner escaped quote,
    // and a final unterminated continuation (which PSReadLine itself skips).
    try tmp.dir.writeFile(io, .{ .sub_path = "history.txt", .data = "\xEF\xBB\xBFgit status\r\n" ++
        "foreach ($x in 1..3) {`\r\n  $x`\r\n}\r\n" ++
        "Write-Host `\"quoted`\"\r\n" ++
        "first`\r\n\r\n" ++
        "incomplete`\r\n" });
    const file = try tmp.dir.openFile(io, "history.txt", .{});
    defer file.close(io);
    const parsed = try import_history.parseHistoryFile(allocator, io, file);
    defer {
        for (parsed.entries) |entry| allocator.free(entry.cmd);
        allocator.free(parsed.entries);
    }
    const expected = [_][]const u8{
        "git status",
        "foreach ($x in 1..3) {\n  $x\n}",
        "Write-Host `\"quoted`\"",
        "first",
    };
    try std.testing.expectEqual(expected.len, parsed.count);
    for (expected, parsed.entries) |want, entry| try std.testing.expectEqualStrings(want, entry.cmd);
}

test "re-importing PSReadLine history is idempotent and skips commands already recorded live" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "history.txt", .data = "git status\necho one\ngit status\nGit Status\n" });
    const path = try tmp.dir.realPathFileAlloc(io, "history.txt", allocator);
    defer allocator.free(path);
    var db = try zigstory.db.initDb(":memory:");
    defer db.deinit();
    // The shell hook already recorded one execution that PSReadLine also saved.
    try add.addCommand(&db, .{ .cmd = "git status", .cwd = "C:\\repo", .exit_code = 0, .duration_ms = 0 }, allocator, io);

    const first = try import_history.importHistoryFile(&db, path, "C:\\repo", allocator, io, false);
    try std.testing.expectEqual(@as(usize, 4), first.total);
    try std.testing.expectEqual(@as(usize, 3), first.imported);
    try std.testing.expectEqual(@as(usize, 1), first.skipped);

    const second = try import_history.importHistoryFile(&db, path, "C:\\repo", allocator, io, false);
    try std.testing.expectEqual(@as(usize, 0), second.imported);
    try std.testing.expectEqual(@as(usize, 4), second.skipped);

    // Later entries, such as commands from sessions without the hook, still import once.
    try tmp.dir.writeFile(io, .{ .sub_path = "history.txt", .data = "git status\necho one\ngit status\nGit Status\necho one\n" });
    const third = try import_history.importHistoryFile(&db, path, "C:\\repo", allocator, io, false);
    try std.testing.expectEqual(@as(usize, 1), third.imported);
    try std.testing.expectEqual(@as(i64, 2), try scalar(&db, "SELECT COUNT(*) FROM history WHERE cmd = 'git status'"));
    try std.testing.expectEqual(@as(i64, 1), try scalar(&db, "SELECT COUNT(*) FROM history WHERE cmd = 'Git Status'"));
    try std.testing.expectEqual(@as(i64, 2), try scalar(&db, "SELECT COUNT(*) FROM history WHERE cmd = 'echo one'"));
    try std.testing.expectEqual(@as(i64, 2), try scalar(&db, "SELECT frequency FROM commands WHERE cmd = 'echo one'"));
}

test "PSReadLine reconciliation counts use the command index" {
    var db = try zigstory.db.initDb(":memory:");
    defer db.deinit();
    var stmt = try db.prepareDynamic("EXPLAIN QUERY PLAN " ++ import_history.existing_count_sql);
    defer stmt.deinit();
    var rows = try stmt.iterator(struct { id: i64, parent: i64, unused: i64, detail: []const u8 }, .{ @as([]const u8, "git status"), @as([]const u8, "git status") });
    var found = false;
    while (try rows.nextAlloc(allocator, .{})) |row| {
        defer allocator.free(row.detail);
        found = found or std.mem.indexOf(u8, row.detail, "sqlite_autoindex_commands_1") != null;
    }
    try std.testing.expect(found);
}

const TestArgs = struct {
    args: []const []const u8,
    index: usize = 0,

    pub fn next(self: *TestArgs) ?[]const u8 {
        if (self.index == self.args.len) return null;
        defer self.index += 1;
        return self.args[self.index];
    }
};

test "interactive commands accept an output file and reject unknown options" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var with_output = TestArgs{ .args = &.{ "--output", "C:\\Users\\A User\\out file.tmp" } };
    try std.testing.expectEqualStrings("C:\\Users\\A User\\out file.tmp", (try zigstory.cli.parseSelection(arena.allocator(), &with_output, true)).output.?);
    var short = TestArgs{ .args = &.{ "-o", "out.tmp" } };
    try std.testing.expectEqualStrings("out.tmp", (try zigstory.cli.parseSelection(arena.allocator(), &short, true)).output.?);
    var none = TestArgs{ .args = &.{} };
    try std.testing.expect((try zigstory.cli.parseSelection(arena.allocator(), &none, true)).output == null);
    var missing = TestArgs{ .args = &.{"--output"} };
    try std.testing.expectError(error.MissingArgValue, zigstory.cli.parseSelection(arena.allocator(), &missing, true));
    var unknown = TestArgs{ .args = &.{"--clipboard"} };
    try std.testing.expectError(error.UnknownSelectionOption, zigstory.cli.parseSelection(arena.allocator(), &unknown, true));
    var query = TestArgs{ .args = &.{ "--query-file", "query.tmp", "-o", "out.tmp" } };
    try std.testing.expectEqualStrings("query.tmp", (try zigstory.cli.parseSelection(arena.allocator(), &query, true)).query_file.?);
    var fzf_query = TestArgs{ .args = &.{ "--query-file", "query.tmp" } };
    try std.testing.expectError(error.UnknownSelectionOption, zigstory.cli.parseSelection(arena.allocator(), &fzf_query, false));
}

test "initial query files keep exact text and ignore unusable input" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "query.tmp", .data = "" });
    const path = try tmp.dir.realPathFileAlloc(io, "query.tmp", allocator);
    defer allocator.free(path);
    const query = "git commit \"\u{e9}\nline\" ";
    try tmp.dir.writeFile(io, .{ .sub_path = "query.tmp", .data = query });
    const read = (try selection.readQuery(io, path, allocator)).?;
    defer allocator.free(read);
    try std.testing.expectEqualStrings(query, read);
    const oversized: [5000]u8 = @splat('q');
    for ([_][]const u8{ "", " \r\n", "\xff", &oversized }) |unusable| {
        try tmp.dir.writeFile(io, .{ .sub_path = "query.tmp", .data = unusable });
        try std.testing.expect(try selection.readQuery(io, path, allocator) == null);
    }
}

test "delete options require an ID and stay a dry run unless confirmed" {
    var preview = TestArgs{ .args = &.{ "--id", "42" } };
    try std.testing.expectEqual(zigstory.cli.DeleteParams{ .id = 42 }, try zigstory.cli.parseDelete(&preview));
    var all = TestArgs{ .args = &.{ "--all", "--yes", "--id", "7" } };
    try std.testing.expectEqual(zigstory.cli.DeleteParams{ .id = 7, .all = true, .confirmed = true }, try zigstory.cli.parseDelete(&all));
    var missing = TestArgs{ .args = &.{"--yes"} };
    try std.testing.expectError(error.MissingRequiredArgs, zigstory.cli.parseDelete(&missing));
    var unknown = TestArgs{ .args = &.{ "--id", "1", "--force" } };
    try std.testing.expectError(error.UnknownDeleteOption, zigstory.cli.parseDelete(&unknown));
}

test "selection files hold the exact command and are emptied on cancel" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "selection.tmp", .data = "stale selection" });
    const path = try tmp.dir.realPathFileAlloc(io, "selection.tmp", allocator);
    defer allocator.free(path);
    var buffer: [128]u8 = undefined;
    const command = "git commit -m \"multi\nline\" \u{e9}\u{1f680}";
    try selection.writeOutput(io, path, command);
    try std.testing.expectEqualStrings(command, try tmp.dir.readFile(io, "selection.tmp", &buffer));
    try selection.writeOutput(io, path, null);
    try std.testing.expectEqual(@as(usize, 0), (try tmp.dir.readFile(io, "selection.tmp", &buffer)).len);
}

test "report truncation keeps whole UTF-8 sequences and only the first line" {
    try std.testing.expectEqualStrings("short", output.displayPrefix("short", 10).text);
    try std.testing.expect(!output.displayPrefix("short", 10).truncated);
    // U+00E9 is two bytes; cutting after its first byte must back off to a boundary.
    const cut = output.displayPrefix("ab\u{e9}cd", 3);
    try std.testing.expectEqualStrings("ab", cut.text);
    try std.testing.expect(cut.truncated);
    const multi = output.displayPrefix("first line\nsecond", 40);
    try std.testing.expectEqualStrings("first line", multi.text);
    try std.testing.expect(multi.truncated);
    var buffer: [10]u8 = undefined;
    try std.testing.expectEqualStrings("fits", output.ellipsize(&buffer, "fits", buffer.len));
    try std.testing.expectEqualStrings("abcdefg...", output.ellipsize(&buffer, "abcdefghijklmnop", buffer.len));
    try std.testing.expectEqualStrings("\u{4e2d}\u{4e2d}...", output.ellipsize(&buffer, "\u{4e2d}\u{4e2d}\u{4e2d}\u{4e2d}", buffer.len));
    try std.testing.expectEqualStrings("first...", output.ellipsize(&buffer, "first\nsecond", buffer.len));
}

fn scalar(db: *sqlite.Db, comptime sql: []const u8) !i64 {
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    var rows = try stmt.iterator(struct { value: i64 }, .{});
    return (try rows.next(.{})).?.value;
}

test "schema upgrades legacy history once and reopening avoids full-history scans" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "legacy.db", .data = "" });
    const path = try tmp.dir.realPathFileAlloc(io, "legacy.db", allocator);
    defer allocator.free(path);
    {
        var db = try sqlite.Db.init(.{ .mode = .{ .File = path }, .open_flags = .{ .write = true } });
        defer db.deinit();
        try db.exec("CREATE TABLE history (id INTEGER PRIMARY KEY, cmd TEXT, cwd TEXT, exit_code INTEGER, duration_ms INTEGER, timestamp INTEGER)", .{}, .{});
        try db.exec(
            \\WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i < 10000)
            \\INSERT INTO history SELECT i, printf('legacy %06d',i), 'C:\repo', 0, 0, i FROM n
        , .{}, .{});
    }
    var schema: i64 = 0;
    {
        var db = try zigstory.db.initDb(path);
        defer db.deinit();
        try std.testing.expectEqual(@as(i64, zigstory.db.schema_version), try scalar(&db, "PRAGMA user_version"));
        try std.testing.expectEqual(@as(i64, 10000), try scalar(&db, "SELECT COUNT(*) FROM commands_fts WHERE commands_fts MATCH 'legacy'"));
        try std.testing.expectEqual(@as(i64, 0), try scalar(&db, "SELECT COUNT(*) FROM pragma_table_info('history_events') WHERE name IN ('rank','cmd_hash','cmd','cwd')"));
        schema = try scalar(&db, "PRAGMA schema_version");
    }
    var db = try zigstory.db.initDb(path);
    defer db.deinit();
    var misses: c_int = 0;
    var high_water: c_int = 0;
    try std.testing.expectEqual(sqlite.c.SQLITE_OK, sqlite.c.sqlite3_db_status(db.db, sqlite.c.SQLITE_DBSTATUS_CACHE_MISS, &misses, &high_water, 0));
    try std.testing.expect(misses < 50);
    try std.testing.expectEqual(schema, try scalar(&db, "PRAGMA schema_version"));
}

test "explicit maintenance repairs FTS and metadata updates leave it untouched" {
    var db = try zigstory.db.initDb(":memory:");
    defer db.deinit();
    try add.addCommand(&db, .{ .cmd = "echo original", .cwd = "local", .exit_code = 0, .duration_ms = 0 }, allocator, io);
    const before = sqlite.c.sqlite3_total_changes(db.db);
    try db.exec("UPDATE commands SET score_key = 123 WHERE id = 1", .{}, .{});
    try std.testing.expectEqual(@as(c_int, 1), sqlite.c.sqlite3_total_changes(db.db) - before);
    try db.exec("INSERT INTO commands_fts(commands_fts,rowid,cmd) VALUES('delete',1,'echo original')", .{}, .{});
    try std.testing.expectEqual(@as(i64, 0), try scalar(&db, "SELECT COUNT(*) FROM commands_fts WHERE commands_fts MATCH 'original'"));
    try zigstory.db.maintain(&db);
    try std.testing.expectEqual(@as(i64, 1), try scalar(&db, "SELECT COUNT(*) FROM commands_fts WHERE commands_fts MATCH 'original'"));
    try db.exec("UPDATE commands SET cmd = 'echo renamed' WHERE id = 1", .{}, .{});
    try std.testing.expectEqual(@as(i64, 0), try scalar(&db, "SELECT COUNT(*) FROM commands_fts WHERE commands_fts MATCH 'original'"));
    try std.testing.expectEqual(@as(i64, 1), try scalar(&db, "SELECT COUNT(*) FROM commands_fts WHERE commands_fts MATCH 'renamed'"));
    try db.exec("UPDATE history_events SET id = 42 WHERE id = 1", .{}, .{});
    try zigstory.db.maintain(&db);
    try std.testing.expectEqual(@as(i64, 42), try scalar(&db, "SELECT latest_history_id FROM commands WHERE cmd='echo renamed'"));
    try db.exec("DELETE FROM history_events WHERE id = 42", .{}, .{});
    try zigstory.db.maintain(&db);
    try std.testing.expectEqual(@as(i64, 0), try scalar(&db, "SELECT COUNT(*) FROM commands_fts WHERE commands_fts MATCH 'renamed'"));
}

test "failed migrations roll back all schema changes and preserve legacy history" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "broken.db", .data = "" });
    const path = try tmp.dir.realPathFileAlloc(io, "broken.db", allocator);
    defer allocator.free(path);
    {
        var db = try sqlite.Db.init(.{ .mode = .{ .File = path }, .open_flags = .{ .write = true } });
        defer db.deinit();
        try db.exec("CREATE TABLE history (id INTEGER PRIMARY KEY, cmd TEXT, cwd TEXT, timestamp INTEGER)", .{}, .{});
        try db.exec("INSERT INTO history VALUES(1,'legacy','local',1)", .{}, .{});
        try db.exec("CREATE TABLE idx_rank (conflict TEXT)", .{}, .{});
    }
    try std.testing.expectError(error.SQLiteError, zigstory.db.initDb(path));
    var db = try sqlite.Db.init(.{ .mode = .{ .File = path }, .open_flags = .{ .write = true } });
    defer db.deinit();
    try std.testing.expectEqual(@as(i64, 0), try scalar(&db, "PRAGMA user_version"));
    try std.testing.expectEqual(@as(i64, 0), try scalar(&db, "SELECT COUNT(*) FROM pragma_table_info('history') WHERE name IN ('rank','cmd_hash')"));
    try std.testing.expectEqual(@as(i64, 0), try scalar(&db, "SELECT COUNT(*) FROM sqlite_schema WHERE name = 'history_fts'"));
    try std.testing.expectEqual(@as(i64, 1), try scalar(&db, "SELECT COUNT(*) FROM history"));
}

test "newer database versions are rejected without downgrading" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "future.db", .data = "" });
    const path = try tmp.dir.realPathFileAlloc(io, "future.db", allocator);
    defer allocator.free(path);
    {
        var db = try sqlite.Db.init(.{ .mode = .{ .File = path }, .open_flags = .{ .write = true } });
        defer db.deinit();
        try db.exec("PRAGMA user_version=999", .{}, .{});
    }
    try std.testing.expectError(error.UnsupportedSchemaVersion, zigstory.db.initDb(path));
    try std.testing.expectError(error.UnsupportedSchemaVersion, recalc.recalcRanks(.{ .db_path = path }, allocator, io));
    var db = try sqlite.Db.init(.{ .mode = .{ .File = path }, .open_flags = .{ .write = true } });
    defer db.deinit();
    try std.testing.expectEqual(@as(i64, 999), try scalar(&db, "PRAGMA user_version"));
    try std.testing.expectEqual(@as(i64, 0), try scalar(&db, "SELECT COUNT(*) FROM sqlite_schema WHERE name = 'history'"));
}

test "time and directory indexes cover deterministic latest-entry queries" {
    var db = try zigstory.db.initDb(":memory:");
    defer db.deinit();
    for ([_][]const u8{
        "EXPLAIN QUERY PLAN SELECT * FROM history ORDER BY timestamp DESC, id DESC LIMIT 100",
        "EXPLAIN QUERY PLAN SELECT * FROM history WHERE cwd = 'C:\\repo' ORDER BY timestamp DESC, id DESC LIMIT 1",
    }, [_][]const u8{ "idx_events_time", "idx_events_directory_time" }) |sql, index| {
        var stmt = try db.prepareDynamic(sql);
        defer stmt.deinit();
        var rows = try stmt.iterator(struct { id: i64, parent: i64, unused: i64, detail: []const u8 }, .{});
        var found = false;
        while (try rows.nextAlloc(allocator, .{})) |row| {
            defer allocator.free(row.detail);
            try std.testing.expect(std.mem.indexOf(u8, row.detail, "TEMP B-TREE") == null);
            found = found or std.mem.indexOf(u8, row.detail, index) != null;
        }
        try std.testing.expect(found);
    }
}

test "version one databases gain event identities without changing existing history" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "v1.db", .data = "" });
    const path = try tmp.dir.realPathFileAlloc(io, "v1.db", allocator);
    defer allocator.free(path);
    {
        var db = try sqlite.Db.init(.{ .mode = .{ .File = path }, .open_flags = .{ .write = true } });
        defer db.deinit();
        try db.exec("CREATE TABLE history (id INTEGER PRIMARY KEY,cmd TEXT,cwd TEXT,exit_code INTEGER,duration_ms INTEGER,timestamp INTEGER,session_id TEXT,hostname TEXT)", .{}, .{});
        try db.exec("INSERT INTO history VALUES(1,'existing','original',0,7,100,'s','h')", .{}, .{});
        try db.exec("PRAGMA user_version=1", .{}, .{});
    }
    var db = try zigstory.db.initDb(path);
    defer db.deinit();
    try std.testing.expectEqual(@as(i64, 3), try scalar(&db, "PRAGMA user_version"));
    try std.testing.expectEqual(@as(i64, 1), try scalar(&db, "SELECT COUNT(*) FROM history WHERE cmd='existing' AND event_id IS NULL"));
    try std.testing.expectEqual(@as(i64, 1), try scalar(&db, "SELECT COUNT(*) FROM sqlite_schema WHERE name='idx_events_event'"));
}

test "recording imports preserve metadata and retry without incrementing history or statistics" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "event.json", .data =
        \\[{"cmd":"recorded","cwd":"before","exit_code":7,"duration_ms":3000000000,
        \\ "timestamp":1234567890,"session_id":"shell-session","hostname":"shell-host","event_id":"unique-event"}]
    });
    const path = try tmp.dir.realPathFileAlloc(io, "event.json", allocator);
    defer allocator.free(path);
    var db = try zigstory.db.initDb(":memory:");
    defer db.deinit();
    try std.testing.expectEqual(@as(usize, 1), (try import_history.importRecordingFile(&db, path, "default", allocator, io)).imported);
    try std.testing.expectEqual(@as(usize, 0), (try import_history.importRecordingFile(&db, path, "default", allocator, io)).imported);
    try std.testing.expectEqual(@as(i64, 1), try scalar(&db, "SELECT COUNT(*) FROM history WHERE cwd='before' AND exit_code=7 AND duration_ms=3000000000 AND timestamp=1234567890 AND session_id='shell-session' AND hostname='shell-host'"));
    try std.testing.expectEqual(@as(i64, 1), try scalar(&db, "SELECT frequency FROM commands"));
    try std.testing.expectEqual(@as(i64, 1234567890), try scalar(&db, "SELECT last_used FROM commands"));
    try tmp.dir.writeFile(io, .{ .sub_path = "event.json", .data = "[{\"cmd\":\"legacy\"}]" });
    try std.testing.expectError(error.MissingEventId, import_history.importRecordingFile(&db, path, "default", allocator, io));
    try std.testing.expectEqual(@as(usize, 1), (try import_history.importFromFile(&db, path, "default", allocator, io)).imported);
    try std.testing.expectEqual(@as(usize, 1), (try import_history.importFromFile(&db, path, "default", allocator, io)).imported);
    try std.testing.expectEqual(@as(i64, 3), try scalar(&db, "SELECT COUNT(*) FROM history"));
    try tmp.dir.writeFile(io, .{ .sub_path = "event.json", .data = "[{\"cmd\":\"would insert\",\"event_id\":\"new-event\"},{\"cmd\":\"missing event\"}]" });
    try std.testing.expectError(error.MissingEventId, import_history.importRecordingFile(&db, path, "default", allocator, io));
    try std.testing.expectEqual(@as(i64, 3), try scalar(&db, "SELECT COUNT(*) FROM history"));
    try tmp.dir.writeFile(io, .{ .sub_path = "event.json", .data = "[{\"cmd\":\"bad\",\"timestamp\":-1}]" });
    try std.testing.expectError(error.InvalidTimestamp, import_history.importFromFile(&db, path, "default", allocator, io));
    try tmp.dir.writeFile(io, .{ .sub_path = "event.json", .data = "[{\"cmd\":\"bad\",\"duration_ms\":-1}]" });
    try std.testing.expectError(error.InvalidDuration, import_history.importFromFile(&db, path, "default", allocator, io));
}

test "add updates history and statistics atomically and captures the correct row ID" {
    var db = try zigstory.db.initDb(":memory:");
    defer db.deinit();
    for ([_][]const u8{ "git status", "echo other", "git status" }) |cmd| {
        try add.addCommand(&db, .{ .cmd = cmd, .cwd = "C:\\repo", .exit_code = 0, .duration_ms = 10 }, allocator, io);
    }
    try std.testing.expectEqual(@as(i64, 3), try scalar(&db, "SELECT COUNT(*) FROM history_events e JOIN commands c ON c.id=e.command_id WHERE c.score_key>0"));
    try std.testing.expectEqual(@as(i64, 2), try scalar(&db, "SELECT frequency AS value FROM commands WHERE cmd = 'git status'"));
    try db.exec("CREATE TRIGGER reject_stats BEFORE INSERT ON commands BEGIN SELECT RAISE(ABORT, 'reject stats'); END", .{}, .{});
    try std.testing.expectError(error.SQLiteConstraint, add.addCommand(&db, .{
        .cmd = "must roll back",
        .cwd = "C:\\repo",
        .exit_code = 0,
        .duration_ms = 0,
    }, allocator, io));
    try std.testing.expectEqual(@as(i64, 3), try scalar(&db, "SELECT COUNT(*) AS value FROM history"));
}

test "JSON imports share ranking updates and roll back invalid batches" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{
        .sub_path = "batch.json",
        .data =
        \\[{"cmd":"echo \"hello\"\nnext","cwd":"C:\\repo","exit_code":0,"duration_ms":100},
        \\ {"cmd":"git status"},{"cmd":"git status"}]
        ,
    });
    const path = try tmp.dir.realPathFileAlloc(io, "batch.json", allocator);
    defer allocator.free(path);
    var db = try zigstory.db.initDb(":memory:");
    defer db.deinit();
    const result = try import_history.importFromFile(&db, path, "C:\\default", allocator, io);
    try std.testing.expectEqual(@as(usize, 3), result.imported);
    try std.testing.expectEqual(@as(i64, 3), try scalar(&db, "SELECT COUNT(*) FROM history_events e JOIN commands c ON c.id=e.command_id WHERE c.score_key>0"));
    try std.testing.expectEqual(@as(i64, 2), try scalar(&db, "SELECT frequency AS value FROM commands WHERE cmd = 'git status'"));
    try tmp.dir.writeFile(io, .{
        .sub_path = "batch.json",
        .data = "[{\"cmd\":\"valid\"},{\"cmd\":\"\"}]",
    });
    try std.testing.expectError(error.EmptyCommand, import_history.importFromFile(&db, path, "C:\\default", allocator, io));
    try std.testing.expectEqual(@as(i64, 3), try scalar(&db, "SELECT COUNT(*) AS value FROM history"));
    try std.testing.expectEqual(@as(i64, 2), try scalar(&db, "SELECT COUNT(*) AS value FROM commands"));
    try tmp.dir.writeFile(io, .{ .sub_path = "batch.json", .data = "[{\"cmd\":\"bad\",\"exit_code\":2147483648}]" });
    try std.testing.expectError(error.Overflow, import_history.importFromFile(&db, path, "C:\\default", allocator, io));
}

test "older imported timestamps do not move command recency backwards" {
    var db = try zigstory.db.initDb(":memory:");
    defer db.deinit();
    var writer = try zigstory.record.Writer.init(&db);
    defer writer.deinit();
    try db.exec("BEGIN", .{}, .{});
    errdefer zigstory.record.rollback(&db);
    for ([_]i64{ 200000, 100000 }) |timestamp| {
        _ = try writer.record(.{
            .cmd = "git status",
            .cwd = "C:\\repo",
            .exit_code = 0,
            .duration_ms = 0,
            .session_id = "session",
            .hostname = "host",
            .timestamp = timestamp,
        }, allocator, 200000);
    }
    try db.exec("COMMIT", .{}, .{});
    try std.testing.expectEqual(@as(i64, 200000), try scalar(&db, "SELECT last_used AS value FROM commands"));
    try std.testing.expectEqual(@as(i64, 2), try scalar(&db, "SELECT frequency AS value FROM commands"));
}

test "recalculation rebuilds partially populated statistics and handles sparse IDs" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "history.db", .data = "" });
    const path = try tmp.dir.realPathFileAlloc(io, "history.db", allocator);
    defer allocator.free(path);
    {
        var db = try zigstory.db.initDb(path);
        defer db.deinit();
        try add.addCommand(&db, .{ .cmd = "git status", .cwd = "C:\\repo", .exit_code = 0, .duration_ms = 0 }, allocator, io);
        try add.addCommand(&db, .{ .cmd = "legacy", .cwd = "C:\\repo", .exit_code = 0, .duration_ms = 0 }, allocator, io);
        try add.addCommand(&db, .{ .cmd = "git status", .cwd = "C:\\repo", .exit_code = 0, .duration_ms = 0 }, allocator, io);
        try db.exec("UPDATE history_events SET id=1000,timestamp=100000 WHERE id=2", .{}, .{});
        try db.exec("UPDATE history_events SET id=2000,timestamp=100001 WHERE id=3", .{}, .{});
        try db.exec("UPDATE commands SET frequency=999,score_key=0,latest_history_id=NULL", .{}, .{});
    }
    try recalc.recalcRanks(.{ .db_path = path, .batch_size = 1 }, allocator, io);
    try recalc.recalcRanks(.{ .db_path = path, .batch_size = 2 }, allocator, io);
    var db = try zigstory.db.initDb(path);
    defer db.deinit();
    try std.testing.expectEqual(@as(i64, 3), try scalar(&db, "SELECT COUNT(*) FROM history_events e JOIN commands c ON c.id=e.command_id WHERE c.score_key>0"));
    try std.testing.expectEqual(@as(i64, 2), try scalar(&db, "SELECT frequency AS value FROM commands WHERE cmd = 'git status'"));
    try std.testing.expectEqual(@as(i64, 1), try scalar(&db, "SELECT frequency AS value FROM commands WHERE cmd = 'legacy'"));
    try std.testing.expectError(error.InvalidBatchSize, recalc.recalcRanks(.{ .db_path = path, .batch_size = 0 }, allocator, io));
}

test "redaction matches the shared cases, is idempotent and can be disabled" {
    const Case = struct { name: []const u8, input: []const u8, expected: []const u8, prefixes: []const u8 = "" };
    const parsed = try std.json.parseFromSlice([]Case, allocator, @embedFile("redaction_cases.json"), .{});
    defer parsed.deinit();
    for (parsed.value) |case| {
        // Samples are split with {+} so that secret scanners ignore this repository.
        const input = try std.mem.replaceOwned(u8, allocator, case.input, "{+}", "");
        defer allocator.free(input);
        const options: zigstory.redact.Options = .{ .prefixes = case.prefixes };
        const result = try zigstory.redact.redact(allocator, input, options);
        defer if (result) |text| allocator.free(text);
        std.testing.expectEqualStrings(case.expected, result orelse input) catch |err| {
            std.debug.print("Redaction case failed: {s}\n", .{case.name});
            return err;
        };
        try std.testing.expect(try zigstory.redact.redact(allocator, result orelse input, options) == null);
        try std.testing.expect(try zigstory.redact.redact(allocator, input, .{ .enabled = false }) == null);
    }
}

test "every writer stores redacted commands and re-imports match earlier originals" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const secret = "tool --password hunter2";
    const redacted = "tool --password <REDACTED>";
    try tmp.dir.writeFile(io, .{ .sub_path = "history.txt", .data = secret ++ "\necho one\n" ++ secret ++ "\ntool --password other3\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "events.json", .data = "[{\"cmd\":\"" ++ secret ++ "\",\"cwd\":\"local\",\"event_id\":\"one\"}]" });
    const history = try tmp.dir.realPathFileAlloc(io, "history.txt", allocator);
    defer allocator.free(history);
    const events = try tmp.dir.realPathFileAlloc(io, "events.json", allocator);
    defer allocator.free(events);
    var db = try zigstory.db.initDb(":memory:");
    defer db.deinit();

    // One original stored before redaction existed.
    {
        var writer = try zigstory.record.Writer.init(&db);
        defer writer.deinit();
        writer.redaction = .{ .enabled = false };
        try db.exec("BEGIN IMMEDIATE", .{}, .{});
        _ = try writer.record(.{ .cmd = secret, .cwd = "local", .exit_code = 0, .duration_ms = 0, .session_id = "s", .hostname = "h", .timestamp = 1 }, allocator, 1);
        try db.exec("COMMIT", .{}, .{});
    }
    const first = try import_history.importHistoryFile(&db, history, "local", allocator, io, false);
    try std.testing.expectEqual(@as(usize, 3), first.imported);
    try std.testing.expectEqual(@as(usize, 1), first.skipped);
    const second = try import_history.importHistoryFile(&db, history, "local", allocator, io, false);
    try std.testing.expectEqual(@as(usize, 0), second.imported);

    try add.addCommand(&db, .{ .cmd = secret, .cwd = "local", .exit_code = 0, .duration_ms = 0 }, allocator, io);
    _ = try import_history.importRecordingFile(&db, events, "local", allocator, io);
    try std.testing.expectEqual(@as(i64, 4), try scalar(&db, "SELECT COUNT(*) FROM history WHERE cmd='" ++ redacted ++ "'"));
    // Only the earlier original remains, also in the search index.
    try std.testing.expectEqual(@as(i64, 1), try scalar(&db, "SELECT COUNT(*) FROM history WHERE instr(cmd,'hunter2')+instr(cmd,'other3')>0"));
    try std.testing.expectEqual(@as(i64, 0), try scalar(&db, "SELECT COUNT(*) FROM commands_fts WHERE commands_fts MATCH '\"other3\"'"));
}

test "redact options name what to change before anything is rewritten" {
    var scan = TestArgs{ .args = &.{} };
    const listed = try zigstory.cli.parseRedact(allocator, &scan);
    try std.testing.expect(listed.ids.len == 0 and !listed.confirmed);
    var some = TestArgs{ .args = &.{ "--id", "7", "--yes", "--id", "9" } };
    const chosen = try zigstory.cli.parseRedact(allocator, &some);
    defer allocator.free(chosen.ids);
    try std.testing.expectEqualSlices(i64, &.{ 7, 9 }, chosen.ids);
    try std.testing.expect(chosen.confirmed);
    var bare = TestArgs{ .args = &.{"--yes"} };
    try std.testing.expectError(error.MissingRequiredArgs, zigstory.cli.parseRedact(allocator, &bare));
    var both = TestArgs{ .args = &.{ "--id", "7", "--all" } };
    try std.testing.expectError(error.ConflictingRedactOptions, zigstory.cli.parseRedact(allocator, &both));
    var unknown = TestArgs{ .args = &.{ "--id", "7", "--force" } };
    try std.testing.expectError(error.UnknownRedactOption, zigstory.cli.parseRedact(allocator, &unknown));
}

test "redaction excerpts are one line around the marker without splitting UTF-8" {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try redact_history.writeExcerpt(&out.writer, "éééééééééééééééééééééééééééééééééééééééééééééééééé\n\x1b[31m--token <REDACTED>éééééééééééééééééééééééééééééééééééééééééééééééééé");
    try std.testing.expect(std.unicode.utf8ValidateSlice(out.written()));
    try std.testing.expect(std.mem.startsWith(u8, out.written(), "...") and std.mem.endsWith(u8, out.written(), "..."));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "--token <REDACTED>") != null);
    try std.testing.expect(std.mem.indexOfAny(u8, out.written(), "\n\x1b") == null);
}

test "redaction reports when an open reader keeps old text in the write-ahead log" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(home);
    var reader = try zigstory.db.openUserDb(home, allocator, io);
    defer reader.deinit();
    var db = try zigstory.db.openUserDb(home, allocator, io);
    defer db.deinit();
    {
        var writer = try zigstory.record.Writer.init(&db);
        defer writer.deinit();
        writer.redaction = .{ .enabled = false };
        try db.exec("BEGIN IMMEDIATE", .{}, .{});
        _ = try writer.record(.{ .cmd = "tool --password hunter2", .cwd = "a", .exit_code = 0, .duration_ms = 0, .session_id = "s", .hostname = "h", .timestamp = 1 }, allocator, 1);
        try db.exec("COMMIT", .{}, .{});
    }
    try reader.exec("BEGIN", .{}, .{});
    _ = try scalar(&reader, "SELECT COUNT(*) FROM commands");
    const blocked = try zigstory.catalog.redactHistory(&db, .{}, null, allocator);
    try std.testing.expect(blocked.commands == 1 and !blocked.scrubbed);
    try reader.exec("COMMIT", .{}, .{});
    // An idle connection, such as the predictor's, does not block the cleanup.
    const finished = try zigstory.catalog.redactHistory(&db, .{}, null, allocator);
    try std.testing.expect(finished.commands == 0 and finished.scrubbed);
}

test "redacting stored history merges commands, keeps executions and matches a full repair" {
    var db = try zigstory.db.initDb(":memory:");
    defer db.deinit();
    const catalog = zigstory.catalog;
    {
        var writer = try zigstory.record.Writer.init(&db);
        defer writer.deinit();
        writer.redaction = .{ .enabled = false };
        try db.exec("BEGIN IMMEDIATE", .{}, .{});
        const rows = [_]struct { cmd: []const u8, cwd: []const u8, exit: i32 }{
            .{ .cmd = "tool --password first1", .cwd = "a", .exit = 0 }, .{ .cmd = "tool --password second2", .cwd = "b", .exit = 1 },
            .{ .cmd = "tool --password first1", .cwd = "b", .exit = 0 }, .{ .cmd = "tool --password <REDACTED>", .cwd = "a", .exit = 0 },
            .{ .cmd = "other --token third3", .cwd = "a", .exit = 0 },   .{ .cmd = "git status", .cwd = "a", .exit = 0 },
        };
        for (rows, 1..) |row, i| _ = try writer.record(.{ .cmd = row.cmd, .cwd = row.cwd, .exit_code = row.exit, .duration_ms = 5, .session_id = "s", .hostname = "h", .timestamp = @intCast(i * 86400) }, allocator, 0);
        try db.exec("COMMIT", .{}, .{});
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const matches = try catalog.findSecrets(&db, .{}, null, arena.allocator());
    try std.testing.expectEqual(@as(usize, 3), matches.len);
    for (matches) |match| try std.testing.expect(std.mem.indexOf(u8, match.redacted, "<REDACTED>") != null);

    // An unknown ID changes nothing, even next to a valid one.
    try std.testing.expectError(error.HistoryEntryNotFound, catalog.redactHistory(&db, .{}, &.{ 5, 999 }, allocator));
    try std.testing.expectEqual(@as(i64, 1), try scalar(&db, "SELECT COUNT(*) FROM commands WHERE cmd='other --token third3'"));

    // Any execution selects its whole command; others stay.
    const one = try catalog.redactHistory(&db, .{}, &.{1}, allocator);
    try std.testing.expectEqual(@as(usize, 1), one.commands);
    try std.testing.expectEqual(@as(i64, 2), one.executions);
    try std.testing.expectEqual(@as(usize, 2), (try catalog.findSecrets(&db, .{}, null, arena.allocator())).len);

    const rest = try catalog.redactHistory(&db, .{}, null, allocator);
    try std.testing.expectEqual(@as(usize, 2), rest.commands);
    try std.testing.expectEqual(@as(usize, 0), (try catalog.redactHistory(&db, .{}, null, allocator)).commands);
    try std.testing.expectEqual(@as(i64, 6), try scalar(&db, "SELECT COUNT(*) FROM history WHERE duration_ms=5 AND session_id='s' AND timestamp=id*86400"));
    try std.testing.expectEqual(@as(i64, 3), try scalar(&db, "SELECT COUNT(*) FROM commands"));
    try std.testing.expectEqual(@as(i64, 4), try scalar(&db, "SELECT frequency FROM commands WHERE cmd='tool --password <REDACTED>' AND success_count=3 AND last_used=4*86400 AND latest_history_id=4"));
    try std.testing.expectEqual(@as(i64, 0), try scalar(&db, "SELECT COUNT(*) FROM commands_fts WHERE commands_fts MATCH '\"first1\" OR \"second2\" OR \"third3\"'"));

    // Incremental summaries equal a complete rebuild.
    try db.exec("CREATE TEMP TABLE before AS SELECT cmd,frequency,success_count,last_used,latest_history_id,round(score_key,9) k FROM commands", .{}, .{});
    try db.exec("CREATE TEMP TABLE places AS SELECT * FROM command_locations", .{}, .{});
    try catalog.repair(&db);
    try std.testing.expectEqual(@as(i64, 0), try scalar(&db, "SELECT COUNT(*) FROM (SELECT * FROM before EXCEPT SELECT cmd,frequency,success_count,last_used,latest_history_id,round(score_key,9) FROM commands)"));
    try std.testing.expectEqual(@as(i64, 0), try scalar(&db, "SELECT COUNT(*) FROM (SELECT * FROM places EXCEPT SELECT * FROM command_locations)"));
    try std.testing.expectEqual(try scalar(&db, "SELECT COUNT(*) FROM places"), try scalar(&db, "SELECT COUNT(*) FROM command_locations"));
}
