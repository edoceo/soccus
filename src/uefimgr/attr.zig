//
// EFI Attribute Details
//

const std = @import("std");

const EfiAttr = struct {
    bit: u32,
    name: []const u8,
    description: []const u8,
};

const EfiAttrList = [_]EfiAttr{
    .{
        .bit = 0x01,
        .name = "NON_VOLATILE",
        .description = "Variable persists across reboots",
    },
    .{
        .bit = 0x02,
        .name = "BOOTSERVICE_ACCESS",
        .description = "Accessible during UEFI Boot Services",
    },
    .{
        .bit = 0x04,
        .name = "RUNTIME_ACCESS",
        .description = "Accessible through UEFI Runtime Services",
    },
    .{
        .bit = 0x08,
        .name = "HARDWARE_ERROR_RECORD",
        .description = "Contains a hardware error record",
    },
    .{
        .bit = 0x10,
        .name = "AUTHENTICATED_WRITE_ACCESS",
        .description = "Requires authenticated writes",
    },
    .{
        .bit = 0x20,
        .name = "TIME_BASED_AUTHENTICATED_WRITE_ACCESS",
        .description = "Uses time-based authenticated writes",
    },
    .{
        .bit = 0x40,
        .name = "APPEND_WRITE",
        .description = "New data is appended to the variable",
    },
    .{
        .bit = 0x80,
        .name = "ENHANCED_AUTHENTICATED_ACCESS",
        .description = "Uses enhanced authenticated access",
    },
};

pub fn printAttributes(value: u32) void {
    std.debug.print("Attributes: 0x{x:0>8}\n", .{value});

    for (EfiAttrList) |attr| {
        if (value & attr.bit != 0) {
            std.debug.print(
                "  {s:<40} {s}\n",
                .{ attr.name, attr.description },
            );
        }
    }
}
