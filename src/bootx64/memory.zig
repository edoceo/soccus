//
// Memory information, the UEFI counterpart of SYSLINUX's meminfo.c32.
//
// meminfo.c32 shows the BIOS INT 15h E820 map and the E801/88 sizes. Under
// UEFI the source is BootServices.GetMemoryMap(). This shows three views:
//   1. a summary: totals by type, plus usable memory below 1 MiB, below 4 GiB and above,
//   2. the raw UEFI memory map: one line per descriptor, with attributes,
//   3. an E820-style map: UEFI types converted the way the Linux EFI stub does
//      (arch/x86/boot/compressed / libstub setup_e820), with neighbours merged.
//      This is roughly what the kernel will print as "BIOS-e820".
//
// The map is a snapshot. Every allocation (including our own) can change it.
//

const std = @import("std");
const uefi = std.os.uefi;
const console = @import("console.zig");
const print = console.print;

const MemoryType = uefi.tables.MemoryType;
const MemoryDescriptor = uefi.tables.MemoryDescriptor;
const MemoryMapSlice = uefi.tables.MemoryMapSlice;

const page_size: u64 = 4096;
const one_mib: u64 = 1 << 20;
const four_gib: u64 = 1 << 32;

/// Get the memory map into pool memory. The caller frees `buffer`.
const Map = struct {
    slice: MemoryMapSlice,
    buffer: []align(@alignOf(MemoryDescriptor)) u8,

    fn get(bs: *uefi.tables.BootServices) !Map {
        // Allocating the buffer can itself add descriptors, so leave room and retry.
        var attempts: usize = 0;
        while (attempts < 4) : (attempts += 1) {
            const info = try bs.getMemoryMapInfo();
            const size = (info.len + 16) * info.descriptor_size;
            const buffer = try bs.allocatePool(.loader_data, size);
            if (bs.getMemoryMap(buffer)) |slice| {
                return .{ .slice = slice, .buffer = buffer };
            } else |err| {
                bs.freePool(buffer.ptr) catch {};
                if (err != error.BufferTooSmall) return err;
            }
        }
        return error.BufferTooSmall;
    }

    fn free(self: Map, bs: *uefi.tables.BootServices) void {
        bs.freePool(self.buffer.ptr) catch {};
    }
};

// ---------------------------------------------------------------------------
// Type names and classification
// ---------------------------------------------------------------------------

fn typeIndex(t: MemoryType) ?usize {
    const v = @intFromEnum(t);
    return if (v < type_names.len) v else null;
}

/// Short names, indexed by the UEFI memory type value (0..16).
const type_names = [_][]const u8{
    "Reserved", // 0  EfiReservedMemoryType
    "LdrCode", //  1  EfiLoaderCode
    "LdrData", //  2  EfiLoaderData
    "BSCode", //   3  EfiBootServicesCode
    "BSData", //   4  EfiBootServicesData
    "RTCode", //   5  EfiRuntimeServicesCode
    "RTData", //   6  EfiRuntimeServicesData
    "Conv", //     7  EfiConventionalMemory
    "Unusable", // 8  EfiUnusableMemory
    "ACPIRecl", // 9  EfiACPIReclaimMemory
    "ACPINVS", // 10  EfiACPIMemoryNVS
    "MMIO", //    11  EfiMemoryMappedIO
    "MMIOPort", //12  EfiMemoryMappedIOPortSpace
    "PalCode", // 13  EfiPalCode
    "Persist", // 14  EfiPersistentMemory
    "Unaccept", //15  EfiUnacceptedMemoryType
};

fn typeName(t: MemoryType) []const u8 {
    if (typeIndex(t)) |i| return type_names[i];
    const v = @intFromEnum(t);
    if (v >= 0x80000000) return "OSVendor";
    if (v >= 0x70000000) return "OEM";
    return "Invalid";
}

/// E820 types as used by Linux.
const E820 = enum(u32) {
    ram = 1,
    reserved = 2,
    acpi = 3,
    nvs = 4,
    unusable = 5,
    pmem = 7,

    fn name(self: E820) []const u8 {
        return switch (self) {
            .ram => "usable",
            .reserved => "reserved",
            .acpi => "ACPI data",
            .nvs => "ACPI NVS",
            .unusable => "unusable",
            .pmem => "persistent",
        };
    }
};

/// UEFI type -> E820 type, following the Linux x86 EFI stub. Boot-services
/// and loader memory become usable RAM once ExitBootServices is called.
fn toE820(d: *const MemoryDescriptor) E820 {
    return switch (@intFromEnum(d.type)) {
        1, 2, 3, 4, 7, 15 => if (d.attribute.sp) .reserved else .ram, // SP = "specific purpose" (soft reserved)
        8 => .unusable,
        9 => .acpi,
        10 => .nvs,
        14 => .pmem,
        else => .reserved, // reserved, runtime code/data, MMIO, MMIO port, PAL code, OEM/OS vendor
    };
}

