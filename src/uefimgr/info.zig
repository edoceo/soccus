//
// Information about the UEFI Variable
//
// EfiVar.name is the Variable Name
// EfiVar.guid is the Variable (vendor) GUID
//

const std = @import("std");
const data = @import("data.zig");

pub const EfiGuid = struct {
    data1: u32,
    data2: u16,
    data3: u16,
    data4: [8]u8,

    pub const zero: EfiGuid = .{ .data1 = 0, .data2 = 0, .data3 = 0, .data4 = @splat(0) };

    /// Parse "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"
    pub fn parse(text: []const u8) !EfiGuid {
        if (text.len != 36)
            return error.InvalidGuid;

        if (text[8] != '-' or
            text[13] != '-' or
            text[18] != '-' or
            text[23] != '-')
        {
            return error.InvalidGuid;
        }

        return .{
            .data1 = try parseHex(u32, text[0..8]),
            .data2 = try parseHex(u16, text[9..13]),
            .data3 = try parseHex(u16, text[14..18]),
            .data4 = .{
                try parseHex(u8, text[19..21]),
                try parseHex(u8, text[21..23]),
                try parseHex(u8, text[24..26]),
                try parseHex(u8, text[26..28]),
                try parseHex(u8, text[28..30]),
                try parseHex(u8, text[30..32]),
                try parseHex(u8, text[32..34]),
                try parseHex(u8, text[34..36]),
            },
        };
    }

    /// Decode the 16-byte binary (mixed-endian) EFI_GUID layout.
    pub fn fromBytes(b: *const [16]u8) EfiGuid {
        return .{
            .data1 = std.mem.readInt(u32, b[0..4], .little),
            .data2 = std.mem.readInt(u16, b[4..6], .little),
            .data3 = std.mem.readInt(u16, b[6..8], .little),
            .data4 = b[8..16].*,
        };
    }

    fn parseHex(comptime T: type, text: []const u8) !T {
        return std.fmt.parseInt(T, text, 16);
    }

    pub fn eql(a: EfiGuid, b: EfiGuid) bool {
        return a.data1 == b.data1 and a.data2 == b.data2 and a.data3 == b.data3 and
            std.mem.eql(u8, &a.data4, &b.data4);
    }

    /// Look up a friendly name for this GUID, if it is well-known.
    pub fn known(self: EfiGuid) ?data.KnownGuid {
        var buf: [36]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "{f}", .{self}) catch return null;
        for (data.known_guids) |k| {
            if (std.ascii.eqlIgnoreCase(k.guid, text)) return k;
        }
        return null;
    }

    /// Use with "{f}"
    pub fn format(self: EfiGuid, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{x:0>8}-{x:0>4}-{x:0>4}-{x}-{x}", .{
            self.data1,
            self.data2,
            self.data3,
            self.data4[0..2].*,
            self.data4[2..8].*,
        });
    }
};

pub const EfiVar = struct {
    name: []const u8,
    guid: EfiGuid,
};

/// Parse an efivarfs file name: "<Name>-<GUID>"
pub fn parseEfiVarFilename(filename: []const u8) !EfiVar {
    // GUID is always 36 characters:
    // xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx
    if (filename.len < 38) {
        return .{ .name = filename, .guid = .zero };
    }

    const guid_start = filename.len - 36;

    // There must be a '-' between name and GUID.
    if (filename[guid_start - 1] != '-') {
        return .{ .name = filename, .guid = .zero };
    }

    return .{
        .name = filename[0 .. guid_start - 1],
        .guid = try EfiGuid.parse(filename[guid_start..]),
    };
}

test parseEfiVarFilename {
    const v = try parseEfiVarFilename("BootOrder-8be4df61-93ca-11d2-aa0d-00e098032b8c");
    try std.testing.expectEqualStrings("BootOrder", v.name);
    try std.testing.expectEqual(@as(u32, 0x8be4df61), v.guid.data1);

    var buf: [36]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "{f}", .{v.guid});
    try std.testing.expectEqualStrings("8be4df61-93ca-11d2-aa0d-00e098032b8c", text);
    try std.testing.expectEqualStrings("global", v.guid.known().?.name);
}
