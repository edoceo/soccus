//
// EFI Attribute Details
//

const std = @import("std");

const EfiAttr = struct {
    bit: u32,
    short: []const u8,
    name: []const u8,
    description: []const u8,
};

const EfiAttrList = [_]EfiAttr{
    .{
        .bit = 0x01,
        .short = "NV",
        .name = "NON_VOLATILE",
        .description = "Variable persists across reboots",
    },
    .{
        .bit = 0x02,
        .short = "BS",
        .name = "BOOTSERVICE_ACCESS",
        .description = "Accessible during UEFI Boot Services",
    },
    .{
        .bit = 0x04,
        .short = "RT",
        .name = "RUNTIME_ACCESS",
        .description = "Accessible through UEFI Runtime Services",
    },
    .{
        .bit = 0x08,
        .short = "HR",
        .name = "HARDWARE_ERROR_RECORD",
        .description = "Contains a hardware error record",
    },
    .{
        .bit = 0x10,
        .short = "AW",
        .name = "AUTHENTICATED_WRITE_ACCESS",
        .description = "Requires authenticated writes",
    },
    .{
        .bit = 0x20,
        .short = "AT",
        .name = "TIME_BASED_AUTHENTICATED_WRITE_ACCESS",
        .description = "Uses time-based authenticated writes",
    },
    .{
        .bit = 0x40,
        .short = "AP",
        .name = "APPEND_WRITE",
        .description = "New data is appended to the variable",
    },
    .{
        .bit = 0x80,
        .short = "EA",
        .name = "ENHANCED_AUTHENTICATED_ACCESS",
        .description = "Uses enhanced authenticated access",
    },
};

/// One line: "0x00000007  NV BS RT"
pub fn writeShort(w: *std.Io.Writer, value: u32) std.Io.Writer.Error!void {
    try w.print("0x{x:0>8} ", .{value});
    for (EfiAttrList) |attr| {
        if (value & attr.bit != 0) try w.print(" {s}", .{attr.short});
    }
}

/// Just the short codes, e.g. "NV,BS,RT" ("-" when none are set).
pub fn writeCodes(w: *std.Io.Writer, value: u32) std.Io.Writer.Error!void {
    var first = true;
    for (EfiAttrList) |attr| {
        if (value & attr.bit != 0) {
            if (!first) try w.writeByte(',');
            try w.writeAll(attr.short);
            first = false;
        }
    }
    if (first) try w.writeByte('-');
}

/// One line per set attribute, with its description.
pub fn writeLong(w: *std.Io.Writer, value: u32, indent: []const u8) std.Io.Writer.Error!void {
    for (EfiAttrList) |attr| {
        if (value & attr.bit != 0) {
            try w.print("{s}{s:<2} {s:<38} {s}\n", .{ indent, attr.short, attr.name, attr.description });
        }
    }
}
