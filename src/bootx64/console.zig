//
// Text console: output helpers, key input and text-mode handling.
//

const std = @import("std");
const graphics = @import("graphics.zig");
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
pub fn reportText(pager: *Pager) void {
    const o = out orelse return;
    defer pager.line();
    const mode = o.mode;
    if (o.queryMode(mode.mode)) |geo| {
        print("Console: {d}x{d} text (mode {d}, {d} available)\n", .{ geo.columns, geo.rows, mode.mode, mode.max_mode });
    } else |err| {
        print("Console: size unknown: {t}\n", .{err});
    }
}

/// Switch to each text mode in turn and draw a full-screen test pattern
/// (see `drawTextPattern`), waiting for a key between modes. Esc stops
/// early. Restores the starting mode and clears the screen afterwards.
/// Modes 0 (80x25) and 1 (80x50) are defined by the spec but mode 1 may be
/// unsupported; modes 2+ are firmware specific.
pub fn cycleTextModes() void {
    const o = out orelse return;
    const original = o.mode.mode;
    const count = o.mode.max_mode;

    showCursor(false);
    defer {
        o.setMode(original) catch {};
        setAttribute(normal);
        clear();
        showCursor(true);
    }

    var m: u32 = 0;
    while (m < count) : (m += 1) {
        const geo = o.queryMode(m) catch |err| {
            if (!modeMessage(m, count, "not available", err)) return;
            continue;
        };
        o.setMode(m) catch |err| {
            if (!modeMessage(m, count, "setMode failed", err)) return;
            continue;
        };
        drawTextPattern(m, count, geo.columns, geo.rows);
        if (waitForKey()) |k| {
            if (k.scan_code == scan_esc) return;
        }
    }
}

/// A mode that can't be shown: clear the screen, explain, wait for a key.
/// Returns false if Esc was pressed.
fn modeMessage(mode: u32, count: u32, what: []const u8, err: anyerror) bool {
    setAttribute(normal);
    clear();
    setCursor(2, 1);
    print("Text mode {d} of {d}: {s} ({t})", .{ mode, count, what, err });
    setCursor(2, 3);
    print("Any key: next mode   Esc: stop", .{});
    const key = waitForKey() orelse return true;
    return key.scan_code != scan_esc;
}

/// Background colours for the bars, left to right; the same order as the
/// graphics test (white, yellow, cyan, green, magenta, red, blue, black).
const bar_colors = [_]Attribute.BackgroundColor{ .lightgray, .brown, .cyan, .green, .magenta, .red, .blue, .black };

