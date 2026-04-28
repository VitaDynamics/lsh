const std = @import("std");

pub const ImportedEntry = struct {
    name: []u8,
    host: []u8,
    port: u16,
    user: []u8,
    identity_file: ?[]u8,
};

/// Caller owns each ImportedEntry's strings and the outer slice.
/// `default_user` is used when a Host block has no `User` directive.
/// Wildcard Host patterns (containing '*', '?', '!') are skipped.
/// The `Include` directive is *not* recursed into in this implementation.
pub fn parseFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    default_user: []const u8,
) ![]ImportedEntry {
    const contents = readFileAlloc(allocator, io, path, 1024 * 1024) catch |err| switch (err) {
        error.FileNotFound => return error.SshConfigNotFound,
        else => return err,
    };
    defer allocator.free(contents);

    return parseSlice(allocator, contents, default_user);
}

fn parseSlice(
    allocator: std.mem.Allocator,
    contents: []const u8,
    default_user: []const u8,
) ![]ImportedEntry {
    var out: std.ArrayList(ImportedEntry) = .empty;
    errdefer freeEntries(allocator, &out);

    var current_aliases: std.ArrayList([]const u8) = .empty;
    defer current_aliases.deinit(allocator);

    var current_hostname: ?[]const u8 = null;
    var current_port: ?u16 = null;
    var current_user: ?[]const u8 = null;
    var current_identity: ?[]const u8 = null;

    var lines = std.mem.splitScalar(u8, contents, '\n');
    while (lines.next()) |raw_line| {
        const line = stripComment(raw_line);
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;

        const kv = splitKeyValue(trimmed) orelse continue;

        if (eqIgnoreCase(kv.key, "Host")) {
            try flushBlock(
                allocator,
                &out,
                current_aliases.items,
                current_hostname,
                current_port,
                current_user,
                current_identity,
                default_user,
            );

            current_aliases.clearRetainingCapacity();
            current_hostname = null;
            current_port = null;
            current_user = null;
            current_identity = null;

            var alias_iter = std.mem.tokenizeAny(u8, kv.value, " \t");
            while (alias_iter.next()) |alias| {
                try current_aliases.append(allocator, alias);
            }
            continue;
        }

        if (eqIgnoreCase(kv.key, "HostName")) {
            current_hostname = kv.value;
        } else if (eqIgnoreCase(kv.key, "Port")) {
            current_port = std.fmt.parseUnsigned(u16, kv.value, 10) catch null;
        } else if (eqIgnoreCase(kv.key, "User")) {
            current_user = kv.value;
        } else if (eqIgnoreCase(kv.key, "IdentityFile")) {
            current_identity = kv.value;
        }
    }

    try flushBlock(
        allocator,
        &out,
        current_aliases.items,
        current_hostname,
        current_port,
        current_user,
        current_identity,
        default_user,
    );

    return out.toOwnedSlice(allocator);
}

fn flushBlock(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(ImportedEntry),
    aliases: []const []const u8,
    hostname: ?[]const u8,
    port: ?u16,
    user: ?[]const u8,
    identity: ?[]const u8,
    default_user: []const u8,
) !void {
    for (aliases) |alias| {
        if (isWildcard(alias)) continue;
        if (alias.len == 0) continue;

        const effective_user = user orelse default_user;
        if (effective_user.len == 0) continue; // no usable user, skip silently
        const effective_host = hostname orelse alias;
        const effective_port = port orelse 22;

        const name_buf = try allocator.dupe(u8, alias);
        errdefer allocator.free(name_buf);
        const host_buf = try allocator.dupe(u8, effective_host);
        errdefer allocator.free(host_buf);
        const user_buf = try allocator.dupe(u8, effective_user);
        errdefer allocator.free(user_buf);
        const identity_buf: ?[]u8 = if (identity) |id|
            try allocator.dupe(u8, id)
        else
            null;

        try out.append(allocator, .{
            .name = name_buf,
            .host = host_buf,
            .port = effective_port,
            .user = user_buf,
            .identity_file = identity_buf,
        });
    }
}

fn freeEntries(allocator: std.mem.Allocator, out: *std.ArrayList(ImportedEntry)) void {
    for (out.items) |*e| freeEntry(allocator, e);
    out.deinit(allocator);
}

pub fn freeEntry(allocator: std.mem.Allocator, e: *ImportedEntry) void {
    allocator.free(e.name);
    allocator.free(e.host);
    allocator.free(e.user);
    if (e.identity_file) |id| allocator.free(id);
}

pub fn freeImportedEntries(allocator: std.mem.Allocator, entries: []ImportedEntry) void {
    for (entries) |*e| freeEntry(allocator, e);
    allocator.free(entries);
}

fn isWildcard(alias: []const u8) bool {
    for (alias) |c| {
        if (c == '*' or c == '?' or c == '!') return true;
    }
    return false;
}

fn stripComment(line: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, line, '#')) |i| return line[0..i];
    return line;
}

const KeyValue = struct { key: []const u8, value: []const u8 };

fn splitKeyValue(line: []const u8) ?KeyValue {
    // ssh_config keywords accept either `Key Value` or `Key=Value` (with optional surrounding whitespace).
    const eq_idx = std.mem.indexOfScalar(u8, line, '=');
    const space_idx = blk: {
        for (line, 0..) |c, i| {
            if (c == ' ' or c == '\t') break :blk i;
        }
        break :blk null;
    };

    var sep: ?usize = null;
    if (eq_idx) |e| sep = e;
    if (space_idx) |s| {
        if (sep) |cur| {
            if (s < cur) sep = s;
        } else sep = s;
    }

    const sep_idx = sep orelse return null;
    const key = std.mem.trim(u8, line[0..sep_idx], " \t");
    var rest = line[sep_idx + 1 ..];
    rest = std.mem.trimStart(u8, rest, " \t=");
    rest = std.mem.trimEnd(u8, rest, " \t");

    if (key.len == 0 or rest.len == 0) return null;
    return .{ .key = key, .value = rest };
}

fn eqIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (std.ascii.toLower(ca) != std.ascii.toLower(cb)) return false;
    }
    return true;
}

fn readFileAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    file_path: []const u8,
    max_bytes: usize,
) ![]u8 {
    var file = try std.Io.Dir.cwd().openFile(io, file_path, .{ .allow_directory = false });
    defer file.close(io);

    const stat = try file.stat(io);
    if (stat.size > max_bytes) return error.FileTooBig;

    const buffer = try allocator.alloc(u8, @intCast(stat.size));
    errdefer allocator.free(buffer);

    const n = try file.readPositionalAll(io, buffer, 0);
    return buffer[0..n];
}
