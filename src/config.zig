const std = @import("std");
const models = @import("models.zig");

pub const LoadedConfig = struct {
    parsed: std.json.Parsed(models.ConfigFile),

    pub fn deinit(self: *LoadedConfig) void {
        self.parsed.deinit();
    }
};

const template =
    \\{
    \\  "version": 1,
    \\  "entries": []
    \\}
;

pub fn resolveConfigPath(allocator: std.mem.Allocator, env_map: *const std.process.Environ.Map) ![]u8 {
    const config_dir = try resolveConfigDir(allocator, env_map);
    defer allocator.free(config_dir);

    return try std.fs.path.join(allocator, &.{ config_dir, "config.json" });
}

pub fn initConfigFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    env_map: *const std.process.Environ.Map,
) ![]u8 {
    const config_path = try resolveConfigPath(allocator, env_map);
    errdefer allocator.free(config_path);

    const config_dir = std.fs.path.dirname(config_path) orelse return error.InvalidConfigPath;
    _ = try std.Io.Dir.cwd().createDirPathStatus(io, config_dir, @enumFromInt(0o700));

    var file = std.Io.Dir.cwd().createFile(io, config_path, .{
        .read = true,
        .exclusive = true,
        .permissions = @enumFromInt(0o600),
    }) catch |err| switch (err) {
        error.PathAlreadyExists, error.IsDir => return error.PathAlreadyExists,
        else => return err,
    };
    defer file.close(io);

    try file.writeStreamingAll(io, template);
    try file.setPermissions(io, @enumFromInt(0o600));

    return config_path;
}

pub fn loadConfig(
    allocator: std.mem.Allocator,
    io: std.Io,
    env_map: *const std.process.Environ.Map,
) !LoadedConfig {
    const config_path = try resolveConfigPath(allocator, env_map);
    defer allocator.free(config_path);

    const contents = try readFileAlloc(allocator, io, config_path, 1024 * 1024);
    defer allocator.free(contents);

    var parsed = try std.json.parseFromSlice(models.ConfigFile, allocator, contents, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = false,
    });
    errdefer parsed.deinit();

    try parsed.value.validate();

    return .{ .parsed = parsed };
}

/// Atomically write `cfg` to the resolved config path.
///
/// Strategy: write to `config.json.tmp` with 0o600, then rename onto the final
/// path so a crash cannot leave a half-written config.
pub fn saveConfig(
    allocator: std.mem.Allocator,
    io: std.Io,
    env_map: *const std.process.Environ.Map,
    cfg: models.ConfigFile,
) !void {
    try cfg.validate();

    const config_path = try resolveConfigPath(allocator, env_map);
    defer allocator.free(config_path);

    const config_dir = std.fs.path.dirname(config_path) orelse return error.InvalidConfigPath;
    _ = try std.Io.Dir.cwd().createDirPathStatus(io, config_dir, @enumFromInt(0o700));

    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp", .{config_path});
    defer allocator.free(tmp_path);

    const json_bytes = try std.json.Stringify.valueAlloc(allocator, cfg, .{
        .whitespace = .indent_2,
        .emit_null_optional_fields = false,
    });
    defer allocator.free(json_bytes);

    {
        var file = std.Io.Dir.cwd().createFile(io, tmp_path, .{
            .read = false,
            .truncate = true,
            .exclusive = false,
            .permissions = @enumFromInt(0o600),
        }) catch |err| return err;
        errdefer std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};

        try file.writeStreamingAll(io, json_bytes);
        try file.setPermissions(io, @enumFromInt(0o600));
        file.close(io);
    }

    std.Io.Dir.cwd().rename(tmp_path, std.Io.Dir.cwd(), config_path, io) catch |err| {
        std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
        return err;
    };
}

fn resolveConfigDir(
    allocator: std.mem.Allocator,
    env_map: *const std.process.Environ.Map,
) ![]u8 {
    if (env_map.get("XDG_CONFIG_HOME")) |xdg_config_home| {
        if (xdg_config_home.len != 0 and std.fs.path.isAbsolute(xdg_config_home)) {
            return try std.fs.path.join(allocator, &.{ xdg_config_home, "lsh" });
        }
    }

    const home = env_map.get("HOME") orelse return error.HomeNotSet;
    return try std.fs.path.join(allocator, &.{ home, ".config", "lsh" });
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
    if (stat.size > max_bytes) {
        return error.FileTooBig;
    }

    const buffer = try allocator.alloc(u8, @intCast(stat.size));
    errdefer allocator.free(buffer);

    const bytes_read = try file.readPositionalAll(io, buffer, 0);
    return buffer[0..bytes_read];
}
