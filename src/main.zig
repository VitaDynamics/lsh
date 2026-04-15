const std = @import("std");
const cli = @import("cli.zig");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    cli.run(init.gpa, init.io, init.environ_map, args) catch |err| {
        if (err != cli.UserMessagePrinted.UserMessagePrinted) {
            var stderr_buffer: [1024]u8 = undefined;
            var stderr_writer = std.Io.File.stderr().writer(init.io, &stderr_buffer);
            stderr_writer.interface.print("error: {s}\n", .{@errorName(err)}) catch {};
            stderr_writer.interface.flush() catch {};
        }

        std.process.exit(1);
    };
}
