const std = @import("std");
const config = @import("config.zig");
const models = @import("models.zig");
const ssh_exec = @import("ssh_exec.zig");
const ssh_config = @import("ssh_config.zig");
const interactive = @import("interactive.zig");

pub const UserMessagePrinted = error{UserMessagePrinted};

pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    env_map: *const std.process.Environ.Map,
    args: []const [:0]const u8,
) !void {
    var stdout_buffer: [1024]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buffer);
    const stdout = &stdout_writer.interface;
    defer stdout.flush() catch {};

    if (args.len <= 1) {
        try printUsage(stdout);
        return;
    }

    const command = args[1];

    if (isHelp(command)) {
        try printUsage(stdout);
        return;
    }

    if (std.mem.eql(u8, command, "init")) {
        if (args.len != 2) {
            try printUsage(stdout);
            return error.UserMessagePrinted;
        }
        return handleInit(allocator, io, env_map, stdout);
    }

    if (std.mem.eql(u8, command, "config-path")) {
        if (args.len != 2) {
            try printUsage(stdout);
            return error.UserMessagePrinted;
        }
        return handleConfigPath(allocator, env_map, stdout);
    }

    if (std.mem.eql(u8, command, "list")) {
        if (args.len != 2) {
            try printUsage(stdout);
            return error.UserMessagePrinted;
        }
        return handleList(allocator, io, env_map, stdout);
    }

    if (std.mem.eql(u8, command, "add")) {
        return handleAdd(allocator, io, env_map, stdout, args[2..]);
    }

    if (std.mem.eql(u8, command, "edit")) {
        return handleEdit(allocator, io, env_map, stdout, args[2..]);
    }

    if (std.mem.eql(u8, command, "remove") or std.mem.eql(u8, command, "rm")) {
        return handleRemove(allocator, io, env_map, stdout, args[2..]);
    }

    if (std.mem.eql(u8, command, "import")) {
        return handleImport(allocator, io, env_map, stdout, args[2..]);
    }

    if (std.mem.eql(u8, command, "connect")) {
        try stdout.writeAll("Use `lsh <number>` instead of `lsh connect <number>`.\n\n");
        try printUsage(stdout);
        return error.UserMessagePrinted;
    }

    if (args.len == 2) {
        return handleConnectBySelector(allocator, io, env_map, stdout, command);
    }

    try stdout.print("Unknown command: {s}\n\n", .{command});
    try printUsage(stdout);
    return error.UserMessagePrinted;
}

fn handleInit(
    allocator: std.mem.Allocator,
    io: std.Io,
    env_map: *const std.process.Environ.Map,
    writer: *std.Io.Writer,
) !void {
    const config_path = config.initConfigFile(allocator, io, env_map) catch |err| switch (err) {
        error.PathAlreadyExists => {
            const path = try config.resolveConfigPath(allocator, env_map);
            defer allocator.free(path);
            try writer.print("Config already exists: {s}\n", .{path});
            return error.UserMessagePrinted;
        },
        else => return err,
    };
    defer allocator.free(config_path);

    try writer.print("Created config: {s}\n", .{config_path});
    try writer.writeAll("Add entries with `lsh add`, `lsh import`, or by editing the JSON file directly.\n");
}

fn handleConfigPath(
    allocator: std.mem.Allocator,
    env_map: *const std.process.Environ.Map,
    writer: *std.Io.Writer,
) !void {
    const config_path = try config.resolveConfigPath(allocator, env_map);
    defer allocator.free(config_path);

    try writer.print("{s}\n", .{config_path});
}

fn handleList(
    allocator: std.mem.Allocator,
    io: std.Io,
    env_map: *const std.process.Environ.Map,
    writer: *std.Io.Writer,
) !void {
    var loaded = loadConfigOrPrint(allocator, io, env_map, writer) catch |err| switch (err) {
        error.UserMessagePrinted => return error.UserMessagePrinted,
        else => return err,
    };
    defer loaded.deinit();

    if (loaded.parsed.value.entries.len == 0) {
        try writer.writeAll("No SSH entries configured yet. Edit the config file after running `lsh init`.\n");
        return;
    }

    try printEntries(writer, loaded.parsed.value.entries);
}

