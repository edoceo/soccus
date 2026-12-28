//
// UEFI Bootloader
//
// Built for x86_64-uefi; std's start code (EfiMain) fills in
// `uefi.handle` and `uefi.system_table` before calling `main`.
//

const std = @import("std");
const uefi = std.os.uefi;
const L = std.unicode.utf8ToUtf16LeStringLiteral;

const console = @import("console.zig");
const graphics = @import("graphics.zig");
const files = @import("files.zig");
const menu = @import("menu.zig");
const power = @import("power.zig");
const linux = @import("linux.zig");
const memory = @import("memory.zig");
const print = console.print;

fn pause(comptime what: []const u8) void {
    print("\nPress any key to " ++ what ++ "...\n", .{});
    _ = console.waitForKey();
}

fn showBootOrder(pager: *console.Pager) void {
    defer pager.line();
    var data_buffer: [256]u8 align(2) = undefined;
    const rs = uefi.system_table.runtime_services;

    if (rs.getVariable(L("BootOrder"), &uefi.tables.global_variable, &data_buffer)) |result| {
        if (result) |found| {
            const data, const attrs = found;
            print("BootOrder ({d} bytes, attr 0x{x:0>8}):", .{ data.len, @as(u32, @bitCast(attrs)) });
            var i: usize = 0;
            while (i + 2 <= data.len) : (i += 2) {
                const num = std.mem.readInt(u16, data[i..][0..2], .little);
                print(" Boot{X:0>4}", .{num});
            }
            print("\n", .{});
        } else {
            print("BootOrder: not found\n", .{});
        }
    } else |err| {
        print("BootOrder: read failed: {t}\n", .{err});
    }
}

/// All output goes through one pager so nothing scrolls off the screen.
fn showSystemInfo() void {
    var pager: console.Pager = .init();
    console.puts16(L("Firmware: "));
    console.puts16(uefi.system_table.firmware_vendor);
    print(" rev 0x{x:0>8}\n", .{uefi.system_table.firmware_revision});
    pager.line();
    showBootOrder(&pager);
    if (pager.stopped) return;
    print("Boot to firmware setup: {s}\n", .{if (power.firmwareSetupSupported()) "supported" else "not supported"});
    pager.line();
    if (pager.stopped) return;
    console.reportText(&pager);
    if (pager.stopped) return;
    graphics.report(&pager);
    if (pager.stopped) return;
    print("Graphics modes (* = current):\n", .{});
    pager.line();
    if (pager.stopped) return;
    graphics.listModes(&pager);
}

const Task = enum {
    boot_linux,
    test_console,
    test_graphics,
    system_info,
    memory_info,
    list_files,
    firmware_setup,
    reboot,
    power_off,
};

const tasks = [_]struct { task: Task, item: menu.Item }{
    .{ .task = .boot_linux, .item = .{ .label = "Boot " ++ linux.default_entry.name, .help = "Kernel " ++ linux.default_entry.kernel } },
    .{ .task = .test_console, .item = .{ .label = "Test console", .help = "Step through the text modes" } },
    .{ .task = .test_graphics, .item = .{ .label = "Test graphics", .help = "Step through the GOP modes with a test pattern" } },
    .{ .task = .system_info, .item = .{ .label = "System information", .help = "Console, graphics modes, firmware, BootOrder" } },
    .{ .task = .memory_info, .item = .{ .label = "Memory information", .help = "UEFI memory map, totals and E820 view (like meminfo.c32)" } },
    .{ .task = .list_files, .item = .{ .label = "List files", .help = "Files on the partition bootx64 was loaded from" } },
    .{ .task = .firmware_setup, .item = .{ .label = "Firmware setup", .help = "Reboot into the UEFI setup screen" } },
    .{ .task = .reboot, .item = .{ .label = "Reboot" } },
    .{ .task = .power_off, .item = .{ .label = "Power off" } },
};

const menu_items: [tasks.len]menu.Item = blk: {
    var items: [tasks.len]menu.Item = undefined;
    for (tasks, 0..) |t, i| items[i] = t.item;
    break :blk items;
};

/// Run a task. Returns when the task is done and the menu should be shown again.
fn runTask(task: Task) void {
    switch (task) {
        .boot_linux => linux.boot(linux.default_entry) catch |err| {
            print("Boot failed: {t}\n", .{err});
        },
        .test_console => {
            console.cycleTextModes();
            return; // already paused between modes
        },
        .test_graphics => {
            graphics.cycleModes();
            return;
        },
        .system_info => showSystemInfo(),
        .memory_info => memory.show(),
        .list_files => files.listBootVolume(),
        .firmware_setup => power.firmwareSetup() catch |err| {
            print("Cannot reboot to firmware setup: {t}\n", .{err});
        },
        .reboot => power.reboot(),
        .power_off => power.powerOff(),
    }
    pause("return to the menu");
}

pub fn main() noreturn {
    console.init();

    // Stop the firmware rebooting us after 5 minutes of waiting at the console.
    if (uefi.system_table.boot_services) |bs| bs.setWatchdogTimer(0, 0, null) catch {};

    var selected: usize = 0;
    while (true) {
        if (menu.run("bootx64", &menu_items, selected)) |idx| {
            selected = idx;
            runTask(tasks[idx].task);
        }
    }
}
