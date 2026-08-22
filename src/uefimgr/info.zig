//
// Information about th UEFI Thing
//
// Info.name is the Variable Name
// Info.guid is the Variable GUID
//

const std = @import("std");

const guid_zero = "00000000-0000-0000-0000-000000000000";

const EfiGuid = struct {
    data1: u32,
    data2: u16,
    data3: u16,
    data4: [8]u8,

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

    fn parseHex(comptime T: type, text: []const u8) !T {
        return std.fmt.parseInt(T, text, 16);
    }

    fn print() void {
        std.debug.print("{:8}-\n", .{.data1});
    }
};

const EfiVar = struct {
    name: []const u8,
    guid: EfiGuid, // []const u8,
};

// Parse the File Name and GUID
pub fn parseEfiVarFilename(filename: []const u8) EfiVar {
    // GUID is always 36 characters:
    // xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx
    if (filename.len < 38) {
        return .{
            .name = filename,
            .guid = try EfiGuid.parse(guid_zero),
        };
    }

    const guid_start = filename.len - 36;

    // There must be a '-' between name and GUID.
    if (filename[guid_start - 1] != '-') {
        return .{
            .name = filename,
            .guid = try EfiGuid.parse(guid_zero),
        };
    }

    return .{
        .name = filename[0 .. guid_start - 1],
        .guid = try EfiGuid.parse(filename[guid_start..]),
    };
}