fn handleConnectBySelector(
    allocator: std.mem.Allocator,
    io: std.Io,
    env_map: *const std.process.Environ.Map,
    writer: *std.Io.Writer,
    token: []const u8,
) !void {
    var loaded = loadConfigOrPrint(allocator, io, env_map, writer) catch |err| switch (err) {
        error.UserMessagePrinted => return error.UserMessagePrinted,
        else => return err,
    };
    defer loaded.deinit();

    const entries = loaded.parsed.value.entries;
    if (entries.len == 0) {
        try writer.writeAll("No SSH entries configured yet. Edit the config file after running `lsh init`.\n");
        return error.UserMessagePrinted;
    }

    const selection = resolveSelector(entries, token) catch {
        try writer.print("No entry matches `{s}`.\n", .{token});
        return error.UserMessagePrinted;
    };

    const entry = entries[selection];
    try writer.print("Connecting to {s} ({s}@{s}:{d})...\n", .{ entry.name, entry.user, entry.host, entry.port });
    try writer.flush();

    ssh_exec.connect(allocator, io, env_map, entry) catch |err| switch (err) {
        error.SshpassNotFound => {
            try writer.writeAll("`sshpass` was not found in PATH. Install it first, then retry.\n");
            return error.UserMessagePrinted;
        },
        error.SshNotFound => {
            try writer.writeAll("`ssh` was not found in PATH. Install OpenSSH client first, then retry.\n");
            return error.UserMessagePrinted;
        },
        error.ConnectionFailed => {
            try writer.writeAll("SSH process exited with a non-zero status.\n");
            return error.UserMessagePrinted;
        },
        else => return err,
    };
}

const EntryFlags = struct {
    name: ?[]const u8 = null,
    host: ?[]const u8 = null,
    user: ?[]const u8 = null,
    port: ?u16 = null,
    password: ?[]const u8 = null,
    no_password: bool = false,
    clear_password: bool = false,
    extra_args: std.ArrayList([]const u8) = .empty,
    extra_args_set: bool = false,

    fn deinit(self: *EntryFlags, allocator: std.mem.Allocator) void {
        self.extra_args.deinit(allocator);
    }
};

const FlagParseError = error{
    UnknownFlag,
    MissingValue,
    InvalidPort,
    UnexpectedPositional,
};

fn parseEntryFlags(
    allocator: std.mem.Allocator,
    args: []const [:0]const u8,
    out: *EntryFlags,
) FlagParseError!void {
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--name")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            out.name = args[i];
        } else if (std.mem.eql(u8, a, "--host")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            out.host = args[i];
        } else if (std.mem.eql(u8, a, "--user")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            out.user = args[i];
        } else if (std.mem.eql(u8, a, "--port")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            out.port = std.fmt.parseUnsigned(u16, args[i], 10) catch return error.InvalidPort;
            if (out.port.? == 0) return error.InvalidPort;
        } else if (std.mem.eql(u8, a, "--password")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            out.password = args[i];
        } else if (std.mem.eql(u8, a, "--no-password")) {
            out.no_password = true;
        } else if (std.mem.eql(u8, a, "--clear-password")) {
            out.clear_password = true;
        } else if (std.mem.eql(u8, a, "--extra")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            out.extra_args.append(allocator, args[i]) catch return error.MissingValue;
            out.extra_args_set = true;
        } else if (std.mem.startsWith(u8, a, "--")) {
            return error.UnknownFlag;
        } else {
            return error.UnexpectedPositional;
        }
    }
}

fn reportFlagError(writer: *std.Io.Writer, err: FlagParseError, args: []const [:0]const u8) !void {
    switch (err) {
        error.UnknownFlag => try writer.writeAll("Unknown flag.\n"),
        error.MissingValue => try writer.writeAll("Flag is missing its value.\n"),
        error.InvalidPort => try writer.writeAll("Invalid --port value (must be 1-65535).\n"),
        error.UnexpectedPositional => try writer.writeAll("Unexpected positional argument.\n"),
    }
    _ = args;
    try printUsage(writer);
}

