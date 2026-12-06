//
// Decode UEFI variable payloads into readable text
//
// Known variables (Boot####, BootOrder, SecureBoot, PK/KEK/db/dbx, ...) are
// decoded structurally; anything else falls back to an ASCII / UTF-16
// string if it looks like one, a plain integer for 1/2/4/8 byte values,
// or a hexdump.
//

const std = @import("std");
const Writer = std.Io.Writer;
const EfiGuid = @import("info.zig").EfiGuid;

pub const Options = struct {
    /// Always append a full hexdump of the raw data.
    verbose: bool = false,
    /// Hexdump bytes shown when not verbose.
    hexdump_limit: usize = 256,
};

const indent = "    ";

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

/// Write a human-readable rendering of `data` (payload, attributes already stripped).
pub fn writeValue(w: *Writer, name: []const u8, data: []const u8, opts: Options) Writer.Error!void {
    if (data.len == 0) {
        try w.writeAll("  value  (empty)\n");
        return;
    }

    if (loadOptionPrefix(name)) |_| {
        try writeLoadOption(w, data, opts);
    } else if (orderLabel(name)) |label| {
        try writeOrder(w, label, data);
    } else if (eqlAny(name, &.{ "BootCurrent", "BootNext" }) and data.len == 2) {
        try w.print("  value  Boot{X:0>4}\n", .{readU16(data, 0)});
    } else if (std.mem.eql(u8, name, "Timeout") and data.len == 2) {
        try w.print("  value  {d} seconds\n", .{readU16(data, 0)});
    } else if (eqlAny(name, &.{ "SecureBoot", "SetupMode", "AuditMode", "DeployedMode", "VendorKeys" }) and data.len == 1) {
        try w.print("  value  {d} ({s})\n", .{ data[0], if (data[0] != 0) "enabled" else "disabled" });
    } else if (eqlAny(name, &.{ "OsIndications", "OsIndicationsSupported" }) and data.len == 8) {
        try writeOsIndications(w, std.mem.readInt(u64, data[0..8], .little));
    } else if (eqlAny(name, &.{ "ConIn", "ConOut", "ErrOut", "ConInDev", "ConOutDev", "ErrOutDev" })) {
        try w.writeAll("  value  ");
        try writeDevicePath(w, data);
        try w.writeAll("\n");
    } else if (isSignatureDb(name)) {
        try writeSignatureLists(w, data);
    } else {
        try writeGeneric(w, data, opts);
        return; // generic already decided whether to hexdump
    }

    if (opts.verbose) {
        try w.writeAll("  raw\n");
        try writeHexdump(w, data, data.len);
    }
}

// ---------------------------------------------------------------------------
// Brief (one-line) values
// ---------------------------------------------------------------------------

/// Short one-line form of a value for the brief listing: a short string,
/// an integer, or a well-known small value. Returns an empty slice when the
/// value has no short form (large or binary data). The result lives in `buf`
/// and is cut to `max_len` bytes, ending in "..." when cut.
pub fn brief(buf: []u8, name: []const u8, data: []const u8, max_len: usize) []const u8 {
    var w: Writer = .fixed(buf);
    // A full buffer means the value was long; whatever fits is still used.
    writeBrief(&w, name, data) catch {};
    const text = w.buffered();
    if (text.len <= max_len) return text;

    // Cut on a UTF-8 character boundary and mark it
    if (max_len < 4) return text[0..0];
    var end = max_len - 3;
    while (end > 0 and text[end] & 0xC0 == 0x80) end -= 1;
    @memcpy(buf[end..][0..3], "...");
    return buf[0 .. end + 3];
}

/// What kind of data a variable holds, as shown in the TYPE column.
pub const Kind = enum {
    empty,
    load_option,
    order,
    boot_number,
    seconds,
    boolean,
    os_indications,
    device_path,
    signature_db,
    utf16,
    ascii,
    uint8,
    uint16,
    uint32,
    uint64,
    guid,
    binary,

    pub fn label(k: Kind) []const u8 {
        return switch (k) {
            .empty => "empty",
            .load_option => "load-option",
            .order => "u16[]",
            .boot_number => "boot-number",
            .seconds => "seconds",
            .boolean => "bool",
            .os_indications => "u64-flags",
            .device_path => "device-path",
            .signature_db => "sig-list",
            .utf16 => "utf16",
            .ascii => "ascii",
            .uint8 => "u8",
            .uint16 => "u16",
            .uint32 => "u32",
            .uint64 => "u64",
            .guid => "guid",
            .binary => "binary",
        };
    }
};

