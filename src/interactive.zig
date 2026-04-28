const std = @import("std");

pub fn isStdinTty(io: std.Io) bool {
    const stdin = std.Io.File.stdin();
    return stdin.isTty(io) catch false;
}

/// Print `prompt` to `writer` and read one line from stdin.
/// Returned slice is owned by the caller and trimmed of trailing CR/LF.
pub fn readLine(
    allocator: std.mem.Allocator,
    io: std.Io,
    writer: *std.Io.Writer,
    prompt: []const u8,
) ![]u8 {
    try writer.writeAll(prompt);
    try writer.flush();

    var read_buf: [4096]u8 = undefined;
    var stdin_reader = std.Io.File.stdin().readerStreaming(io, &read_buf);
    const line_or_null = stdin_reader.interface.takeDelimiter('\n') catch |err| switch (err) {
        error.StreamTooLong => return error.LineTooLong,
        else => |e| return e,
    };
    const line = line_or_null orelse return try allocator.dupe(u8, "");

    const trimmed = std.mem.trimEnd(u8, line, "\r\n");
    return try allocator.dupe(u8, trimmed);
}

/// Like `readLine`, but if the user just presses Enter the supplied `default`
/// is returned (duplicated). The prompt is rendered as `<prompt> [<default>]: `.
pub fn readLineWithDefault(
    allocator: std.mem.Allocator,
    io: std.Io,
    writer: *std.Io.Writer,
    label: []const u8,
    default: []const u8,
) ![]u8 {
    const prompt = try std.fmt.allocPrint(allocator, "{s} [{s}]: ", .{ label, default });
    defer allocator.free(prompt);

    const line = try readLine(allocator, io, writer, prompt);
    if (line.len == 0) {
        allocator.free(line);
        return try allocator.dupe(u8, default);
    }
    return line;
}

/// Password input *with* echo. Echo-off via termios is intentionally not done
/// here; pass the password as `--password` on the command line if you want to
/// avoid having it appear on screen.
pub fn readPassword(
    allocator: std.mem.Allocator,
    io: std.Io,
    writer: *std.Io.Writer,
    label: []const u8,
) ![]u8 {
    const prompt = try std.fmt.allocPrint(allocator, "{s} (input is visible): ", .{label});
    defer allocator.free(prompt);

    return readLine(allocator, io, writer, prompt);
}