fn handleAdd(
    allocator: std.mem.Allocator,
    io: std.Io,
    env_map: *const std.process.Environ.Map,
    writer: *std.Io.Writer,
    args: []const [:0]const u8,
) !void {
    var flags: EntryFlags = .{};
    defer flags.deinit(allocator);

    parseEntryFlags(allocator, args, &flags) catch |err| {
        try reportFlagError(writer, err, args);
        return error.UserMessagePrinted;
    };

    var loaded = loadConfigOrPrint(allocator, io, env_map, writer) catch |err| switch (err) {
        error.UserMessagePrinted => return error.UserMessagePrinted,
        else => return err,
    };
    defer loaded.deinit();

    // Owned strings allocated during interactive prompts. Keep alive until saveConfig finishes.
    var owned_strings: std.ArrayList([]u8) = .empty;
    defer {
        for (owned_strings.items) |s| allocator.free(s);
        owned_strings.deinit(allocator);
    }

    var name = flags.name;
    var host = flags.host;
    var user = flags.user;
    var port = flags.port;
    var password = flags.password;

    const tty = interactive.isStdinTty(io);

    if (name == null) {
        if (!tty) {
            try writer.writeAll("Missing --name (and stdin is not a TTY for interactive prompt).\n");
            return error.UserMessagePrinted;
        }
        const v = try interactive.readLine(allocator, io, writer, "Name: ");
        try owned_strings.append(allocator, v);
        name = v;
    }
    if (host == null) {
        if (!tty) {
            try writer.writeAll("Missing --host.\n");
            return error.UserMessagePrinted;
        }
        const v = try interactive.readLine(allocator, io, writer, "Host: ");
        try owned_strings.append(allocator, v);
        host = v;
    }
    if (user == null) {
        if (!tty) {
            try writer.writeAll("Missing --user.\n");
            return error.UserMessagePrinted;
        }
        const v = try interactive.readLine(allocator, io, writer, "User: ");
        try owned_strings.append(allocator, v);
        user = v;
    }
    if (port == null) {
        if (tty) {
            const v = try interactive.readLineWithDefault(allocator, io, writer, "Port", "22");
            defer allocator.free(v);
            port = std.fmt.parseUnsigned(u16, v, 10) catch {
                try writer.writeAll("Invalid port.\n");
                return error.UserMessagePrinted;
            };
        } else {
            port = 22;
        }
    }
    if (password == null and !flags.no_password and tty) {
        const v = try interactive.readLine(allocator, io, writer, "Password (leave blank for key-based auth): ");
        if (v.len == 0) {
            allocator.free(v);
        } else {
            try owned_strings.append(allocator, v);
            password = v;
        }
    }

    if (name.?.len == 0 or host.?.len == 0 or user.?.len == 0 or port.? == 0) {
        try writer.writeAll("name/host/user must be non-empty and port must be non-zero.\n");
        return error.UserMessagePrinted;
    }

    for (loaded.parsed.value.entries) |existing| {
        if (std.mem.eql(u8, existing.name, name.?)) {
            try writer.print("Entry with name `{s}` already exists. Use `lsh edit` instead.\n", .{name.?});
            return error.UserMessagePrinted;
        }
    }

    const new_entry: models.Entry = .{
        .name = name.?,
        .host = host.?,
        .port = port.?,
        .user = user.?,
        .password = password,
        .extra_args = flags.extra_args.items,
    };

    var entries: std.ArrayList(models.Entry) = .empty;
    defer entries.deinit(allocator);
    try entries.appendSlice(allocator, loaded.parsed.value.entries);
    try entries.append(allocator, new_entry);

    const updated: models.ConfigFile = .{
        .version = loaded.parsed.value.version,
        .entries = entries.items,
    };

    config.saveConfig(allocator, io, env_map, updated) catch |err| {
        try writer.print("Failed to save config: {s}\n", .{@errorName(err)});
        return error.UserMessagePrinted;
    };

    try writer.print("Added entry: {s}\n", .{name.?});
}

