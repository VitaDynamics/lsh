const std = @import("std");
const models = @import("models.zig");

pub fn connect(
    allocator: std.mem.Allocator,
    io: std.Io,
    env_map: *const std.process.Environ.Map,
    entry: models.Entry,
) !void {
    const has_password = if (entry.password) |pw| pw.len != 0 else false;

    if (has_password) {
        try ensureCommandAvailable(allocator, io, env_map, "sshpass");
    }
    try ensureCommandAvailable(allocator, io, env_map, "ssh");

    const target = try std.fmt.allocPrint(allocator, "{s}@{s}", .{ entry.user, entry.host });
    defer allocator.free(target);

    const port_text = try std.fmt.allocPrint(allocator, "{d}", .{entry.port});
    defer allocator.free(port_text);

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);

    if (has_password) {
        try argv.append(allocator, "sshpass");
        try argv.append(allocator, "-p");
        try argv.append(allocator, entry.password.?);
    }
    try argv.append(allocator, "ssh");
    try argv.append(allocator, "-p");
    try argv.append(allocator, port_text);

    for (entry.extra_args) |arg| {
        try argv.append(allocator, arg);
    }

    try argv.append(allocator, target);

    var child = std.process.spawn(io, .{
        .argv = argv.items,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch |err| switch (err) {
        error.FileNotFound => return if (has_password) error.SshpassNotFound else error.SshNotFound,
        else => return err,
    };

    const term = try child.wait(io);
    switch (term) {
        .exited => |code| {
            if (code != 0) {
                return error.ConnectionFailed;
            }
        },
        else => return error.ConnectionFailed,
    }
}

fn ensureCommandAvailable(
    allocator: std.mem.Allocator,
    io: std.Io,
    env_map: *const std.process.Environ.Map,
    name: []const u8,
) !void {
    if (try commandExists(allocator, io, env_map, name)) {
        return;
    }

    if (std.mem.eql(u8, name, "sshpass")) {
        return error.SshpassNotFound;
    }

    return error.SshNotFound;
}

fn commandExists(
    allocator: std.mem.Allocator,
    io: std.Io,
    env_map: *const std.process.Environ.Map,
    name: []const u8,
) !bool {
    const path_value = env_map.get("PATH") orelse return false;

    var path_iter = std.mem.splitScalar(u8, path_value, ':');
    while (path_iter.next()) |dir| {
        if (dir.len == 0) {
            continue;
        }

        const candidate = try std.fs.path.join(allocator, &.{ dir, name });
        defer allocator.free(candidate);

        var file = std.Io.Dir.cwd().openFile(io, candidate, .{ .allow_directory = false }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.AccessDenied, error.IsDir => continue,
            else => continue,
        };
        defer file.close(io);

        const stat = file.stat(io) catch continue;
        if (stat.kind != .file) {
            continue;
        }

        if (!std.Io.File.Permissions.has_executable_bit) {
            return true;
        }

        if (stat.permissions.toMode() & 0o111 != 0) {
            return true;
        }
    }

    return false;
}