/// Does this type count as installed RAM (as opposed to MMIO address space)?
fn isRam(t: MemoryType) bool {
    return switch (@intFromEnum(t)) {
        0...10, 14, 15 => true,
        else => false,
    };
}

// ---------------------------------------------------------------------------
// Formatting
// ---------------------------------------------------------------------------

/// "640 KiB", "15.5 MiB", "7.8 GiB": at most 10 characters.
fn fmtSize(buf: []u8, bytes: u64) []const u8 {
    const units = [_][]const u8{ "B", "KiB", "MiB", "GiB", "TiB" };
    var unit: usize = 0;
    var whole = bytes;
    var rem: u64 = 0;
    while (whole >= 1024 and unit + 1 < units.len) : (unit += 1) {
        rem = whole % 1024;
        whole /= 1024;
    }
    if (whole >= 100 or unit == 0) return std.fmt.bufPrint(buf, "{d} {s}", .{ whole, units[unit] }) catch "?";
    const tenth = rem * 10 / 1024;
    return std.fmt.bufPrint(buf, "{d}.{d} {s}", .{ whole, tenth, units[unit] }) catch "?";
}

/// Short attribute list: cacheability, then RT (runtime), XP, RO, WP, RP, NV, SP.
fn fmtAttr(buf: []u8, d: *const MemoryDescriptor) []const u8 {
    const a = d.attribute;
    var w: std.Io.Writer = .fixed(buf);
    const flags = [_]struct { on: bool, s: []const u8 }{
        .{ .on = a.uc, .s = "UC" },
        .{ .on = a.wc, .s = "WC" },
        .{ .on = a.wt, .s = "WT" },
        .{ .on = a.wb, .s = "WB" },
        .{ .on = a.memory_runtime, .s = "RT" },
        .{ .on = a.xp, .s = "XP" },
        .{ .on = a.ro, .s = "RO" },
        .{ .on = a.wp, .s = "WP" },
        .{ .on = a.rp, .s = "RP" },
        .{ .on = a.nv, .s = "NV" },
        .{ .on = a.sp, .s = "SP" },
    };
    for (flags) |f| {
        if (!f.on) continue;
        if (w.end > 0) w.writeByte(' ') catch break;
        w.writeAll(f.s) catch break;
    }
    return w.buffered();
}

// ---------------------------------------------------------------------------
// Views
// ---------------------------------------------------------------------------

/// Bytes of [start, end) that fall inside [lo, hi).
fn overlap(start: u64, end: u64, lo: u64, hi: u64) u64 {
    const s = @max(start, lo);
    const e = @min(end, hi);
    return if (e > s) e - s else 0;
}

fn showSummary(map: Map, pager: *console.Pager) void {
    var by_type: [type_names.len]u64 = @splat(0);
    var other: u64 = 0;
    var installed: u64 = 0;
    var os_usable: u64 = 0;
    var low_usable: u64 = 0; // < 1 MiB  (meminfo: "DOS RAM")
    var below_4g_usable: u64 = 0; //      (meminfo: "Lowmem")
    var above_4g_usable: u64 = 0; //      (meminfo: "Highmem")
    var highest_ram: u64 = 0;

    var it = map.slice.iterator();
    while (it.next()) |d| {
        const bytes = d.number_of_pages * page_size;
        const start = d.physical_start;
        const end = start + bytes;
        if (typeIndex(d.type)) |i| by_type[i] += bytes else other += bytes;
        if (isRam(d.type)) {
            installed += bytes;
            highest_ram = @max(highest_ram, end);
        }
        if (toE820(d) == .ram) {
            os_usable += bytes;
            low_usable += overlap(start, end, 0, one_mib);
            below_4g_usable += overlap(start, end, 0, four_gib);
            above_4g_usable += overlap(start, end, four_gib, std.math.maxInt(u64));
        }
    }

    var b1: [16]u8 = undefined;
    const info = map.slice.info;
    print("UEFI memory map: {d} descriptors, {d} bytes each, version {d}\n", .{ info.len, info.descriptor_size, info.descriptor_version });
    pager.line();
    print("\n", .{});
    pager.line();

    const rows = [_]struct { label: []const u8, bytes: u64 }{
        .{ .label = "RAM in the map (excl. MMIO)", .bytes = installed },
        .{ .label = "Usable by the OS (after ExitBootServices)", .bytes = os_usable },
        .{ .label = "  below 1 MiB   (meminfo: DOS RAM)", .bytes = low_usable },
        .{ .label = "  below 4 GiB   (meminfo: Lowmem)", .bytes = below_4g_usable },
        .{ .label = "  above 4 GiB   (meminfo: Highmem)", .bytes = above_4g_usable },
        .{ .label = "Free right now (Conventional)", .bytes = by_type[7] },
    };
    for (rows) |r| {
        if (pager.stopped) return;
        print("{s:<44}{s:>10}\n", .{ r.label, fmtSize(&b1, r.bytes) });
        pager.line();
    }
    print("{s:<44}0x{x}\n", .{ "Top of RAM (end address)", highest_ram });
    pager.line();

    print("\nBy UEFI type:\n", .{});
    pager.line();
    pager.line();
    for (by_type, 0..) |bytes, i| {
        if (bytes == 0) continue;
        if (pager.stopped) return;
        print("  {s:<10}{s:>10}\n", .{ type_names[i], fmtSize(&b1, bytes) });
        pager.line();
    }
    if (other != 0) {
        print("  {s:<10}{s:>10}\n", .{ "OEM/other", fmtSize(&b1, other) });
        pager.line();
    }
}