fn handleEdit(
    allocator: std.mem.Allocator,
    io: std.Io,
    env_map: *const std.process.Environ.Map,
    writer: *std.Io.Writer,
    args: []const [:0]const u8,
) !void {
    if (args.len < 1) {
        try writer.writeAll("Usage: lsh edit <number|name> [flags...]\n");
        return error.UserMessagePrinted;
    }
    const selector = args[0];

    var flags: EntryFlags = .{};
    defer flags.deinit(allocator);

    parseEntryFlags(allocator, args[1..], &flags) catch |err| {
        try reportFlagError(writer, err, args[1..]);
        return error.UserMessagePrinted;
    };

    var loaded = loadConfigOrPrint(allocator, io, env_map, writer) catch |err| switch (err) {
        error.UserMessagePrinted => return error.UserMessagePrinted,
        else => return err,
    };
    defer loaded.deinit();

    const entries_in = loaded.parsed.value.entries;
    if (entries_in.len == 0) {
        try writer.writeAll("No SSH entries configured yet. Use `lsh add` first.\n");
        return error.UserMessagePrinted;
    }
    const idx = resolveSelector(entries_in, selector) catch {
        try writer.print("No entry matches `{s}`.\n", .{selector});
        return error.UserMessagePrinted;
    };

    var owned_strings: std.ArrayList([]u8) = .empty;
    defer {
        for (owned_strings.items) |s| allocator.free(s);
        owned_strings.deinit(allocator);
    }

    var entries: std.ArrayList(models.Entry) = .empty;
    defer entries.deinit(allocator);
    try entries.appendSlice(allocator, entries_in);

    const cur = entries.items[idx];
    var new_entry = cur;

    const any_flag = flags.name != null or flags.host != null or flags.user != null or flags.port != null or
        flags.password != null or flags.no_password or flags.clear_password or flags.extra_args_set;

    if (any_flag) {
        if (flags.name) |v| new_entry.name = v;
        if (flags.host) |v| new_entry.host = v;
        if (flags.user) |v| new_entry.user = v;
        if (flags.port) |v| new_entry.port = v;
        if (flags.clear_password) {
            new_entry.password = null;
        } else if (flags.password) |v| {
            new_entry.password = v;
        } else if (flags.no_password) {
            new_entry.password = null;
        }
        if (flags.extra_args_set) {
            new_entry.extra_args = flags.extra_args.items;
        }
    } else {
        if (!interactive.isStdinTty(io)) {
            try writer.writeAll("No flags given and stdin is not a TTY. Pass flags like `--host new.host`.\n");
            return error.UserMessagePrinted;
        }
        const name_v = try interactive.readLineWithDefault(allocator, io, writer, "Name", cur.name);
        try owned_strings.append(allocator, name_v);
        new_entry.name = name_v;

        const host_v = try interactive.readLineWithDefault(allocator, io, writer, "Host", cur.host);
        try owned_strings.append(allocator, host_v);
        new_entry.host = host_v;

        const user_v = try interactive.readLineWithDefault(allocator, io, writer, "User", cur.user);
        try owned_strings.append(allocator, user_v);
        new_entry.user = user_v;

        const port_default = try std.fmt.allocPrint(allocator, "{d}", .{cur.port});
        defer allocator.free(port_default);
        const port_v = try interactive.readLineWithDefault(allocator, io, writer, "Port", port_default);
        defer allocator.free(port_v);
        new_entry.port = std.fmt.parseUnsigned(u16, port_v, 10) catch {
            try writer.writeAll("Invalid port.\n");
            return error.UserMessagePrinted;
        };

        const pw_default = cur.password orelse "";
        const pw_label = if (cur.password == null) "Password (blank=key auth)" else "Password (blank=keep)";
        const pw_v = try interactive.readLineWithDefault(allocator, io, writer, pw_label, pw_default);
        if (pw_v.len == 0 and cur.password == null) {
            allocator.free(pw_v);
            new_entry.password = null;
        } else {
            try owned_strings.append(allocator, pw_v);
            new_entry.password = pw_v;
        }
    }

    if (!std.mem.eql(u8, new_entry.name, cur.name)) {
        for (entries.items, 0..) |e, j| {
            if (j == idx) continue;
            if (std.mem.eql(u8, e.name, new_entry.name)) {
                try writer.print("Entry with name `{s}` already exists.\n", .{new_entry.name});
                return error.UserMessagePrinted;
            }
        }
    }

    entries.items[idx] = new_entry;

    const updated: models.ConfigFile = .{
        .version = loaded.parsed.value.version,
        .entries = entries.items,
    };

    config.saveConfig(allocator, io, env_map, updated) catch |err| {
        try writer.print("Failed to save config: {s}\n", .{@errorName(err)});
        return error.UserMessagePrinted;
    };

    try writer.print("Updated entry: {s}\n", .{new_entry.name});
}