/// Decide how to interpret a variable: by its well-known name first, then
/// by the shape of the data (text, a 1/2/4/8-byte integer, a GUID, binary).
pub fn classify(name: []const u8, data: []const u8) Kind {
    if (data.len == 0) return .empty;
    if (loadOptionPrefix(name) != null) return .load_option;
    if (orderLabel(name) != null) return .order;
    if (eqlAny(name, &.{ "BootCurrent", "BootNext" }) and data.len == 2) return .boot_number;
    if (std.mem.eql(u8, name, "Timeout") and data.len == 2) return .seconds;
    if (eqlAny(name, &.{ "SecureBoot", "SetupMode", "AuditMode", "DeployedMode", "VendorKeys" }) and data.len == 1) return .boolean;
    if (eqlAny(name, &.{ "OsIndications", "OsIndicationsSupported" }) and data.len == 8) return .os_indications;
    if (isSignatureDb(name)) return .signature_db;
    if (eqlAny(name, &.{ "ConIn", "ConOut", "ErrOut", "ConInDev", "ConOutDev", "ErrOutDev" })) return .device_path;
    // Require a few characters so small integers are not mistaken for text
    if (minLen(utf16AsciiText(data), 6) != null) return .utf16;
    if (minLen(asciiText(data), 3) != null) return .ascii;
    return switch (data.len) {
        1 => .uint8,
        2 => .uint16,
        4 => .uint32,
        8 => .uint64,
        16 => .guid,
        else => .binary,
    };
}

fn writeBrief(w: *Writer, name: []const u8, data: []const u8) Writer.Error!void {
    switch (classify(name, data)) {
        .empty, .device_path, .signature_db, .binary => {}, // nothing short to show
        .load_option => {
            // The description, e.g. "Linux Boot Manager"
            if (data.len < 6) return;
            const attrs = readU32(data, 0);
            const desc_len = utf16Len(data[6..]) orelse return;
            try w.writeByte('"');
            try writeUtf16(w, data[6..][0..desc_len]);
            try w.writeByte('"');
            if (attrs & 0x1 == 0) try w.writeAll(" (inactive)");
            if (attrs & 0x8 != 0) try w.writeAll(" (hidden)");
        },
        .order => {
            const label = orderLabel(name).?;
            var i: usize = 0;
            while (i + 2 <= data.len) : (i += 2) {
                if (i != 0) try w.writeByte(',');
                try w.print("{s}{X:0>4}", .{ label, readU16(data, i) });
            }
        },
        .boot_number => try w.print("Boot{X:0>4}", .{readU16(data, 0)}),
        .seconds => try w.print("{d} s", .{readU16(data, 0)}),
        .boolean => try w.print("{d} ({s})", .{ data[0], if (data[0] != 0) "enabled" else "disabled" }),
        .os_indications, .uint64 => try w.print("0x{x}", .{readU64(data, 0)}),
        .utf16 => {
            try w.writeByte('"');
            try writeUtf16(w, utf16AsciiText(data).?);
            try w.writeByte('"');
        },
        .ascii => try w.print("\"{s}\"", .{asciiText(data).?}),
        .uint8 => try w.print("{d}", .{data[0]}),
        .uint16 => try w.print("{d}", .{readU16(data, 0)}),
        .uint32 => try w.print("{d}", .{readU32(data, 0)}),
        .guid => try w.print("{f}", .{readGuid(data, 0)}),
    }
}

// ---------------------------------------------------------------------------
// Name matching
// ---------------------------------------------------------------------------

fn eqlAny(name: []const u8, list: []const []const u8) bool {
    for (list) |s| if (std.mem.eql(u8, name, s)) return true;
    return false;
}

