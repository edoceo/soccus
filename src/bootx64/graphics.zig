//
// Graphics Output Protocol (GOP): mode listing, mode cycling, test pattern.
//

const std = @import("std");
const uefi = std.os.uefi;
const console = @import("console.zig");
const print = console.print;

const GraphicsOutput = uefi.protocol.GraphicsOutput;
const Pixel = GraphicsOutput.BltPixel;

fn rgb(r: u8, g: u8, b: u8) Pixel {
    return .{ .red = r, .green = g, .blue = b, .reserved = 0 };
}

const white = rgb(0xff, 0xff, 0xff);
const black = rgb(0x00, 0x00, 0x00);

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

pub fn locate() ?*GraphicsOutput {
    const bs = uefi.system_table.boot_services orelse return null;
    return bs.locateProtocol(GraphicsOutput, null) catch null;
}

/// Print the current pixel resolution, or that there is no GOP.
pub fn report() void {
    const gop = locate() orelse {
        print("Graphics: no GOP\n", .{});
        return;
    };
    const info = gop.mode.info;
    print("Graphics: {d}x{d} pixels, {t} (mode {d}, {d} available)\n", .{
        info.horizontal_resolution, info.vertical_resolution, info.pixel_format, gop.mode.mode, gop.mode.max_mode,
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

/// Fill a rectangle with a solid colour (clipped to the screen).
fn fill(gop: *GraphicsOutput, color: Pixel, x: usize, y: usize, w: usize, h: usize) void {
    const sw = gop.mode.info.horizontal_resolution;
    const sh = gop.mode.info.vertical_resolution;
    if (x >= sw or y >= sh) return;
    const cw = @min(w, sw - x);
    const ch = @min(h, sh - y);
    if (cw == 0 or ch == 0) return;
    var px = color;
    gop.blt(@ptrCast(&px), .blt_video_fill, 0, 0, x, y, cw, ch, 0) catch {};
}

/// Draw a test pattern for the current mode:
///   - a 2 pixel white frame on the screen edge (shows overscan/cropping),
///   - a band of colour bars across the middle,
///   - a white-bordered box below it whose colour changes with `index`.
/// The top quarter of the screen is left free for text.
fn drawTestPattern(gop: *GraphicsOutput, index: u32) void {
    const w = gop.mode.info.horizontal_resolution;
    const h = gop.mode.info.vertical_resolution;
    const t = 2; // frame thickness

    // Edge frame
    fill(gop, white, 0, 0, w, t);
    fill(gop, white, 0, h - t, w, t);
    fill(gop, white, 0, 0, t, h);
    fill(gop, white, w - t, 0, t, h);

    // Colour bars: y in [h/4, h/2)
    const bar_w = (w - 2 * t) / bars.len;
    for (bars, 0..) |c, i| {
        fill(gop, c, t + i * bar_w, h / 4, bar_w, h / 4);
    }

    // Box: centred horizontally, y in [h/2 + h/16, h/2 + h/16 + h/4)
    const box_w = w / 2;
    const box_h = h / 4;
    const box_x = (w - box_w) / 2;
    const box_y = h / 2 + h / 16;
    const border = @max(4, w / 160);
    fill(gop, white, box_x, box_y, box_w, box_h);
    fill(gop, bars[(index + 1) % bars.len], box_x + border, box_y + border, box_w - 2 * border, box_h - 2 * border);
    // A black square in the middle of the box makes the centre easy to see.
    const sq = box_h / 3;
    fill(gop, black, box_x + (box_w - sq) / 2, box_y + (box_h - sq) / 2, sq, sq);
}

/// Switch to each GOP mode in turn, draw the test pattern and wait for a key.
/// Esc stops early. Restores the starting mode and resyncs the text console.
///
/// Note: ConOut doesn't know the GOP mode changed, so the info text it draws
/// may be offset or missing in some modes. The text summary from `listModes`
/// afterwards is the reliable record.
pub fn cycleModes() void {
    const gop = locate() orelse {
        print("Graphics: no GOP, skipping graphics modes\n", .{});
        return;
    };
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
        // setMode clears the screen to black.
        drawTestPattern(gop, m);
        console.home();
        print("Graphics mode {d} of {d}: {d}x{d} {t}\n", .{ m, count, w, h, info.pixel_format });
        print("Any key: next mode   Esc: stop\n", .{});

        if (console.waitForKey()) |k| {
            if (k.scan_code == console.scan_esc) break;
        }
    }

    gop.setMode(original) catch {};
    console.resync();
}