fn handleRemove(
    allocator: std.mem.Allocator,
    io: std.Io,
    env_map: *const std.process.Environ.Map,
    writer: *std.Io.Writer,
    args: []const [:0]const u8,
) !void {
    if (args.len != 1) {
        try writer.writeAll("Usage: lsh remove <number|name>\n");
        return error.UserMessagePrinted;
    }

    var loaded = loadConfigOrPrint(allocator, io, env_map, writer) catch |err| switch (err) {
        error.UserMessagePrinted => return error.UserMessagePrinted,
        else => return err,
    };
    defer loaded.deinit();

    const entries_in = loaded.parsed.value.entries;
    if (entries_in.len == 0) {
        try writer.writeAll("No SSH entries configured yet.\n");
        return error.UserMessagePrinted;
    }
    const idx = resolveSelector(entries_in, args[0]) catch {
        try writer.print("No entry matches `{s}`.\n", .{args[0]});
        return error.UserMessagePrinted;
    };

    var entries: std.ArrayList(models.Entry) = .empty;
    defer entries.deinit(allocator);
    try entries.appendSlice(allocator, entries_in);
    const removed = entries.orderedRemove(idx);

    const updated: models.ConfigFile = .{
        .version = loaded.parsed.value.version,
        .entries = entries.items,
    };

    config.saveConfig(allocator, io, env_map, updated) catch |err| {
        try writer.print("Failed to save config: {s}\n", .{@errorName(err)});
        return error.UserMessagePrinted;
    };

    try writer.print("Removed entry: {s}\n", .{removed.name});
}

fn handleImport(
    allocator: std.mem.Allocator,
    io: std.Io,
    env_map: *const std.process.Environ.Map,
    writer: *std.Io.Writer,
    args: []const [:0]const u8,
) !void {
    var ssh_config_path: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--ssh-config")) {
            i += 1;
            if (i >= args.len) {
                try writer.writeAll("--ssh-config requires a path.\n");
                return error.UserMessagePrinted;
            }
            ssh_config_path = args[i];
        } else {
            try writer.print("Unknown argument: {s}\n", .{a});
            return error.UserMessagePrinted;
        }
    }

    const default_path = if (ssh_config_path == null) blk: {
        const home = env_map.get("HOME") orelse {
            try writer.writeAll("$HOME is not set; pass --ssh-config <path>.\n");
            return error.UserMessagePrinted;
        };
        break :blk try std.fs.path.join(allocator, &.{ home, ".ssh", "config" });
    } else null;
    defer if (default_path) |p| allocator.free(p);
    const resolved_path = ssh_config_path orelse default_path.?;

    const default_user = env_map.get("USER") orelse env_map.get("LOGNAME") orelse "";

    const imported = ssh_config.parseFile(allocator, io, resolved_path, default_user) catch |err| switch (err) {
        error.SshConfigNotFound => {
            try writer.print("No ssh config at {s}.\n", .{resolved_path});
            return error.UserMessagePrinted;
        },
        else => |e| {
            try writer.print("Failed to read ssh config: {s}\n", .{@errorName(e)});
            return error.UserMessagePrinted;
        },
    };
    defer ssh_config.freeImportedEntries(allocator, imported);

    var loaded = loadConfigOrPrint(allocator, io, env_map, writer) catch |err| switch (err) {
        error.UserMessagePrinted => return error.UserMessagePrinted,
        else => return err,
    };
    defer loaded.deinit();

    var entries: std.ArrayList(models.Entry) = .empty;
    defer entries.deinit(allocator);
    try entries.appendSlice(allocator, loaded.parsed.value.entries);

    // The extra_args slices for newly imported entries are constructed from
    // allocations we own here. Keep them alive until saveConfig finishes.
    var extra_arg_strings: std.ArrayList([]u8) = .empty;
    defer {
        for (extra_arg_strings.items) |s| allocator.free(s);
        extra_arg_strings.deinit(allocator);
    }
    var extra_arg_slices: std.ArrayList([]const []const u8) = .empty;
    defer {
        for (extra_arg_slices.items) |arr| allocator.free(@constCast(arr));
        extra_arg_slices.deinit(allocator);
    }

    var imported_count: usize = 0;
    var skipped_count: usize = 0;

    outer: for (imported) |it| {
        for (entries.items) |existing| {
            if (std.mem.eql(u8, existing.name, it.name)) {
                skipped_count += 1;
                continue :outer;
            }
        }

        var extra_for_entry: []const []const u8 = &.{};
        if (it.identity_file) |id| {
            const dash_i = try allocator.dupe(u8, "-i");
            try extra_arg_strings.append(allocator, dash_i);
            const id_copy = try allocator.dupe(u8, id);
            try extra_arg_strings.append(allocator, id_copy);

            const arr = try allocator.alloc([]const u8, 2);
            arr[0] = dash_i;
            arr[1] = id_copy;
            try extra_arg_slices.append(allocator, arr);
            extra_for_entry = arr;
        }

        try entries.append(allocator, .{
            .name = it.name,
            .host = it.host,
            .port = it.port,
            .user = it.user,
            .password = null,
            .extra_args = extra_for_entry,
        });
        imported_count += 1;
    }

    if (imported_count == 0) {
        try writer.print("Nothing imported. Skipped {d} (already exists or wildcard).\n", .{skipped_count});
        return;
    }

    const updated: models.ConfigFile = .{
        .version = loaded.parsed.value.version,
        .entries = entries.items,
    };

    config.saveConfig(allocator, io, env_map, updated) catch |err| {
        try writer.print("Failed to save config: {s}\n", .{@errorName(err)});
        return error.UserMessagePrinted;
    };

    try writer.print("Imported {d}, skipped {d} (already exists or wildcard).\n", .{ imported_count, skipped_count });
}

