//
// Read and Write the UEFI Varabiles
//

const std = @import("std");
const efi_attr = @import("attr.zig");
const efi_info = @import("info.zig");

const EFI_VARS = "/sys/firmware/efi/efivars";

fn timestamp(io: std.Io, created_at: std.Io.Timestamp) void {
    const updated_at = std.Io.Timestamp.now(io, .real);
    const elapsed_ns = updated_at.nanoseconds - created_at.nanoseconds; // .durationFrom(created_at);
    // const elapsed_us = @divTrunc(elapsed_ns, 1_000);  // Micro Seconds
    const elapsed_ms = @divTrunc(elapsed_ns, 1_000_000); // Milli Seconds
    std.debug.print("[{:5} ms] ", .{elapsed_ms});
}

pub fn main(init: std.process.Init) !void {

    // Basic Stuff
    const io = init.io;
    const allocator = init.gpa;

    const main_init_time = std.Io.Timestamp.now(io, .real);

    var dir = try std.Io.Dir.openDirAbsolute(
        io,
        EFI_VARS,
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

        const info = efi_info.parseEfiVarFilename(file_name);
        // std.debug.print("{s} {s}", .{ efi_info.guid, efi_info.name });
        std.debug.print("{s}", .{info.name});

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

        const attr = std.mem.readInt(
            u32,
            data[0..4],
            .little,
        );

        // std.debug.print("      attr: 0x{x:0>8}\n", .{attr});
        efi_attr.printAttributes(attr);
        // std.debug.print("  Data size: {}\n", .{data.len - 4});
        // std.debug.print("  Data: ", .{});

        // for (data[4..]) |byte| {
        //     std.debug.print("{x:0>2} ", .{byte});
        // }
    }
}