/// Full-screen text test pattern, the text-mode version of the graphics one:
///   - the screen cleared, then the 8 background colours as bars,
///   - a band of all 16 foreground colours in full blocks (shows the palette),
///   - a frame on the screen edge and the corner coordinates (shows cropping),
///   - a centred info panel, its frame colour changing with the mode.
fn drawTextPattern(mode: u32, count: u32, cols: usize, row_count: usize) void {
    if (cols < 20 or row_count < 8) return;
    const last_row = row_count - 1;

    // Clear to the last bar's colour, so that bar (which holds the screen's
    // last cell, which must not be written) is already in place.
    setAttribute(.{ .foreground = .white, .background = bar_colors[bar_colors.len - 1] });
    clear();

    // Bars, full height, except the last one (done by the clear)
    const bar_w = cols / bar_colors.len;
    for (bar_colors[0 .. bar_colors.len - 1], 0..) |bg, i| {
        setAttribute(.{ .foreground = .white, .background = bg });
        var row: usize = 0;
        while (row < row_count) : (row += 1) fillRow(i * bar_w, row, bar_w, ' ');
    }

    // Foreground colour band above the bottom row: 16 swatches of full blocks
    const band_h = @max(1, row_count / 8);
    const fg_count = 16;
    const swatch_w = cols / fg_count;
    for (0..fg_count) |i| {
        setAttribute(.{ .foreground = @fromBackingInt(@intCast(i)), .background = .black });
        const x = i * swatch_w;
        // The last swatch takes the rounding remainder, but stops short of the
        // last column so the band never reaches the screen's last cell.
        const sw = if (i == fg_count - 1) cols - 1 - x else swatch_w;
        var r: usize = 0;
        while (r < band_h) : (r += 1) fillRow(x, last_row - band_h + r, sw, SimpleTextOutput.blockelement_full_block);
    }

    // Edge frame (right edge one column in) and corner coordinates inside it
    drawBox(0, 0, cols - 1, row_count, .{ .foreground = .white, .background = .black }, false);
    var buf: [32]u8 = undefined;
    setAttribute(.{ .foreground = .white, .background = .black });
    setCursor(1, 1);
    print("0,0", .{});
    const br = std.fmt.bufPrint(&buf, "{d},{d}", .{ cols - 1, row_count - 1 }) catch "";
    setCursor(cols - 2 - br.len, last_row - 1);
    print("{s}", .{br});

    // Info panel
    var lines_buf: [6][64]u8 = undefined;
    var n: usize = 0;
    addLine(&lines_buf, &n, "Text mode {d} of {d}", .{ mode, count });
    addLine(&lines_buf, &n, "{d} x {d} characters", .{ cols, row_count });
    if (graphics.locate()) |gop| {
        const info = gop.mode.info;
        addLine(&lines_buf, &n, "{d} x {d} pixels", .{ info.horizontal_resolution, info.vertical_resolution });
        addLine(&lines_buf, &n, "Cell {d} x {d} pixels", .{ info.horizontal_resolution / cols, info.vertical_resolution / row_count });
    } else {
        addLine(&lines_buf, &n, "No GOP (serial or text-only console)", .{});
    }
    addLine(&lines_buf, &n, "Box drawing: {s}", .{if (hasBoxDrawing()) "yes" else "no (ASCII)"});
    addLine(&lines_buf, &n, "Any key: next mode   Esc: stop", .{});

    var text_w: usize = 0;
    for (lines_buf[0..n]) |*l| text_w = @max(text_w, std.mem.sliceTo(l, 0).len);
    const panel_w = @min(text_w + 6, cols - 3);
    const panel_h = @min(n + 4, row_count - 2);
    const px = (cols - 1 - panel_w) / 2;
    const py = (row_count - panel_h) / 2;

    const accent: Attribute.ForegroundColor = switch (mode % 6) {
        0 => .yellow,
        1 => .lightcyan,
        2 => .lightgreen,
        3 => .lightmagenta,
        4 => .lightred,
        else => .lightblue,
    };
    drawBox(px, py, panel_w, panel_h, .{ .foreground = accent, .background = .black }, true);
    setAttribute(.{ .foreground = .white, .background = .black });
    for (lines_buf[0..n], 0..) |*l, i| {
        if (2 + i >= panel_h - 1) break;
        const text = std.mem.sliceTo(l, 0);
        setCursor(px + 3, py + 2 + i);
        print("{s}", .{text[0..@min(text.len, panel_w -| 6)]});
    }
    setAttribute(normal);
}

