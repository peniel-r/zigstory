const std = @import("std");

pub const Action = union(enum) {
    add: AddParams,
    search: SelectionParams,
    import: ImportParams,
    stats: void,
    list: ListParams,
    fzf: SelectionParams,
    recalc_rank: void,
    maintenance: void,
    perf: PerfParams,
    delete: DeleteParams,
    redact: RedactParams,
    help: void,
};

pub const AddParams = struct {
    cmd: []const u8,
    cwd: []const u8,
    exit_code: i32,
    duration: i64,
};

/// Options for the interactive `search` and `fzf` commands.
pub const SelectionParams = struct {
    /// Shell integrations receive the selection in this file instead of the clipboard.
    output: ?[]const u8 = null,
    /// `search` starts from the text in this file. A file keeps half-typed command
    /// lines, which may hold secrets, out of process listings and quoting rules.
    query_file: ?[]const u8 = null,
    /// `search` can restrict results to this recording session.
    session: ?[]const u8 = null,
};

pub const DeleteParams = struct {
    id: i64,
    /// Every execution of the same exact command, not only this one.
    all: bool = false,
    confirmed: bool = false,
};

pub const RedactParams = struct {
    /// Executions whose commands are redacted; empty means every match.
    ids: []const i64 = &.{},
    confirmed: bool = false,
};

pub const ListParams = struct {
    count: usize = 5,
};

pub const ImportParams = struct {
    file: ?[]const u8 = null,
    consume: bool = false,
};

pub const PerfParams = struct {
    cwd: ?[]const u8 = null,
    // Use string literals for format to avoid memory leaks
    format: []const u8 = "text",
    threshold: i64 = 5000,
};

pub fn parse(allocator: std.mem.Allocator, process_args: std.process.Args) !Action {
    // std.process.argsWithAllocator was removed in Zig 0.16.
    // The new API: receive std.process.Args from main() and call iterateAllocator.
    var iter = try process_args.iterateAllocator(allocator);
    defer iter.deinit();

    _ = iter.skip(); // skip binary name

    const command = iter.next() orelse return .help;

    if (std.mem.eql(u8, command, "add")) {
        return parseAdd(allocator, &iter);
    } else if (std.mem.eql(u8, command, "search")) {
        return .{ .search = try parseSelection(allocator, &iter, true) };
    } else if (std.mem.eql(u8, command, "import")) {
        return parseImport(allocator, &iter);
    } else if (std.mem.eql(u8, command, "stats")) {
        return .stats;
    } else if (std.mem.eql(u8, command, "list")) {
        return parseList(allocator, &iter);
    } else if (std.mem.eql(u8, command, "fzf")) {
        return .{ .fzf = try parseSelection(allocator, &iter, false) };
    } else if (std.mem.eql(u8, command, "recalc-rank")) {
        return .recalc_rank;
    } else if (std.mem.eql(u8, command, "maintenance")) {
        return .maintenance;
    } else if (std.mem.eql(u8, command, "delete")) {
        return .{ .delete = try parseDelete(&iter) };
    } else if (std.mem.eql(u8, command, "redact")) {
        return .{ .redact = try parseRedact(allocator, &iter) };
    } else if (std.mem.eql(u8, command, "perf")) {
        return parsePerf(allocator, &iter);
    } else if (std.mem.eql(u8, command, "-h") or std.mem.eql(u8, command, "--help")) {
        return .help;
    }

    return .help;
}

fn parseAdd(allocator: std.mem.Allocator, iter: *std.process.Args.Iterator) !Action {
    var cmd: ?[]const u8 = null;
    var cwd: ?[]const u8 = null;
    var exit_code: i32 = 0;
    var duration: i64 = 0;

    while (iter.next()) |arg| {
        if (std.mem.eql(u8, arg, "--cmd") or std.mem.eql(u8, arg, "-c")) {
            cmd = try allocator.dupe(u8, iter.next() orelse return error.MissingArgValue);
        } else if (std.mem.eql(u8, arg, "--cwd") or std.mem.eql(u8, arg, "-w")) {
            cwd = try allocator.dupe(u8, iter.next() orelse return error.MissingArgValue);
        } else if (std.mem.eql(u8, arg, "--exit") or std.mem.eql(u8, arg, "-e")) {
            const val = iter.next() orelse return error.MissingArgValue;
            exit_code = try std.fmt.parseInt(i32, val, 10);
        } else if (std.mem.eql(u8, arg, "--duration") or std.mem.eql(u8, arg, "-d")) {
            const val = iter.next() orelse return error.MissingArgValue;
            duration = try std.fmt.parseInt(i64, val, 10);
        }
    }

    if (cmd == null or cwd == null) {
        return error.MissingRequiredArgs;
    }

    return Action{
        .add = .{
            .cmd = cmd.?,
            .cwd = cwd.?,
            .exit_code = exit_code,
            .duration = duration,
        },
    };
}

