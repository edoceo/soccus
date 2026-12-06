//
// Build EFI_LOAD_OPTION values (Boot####, Driver####, SysPrep####)
//
//   u32     Attributes
//   u16     FilePathListLength
//   CHAR16  Description[]            NUL-terminated UTF-16
//   EFI_DEVICE_PATH FilePathList[]   HD(...)/File(...)/End
//   u8      OptionalData[]
//
// The HD() node is built by reading the partition table of the disk,
// the same way efibootmgr does it.
//

const std = @import("std");
const Io = std.Io;

pub const LOAD_OPTION_ACTIVE: u32 = 0x00000001;
pub const LOAD_OPTION_FORCE_RECONNECT: u32 = 0x00000002;
pub const LOAD_OPTION_HIDDEN: u32 = 0x00000008;
pub const LOAD_OPTION_CATEGORY_APP: u32 = 0x00000100;

// ---------------------------------------------------------------------------
// Partitions
// ---------------------------------------------------------------------------

pub const Partition = struct {
    number: u32,
    /// In logical blocks of the disk
    start: u64,
    size: u64,
    scheme: enum { mbr, gpt },
    /// GPT: unique partition GUID (on-disk byte order). MBR: disk signature in the first 4 bytes.
    signature: [16]u8,
};

/// Find partition `number` (1-based) on the disk at `disk_path` (a block
/// device such as /dev/nvme0n1, or a disk image file).
pub fn findPartition(io: Io, disk_path: []const u8, number: u32) !Partition {
    var file = Io.Dir.cwd().openFile(io, disk_path, .{}) catch |err| {
        std.debug.print("cannot open disk {s}: {t}\n", .{ disk_path, err });
        return err;
    };
    defer file.close(io);

    var head: [4096 + 512]u8 = @splat(0);
    _ = try file.readPositionalAll(io, &head, 0);

    // GPT header at LBA 1, for 512 or 4096 byte logical blocks
    for ([_]u64{ 512, 4096 }) |block| {
        const hdr = head[block..][0..92];
        if (!std.mem.eql(u8, hdr[0..8], "EFI PART")) continue;

        const entries_lba = std.mem.readInt(u64, hdr[72..80], .little);
        const count = std.mem.readInt(u32, hdr[80..84], .little);
        const entry_size = std.mem.readInt(u32, hdr[84..88], .little);
        if (entry_size < 128 or entry_size > 4096) return error.InvalidPartitionTable;
        if (number == 0 or number > count) return partitionNotFound(disk_path, number);

        var entry_buf: [4096]u8 = undefined;
        const entry = entry_buf[0..entry_size];
        const n = try file.readPositionalAll(io, entry, entries_lba * block + (number - 1) * @as(u64, entry_size));
        if (n != entry_size) return error.InvalidPartitionTable;
        return parseGptEntry(entry, number) orelse partitionNotFound(disk_path, number);
    }

    // MBR (primary partitions only)
    return parseMbr(head[0..512], number) catch |err| switch (err) {
        error.PartitionNotFound => partitionNotFound(disk_path, number),
        else => {
            std.debug.print("{s}: no GPT or MBR partition table found\n", .{disk_path});
            return err;
        },
    };
}

fn partitionNotFound(disk_path: []const u8, number: u32) error{PartitionNotFound} {
    std.debug.print("{s}: partition {d} not found\n", .{ disk_path, number });
    return error.PartitionNotFound;
}

fn parseGptEntry(entry: []const u8, number: u32) ?Partition {
    const type_guid = entry[0..16];
    if (std.mem.allEqual(u8, type_guid, 0)) return null; // unused slot
    const first = std.mem.readInt(u64, entry[32..40], .little);
    const last = std.mem.readInt(u64, entry[40..48], .little);
    if (last < first) return null;
    return .{
        .number = number,
        .start = first,
        .size = last - first + 1,
        .scheme = .gpt,
        .signature = entry[16..32].*,
    };
}

fn parseMbr(sector: []const u8, number: u32) !Partition {
    if (sector[510] != 0x55 or sector[511] != 0xaa) return error.InvalidPartitionTable;
    if (number == 0 or number > 4) return error.PartitionNotFound;
    const e = sector[446 + (number - 1) * 16 ..][0..16];
    const ptype = e[4];
    if (ptype == 0) return error.PartitionNotFound;
    if (ptype == 0xee) return error.InvalidPartitionTable; // protective MBR without a readable GPT
    var sig: [16]u8 = @splat(0);
    @memcpy(sig[0..4], sector[440..444]);
    return .{
        .number = number,
        .start = std.mem.readInt(u32, e[8..12], .little),
        .size = std.mem.readInt(u32, e[12..16], .little),
        .scheme = .mbr,
        .signature = sig,
    };
}

// ---------------------------------------------------------------------------
// Device path and load option
// ---------------------------------------------------------------------------