fn loadConfigOrPrint(
    allocator: std.mem.Allocator,
    io: std.Io,
    env_map: *const std.process.Environ.Map,
    writer: *std.Io.Writer,
) !config.LoadedConfig {
    return config.loadConfig(allocator, io, env_map) catch |err| switch (err) {
        error.FileNotFound => {
            const config_path = try config.resolveConfigPath(allocator, env_map);
            defer allocator.free(config_path);
            try writer.print("Config not found: {s}\nRun `lsh init` first.\n", .{config_path});
            return error.UserMessagePrinted;
        },
        error.InvalidConfig => {
            try writer.writeAll("Config file is invalid. Check required fields and JSON structure.\n");
            return error.UserMessagePrinted;
        },
        error.UnsupportedConfigVersion => {
            try writer.writeAll("Config version is not supported.\n");
            return error.UserMessagePrinted;
        },
        error.DuplicateEntryName => {
            try writer.writeAll("Config has duplicate entry names; please make them unique.\n");
            return error.UserMessagePrinted;
        },
        else => {
            try writer.print("Failed to load config: {s}\n", .{@errorName(err)});
            return error.UserMessagePrinted;
        },
    };
}

fn parseSelection(raw: []const u8, max: usize) !usize {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) {
        return error.InvalidSelection;
    }

    const number = std.fmt.parseUnsigned(usize, trimmed, 10) catch {
        return error.InvalidSelection;
    };

    if (number == 0 or number > max) {
        return error.InvalidSelection;
    }

    return number - 1;
}

/// Resolve a CLI selector token to an entry index. Tries number first, then
/// exact name match. Returns `error.NotFound` on miss.
fn resolveSelector(entries: []const models.Entry, token: []const u8) !usize {
    if (parseSelection(token, entries.len)) |idx| {
        return idx;
    } else |_| {}

    for (entries, 0..) |e, i| {
        if (std.mem.eql(u8, e.name, token)) return i;
    }
    return error.NotFound;
}

fn printEntries(writer: *std.Io.Writer, entries: []const models.Entry) !void {
    for (entries, 0..) |entry, index| {
        try writer.print("{d}. {s} - {s}@{s}:{d}\n", .{ index + 1, entry.name, entry.user, entry.host, entry.port });
    }
}

fn printUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        "lsh - SSH connection manager\n\n" ++
            "Usage:\n" ++
            "  lsh init\n" ++
            "  lsh config-path\n" ++
            "  lsh list\n" ++
            "  lsh <number|name>\n" ++
            "  lsh add    [--name X] [--host Y] [--user Z] [--port N]\n" ++
            "             [--password W | --no-password] [--extra <arg>]*\n" ++
            "  lsh edit   <number|name> [flags as in add | --clear-password]\n" ++
            "  lsh remove <number|name>\n" ++
            "  lsh import [--ssh-config <path>]\n" ++
            "  lsh help\n\n" ++
            "Notes:\n" ++
            "  - password is optional; without it `lsh` skips sshpass and uses ssh keys\n" ++
            "  - add/edit prompt for missing fields when stdin is a TTY\n" ++
            "  - import reads ~/.ssh/config and skips wildcard hosts and existing names\n",
    );
}

fn isHelp(command: []const u8) bool {
    return std.mem.eql(u8, command, "help") or
        std.mem.eql(u8, command, "-h") or
        std.mem.eql(u8, command, "--help");
}
