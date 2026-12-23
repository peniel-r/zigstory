//! Replaces recognizable secrets in command text before it is stored.
//!
//! `Protect-ZigstoryCommand` in scripts/zsprofile.ps1 implements the same rules,
//! because the shell hook must redact before writing its pending payload. Change
//! both together; src/redaction_cases.json is checked against both.
const std = @import("std");

pub const marker = "<REDACTED>";

pub const Options = struct {
    enabled: bool = true,
    /// Extra token prefixes separated by semicolons, for example "corp_;acme-".
    prefixes: []const u8 = "",

    /// Only an explicit "Off" disables redaction, so a typo cannot expose secrets.
    pub fn fromEnvironment() Options {
        const mode = if (std.c.getenv("ZIGSTORY_REDACTION")) |value| std.mem.sliceTo(value, 0) else "";
        const prefixes = if (std.c.getenv("ZIGSTORY_REDACT_PREFIXES")) |value| std.mem.sliceTo(value, 0) else "";
        return .{ .enabled = !std.ascii.eqlIgnoreCase(mode, "off"), .prefixes = prefixes };
    }
};

/// A candidate secret. Kept candidates (variable references and placeholders)
/// stay unchanged, and scanning resumes at their start to find nested secrets.
const Match = struct { start: usize, end: usize, keep: bool = false };
const Rule = *const fn (text: []const u8, from: usize, options: Options) ?Match;
const rules = [_]Rule{ privateKey, urlPassword, namedValue, secureString, curlUser, tokenFormat };

/// Returns redacted text owned by the caller, or null when nothing was redacted.
pub fn redact(allocator: std.mem.Allocator, text: []const u8, options: Options) !?[]u8 {
    if (!options.enabled) return null;
    var current: ?[]u8 = null;
    errdefer if (current) |owned| allocator.free(owned);
    for (rules) |rule| {
        const replaced = try applyRule(allocator, current orelse text, rule, options) orelse continue;
        if (current) |owned| allocator.free(owned);
        current = replaced;
    }
    return current;
}

fn applyRule(allocator: std.mem.Allocator, text: []const u8, rule: Rule, options: Options) !?[]u8 {
    var result: std.ArrayListUnmanaged(u8) = .empty;
    errdefer result.deinit(allocator);
    var copied: usize = 0;
    var position: usize = 0;
    while (rule(text, position, options)) |match| {
        if (match.keep) {
            position = match.start;
            continue;
        }
        try result.appendSlice(allocator, text[copied..match.start]);
        try result.appendSlice(allocator, marker);
        copied = match.end;
        position = match.end;
    }
    if (copied == 0) return null;
    try result.appendSlice(allocator, text[copied..]);
    return try result.toOwnedSlice(allocator);
}

/// The body of a PEM private key, up to its END line or the end of the text.
fn privateKey(text: []const u8, from: usize, _: Options) ?Match {
    const opening = "-----BEGIN ";
    var position = from;
    while (std.mem.indexOfPos(u8, text, position, opening)) |begin| {
        position = begin + opening.len;
        var label = position;
        while (label < text.len and (std.ascii.isUpper(text[label]) or std.ascii.isDigit(text[label]) or text[label] == ' ')) label += 1;
        if (!std.mem.endsWith(u8, text[position..label], "PRIVATE KEY") or !std.mem.startsWith(u8, text[label..], "-----")) continue;
        const start = label + 5;
        const end = std.mem.indexOfPos(u8, text, start, "-----END") orelse text.len;
        return .{ .start = start, .end = end, .keep = isReference(text[start..end]) };
    }
    return null;
}

/// scheme://user:password@host
fn urlPassword(text: []const u8, from: usize, _: Options) ?Match {
    var position = from;
    while (std.mem.indexOfPos(u8, text, position, "://")) |scheme| {
        position = scheme + 3;
        const user = skipUntil(text, position, " \t\r\n/?#'\"@:");
        if (user == text.len or text[user] != ':') continue;
        const start = user + 1;
        const at = std.mem.lastIndexOfScalar(u8, text[start..skipUntil(text, start, " \t\r\n/?#'\"")], '@') orelse continue;
        if (at == 0) continue;
        return .{ .start = start, .end = start + at, .keep = isReference(text[start..][0..at]) };
    }
    return null;
}

const secret_names = [_][]const u8{
    "password", "passwd",    "pwd",        "passphrase", "secret",     "token",         "apikey",      "api_key",
    "api-key",  "accesskey", "access_key", "access-key", "accountkey", "authorization", "account_key", "account-key",
};

