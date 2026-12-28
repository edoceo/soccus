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
const config = @import("config.zig");
const chainload = @import("chainload.zig");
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
    if (loaded.path) |p| {
        print("Config: {s}, {d} entries\n", .{ p, loaded.config.entries.len });
    } else {
        print("Config: built-in (no soccus-config.zon found or it had errors)\n", .{});
    }
    pager.line();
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
    test_console,
    test_graphics,
    system_info,
    memory_info,
    list_files,
    firmware_setup,
    reboot,
    power_off,
};

const tools = [_]struct { task: Task, item: menu.Item }{
    .{ .task = .test_console, .item = .{ .label = "Test console", .help = "Step through the text modes" } },
    .{ .task = .test_graphics, .item = .{ .label = "Test graphics", .help = "Step through the GOP modes with a test pattern" } },
    .{ .task = .system_info, .item = .{ .label = "System information", .help = "Config, console, graphics modes, firmware, BootOrder" } },
    .{ .task = .memory_info, .item = .{ .label = "Memory information", .help = "UEFI memory map, totals and E820 view (like meminfo.c32)" } },
    .{ .task = .list_files, .item = .{ .label = "List files", .help = "Files on the partition bootx64 was loaded from" } },
    .{ .task = .firmware_setup, .item = .{ .label = "Firmware setup", .help = "Reboot into the UEFI setup screen" } },
    .{ .task = .reboot, .item = .{ .label = "Reboot" } },
    .{ .task = .power_off, .item = .{ .label = "Power off" } },
};

const tool_items: [tools.len]menu.Item = blk: {
    var items: [tools.len]menu.Item = undefined;
    for (tools, 0..) |t, i| items[i] = t.item;
    break :blk items;
};

/// The main menu's last line when `.tools` is on.
const tools_item: menu.Item = .{ .label = "Tools...", .help = "Tests, system and memory information, firmware setup, reboot" };

/// A main menu line: a boot entry from the config, or the Tools sub-menu.
const Choice = union(enum) {
    entry: *const config.Entry,
    tools,
};

const Menu = struct {
    items: []menu.Item,
    choices: []Choice,
};

/// Config entries, then "Tools..." (if enabled). Allocated once, never freed.
fn buildMenu(cfg: config.Config) !Menu {
    const gpa = uefi.pool_allocator;
    const n = cfg.entries.len + @intFromBool(cfg.tools);
    const items = try gpa.alloc(menu.Item, n);
    const choices = try gpa.alloc(Choice, n);
    for (cfg.entries, 0..) |*e, i| {
        items[i] = .{ .label = e.name, .help = config.describe(gpa, e.*) catch "" };
        choices[i] = .{ .entry = e };
    }
    if (cfg.tools) {
        items[n - 1] = tools_item;
        choices[n - 1] = .tools;
    }
    return .{ .items = items, .choices = choices };
}

/// Boot a config entry. Returns if it failed or the image exited.
fn bootEntry(e: *const config.Entry) void {
    print("Booting {s}\n", .{e.name});
    switch (e.boot) {
        .linux => |l| linux.boot(l) catch |err| print("Boot failed: {t}\n", .{err}),
        .efi => |x| chainload.boot(x) catch |err| print("Boot failed: {t}\n", .{err}),
        .boot_next => |num| power.bootNext(num) catch |err| print("Cannot set BootNext to Boot{X:0>4}: {t}\n", .{ num, err }),
    }
    pause("return to the menu");
}

/// Run a tool. Returns when it is done and the Tools menu should be shown again.
fn runTask(task: Task) void {
    switch (task) {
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

/// The Tools sub-menu. Esc goes back to the main menu.
fn toolsMenu() void {
    var selected: usize = 0;
    while (menu.run("Tools", &tool_items, selected)) |idx| {
        selected = idx;
        runTask(tools[idx].task);
    }
}

/// The configuration in use, for System information.
var loaded: config.Loaded = .{ .config = config.fallback, .path = null };

pub fn main() noreturn {
    console.init();

    // Stop the firmware rebooting us after 5 minutes of waiting at the console.
    if (uefi.system_table.boot_services) |bs| bs.setWatchdogTimer(0, 0, null) catch {};

    loaded = config.load();
    const cfg = loaded.config;
    const m = buildMenu(cfg) catch |err| {
        print("Cannot build the menu: {t}\n", .{err});
        pause("reboot");
        power.reboot();
    };

    var selected: usize = config.defaultIndex(cfg) catch 0;
    while (true) {
        if (menu.run(cfg.title, m.items, selected)) |idx| {
            selected = idx;
            switch (m.choices[idx]) {
                .entry => |e| bootEntry(e),
                .tools => toolsMenu(),
            }
        }
    }
}