/// Parse `search`/`fzf` options from any iterator whose `next()` returns argument slices.
pub fn parseSelection(allocator: std.mem.Allocator, iter: anytype, is_search: bool) !SelectionParams {
    var params: SelectionParams = .{};
    while (iter.next()) |arg| {
        if (std.mem.eql(u8, arg, "--output") or std.mem.eql(u8, arg, "-o")) {
            params.output = try allocator.dupe(u8, iter.next() orelse return error.MissingArgValue);
        } else if (is_search and std.mem.eql(u8, arg, "--query-file")) {
            params.query_file = try allocator.dupe(u8, iter.next() orelse return error.MissingArgValue);
        } else if (is_search and std.mem.eql(u8, arg, "--session")) {
            params.session = try allocator.dupe(u8, iter.next() orelse return error.MissingArgValue);
        } else {
            return error.UnknownSelectionOption;
        }
    }
    return params;
}

pub fn parseDelete(iter: anytype) !DeleteParams {
    var id: ?i64 = null;
    var params: DeleteParams = .{ .id = undefined };
    while (iter.next()) |arg| {
        if (std.mem.eql(u8, arg, "--id")) {
            id = try std.fmt.parseInt(i64, iter.next() orelse return error.MissingArgValue, 10);
        } else if (std.mem.eql(u8, arg, "--all")) {
            params.all = true;
        } else if (std.mem.eql(u8, arg, "--yes")) {
            params.confirmed = true;
        } else {
            return error.UnknownDeleteOption;
        }
    }
    params.id = id orelse return error.MissingRequiredArgs;
    return params;
}

/// Caller owns `ids`.
pub fn parseRedact(allocator: std.mem.Allocator, iter: anytype) !RedactParams {
    var ids: std.ArrayListUnmanaged(i64) = .empty;
    errdefer ids.deinit(allocator);
    var all = false;
    var confirmed = false;
    while (iter.next()) |arg| {
        if (std.mem.eql(u8, arg, "--id")) {
            try ids.append(allocator, try std.fmt.parseInt(i64, iter.next() orelse return error.MissingArgValue, 10));
        } else if (std.mem.eql(u8, arg, "--all")) {
            all = true;
        } else if (std.mem.eql(u8, arg, "--yes")) {
            confirmed = true;
        } else {
            return error.UnknownRedactOption;
        }
    }
    if (all and ids.items.len > 0) return error.ConflictingRedactOptions;
    // Rewriting history always names what to rewrite.
    if (confirmed and !all and ids.items.len == 0) return error.MissingRequiredArgs;
    return .{ .ids = try ids.toOwnedSlice(allocator), .confirmed = confirmed };
}

fn parseList(_: std.mem.Allocator, iter: *std.process.Args.Iterator) !Action {
    // Default count is 5
    var count: usize = 5;

    // Check if count is provided
    const count_arg = iter.next();
    if (count_arg) |arg| {
        count = try std.fmt.parseInt(usize, arg, 10);
    }

    return Action{
        .list = .{
            .count = count,
        },
    };
}

fn parseImport(allocator: std.mem.Allocator, iter: *std.process.Args.Iterator) !Action {
    var file: ?[]const u8 = null;
    var consume = false;

    while (iter.next()) |arg| {
        if (std.mem.eql(u8, arg, "--file") or std.mem.eql(u8, arg, "-f")) {
            file = try allocator.dupe(u8, iter.next() orelse return error.MissingArgValue);
        } else if (std.mem.eql(u8, arg, "--consume")) {
            consume = true;
        } else {
            return error.UnknownImportOption;
        }
    }
    if (consume and file == null) return error.MissingRequiredArgs;

    return Action{
        .import = .{
            .file = file,
            .consume = consume,
        },
    };
}

fn parsePerf(allocator: std.mem.Allocator, iter: *std.process.Args.Iterator) !Action {
    var cwd: ?[]const u8 = null;
    // Use string literal for format to avoid memory leaks
    var format_str: ?[]const u8 = null;
    var threshold: i64 = 5000;

    while (iter.next()) |arg| {
        if (std.mem.eql(u8, arg, "--cwd") or std.mem.eql(u8, arg, "-c")) {
            cwd = if (iter.next()) |val| try allocator.dupe(u8, val) else return error.MissingArgValue;
        } else if (std.mem.eql(u8, arg, "--format") or std.mem.eql(u8, arg, "-f")) {
            format_str = if (iter.next()) |val| try allocator.dupe(u8, val) else return error.MissingArgValue;
        } else if (std.mem.eql(u8, arg, "--threshold") or std.mem.eql(u8, arg, "-t")) {
            const val = iter.next() orelse return error.MissingArgValue;
            threshold = try std.fmt.parseInt(i64, val, 10);
        }
    }

    return Action{
        .perf = .{
            .cwd = cwd,
            .format = format_str orelse "text",
            .threshold = threshold,
        },
    };
}