/// Format one panel line into the next slot (NUL-terminated).
fn addLine(bufs: *[6][64]u8, n: *usize, comptime fmt: []const u8, args: anytype) void {
    if (n.* >= bufs.len) return;
    const slot = &bufs[n.*];
    const text = std.fmt.bufPrint(slot[0 .. slot.len - 1], fmt, args) catch slot[0..0];
    slot[text.len] = 0;
    n.* += 1;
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

/// Colour of the frame drawn around the screen.
pub const border: Attribute = .{ .foreground = .lightblue, .background = .black };

/// Screen area inside the border: first/last usable column and row.
pub const Inner = struct { left: usize, top: usize, right: usize, bottom: usize };

/// Draw a frame around the whole text console in `border` colours, with
/// `title` centred in the top edge and `footer` in the bottom edge.
/// Returns the area inside the frame.
///
/// The frame's right edge is one column in from the screen edge: writing
/// the last cell of the last row makes UEFI consoles scroll the screen.
pub fn drawBorder(title_text: []const u8, footer: []const u8) Inner {
    const w = columns();
    const h = rows();
    const inner: Inner = .{ .left = 1, .top = 1, .right = w -| 3, .bottom = h -| 2 };
    if (w < 8 or h < 4) return inner;

    const right = w - 2; // column of the right edge
    const bottom = h - 1; // row of the bottom edge
    drawBox(0, 0, right + 1, h, border, false);

    // Title centred in the top edge, footer at the left of the bottom edge
    if (title_text.len > 0 and title_text.len + 4 < right) {
        setCursor((right + 1 - (title_text.len + 2)) / 2, 0);
        setAttribute(title);
        print(" {s} ", .{title_text});
    }
    if (footer.len > 0) {
        setCursor(2, bottom);
        setAttribute(border);
        const room = right -| 5;
        print(" {s} ", .{footer[0..@min(footer.len, room)]});
    }

    setAttribute(normal);
    return inner;
}

/// Draw a double-line box (ASCII if the console has no box characters)
/// covering `width` x `height` cells from (left, top), edges included.
/// With `fill`, the inside is cleared to `attr`'s background.
/// The caller keeps the box off the screen's last cell (see `drawBorder`).
pub fn drawBox(left: usize, top: usize, width: usize, height: usize, attr: Attribute, fill: bool) void {
    if (width < 2 or height < 2) return;
    const g = glyphs();
    const right = left + width - 1;
    const bottom = top + height - 1;

    setAttribute(attr);
    // Top and bottom edges
    fillRow(left, top, 1, g.top_left);
    fillRow(left + 1, top, width - 2, g.horizontal);
    fillRow(right, top, 1, g.top_right);
    fillRow(left, bottom, 1, g.bottom_left);
    fillRow(left + 1, bottom, width - 2, g.horizontal);
    fillRow(right, bottom, 1, g.bottom_right);

    // Sides, and the inside
    var row = top + 1;
    while (row < bottom) : (row += 1) {
        fillRow(left, row, 1, g.vertical);
        if (fill) fillRow(left + 1, row, width - 2, ' ');
        fillRow(right, row, 1, g.vertical);
    }
}

/// Write `count` copies of `ch` from (column, row) in the current attribute.
pub fn fillRow(column: usize, row: usize, count: usize, ch: u16) void {
    var line: [512:0]u16 = undefined;
    var left = count;
    var col = column;
    while (left > 0) {
        const n = @min(left, line.len);
        @memset(line[0..n], ch);
        line[n] = 0;
        setCursor(col, row);
        puts16(line[0..n :0]);
        left -= n;
        col += n;
    }
}

/// True if the console can show the box drawing characters.
pub fn hasBoxDrawing() bool {
    return glyphs().horizontal != '-';
}

const Glyphs = struct {
    horizontal: u16,
    vertical: u16,
    top_left: u16,
    top_right: u16,
    bottom_left: u16,
    bottom_right: u16,
};

/// Double-line box drawing characters if the console can show them, else ASCII.
fn glyphs() Glyphs {
    const T = SimpleTextOutput;
    const boxes: Glyphs = .{
        .horizontal = T.boxdraw_double_horizontal,
        .vertical = T.boxdraw_double_vertical,
        .top_left = T.boxdraw_double_down_right,
        .top_right = T.boxdraw_double_down_left,
        .bottom_left = T.boxdraw_double_up_right,
        .bottom_right = T.boxdraw_double_up_left,
    };
    const ascii: Glyphs = .{
        .horizontal = '-',
        .vertical = '|',
        .top_left = '+',
        .top_right = '+',
        .bottom_left = '+',
        .bottom_right = '+',
    };
    const o = out orelse return ascii;
    const sample = [_:0]u16{ boxes.horizontal, boxes.vertical, boxes.top_left, boxes.top_right, boxes.bottom_left, boxes.bottom_right };
    const ok = o.testString(&sample) catch false;
    return if (ok) boxes else ascii;
}

/// Print `text` padded with spaces to `width` columns (truncated if longer).
pub fn printPadded(text: []const u8, width: usize) void {
    const shown = text[0..@min(text.len, width)];
    print("{s}", .{shown});
    var i: usize = shown.len;
    while (i < width) : (i += 1) print(" ", .{});
}