/// A value assigned to, or passed as an option with, a name that means a secret.
fn namedValue(text: []const u8, from: usize, _: Options) ?Match {
    var position = from;
    while (position < text.len) {
        if (!isTokenChar(text[position]) or (position > 0 and isTokenChar(text[position - 1]))) {
            position += 1;
            continue;
        }
        const start = position;
        position = skipToken(text, start);
        const name = text[start..position];
        const before = if (start > 0) text[start - 1] else 0;
        if (!isSecretName(name) and !(std.ascii.eqlIgnoreCase(name, "sig") and (before == '?' or before == '&'))) continue;

        if (assignedValue(text, position)) |value| {
            // `$name = word` runs a command, and `name = word` is code as well;
            // literals there are quoted.
            const literal_only = before == '$' or (value.equals and value.spaced);
            if (parseValue(text, value.start, literal_only, std.ascii.endsWithIgnoreCase(name, "authorization"))) |match| return match;
        } else if (name[0] == '-') {
            const value = skipBlank(text, position);
            if (value > position and value < text.len and text[value] != '-') {
                if (parseValue(text, value, false, false)) |match| return match;
            }
        }
    }
    return null;
}

fn isSecretName(name: []const u8) bool {
    for (secret_names) |suffix| if (std.ascii.endsWithIgnoreCase(name, suffix)) return true;
    return false;
}

/// Finds the value after `=` or `:`, allowing the name's closing quotes first.
fn assignedValue(text: []const u8, after_name: usize) ?struct { start: usize, equals: bool, spaced: bool } {
    var position = after_name;
    if (position + 1 < text.len and isEscape(text[position]) and isQuote(text[position + 1])) {
        position += 2;
    } else for (0..2) |_| {
        if (position < text.len and isQuote(text[position])) position += 1;
    }
    position = skipSpace(text, position);
    if (position == text.len or (text[position] != '=' and text[position] != ':')) return null;
    const start = skipSpace(text, position + 1);
    return .{ .start = start, .equals = text[position] == '=', .spaced = start > position + 1 };
}

/// Reads a quoted or bare value. Unterminated quotes extend to the end of text:
/// hiding too much is safer than leaving part of a secret.
fn parseValue(text: []const u8, at: usize, literal_only: bool, authorization: bool) ?Match {
    if (at >= text.len) return null;
    const quote = text[at];
    var start = at + 1;
    var end = start;
    if (isEscape(quote) and start < text.len and isQuote(text[start])) {
        // \"value\" inside an outer string.
        const inner = text[start];
        start += 1;
        end = start;
        while (end < text.len and text[end] != inner and !isEscape(text[end])) end += 1;
    } else if (isQuote(quote)) {
        if (at + 2 < text.len and text[at + 1] == quote and std.mem.indexOfScalar(u8, " \t\r\n\"',;&|)}]:", text[at + 2]) == null) {
            // ""value"" inside an outer string.
            start = at + 2;
            end = std.mem.indexOfScalarPos(u8, text, start, quote) orelse text.len;
        } else end = quotedEnd(text, start, quote);
    } else {
        if (literal_only or std.mem.indexOfScalar(u8, "(:=", quote) != null) return null;
        start = if (authorization) skipScheme(text, at, text.len) else at;
        end = skipUntil(text, start, " \t\r\n'\"`;&|");
        if (end == start) return null;
        return .{ .start = start, .end = end, .keep = isReference(text[start..end]) };
    }
    if (authorization) start = skipScheme(text, start, end);
    if (end == start) return null;
    // Single-quoted text is literal, so '$value' is not a variable reference.
    const value = text[start..end];
    return .{ .start = start, .end = end, .keep = if (quote == '\'') isPlaceholder(value) else isReference(value) };
}

fn quotedEnd(text: []const u8, start: usize, quote: u8) usize {
    var end = start;
    while (end < text.len) {
        if (quote == '"' and isEscape(text[end])) {
            if (end + 1 == text.len) return end;
            end += 2;
        } else if (text[end] == quote) {
            if (end + 1 == text.len or text[end + 1] != quote) return end;
            end += 2;
        } else end += 1;
    }
    return end;
}

fn skipScheme(text: []const u8, start: usize, limit: usize) usize {
    for ([_][]const u8{ "bearer", "basic", "token", "apikey" }) |scheme| {
        if (!std.ascii.startsWithIgnoreCase(text[start..limit], scheme)) continue;
        var end = start + scheme.len;
        while (end < limit and (text[end] == ' ' or text[end] == '\t')) end += 1;
        if (end > start + scheme.len) return end;
    }
    return start;
}

