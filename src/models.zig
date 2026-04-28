const std = @import("std");

pub const Entry = struct {
    name: []const u8,
    host: []const u8,
    port: u16 = 22,
    user: []const u8,
    password: ?[]const u8 = null,
    extra_args: []const []const u8 = &.{},
};

pub const ConfigFile = struct {
    version: u8 = 1,
    entries: []Entry = &.{},

    pub fn validate(self: ConfigFile) !void {
        if (self.version != 1) {
            return error.UnsupportedConfigVersion;
        }

        for (self.entries) |entry| {
            if (entry.name.len == 0 or entry.host.len == 0 or entry.user.len == 0) {
                return error.InvalidConfig;
            }

            if (entry.port == 0) {
                return error.InvalidConfig;
            }

            if (entry.password) |pw| {
                if (pw.len == 0) {
                    return error.InvalidConfig;
                }
            }
        }

        // Reject duplicate names so `lsh <name>` and `lsh remove <name>` are unambiguous.
        var i: usize = 0;
        while (i < self.entries.len) : (i += 1) {
            var j: usize = i + 1;
            while (j < self.entries.len) : (j += 1) {
                if (std.mem.eql(u8, self.entries[i].name, self.entries[j].name)) {
                    return error.DuplicateEntryName;
                }
            }
        }
    }
};