/// "Boot0001" -> "Boot", "Driver000A" -> "Driver", etc.
fn loadOptionPrefix(name: []const u8) ?[]const u8 {
    for ([_][]const u8{ "Boot", "Driver", "SysPrep", "PlatformRecovery" }) |prefix| {
        if (name.len == prefix.len + 4 and std.mem.startsWith(u8, name, prefix)) {
            for (name[prefix.len..]) |c| if (!std.ascii.isHex(c)) return null;
            return prefix;
        }
    }
    return null;
}

/// "BootOrder" -> "Boot"
fn orderLabel(name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "BootOrder")) return "Boot";
    if (std.mem.eql(u8, name, "DriverOrder")) return "Driver";
    if (std.mem.eql(u8, name, "SysPrepOrder")) return "SysPrep";
    return null;
}

fn isSignatureDb(name: []const u8) bool {
    const bases = [_][]const u8{ "PK", "KEK", "db", "dbx", "dbt", "dbr" };
    for (bases) |b| {
        if (std.mem.eql(u8, name, b)) return true;
        if (name.len == b.len + "Default".len and std.mem.startsWith(u8, name, b) and
            std.mem.endsWith(u8, name, "Default")) return true;
    }
    // shim's MokList, MokListX, MokListRT, MokListXRT, ...
    return std.mem.startsWith(u8, name, "MokList");
}

// ---------------------------------------------------------------------------
// Little helpers
// ---------------------------------------------------------------------------

fn readU16(b: []const u8, off: usize) u16 {
    return std.mem.readInt(u16, b[off..][0..2], .little);
}
fn readU32(b: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, b[off..][0..4], .little);
}
fn readU64(b: []const u8, off: usize) u64 {
    return std.mem.readInt(u64, b[off..][0..8], .little);
}
fn readGuid(b: []const u8, off: usize) EfiGuid {
    return EfiGuid.fromBytes(b[off..][0..16]);
}

/// Write a GUID, followed by its well-known name when there is one.
fn writeGuidNamed(w: *Writer, g: EfiGuid) Writer.Error!void {
    try w.print("{f}", .{g});
    if (g.known()) |k| try w.print(" ({s})", .{k.name});
}

/// Length in bytes of a NUL-terminated UTF-16LE string at the start of `b`
/// (excluding the terminator), or null if no terminator is found.
pub fn utf16Len(b: []const u8) ?usize {
    var i: usize = 0;
    while (i + 2 <= b.len) : (i += 2) {
        if (readU16(b, i) == 0) return i;
    }
    return null;
}

/// Write UTF-16LE bytes as UTF-8; control chars and bad surrogates become '.' / '?'.
pub fn writeUtf16(w: *Writer, b: []const u8) Writer.Error!void {
    var i: usize = 0;
    while (i + 2 <= b.len) : (i += 2) {
        var cp: u21 = readU16(b, i);
        if (cp == 0) break;
        if (std.unicode.utf16IsHighSurrogate(@intCast(cp)) and i + 4 <= b.len) {
            const lo = readU16(b, i + 2);
            if (std.unicode.utf16IsLowSurrogate(lo)) {
                cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                i += 2;
            } else cp = '?';
        } else if (cp >= 0xD800 and cp <= 0xDFFF) {
            cp = '?';
        }
        if (cp < 0x20 or cp == 0x7f) {
            try w.writeByte('.');
        } else {
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &buf) catch {
                try w.writeByte('?');
                continue;
            };
            try w.writeAll(buf[0..n]);
        }
    }
}

fn isPrintableAscii(c: u8) bool {
    return c >= 0x20 and c < 0x7f;
}

/// Printable ASCII, optionally followed by NUL padding.
pub fn asciiText(b: []const u8) ?[]const u8 {
    const trimmed = std.mem.trimEnd(u8, b, "\x00");
    if (trimmed.len == 0) return null;
    for (trimmed) |c| {
        if (!isPrintableAscii(c) and c != '\t' and c != '\n' and c != '\r') return null;
    }
    return trimmed;
}

/// UTF-16LE text where every code unit is printable ASCII, optionally NUL padded.
pub fn utf16AsciiText(b: []const u8) ?[]const u8 {
    if (b.len < 2 or b.len % 2 != 0) return null;
    var end = b.len;
    while (end >= 2 and readU16(b, end - 2) == 0) end -= 2;
    if (end == 0) return null;
    var i: usize = 0;
    while (i < end) : (i += 2) {
        const u = readU16(b, i);
        if (u > 0x7f or !isPrintableAscii(@intCast(u))) return null;
    }
    return b[0..end];
}

