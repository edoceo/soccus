//
// Read and Write the UEFI Varabiles
//

const std = @import("std");

const EFI_VARS = "/sys/firmware/efi/efivars";

const EfiVar = struct {
    name: []const u8,
    guid: []const u8,
};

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

fn timestamp(io: std.Io, created_at: std.Io.Timestamp) void {
    const updated_at = std.Io.Timestamp.now(io, .real);
    const elapsed_ns = updated_at.nanoseconds - created_at.nanoseconds; // .durationFrom(created_at);
    // const elapsed_us = @divTrunc(elapsed_ns, 1_000);  // Micro Seconds
    const elapsed_ms = @divTrunc(elapsed_ns, 1_000_000); // Milli Seconds
    std.debug.print("[{:5} ms] ", .{elapsed_ms});
}

// Parse the File Name and GUID
fn parseEfiVarFilename(filename: []const u8) EfiVar {
    // GUID is always 36 characters:
    // xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx
    if (filename.len < 38) {
        return .{
            .name = filename,
            .guid = "",
        };
    }

    const guid_start = filename.len - 36;

    // There must be a '-' between name and GUID.
    if (filename[guid_start - 1] != '-') {
        return .{
            .name = filename,
            .guid = "",
        };
    }

    return .{
        .name = filename[0 .. guid_start - 1],
        .guid = filename[guid_start..],
    };
}

pub fn main(init: std.process.Init) !void {

    // Basic Stuff
    const io = init.io;
    const allocator = init.gpa;

    const main_init_time = std.Io.Timestamp.now(io, .real);

    var dir = try std.Io.Dir.openDirAbsolute(
        io,
        "/sys/firmware/efi/efivars",
        .{ .iterate = true },
    );
    defer dir.close(io);

    // List Holder
    var list: std.ArrayList([]u8) = .empty;
    defer {
        for (list.items) |item| allocator.free(item);
        list.deinit(allocator);
    }

    var iter = dir.iterate();

    while (try iter.next(io)) |entry| {
        if (entry.kind != .file) {
            std.debug.print("Not File: {s}\n", .{entry.name});
            continue;
        }

        const copy = try allocator.dupe(u8, entry.name);
        try list.append(allocator, copy);
    }

    // Sort
    std.mem.sort([]u8, list.items, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);

    for (list.items) |file_name| {
        timestamp(init.io, main_init_time);
        // std.debug.print("VAR {s}", .{file_name});

        const efi_info = parseEfiVarFilename(file_name);
        // std.debug.print("{s} {s}", .{ efi_info.guid, efi_info.name });
        std.debug.print("{s}", .{efi_info.name});

        var file = try dir.openFile(io, file_name, .{});
        defer file.close(io);

        const stat = try file.stat(io);
        // if (stat.size < 4) {
        //     std.debug.print("\n!! Invalid variable: only {} bytes\n", .{stat.size});
        //     continue;
        // }
        std.debug.print(" {}\n", .{stat.size});

        var reader = file.reader(io, &.{});

        const data = try reader.interface.allocRemaining(
            allocator,
            .limited(64 * 1024),
        );
        defer allocator.free(data);

        const attributes = std.mem.readInt(
            u32,
            data[0..4],
            .little,
        );

        std.debug.print("      attr: 0x{x:0>8}\n", .{attributes});
        // std.debug.print("  Data size: {}\n", .{data.len - 4});
        // std.debug.print("  Data: ", .{});

        // for (data[4..]) |byte| {
        //     std.debug.print("{x:0>2} ", .{byte});
        // }
    }
}
