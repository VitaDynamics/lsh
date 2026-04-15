const std = @import("std");
const config = @import("config.zig");
const models = @import("models.zig");
const ssh_exec = @import("ssh_exec.zig");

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

    if (std.mem.eql(u8, command, "connect")) {
        try stdout.writeAll("Use `lsh <number>` instead of `lsh connect <number>`.\n\n");
        try printUsage(stdout);
        return error.UserMessagePrinted;
    }

    if (args.len == 2) {
        return handleConnectByNumber(allocator, io, env_map, stdout, command);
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
    try writer.writeAll("Edit the JSON file to add your SSH entries, then run `lsh list` or `lsh <number>`.\n");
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

fn handleConnectByNumber(
    allocator: std.mem.Allocator,
    io: std.Io,
    env_map: *const std.process.Environ.Map,
    writer: *std.Io.Writer,
    number_text: []const u8,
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

    const selection = parseSelection(number_text, entries.len) catch {
        try writer.writeAll("Invalid SSH entry number.\n");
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
            "  lsh <number>\n" ++
            "  lsh help\n\n" ++
            "Commands:\n" ++
            "  init         Create ~/.config/lsh/config.json\n" ++
            "  config-path  Print the config file path\n" ++
            "  list         Show configured SSH entries\n" ++
            "  <number>     Connect directly by list number\n",
    );
}

fn isHelp(command: []const u8) bool {
    return std.mem.eql(u8, command, "help") or
        std.mem.eql(u8, command, "-h") or
        std.mem.eql(u8, command, "--help");
}