// ---------------------------------------------------------------------------
// Generic fallback
// ---------------------------------------------------------------------------

fn minLen(s: ?[]const u8, n: usize) ?[]const u8 {
    const v = s orelse return null;
    return if (v.len >= n) v else null;
}

fn writeGeneric(w: *Writer, data: []const u8, opts: Options) Writer.Error!void {
    var show_hex = opts.verbose;

    // Require a few characters so small integers are not mistaken for text
    if (minLen(utf16AsciiText(data), 6)) |t| {
        try w.writeAll("  value  \"");
        try writeUtf16(w, t);
        try w.writeAll("\"  (UTF-16)\n");
    } else if (minLen(asciiText(data), 3)) |t| {
        try w.print("  value  \"{s}\"\n", .{t});
    } else switch (data.len) {
        1 => try w.print("  value  {d} (0x{x:0>2})\n", .{ data[0], data[0] }),
        2 => try w.print("  value  {d} (0x{x:0>4})\n", .{ readU16(data, 0), readU16(data, 0) }),
        4 => try w.print("  value  {d} (0x{x:0>8})\n", .{ readU32(data, 0), readU32(data, 0) }),
        8 => try w.print("  value  {d} (0x{x:0>16})\n", .{ readU64(data, 0), readU64(data, 0) }),
        16 => {
            // Many vendor variables hold a single GUID
            try w.writeAll("  value  ");
            try writeGuidNamed(w, readGuid(data, 0));
            try w.writeAll("  (as GUID)\n");
            show_hex = true;
        },
        else => {
            try w.print("  value  {d} bytes binary\n", .{data.len});
            show_hex = true;
        },
    }

    if (show_hex) {
        if (opts.verbose) try w.writeAll("  raw\n");
        try writeHexdump(w, data, if (opts.verbose) data.len else opts.hexdump_limit);
    }
}

/// Classic "offset  hex bytes  |ascii|" dump, at most `limit` bytes.
pub fn writeHexdump(w: *Writer, data: []const u8, limit: usize) Writer.Error!void {
    const shown = @min(data.len, limit);
    var off: usize = 0;
    while (off < shown) : (off += 16) {
        const row = data[off..@min(off + 16, shown)];
        try w.print("{s}{x:0>4}  ", .{ indent, off });
        for (0..16) |i| {
            if (i == 8) try w.writeByte(' ');
            if (i < row.len) {
                try w.print("{x:0>2} ", .{row[i]});
            } else {
                try w.writeAll("   ");
            }
        }
        try w.writeAll(" |");
        for (row) |c| try w.writeByte(if (isPrintableAscii(c)) c else '.');
        try w.writeAll("|\n");
    }
    if (shown < data.len) {
        try w.print("{s}... {d} more bytes (use -v for all)\n", .{ indent, data.len - shown });
    }
}

// ---------------------------------------------------------------------------
// BootOrder / DriverOrder
// ---------------------------------------------------------------------------

fn writeOrder(w: *Writer, label: []const u8, data: []const u8) Writer.Error!void {
    try w.writeAll("  value  ");
    var i: usize = 0;
    while (i + 2 <= data.len) : (i += 2) {
        if (i != 0) try w.writeAll(", ");
        try w.print("{s}{X:0>4}", .{ label, readU16(data, i) });
    }
    if (data.len % 2 != 0) try w.writeAll(" <odd trailing byte>");
    try w.writeAll("\n");
}

// ---------------------------------------------------------------------------
// OsIndications
// ---------------------------------------------------------------------------

fn writeOsIndications(w: *Writer, v: u64) Writer.Error!void {
    const bits = [_][]const u8{
        "BOOT_TO_FW_UI",
        "TIMESTAMP_REVOCATION",
        "FILE_CAPSULE_DELIVERY_SUPPORTED",
        "FMP_CAPSULE_SUPPORTED",
        "CAPSULE_RESULT_VAR_SUPPORTED",
        "START_OS_RECOVERY",
        "START_PLATFORM_RECOVERY",
        "JSON_CONFIG_DATA_REFRESH",
    };
    try w.print("  value  0x{x:0>16}\n", .{v});
    for (bits, 0..) |bit_name, i| {
        if (v & (@as(u64, 1) << @intCast(i)) != 0) try w.print("{s}{s}\n", .{ indent, bit_name });
    }
}