fn showRaw(map: Map, pager: *console.Pager) void {
    var b1: [16]u8 = undefined;
    var b2: [48]u8 = undefined;
    print("  # Type     Start         End (excl.)        Size  Attributes\n", .{});
    pager.line();
    var it = map.slice.iterator();
    var i: usize = 0;
    while (it.next()) |d| : (i += 1) {
        if (pager.stopped) return;
        const end = d.physical_start + d.number_of_pages * page_size;
        print("{d:>3} {s:<8} {x:0>12}  {x:0>12} {s:>10}  {s}\n", .{
            i, typeName(d.type), d.physical_start, end,
            fmtSize(&b1, d.number_of_pages * page_size), fmtAttr(&b2, d),
        });
        pager.line();
    }
}

fn showE820(map: Map, pager: *console.Pager) void {
    // UEFI maps are normally sorted by address, but the spec doesn't promise it.
    // Sort descriptor indices by start address (insertion sort; maps are small).
    var order: [512]u16 = undefined;
    const n = @min(map.slice.info.len, order.len);
    for (0..n) |i| order[i] = @intCast(i);
    for (1..n) |i| {
        const key = order[i];
        const key_start = map.slice.getUnchecked(key).physical_start;
        var j = i;
        while (j > 0 and map.slice.getUnchecked(order[j - 1]).physical_start > key_start) : (j -= 1) {
            order[j] = order[j - 1];
        }
        order[j] = key;
    }
    if (map.slice.info.len > order.len) {
        print("(only the first {d} descriptors are shown)\n", .{order.len});
        pager.line();
    }

    var b1: [16]u8 = undefined;
    print("E820-style map (as the Linux EFI stub converts it):\n", .{});
    pager.line();

    var cur_start: u64 = 0;
    var cur_end: u64 = 0;
    var cur_type: ?E820 = null;
    for (order[0..n]) |idx| {
        const d = map.slice.getUnchecked(idx);
        const start = d.physical_start;
        const end = start + d.number_of_pages * page_size;
        const t = toE820(d);
        if (cur_type == t and start == cur_end) {
            cur_end = end; // merge contiguous, same type
            continue;
        }
        if (cur_type) |ct| {
            if (pager.stopped) return;
            print("  [mem 0x{x:0>16}-0x{x:0>16}] {s:<11}{s:>10}\n", .{ cur_start, cur_end - 1, ct.name(), fmtSize(&b1, cur_end - cur_start) });
            pager.line();
        }
        cur_start = start;
        cur_end = end;
        cur_type = t;
    }
    if (cur_type) |ct| {
        if (pager.stopped) return;
        print("  [mem 0x{x:0>16}-0x{x:0>16}] {s:<11}{s:>10}\n", .{ cur_start, cur_end - 1, ct.name(), fmtSize(&b1, cur_end - cur_start) });
        pager.line();
    }
}

fn section(title: []const u8) void {
    console.clear();
    console.setAttribute(console.title);
    console.printPadded(title, console.columns() - 1);
    console.setAttribute(console.normal);
    print("\n", .{});
}

fn nextSection() bool {
    print("\n-- any key: next page, Esc: back to menu --", .{});
    const key = console.waitForKey();
    if (key) |k| return k.scan_code != console.scan_esc;
    return true;
}

/// Show the three views, a page at a time. Esc returns early.
pub fn show() void {
    const bs = uefi.system_table.boot_services orelse {
        print("No boot services\n", .{});
        return;
    };
    const map = Map.get(bs) catch |err| {
        print("GetMemoryMap failed: {t}\n", .{err});
        return;
    };
    defer map.free(bs);

    const views = [_]struct { title: []const u8, f: *const fn (Map, *console.Pager) void }{
        .{ .title = " Memory: summary", .f = showSummary },
        .{ .title = " Memory: UEFI memory map", .f = showRaw },
        .{ .title = " Memory: E820-style map", .f = showE820 },
    };
    for (views, 0..) |v, i| {
        section(v.title);
        var pager: console.Pager = .init();
        pager.line(); // title bar
        v.f(map, &pager);
        if (pager.stopped) return;
        if (i + 1 < views.len and !nextSection()) return;
    }
}
