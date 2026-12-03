//
// Off-screen drawing surface for the Graphics Output Protocol.
//
// Everything is drawn into a backbuffer of BltPixels (B, G, R, reserved;
// GOP converts to the framebuffer's real pixel format), then copied to the
// screen with Blt(BufferToVideo). This gives:
//   - text drawn with our own font, independent of ConOut (which doesn't
//     follow GOP mode changes),
//   - transparent text and translucent panels over an image, because we can
//     read back what's under them,
//   - no flicker: compose a frame, then present it (or just a dirty rect).
//

const std = @import("std");
const uefi = std.os.uefi;
const font_mod = @import("font.zig");

pub const GraphicsOutput = uefi.protocol.GraphicsOutput;
pub const Pixel = GraphicsOutput.BltPixel;
pub const Font = font_mod.Font;

pub fn rgb(r: u8, g: u8, b: u8) Pixel {
    return .{ .red = r, .green = g, .blue = b, .reserved = 0 };
}

pub const white = rgb(0xff, 0xff, 0xff);
pub const black = rgb(0x00, 0x00, 0x00);

pub const Canvas = struct {
    gop: *GraphicsOutput,
    width: usize,
    height: usize,
    pixels: []Pixel,

    /// Allocate a backbuffer matching the current GOP mode.
    pub fn init(gpa: std.mem.Allocator, gop: *GraphicsOutput) !Canvas {
        const w: usize = gop.mode.info.horizontal_resolution;
        const h: usize = gop.mode.info.vertical_resolution;
        return .{ .gop = gop, .width = w, .height = h, .pixels = try gpa.alloc(Pixel, w * h) };
    }

    pub fn deinit(self: *Canvas, gpa: std.mem.Allocator) void {
        gpa.free(self.pixels);
        self.* = undefined;
    }

    /// Clip a rectangle to the canvas; null if nothing is left.
    fn clip(self: *const Canvas, x: usize, y: usize, w: usize, h: usize) ?struct { usize, usize, usize, usize } {
        if (x >= self.width or y >= self.height or w == 0 or h == 0) return null;
        return .{ x, y, @min(w, self.width - x), @min(h, self.height - y) };
    }

    pub fn fill(self: *Canvas, color: Pixel, x: usize, y: usize, w: usize, h: usize) void {
        const cx, const cy, const cw, const ch = self.clip(x, y, w, h) orelse return;
        var row = cy;
        while (row < cy + ch) : (row += 1) {
            @memset(self.pixels[row * self.width + cx ..][0..cw], color);
        }
    }

    /// Blend `color` over the rectangle; alpha 0 = unchanged, 255 = opaque.
    /// Use for translucent panels over a background image.
    pub fn blend(self: *Canvas, color: Pixel, alpha: u8, x: usize, y: usize, w: usize, h: usize) void {
        const cx, const cy, const cw, const ch = self.clip(x, y, w, h) orelse return;
        const a: u16 = alpha;
        const inv: u16 = 255 - a;
        var row = cy;
        while (row < cy + ch) : (row += 1) {
            for (self.pixels[row * self.width + cx ..][0..cw]) |*p| {
                p.red = @intCast((@as(u16, p.red) * inv + @as(u16, color.red) * a) / 255);
                p.green = @intCast((@as(u16, p.green) * inv + @as(u16, color.green) * a) / 255);
                p.blue = @intCast((@as(u16, p.blue) * inv + @as(u16, color.blue) * a) / 255);
            }
        }
    }

    /// Outline of a rectangle, `t` pixels thick, drawn inside it.
    pub fn frame(self: *Canvas, color: Pixel, x: usize, y: usize, w: usize, h: usize, t: usize) void {
        if (w < 2 * t or h < 2 * t) return self.fill(color, x, y, w, h);
        self.fill(color, x, y, w, t);
        self.fill(color, x, y + h - t, w, t);
        self.fill(color, x, y, t, h);
        self.fill(color, x + w - t, y, t, h);
    }

    /// Draw `text` with its top-left corner at (x, y). `bg` null means
    /// transparent: only the glyph pixels are written. Returns the width drawn.
    pub fn text(self: *Canvas, font: Font, x: usize, y: usize, str: []const u8, fg: Pixel, bg: ?Pixel) usize {
        if (bg) |b| self.fill(b, x, y, font.textWidth(str), font.height);
        var gx = x;
        for (str) |c| {
            const g = font.glyph(c);
            var py: u32 = 0;
            while (py < font.height) : (py += 1) {
                const sy = y + py;
                if (sy >= self.height) break;
                var px: u32 = 0;
                while (px < font.width) : (px += 1) {
                    const sx = gx + px;
                    if (sx >= self.width) break;
                    if (font.pixel(g, px, py)) self.pixels[sy * self.width + sx] = fg;
                }
            }
            gx += font.width;
        }
        return gx - x;
    }

    /// Copy the whole backbuffer to the screen.
    pub fn present(self: *Canvas) void {
        self.presentRect(0, 0, self.width, self.height);
    }

    /// Copy one rectangle of the backbuffer to the same place on screen,
    /// e.g. just the menu after the selection moved.
    pub fn presentRect(self: *Canvas, x: usize, y: usize, w: usize, h: usize) void {
        const cx, const cy, const cw, const ch = self.clip(x, y, w, h) orelse return;
        self.gop.blt(self.pixels.ptr, .blt_buffer_to_video, cx, cy, cx, cy, cw, ch, self.width * @sizeOf(Pixel)) catch {};
    }
};