// ---------------------------------------------------------------------------
// EFI_LOAD_OPTION  (Boot####, Driver####, SysPrep####, PlatformRecovery####)
// ---------------------------------------------------------------------------

fn writeLoadOption(w: *Writer, data: []const u8, opts: Options) Writer.Error!void {
    if (data.len < 6) {
        try w.print("  value  <truncated load option, {d} bytes>\n", .{data.len});
        return;
    }
    const attrs = readU32(data, 0);
    const path_len = readU16(data, 4);
    const rest = data[6..];

    const desc_len = utf16Len(rest) orelse {
        try w.writeAll("  value  <load option description not terminated>\n");
        return;
    };

    try w.writeAll("  desc   ");
    try writeUtf16(w, rest[0..desc_len]);
    try w.writeAll("\n");

    try w.print("  flags  0x{x:0>8} ", .{attrs});
    if (attrs & 0x1 != 0) try w.writeAll(" ACTIVE") else try w.writeAll(" inactive");
    if (attrs & 0x2 != 0) try w.writeAll(" FORCE_RECONNECT");
    if (attrs & 0x8 != 0) try w.writeAll(" HIDDEN");
    switch (attrs & 0x1F00) {
        0x0000 => try w.writeAll(" CATEGORY_BOOT"),
        0x0100 => try w.writeAll(" CATEGORY_APP"),
        else => |c| try w.print(" CATEGORY(0x{x})", .{c}),
    }
    try w.writeAll("\n");

    const path_start = desc_len + 2;
    if (path_start + path_len > rest.len) {
        try w.writeAll("  path   <file path list exceeds variable size>\n");
        return;
    }
    try w.writeAll("  path   ");
    try writeDevicePath(w, rest[path_start..][0..path_len]);
    try w.writeAll("\n");

    const optional = rest[path_start + path_len ..];
    if (optional.len > 0) {
        if (utf16AsciiText(optional)) |t| {
            try w.writeAll("  data   \"");
            try writeUtf16(w, t);
            try w.writeAll("\"  (UTF-16)\n");
        } else if (asciiText(optional)) |t| {
            try w.print("  data   \"{s}\"\n", .{t});
        } else {
            try w.print("  data   {d} bytes\n", .{optional.len});
            if (!opts.verbose) try writeHexdump(w, optional, 64);
        }
    }
}

// ---------------------------------------------------------------------------
// Device paths -> UEFI Shell style text, e.g.
//   PciRoot(0x0)/Pci(0x1d,0x0)/NVMe(0x1,...)/HD(1,GPT,<guid>,0x800,0x100000)/\EFI\BOOT\BOOTX64.EFI
// ---------------------------------------------------------------------------

pub fn writeDevicePath(w: *Writer, path: []const u8) Writer.Error!void {
    var off: usize = 0;
    var first = true;
    while (off + 4 <= path.len) {
        const typ = path[off];
        const sub = path[off + 1];
        const len = readU16(path, off + 2);
        if (len < 4 or off + len > path.len) {
            try w.writeAll("<malformed device path>");
            return;
        }
        const node = path[off + 4 .. off + len];
        off += len;

        if (typ == 0x7f) {
            if (sub == 0xff) return; // end of entire path
            try w.writeAll(" , "); // end of this instance, another follows
            first = true;
            continue;
        }

        if (!first) try w.writeByte('/');
        first = false;
        try writeDevicePathNode(w, typ, sub, node);
    }
}