/// HD(part)/File(loader)/End. `loader` may use '/' or '\'.
pub fn devicePath(gpa: std.mem.Allocator, part: Partition, loader: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    // Media / Hard Drive (4.1), 42 bytes
    try out.appendSlice(gpa, &.{ 0x04, 0x01, 42, 0 });
    try appendInt(gpa, &out, u32, part.number);
    try appendInt(gpa, &out, u64, part.start);
    try appendInt(gpa, &out, u64, part.size);
    try out.appendSlice(gpa, &part.signature);
    try out.append(gpa, switch (part.scheme) { // MBR type
        .mbr => 0x01,
        .gpt => 0x02,
    });
    try out.append(gpa, switch (part.scheme) { // signature type
        .mbr => 0x01,
        .gpt => 0x02,
    });

    // Media / File Path (4.4): "\EFI\...\x.efi" as UTF-16 + NUL
    const path16 = try efiPath16(gpa, loader);
    defer gpa.free(path16);
    const node_len = 4 + path16.len * 2;
    if (node_len > 0xffff) return error.PathTooLong;
    try out.appendSlice(gpa, &.{ 0x04, 0x04 });
    try appendInt(gpa, &out, u16, @intCast(node_len));
    for (path16) |c| try appendInt(gpa, &out, u16, c);

    // End of entire device path
    try out.appendSlice(gpa, &.{ 0x7f, 0xff, 0x04, 0x00 });
    return out.toOwnedSlice(gpa);
}

/// Encode an EFI_LOAD_OPTION.
pub fn encode(
    gpa: std.mem.Allocator,
    attributes: u32,
    description: []const u8,
    device_path: []const u8,
    optional_data: []const u8,
) ![]u8 {
    if (device_path.len > 0xffff) return error.PathTooLong;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    try appendInt(gpa, &out, u32, attributes);
    try appendInt(gpa, &out, u16, @intCast(device_path.len));
    const desc16 = try std.unicode.utf8ToUtf16LeAlloc(gpa, description);
    defer gpa.free(desc16);
    for (desc16) |c| try appendInt(gpa, &out, u16, c);
    try appendInt(gpa, &out, u16, 0);
    try out.appendSlice(gpa, device_path);
    try out.appendSlice(gpa, optional_data);
    return out.toOwnedSlice(gpa);
}

/// UTF-16LE bytes of `text` plus a NUL, as EFI applications and the Linux
/// EFI stub expect their load options (efibootmgr -u).
pub fn utf16Args(gpa: std.mem.Allocator, text: []const u8) ![]u8 {
    const t16 = try std.unicode.utf8ToUtf16LeAlloc(gpa, text);
    defer gpa.free(t16);
    const out = try gpa.alloc(u8, (t16.len + 1) * 2);
    for (t16, 0..) |c, i| std.mem.writeInt(u16, out[i * 2 ..][0..2], c, .little);
    std.mem.writeInt(u16, out[t16.len * 2 ..][0..2], 0, .little);
    return out;
}

/// "/EFI/x/y.efi" or "EFI\x\y.efi" -> "\EFI\x\y.efi" (UTF-16, NUL-terminated)
fn efiPath16(gpa: std.mem.Allocator, path: []const u8) ![]u16 {
    const p16 = try std.unicode.utf8ToUtf16LeAlloc(gpa, path);
    defer gpa.free(p16);
    const lead: usize = if (p16.len > 0 and (p16[0] == '/' or p16[0] == '\\')) 0 else 1;
    const out = try gpa.alloc(u16, lead + p16.len + 1);
    if (lead == 1) out[0] = '\\';
    for (p16, 0..) |c, i| out[lead + i] = if (c == '/') '\\' else c;
    out[out.len - 1] = 0;
    return out;
}

fn appendInt(gpa: std.mem.Allocator, out: *std.ArrayList(u8), comptime T: type, v: T) !void {
    var b: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &b, v, .little);
    try out.appendSlice(gpa, &b);
}

/// Set or clear bits in an existing load option's attributes (in place).
pub fn setAttributes(option: []u8, set_bits: u32, clear_bits: u32) !void {
    if (option.len < 6) return error.InvalidLoadOption;
    const a = std.mem.readInt(u32, option[0..4], .little);
    std.mem.writeInt(u32, option[0..4], (a | set_bits) & ~clear_bits, .little);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "encode round trip through the decoder" {
    const gpa = std.testing.allocator;
    const decode = @import("decode.zig");

    var sig: [16]u8 = undefined;
    for (&sig, 0..) |*b, i| b.* = @intCast(i);
    const part: Partition = .{ .number = 1, .start = 2048, .size = 1048576, .scheme = .gpt, .signature = sig };

    const dp = try devicePath(gpa, part, "/EFI/bootx64/bootx64.efi");
    defer gpa.free(dp);
    const args = try utf16Args(gpa, "quiet");
    defer gpa.free(args);
    const opt = try encode(gpa, LOAD_OPTION_ACTIVE, "bootx64 test", dp, args);
    defer gpa.free(opt);

    var buf: [1024]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try decode.writeValue(&w, "Boot0005", opt, .{});
    const out = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, out, "desc   bootx64 test") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "ACTIVE") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "HD(1,GPT,03020100-0504-0706-0809-0a0b0c0d0e0f,0x800,0x100000)/\\EFI\\bootx64\\bootx64.efi") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "data   \"quiet\"") != null);
}

test parseMbr {
    var s: [512]u8 = @splat(0);
    s[510] = 0x55;
    s[511] = 0xaa;
    std.mem.writeInt(u32, s[440..444], 0xdeadbeef, .little);
    s[446 + 4] = 0xef; // EFI System partition
    std.mem.writeInt(u32, s[446 + 8 ..][0..4], 2048, .little);
    std.mem.writeInt(u32, s[446 + 12 ..][0..4], 4096, .little);
    const p = try parseMbr(&s, 1);
    try std.testing.expectEqual(@as(u64, 2048), p.start);
    try std.testing.expectEqual(@as(u64, 4096), p.size);
    try std.testing.expectEqual(@as(u32, 0xdeadbeef), std.mem.readInt(u32, p.signature[0..4], .little));
    try std.testing.expectError(error.PartitionNotFound, parseMbr(&s, 2));
}
