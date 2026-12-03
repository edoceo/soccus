//
// Graphics Output Protocol (GOP): mode listing, mode cycling, test pattern.
//

const std = @import("std");
const uefi = std.os.uefi;
const console = @import("console.zig");
const font = @import("font.zig");
const canvas_mod = @import("canvas.zig");
const print = console.print;

const GraphicsOutput = canvas_mod.GraphicsOutput;
const Pixel = canvas_mod.Pixel;
const Canvas = canvas_mod.Canvas;
const rgb = canvas_mod.rgb;
const white = canvas_mod.white;
const black = canvas_mod.black;

/// Colour bars, left to right.
const bars = [_]Pixel{
    rgb(0xff, 0xff, 0xff), // white
    rgb(0xff, 0xff, 0x00), // yellow
    rgb(0x00, 0xff, 0xff), // cyan
    rgb(0x00, 0xff, 0x00), // green
    rgb(0xff, 0x00, 0xff), // magenta
    rgb(0xff, 0x00, 0x00), // red
    rgb(0x00, 0x00, 0xff), // blue
    rgb(0x80, 0x80, 0x80), // grey
};

/// Where the GOP in use came from.
pub const Source = enum {
    /// The GOP on SystemTable.ConsoleOutHandle: the screen ConOut draws on.
    /// With EDK2's ConSplitter this is a virtual GOP that forwards to the
    /// physical display(s) in the console.
    console_out,
    /// First GOP from LocateProtocol: an arbitrary display. Only used when
    /// the console handle has no GOP (e.g. serial-only ConOut plus a GPU).
    any,
};

const Located = struct { gop: *GraphicsOutput, source: Source };

fn locateWithSource() ?Located {
    const bs = uefi.system_table.boot_services orelse return null;
    if (uefi.system_table.console_out_handle) |handle| {
        if (bs.handleProtocol(GraphicsOutput, handle) catch null) |gop| {
            return .{ .gop = gop, .source = .console_out };
        }
    }
    const gop = (bs.locateProtocol(GraphicsOutput, null) catch null) orelse return null;
    return .{ .gop = gop, .source = .any };
}

/// The GOP to draw on: preferably the console's screen (see `Source`).
pub fn locate() ?*GraphicsOutput {
    const found = locateWithSource() orelse return null;
    return found.gop;
}

/// Number of handles with a GOP (physical outputs, plus ConSplitter's virtual one).
pub fn countInstances() usize {
    const bs = uefi.system_table.boot_services orelse return 0;
    const handles = (bs.locateHandleBuffer(.{ .by_protocol = &GraphicsOutput.guid }) catch return 0) orelse return 0;
    defer bs.freePool(@ptrCast(@alignCast(handles.ptr))) catch {};
    return handles.len;
}

/// Print the current pixel resolution, or that there is no GOP.
pub fn report() void {
    const found = locateWithSource() orelse {
        print("Graphics: no GOP\n", .{});
        return;
    };
    const gop = found.gop;
    const info = gop.mode.info;
    print("Graphics: {d}x{d} pixels, {t} (mode {d}, {d} available)\n", .{
        info.horizontal_resolution, info.vertical_resolution, info.pixel_format, gop.mode.mode, gop.mode.max_mode,
    });
    print("Graphics: using {s} GOP, {d} GOP handle(s) present\n", .{
        switch (found.source) {
            .console_out => "console",
            .any => "first available (console has none)",
        },
        countInstances(),
    });
}

/// Print every GOP mode the firmware offers, marking the current one.
pub fn listModes() void {
    const gop = locate() orelse return;
    var pager: console.Pager = .init();
    var m: u32 = 0;
    while (m < gop.mode.max_mode and !pager.stopped) : (m += 1) {
        const mark: u8 = if (m == gop.mode.mode) '*' else ' ';
        if (gop.queryMode(m)) |info| {
            print("{c} {d:>3}: {d}x{d}\n", .{ mark, m, info.horizontal_resolution, info.vertical_resolution });
        } else |err| {
            print("{c} {d:>3}: {t}\n", .{ mark, m, err });
        }
        pager.line();
    }
}