fn writeDevicePathNode(w: *Writer, typ: u8, sub: u8, n: []const u8) Writer.Error!void {
    switch (typ) {
        // Hardware
        0x01 => switch (sub) {
            0x01 => if (n.len >= 2) return w.print("Pci(0x{x},0x{x})", .{ n[1], n[0] }),
            0x04 => if (n.len >= 16) {
                try w.writeAll("VenHw(");
                try writeGuidNamed(w, readGuid(n, 0));
                return w.writeAll(")");
            },
            else => {},
        },
        // ACPI
        0x02 => switch (sub) {
            0x01 => if (n.len >= 8) {
                const hid = readU32(n, 0);
                const uid = readU32(n, 4);
                if (hid == 0x0a0341d0 or hid == 0x0a0841d0) return w.print("PciRoot(0x{x})", .{uid});
                return w.print("Acpi(PNP{X:0>4},0x{x})", .{ hid >> 16, uid });
            },
            else => {},
        },
        // Messaging
        0x03 => switch (sub) {
            0x01 => if (n.len >= 4) return w.print("Ata({s},{s},0x{x})", .{
                if (n[0] == 0) "Primary" else "Secondary",
                if (n[1] == 0) "Master" else "Slave",
                readU16(n, 2),
            }),
            0x02 => if (n.len >= 4) return w.print("Scsi(0x{x},0x{x})", .{ readU16(n, 0), readU16(n, 2) }),
            0x05 => if (n.len >= 2) return w.print("USB(0x{x},0x{x})", .{ n[0], n[1] }),
            0x0a => if (n.len >= 16) {
                try w.writeAll("VenMsg(");
                try writeGuidNamed(w, readGuid(n, 0));
                return w.writeAll(")");
            },
            0x0b => if (n.len >= 33) {
                try w.writeAll("MAC(");
                const hw_len: usize = if (n[32] == 0x01) 6 else 32;
                for (n[0..hw_len]) |b| try w.print("{x:0>2}", .{b});
                return w.print(",0x{x})", .{n[32]});
            },
            0x0c => if (n.len >= 8) return w.print("IPv4({d}.{d}.{d}.{d})", .{ n[4], n[5], n[6], n[7] }),
            0x0d => if (n.len >= 32) {
                try w.writeAll("IPv6(");
                var i: usize = 16;
                while (i < 32) : (i += 2) {
                    if (i != 16) try w.writeByte(':');
                    try w.print("{x}", .{std.mem.readInt(u16, n[i..][0..2], .big)});
                }
                return w.writeAll(")");
            },
            0x12 => if (n.len >= 6) return w.print("Sata(0x{x},0x{x},0x{x})", .{ readU16(n, 0), readU16(n, 2), readU16(n, 4) }),
            0x17 => if (n.len >= 12) {
                try w.print("NVMe(0x{x},", .{readU32(n, 0)});
                for (n[4..12], 0..) |b, i| {
                    if (i != 0) try w.writeByte('-');
                    try w.print("{X:0>2}", .{b});
                }
                return w.writeAll(")");
            },
            0x18 => return w.print("Uri({s})", .{n}),
            0x1d => if (n.len >= 1) return w.print("eMMC(0x{x})", .{n[0]}),
            else => {},
        },
        // Media
        0x04 => switch (sub) {
            0x01 => if (n.len >= 38) {
                const part = readU32(n, 0);
                const start = readU64(n, 4);
                const size = readU64(n, 12);
                const sig_type = n[37];
                try w.print("HD({d},", .{part});
                switch (sig_type) {
                    0x01 => try w.print("MBR,0x{x:0>8}", .{readU32(n, 20)}),
                    0x02 => try w.print("GPT,{f}", .{readGuid(n, 20)}),
                    else => try w.writeAll("NoSig"),
                }
                return w.print(",0x{x},0x{x})", .{ start, size });
            },
            0x02 => if (n.len >= 20) return w.print("CDROM(0x{x},0x{x},0x{x})", .{ readU32(n, 0), readU64(n, 4), readU64(n, 12) }),
            0x03 => if (n.len >= 16) {
                try w.writeAll("VenMedia(");
                try writeGuidNamed(w, readGuid(n, 0));
                return w.writeAll(")");
            },
            0x04 => return writeUtf16(w, n), // file path, e.g. \EFI\BOOT\BOOTX64.EFI
            0x06 => if (n.len >= 16) return w.print("FvFile({f})", .{readGuid(n, 0)}),
            0x07 => if (n.len >= 16) return w.print("Fv({f})", .{readGuid(n, 0)}),
            0x08 => if (n.len >= 20) return w.print("Offset(0x{x},0x{x})", .{ readU64(n, 4), readU64(n, 12) }),
            else => {},
        },
        // BIOS Boot Specification
        0x05 => if (sub == 0x01 and n.len >= 4) {
            try w.print("BBS(0x{x},", .{readU16(n, 0)});
            try w.writeAll(std.mem.sliceTo(n[4..], 0));
            return w.writeAll(")");
        },
        else => {},
    }

    // Unknown or short node: generic form
    try w.print("Path({d},{d},", .{ typ, sub });
    for (n) |b| try w.print("{x:0>2}", .{b});
    try w.writeAll(")");
}