/// ConvertTo-SecureString "literal" -AsPlainText
fn secureString(text: []const u8, from: usize, _: Options) ?Match {
    const command = "ConvertTo-SecureString";
    var position = from;
    while (std.ascii.findIgnoreCasePos(text, position, command)) |found| {
        position = found + command.len;
        var value = position;
        while (true) {
            const next = skipInlineBlank(text, value);
            if (next == value) break;
            value = next;
            if (value + 1 >= text.len or text[value] != '-' or !std.ascii.isAlphabetic(text[value + 1])) break;
            value += 1;
            while (value < text.len and std.ascii.isAlphabetic(text[value])) value += 1;
        }
        if (value > position and value < text.len and isQuote(text[value])) {
            if (parseValue(text, value, true, false)) |match| return match;
        }
    }
    return null;
}

/// curl -u user:password
fn curlUser(text: []const u8, from: usize, _: Options) ?Match {
    if (std.ascii.findIgnoreCase(text, "curl") == null) return null;
    var position = from;
    while (std.mem.indexOfScalarPos(u8, text, position, '-')) |dash| {
        position = dash + 1;
        if (dash > 0 and !isSpace(text[dash - 1])) continue;
        const rest = text[dash..];
        var value: usize = undefined;
        if (std.mem.startsWith(u8, rest, "-u") or std.mem.startsWith(u8, rest, "-U")) {
            value = skipInlineBlank(text, dash + 2);
            if (value == dash + 2 and (value == text.len or !isQuote(text[value]))) continue;
        } else {
            const option: usize = if (std.mem.startsWith(u8, rest, "--user")) 6 else if (std.mem.startsWith(u8, rest, "--proxy-user")) 12 else continue;
            value = dash + option;
            while (value < text.len and (text[value] == ' ' or text[value] == '\t' or text[value] == '=')) value += 1;
            if (value == dash + option) continue;
        }
        const quote: ?u8 = if (value < text.len and isQuote(text[value])) text[value] else null;
        if (quote != null) value += 1;
        const colon = skipUntil(text, value, " \t\r\n'\":");
        if (colon == text.len or text[colon] != ':') continue;
        const start = colon + 1;
        const end = if (quote) |q| std.mem.indexOfScalarPos(u8, text, start, q) orelse text.len else skipUntil(text, start, " \t\r\n'\"`;&|");
        if (end == start) continue;
        const secret = text[start..end];
        return .{ .start = start, .end = end, .keep = if (quote == '\'') isPlaceholder(secret) else isReference(secret) };
    }
    return null;
}

const Format = struct { prefix: []const u8, length: usize, digit: bool = false };
const formats = [_]Format{
    .{ .prefix = "ghp_", .length = 30 },     .{ .prefix = "gho_", .length = 30 },
    .{ .prefix = "ghu_", .length = 30 },     .{ .prefix = "ghs_", .length = 30 },
    .{ .prefix = "ghr_", .length = 30 },     .{ .prefix = "github_pat_", .length = 30 },
    .{ .prefix = "glpat-", .length = 20 },   .{ .prefix = "sk-", .length = 20, .digit = true },
    .{ .prefix = "xoxa-", .length = 10 },    .{ .prefix = "xoxb-", .length = 10 },
    .{ .prefix = "xoxp-", .length = 10 },    .{ .prefix = "xoxr-", .length = 10 },
    .{ .prefix = "xoxs-", .length = 10 },    .{ .prefix = "xapp-", .length = 10 },
    .{ .prefix = "AKIA", .length = 16 },     .{ .prefix = "ASIA", .length = 16 },
    .{ .prefix = "AIza", .length = 30 },     .{ .prefix = "npm_", .length = 30 },
    .{ .prefix = "sk_live_", .length = 16 }, .{ .prefix = "sk_test_", .length = 16 },
    .{ .prefix = "rk_live_", .length = 16 }, .{ .prefix = "hf_", .length = 30 },
    .{ .prefix = "pypi-", .length = 30 },    .{ .prefix = "dop_v1_", .length = 30 },
};

