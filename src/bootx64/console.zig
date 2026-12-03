//
// Text console: output helpers, key input and text-mode handling.
//

const std = @import("std");
const uefi = std.os.uefi;
const SimpleTextOutput = uefi.protocol.SimpleTextOutput;
pub const Key = uefi.protocol.SimpleTextInput.Key;

/// EFI_SCAN_ESC
pub const scan_esc: u16 = 0x17;

pub var out: ?*SimpleTextOutput = null;

/// Pick up ConOut from the system table and reset it.
pub fn init() void {
    out = uefi.system_table.con_out;
    if (out) |o| o.reset(false) catch {};
}

/// Write a UTF-16 string to the console (silently ignores missing console/errors).
pub fn puts16(msg: [*:0]const u16) void {
    const o = out orelse return;
    _ = o.outputString(msg) catch {};
}

/// Format into a small buffer and write it to the console.
/// Only ASCII is expected; each byte is widened to UCS-2.
pub fn print(comptime fmt: []const u8, args: anytype) void {
    var buf8: [256]u8 = undefined;
    const text: []const u8 = std.fmt.bufPrint(&buf8, fmt, args) catch "<print overflow>\n";

    // Worst case every byte is '\n' and becomes "\r\n".
    var buf16: [buf8.len * 2 + 1]u16 = undefined;
    var n: usize = 0;
    for (text) |c| {
        if (c == '\n') {
            buf16[n] = '\r';
            n += 1;
        }
        buf16[n] = c;
        n += 1;
    }
    buf16[n] = 0;
    puts16(buf16[0..n :0]);
}

pub fn clear() void {
    const o = out orelse return;
    o.clearScreen() catch {};
}

/// Move the cursor to the top-left corner without clearing.
pub fn home() void {
    const o = out orelse return;
    o.setCursorPosition(0, 0) catch {};
}

/// Re-apply the current text mode. Used after the GOP mode was changed
/// behind ConOut's back, so the text console recalculates its layout.
pub fn resync() void {
    const o = out orelse return;
    o.setMode(o.mode.mode) catch {};
    o.clearScreen() catch {};
}

/// Rows in the current text mode (25 if unknown).
pub fn rows() usize {
    const o = out orelse return 25;
    const geo = o.queryMode(o.mode.mode) catch return 25;
    return geo.rows;
}

/// Block until a key is pressed and return it. Falls back to a 3 second
/// pause (returning null) when there is no console input.
pub fn waitForKey() ?Key.Input {
    const bs = uefi.system_table.boot_services orelse return null;
    const in = uefi.system_table.con_in orelse {
        bs.stall(3 * std.time.us_per_s) catch {};
        return null;
    };
    _ = bs.waitForEvent(&.{in.wait_for_key}) catch return null;
    return in.readKeyStroke() catch null;
}

/// Print the text grid (columns x rows) of the current mode.
pub fn reportText() void {
    const o = out orelse return;
    const mode = o.mode;
    if (o.queryMode(mode.mode)) |geo| {
        print("Console: {d}x{d} text (mode {d}, {d} available)\n", .{ geo.columns, geo.rows, mode.mode, mode.max_mode });
    } else |err| {
        print("Console: size unknown: {t}\n", .{err});
    }
}

/// Switch to each text mode in turn, clear the screen and report its size,
/// waiting for a key between modes. Restores the starting mode afterwards.
/// Modes 0 (80x25) and 1 (80x50) are defined by the spec but mode 1 may be
/// unsupported; modes 2+ are firmware specific.
pub fn cycleTextModes() void {
    const o = out orelse return;
    const original = o.mode.mode;
    const count = o.mode.max_mode;

    var m: u32 = 0;
    while (m < count) : (m += 1) {
        if (o.queryMode(m)) |geo| {
            o.setMode(m) catch |err| {
                print("Text mode {d} ({d}x{d}): setMode failed: {t}\n", .{ m, geo.columns, geo.rows, err });
                _ = waitForKey();
                continue;
            };
            o.clearScreen() catch {};
            reportText();
        } else |err| {
            print("Text mode {d}: {t}\n", .{ m, err });
        }
        print("Press any key for the next mode...\n", .{});
        _ = waitForKey();
    }

    o.setMode(original) catch {};
    o.clearScreen() catch {};
}

/// Pauses output every screenful. Esc at the prompt sets `stopped`.
pub const Pager = struct {
    lines: usize = 0,
    page: usize,
    stopped: bool = false,

    pub fn init() Pager {
        return .{ .page = @max(rows(), 3) - 2 };
    }

    /// Call after each printed line.
    pub fn line(self: *Pager) void {
        self.lines += 1;
        if (self.lines < self.page) return;
        print("-- more (any key, Esc to stop) --", .{});
        const key = waitForKey();
        print("\r                                 \r", .{});
        self.lines = 0;
        if (key) |k| {
            if (k.scan_code == scan_esc) self.stopped = true;
        }
    }
};

pub const Attribute = SimpleTextOutput.Attribute;

pub const normal: Attribute = .{ .foreground = .lightgray, .background = .black };
pub const highlight: Attribute = .{ .foreground = .black, .background = .lightgray };
pub const title: Attribute = .{ .foreground = .white, .background = .blue };
pub const error_attr: Attribute = .{ .foreground = .lightred, .background = .black };

pub fn setAttribute(attr: Attribute) void {
    const o = out orelse return;
    o.setAttribute(attr) catch {};
}

pub fn setCursor(column: usize, row: usize) void {
    const o = out orelse return;
    o.setCursorPosition(column, row) catch {};
}

pub fn showCursor(visible: bool) void {
    const o = out orelse return;
    o.enableCursor(visible) catch {};
}

/// Columns in the current text mode (80 if unknown).
pub fn columns() usize {
    const o = out orelse return 80;
    const geo = o.queryMode(o.mode.mode) catch return 80;
    return geo.columns;
}

/// Print `text` padded with spaces to `width` columns (truncated if longer).
pub fn printPadded(text: []const u8, width: usize) void {
    const shown = text[0..@min(text.len, width)];
    print("{s}", .{shown});
    var i: usize = shown.len;
    while (i < width) : (i += 1) print(" ", .{});
}