// ---------------------------------------------------------------------------
// EFI_SIGNATURE_LIST  (PK, KEK, db, dbx, MokList, ...)
// ---------------------------------------------------------------------------

fn writeSignatureLists(w: *Writer, data: []const u8) Writer.Error!void {
    var off: usize = 0;
    var list_index: usize = 0;
    while (off + 28 <= data.len) : (list_index += 1) {
        const sig_type = readGuid(data, off);
        const list_size = readU32(data, off + 16);
        const header_size = readU32(data, off + 20);
        const sig_size = readU32(data, off + 24);

        if (list_size < 28 or off + list_size > data.len or sig_size < 16) {
            try w.print("  list {d}: <malformed signature list>\n", .{list_index});
            return;
        }

        const body_start = off + 28 + header_size;
        const body_end = off + list_size;
        if (body_start > body_end) {
            try w.print("  list {d}: <malformed signature list header>\n", .{list_index});
            return;
        }
        const count = (body_end - body_start) / sig_size;

        try w.print("  list {d}: ", .{list_index});
        try writeGuidNamed(w, sig_type);
        try w.print("  {d} entr{s}\n", .{ count, if (count == 1) "y" else "ies" });

        const is_x509 = if (sig_type.known()) |k| std.mem.eql(u8, k.name, "x509_cert") else false;

        var e = body_start;
        while (e + sig_size <= body_end) : (e += sig_size) {
            const owner = readGuid(data, e);
            const payload = data[e + 16 .. e + sig_size];
            try w.writeAll(indent);
            if (is_x509) {
                try w.writeAll("cert ");
                if (x509CommonName(payload)) |cn| {
                    try w.print("\"{s}\"", .{cn});
                } else {
                    try w.print("({d} bytes)", .{payload.len});
                }
            } else {
                // Hashes: show hex, shortened when long
                for (payload[0..@min(payload.len, 32)]) |b| try w.print("{x:0>2}", .{b});
                if (payload.len > 32) try w.writeAll("...");
            }
            try w.writeAll("  owner ");
            try writeGuidNamed(w, owner);
            try w.writeAll("\n");
        }

        off += list_size;
    }
}

/// Best-effort: return the last commonName (OID 2.5.4.3) string in a DER
/// certificate, which is normally the subject CN (the issuer CN comes first).
fn x509CommonName(der: []const u8) ?[]const u8 {
    const oid = [_]u8{ 0x06, 0x03, 0x55, 0x04, 0x03 };
    var found: ?[]const u8 = null;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, der, i, &oid)) |pos| {
        i = pos + oid.len;
        if (i + 2 > der.len) break;
        const tag = der[i];
        const len = der[i + 1];
        // UTF8String, PrintableString, IA5String, T61String; short-form length only
        if ((tag == 0x0c or tag == 0x13 or tag == 0x16 or tag == 0x14) and len < 0x80 and i + 2 + len <= der.len) {
            found = der[i + 2 .. i + 2 + len];
        }
    }
    return found;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "load option" {
    // attrs=ACTIVE, path_len=..., desc "Linux", path = File(\a) + End
    const bytes = [_]u8{
        0x01, 0x00, 0x00, 0x00, // attributes
        0x0e, 0x00, // file path list length (10 + 4)
        'L', 0, 'i', 0, 'n', 0, 'u', 0, 'x', 0, 0, 0, // "Linux"
        0x04, 0x04, 0x0a, 0x00, '\\', 0, 'a', 0, 0, 0, // FilePath "\a"
        0x7f, 0xff, 0x04, 0x00, // End
    };
    var buf: [512]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try writeValue(&w, "Boot0001", &bytes, .{});
    const out = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, out, "desc   Linux") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "ACTIVE") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "path   \\a") != null);
}