/// Tokens recognizable by themselves, wherever they appear.
fn tokenFormat(text: []const u8, from: usize, options: Options) ?Match {
    for (from..text.len) |start| {
        if (start > 0 and std.ascii.isAlphanumeric(text[start - 1])) continue;
        const rest = text[start..];
        if (std.ascii.startsWithIgnoreCase(rest, "bearer")) {
            const value = skipInlineBlank(text, start + 6);
            var end = value;
            while (end < text.len and (isTokenChar(text[end]) or std.mem.indexOfScalar(u8, ".~+/=", text[end]) != null)) end += 1;
            if (value > start + 6 and end - value >= 16 and hasDigit(text[value..end])) return .{ .start = value, .end = end };
        }
        for (formats) |format| {
            if (!std.mem.startsWith(u8, rest, format.prefix)) continue;
            const end = skipToken(text, start + format.prefix.len);
            const tail = text[start + format.prefix.len .. end];
            if (tail.len >= format.length and (!format.digit or hasDigit(tail))) return .{ .start = start, .end = end };
        }
        if (std.mem.startsWith(u8, rest, "SG.")) {
            const end = skipDotted(text, start + 3);
            if (end - start - 3 >= 30) return .{ .start = start, .end = end };
        }
        if (std.mem.startsWith(u8, rest, "eyJ")) {
            // JSON Web Token: base64url header, then payload and signature.
            const header = skipToken(text, start + 3);
            if (header - start - 3 >= 8 and header < text.len and text[header] == '.') {
                const end = skipDotted(text, header + 1);
                if (end - header - 1 >= 8) return .{ .start = start, .end = end };
            }
        }
        var prefixes = std.mem.splitScalar(u8, options.prefixes, ';');
        while (prefixes.next()) |item| {
            const prefix = std.mem.trim(u8, item, " \t");
            if (prefix.len < 3 or skipToken(prefix, 0) != prefix.len or !std.mem.startsWith(u8, rest, prefix)) continue;
            const end = skipToken(text, start + prefix.len);
            if (end - start - prefix.len >= 8) return .{ .start = start, .end = end };
        }
    }
    return null;
}

/// `<name>` documentation placeholders, including the redaction marker.
fn isPlaceholder(value: []const u8) bool {
    if (value.len == 0 or value[0] != '<') return false;
    var end: usize = 1;
    while (end < value.len and (isTokenChar(value[end]) or value[end] == ' ' or value[end] == '.')) end += 1;
    if (end == value.len or value[end] != '>') return false;
    return std.mem.trimStart(u8, value[end + 1 ..], ",)}]").len == 0;
}

/// Values that only name where a secret comes from.
fn isReference(value: []const u8) bool {
    if (isPlaceholder(value)) return true;
    if (std.mem.startsWith(u8, value, "$(")) return true;
    if (value.len > 1 and value[0] == '$') {
        for (value[1..]) |byte| if (!std.ascii.isAlphanumeric(byte) and std.mem.indexOfScalar(u8, "_:{}.[],)", byte) == null) return false;
        return true;
    }
    if (value.len > 2 and value[0] == '%' and value[value.len - 1] == '%') {
        for (value[1 .. value.len - 1]) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_') return false;
        return true;
    }
    return false;
}

fn isTokenChar(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-';
}

fn isSpace(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\r' or byte == '\n';
}

fn isQuote(byte: u8) bool {
    return byte == '"' or byte == '\'';
}

fn isEscape(byte: u8) bool {
    return byte == '\\' or byte == '`';
}

fn hasDigit(text: []const u8) bool {
    for (text) |byte| if (std.ascii.isDigit(byte)) return true;
    return false;
}

fn skipUntil(text: []const u8, start: usize, stops: []const u8) usize {
    return std.mem.indexOfAnyPos(u8, text, start, stops) orelse text.len;
}

fn skipToken(text: []const u8, start: usize) usize {
    var end = start;
    while (end < text.len and isTokenChar(text[end])) end += 1;
    return end;
}

fn skipDotted(text: []const u8, start: usize) usize {
    var end = start;
    while (end < text.len and (isTokenChar(text[end]) or text[end] == '.')) end += 1;
    return end;
}

fn skipSpace(text: []const u8, start: usize) usize {
    var end = start;
    while (end < text.len and isSpace(text[end])) end += 1;
    return end;
}

fn skipInlineBlank(text: []const u8, start: usize) usize {
    var end = start;
    while (end < text.len and (text[end] == ' ' or text[end] == '\t')) end += 1;
    return end;
}

/// Blanks between arguments, including escaped line breaks.
fn skipBlank(text: []const u8, start: usize) usize {
    var end = start;
    while (true) {
        end = skipInlineBlank(text, end);
        if (end == text.len or !isEscape(text[end])) return end;
        if (std.mem.startsWith(u8, text[end + 1 ..], "\n")) {
            end += 2;
        } else if (std.mem.startsWith(u8, text[end + 1 ..], "\r\n")) {
            end += 3;
        } else return end;
    }
}
