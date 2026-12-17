// SQLite storage conventions. Unix values use UTC and ignore leap seconds.
pub const Blob = struct { bytes: []const u8 };
pub const Uuid = [16]u8;
pub const Date = struct { days_since_epoch: i32 };
pub const Timestamp = struct { unix_micros: i64 };