/// Full-screen test pattern:
///   - colour bars over the whole height,
///   - a black-to-white ramp along the bottom eighth (shows banding),
///   - a 2 pixel white frame on the screen edge (shows overscan/cropping),
///   - the corner coordinates in the top-left and bottom-right corners,
///   - a centred info panel, its border colour changing with the mode.
fn drawTestPattern(c: *Canvas, mode: u32, count: u32) void {
    const w = c.width;
    const h = c.height;
    const f = font.forScreen(h);

    // Colour bars, full height. The last bar takes the rounding remainder.
    const bar_w = w / bars.len;
    for (bars, 0..) |color, i| {
        const x = i * bar_w;
        const bw = if (i == bars.len - 1) w - x else bar_w;
        c.fill(color, x, 0, bw, h);
    }

    // Grey ramp along the bottom eighth.
    const ramp_h = h / 8;
    var x: usize = 0;
    while (x < w) : (x += 1) {
        const v: u8 = @intCast(x * 255 / @max(w - 1, 1));
        c.fill(rgb(v, v, v), x, h - ramp_h, 1, ramp_h);
    }

    // Edge frame.
    c.frame(white, 0, 0, w, h, 2);

    // Corner coordinates.
    var buf: [64]u8 = undefined;
    _ = c.text(f, 4, 4, "0,0", white, black);
    const br = std.fmt.bufPrint(&buf, "{d},{d}", .{ w - 1, h - 1 }) catch "";
    _ = c.text(f, w -| (f.textWidth(br) + 4), h -| (f.height + 4), br, white, black);

    // Info panel.
    const info = c.gop.mode.info;
    var lines_buf: [6][64]u8 = undefined;
    const lines = [_][]const u8{
        std.fmt.bufPrint(&lines_buf[0], "Graphics mode {d} of {d}", .{ mode, count }) catch "",
        std.fmt.bufPrint(&lines_buf[1], "{d} x {d}", .{ w, h }) catch "",
        std.fmt.bufPrint(&lines_buf[2], "{t}", .{info.pixel_format}) catch "",
        std.fmt.bufPrint(&lines_buf[3], "{d} pixels per scan line", .{info.pixels_per_scan_line}) catch "",
        std.fmt.bufPrint(&lines_buf[4], "Font {d}x{d}", .{ f.width, f.height }) catch "",
        "Any key: next mode   Esc: stop",
    };
    var text_w: usize = 0;
    for (lines) |l| text_w = @max(text_w, f.textWidth(l));

    const pad = f.width * 2;
    const border = @max(4, w / 320);
    const panel_w = @min(text_w + 2 * pad + 2 * border, w);
    const panel_h = @min(lines.len * f.height + 2 * pad + 2 * border, h);
    const px = (w - panel_w) / 2;
    const py = (h - panel_h) / 2;

    c.fill(black, px, py, panel_w, panel_h);
    c.frame(bars[(mode + 1) % bars.len], px, py, panel_w, panel_h, border);
    for (lines, 0..) |l, i| {
        _ = c.text(f, px + border + pad, py + border + pad + i * f.height, l, white, null);
    }

    c.present();
}

/// Switch to each GOP mode in turn, draw the test pattern and wait for a key.
/// Esc stops early. Restores the starting mode and resyncs the text console.
pub fn cycleModes() void {
    const gop = locate() orelse {
        print("Graphics: no GOP, skipping graphics modes\n", .{});
        return;
    };
    const gpa = uefi.pool_allocator;
    const original = gop.mode.mode;
    const count = gop.mode.max_mode;

    var m: u32 = 0;
    while (m < count) : (m += 1) {
        const info = gop.queryMode(m) catch |err| {
            print("Graphics mode {d}: {t}\n", .{ m, err });
            continue;
        };
        const w = info.horizontal_resolution;
        const h = info.vertical_resolution;

        gop.setMode(m) catch |err| {
            print("Graphics mode {d} ({d}x{d}): setMode failed: {t}\n", .{ m, w, h, err });
            continue;
        };

        var c = Canvas.init(gpa, gop) catch |err| {
            // ConOut may be unreadable now, but try anyway.
            print("Graphics mode {d} ({d}x{d}): no memory for backbuffer: {t}\n", .{ m, w, h, err });
            continue;
        };
        defer c.deinit(gpa);
        drawTestPattern(&c, m, count);

        if (console.waitForKey()) |k| {
            if (k.scan_code == console.scan_esc) break;
        }
    }

    gop.setMode(original) catch {};
    console.resync();
}