test "boot order" {
    var buf: [128]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try writeValue(&w, "BootOrder", &.{ 0x01, 0x00, 0x00, 0x00, 0x0a, 0x00 }, .{});
    try std.testing.expectEqualStrings("  value  Boot0001, Boot0000, Boot000A\n", w.buffered());
}

test "utf16 string" {
    var buf: [128]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try writeValue(&w, "LoaderInfo", &.{ 'h', 0, 'e', 0, 'y', 0, 0, 0 }, .{});
    try std.testing.expectEqualStrings("  value  \"hey\"  (UTF-16)\n", w.buffered());
}

test brief {
    var buf: [128]u8 = undefined;
    const t = std.testing;

    // Load option -> its description
    const boot = [_]u8{
        0x01, 0x00, 0x00, 0x00, 0x0e, 0x00,
        'L',  0,    'i',  0,    'n',  0,
        'u',  0,    'x',  0,    0,    0,
        0x04, 0x04, 0x0a, 0x00, '\\', 0,
        'a',  0,    0,    0,    0x7f, 0xff,
        0x04, 0x00,
    };
    try t.expectEqualStrings("\"Linux\"", brief(&buf, "Boot0001", &boot, 60));

    try t.expectEqualStrings("Boot0001,Boot0000", brief(&buf, "BootOrder", &.{ 1, 0, 0, 0 }, 60));
    try t.expectEqualStrings("Boot0002", brief(&buf, "BootCurrent", &.{ 2, 0 }, 60));
    try t.expectEqualStrings("5 s", brief(&buf, "Timeout", &.{ 5, 0 }, 60));
    try t.expectEqualStrings("1 (enabled)", brief(&buf, "SecureBoot", &.{1}, 60));
    try t.expectEqualStrings("\"en-US\"", brief(&buf, "PlatformLang", "en-US\x00", 60));
    try t.expectEqualStrings("42", brief(&buf, "Vendor", &.{ 42, 0, 0, 0 }, 60));

    // Binary and structured data have no brief form
    try t.expectEqualStrings("", brief(&buf, "Blob", &.{ 0xde, 0xad, 0xbe, 0xef, 0x00, 0x01 }, 60));
    try t.expectEqualStrings("", brief(&buf, "db", &.{ 1, 2, 3 }, 60));

    // Long strings are cut with "..."
    try t.expectEqualStrings("\"abcdef...", brief(&buf, "Long", "abcdefghijklmnop", 10));
}

test classify {
    const t = std.testing;
    try t.expectEqual(Kind.empty, classify("Anything", &.{}));
    try t.expectEqual(Kind.load_option, classify("Boot0001", &.{ 1, 0, 0, 0, 0, 0, 0, 0 }));
    try t.expectEqual(Kind.load_option, classify("Driver000A", &.{ 1, 0, 0, 0, 0, 0, 0, 0 }));
    try t.expectEqual(Kind.order, classify("SysPrepOrder", &.{ 1, 0 }));
    try t.expectEqual(Kind.boot_number, classify("BootNext", &.{ 1, 0 }));
    try t.expectEqual(Kind.seconds, classify("Timeout", &.{ 5, 0 }));
    try t.expectEqual(Kind.boolean, classify("SecureBoot", &.{1}));
    try t.expectEqual(Kind.signature_db, classify("dbx", &.{ 1, 2, 3 }));
    try t.expectEqual(Kind.device_path, classify("ConOut", &.{ 0x7f, 0xff, 4, 0 }));
    try t.expectEqual(Kind.utf16, classify("LoaderInfo", &.{ 'a', 0, 'b', 0, 'c', 0, 0, 0 }));
    try t.expectEqual(Kind.ascii, classify("PlatformLang", "en-US\x00"));
    try t.expectEqual(Kind.uint32, classify("Vendor", &.{ 42, 0, 0, 0 }));
    try t.expectEqual(Kind.guid, classify("Vendor", &@as([16]u8, @splat(0xaa))));
    try t.expectEqual(Kind.binary, classify("Vendor", &.{ 0xde, 0xad, 0xbe, 0xef, 0x00, 0x01 }));
    try t.expectEqualStrings("load-option", Kind.load_option.label());
}
