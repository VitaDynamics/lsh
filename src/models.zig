pub const Entry = struct {
    name: []const u8,
    host: []const u8,
    port: u16 = 22,
    user: []const u8,
    password: []const u8,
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
            if (entry.name.len == 0 or entry.host.len == 0 or entry.user.len == 0 or entry.password.len == 0) {
                return error.InvalidConfig;
            }

            if (entry.port == 0) {
                return error.InvalidConfig;
            }
        }
    }
};
