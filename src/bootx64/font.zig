//
// Bitmap fonts in PC Screen Font format (PSF1 and PSF2), parsed at compile time.
//
// Bundled: Spleen 8x16 and 16x32 by Frederic Cambus, BSD-2-Clause
// (see fonts/LICENSE.spleen). Glyphs are indexed by code point for ASCII;
// anything outside printable ASCII is drawn as '?'.
//
// No UEFI dependencies, so `zig build test` runs these tests on the host.
//

const std = @import("std");

pub const Font = struct {
    width: u32,
    height: u32,
    /// Bytes per glyph row: (width + 7) / 8. Bit 7 of the first byte is the leftmost pixel.
    row_bytes: u32,
    count: u32,
    glyphs: []const u8,

    pub fn glyph(self: Font, c: u21) []const u8 {
        const i: u32 = if (c >= 0x20 and c < 0x7f and c < self.count) c else '?';
        const size = self.row_bytes * self.height;
        return self.glyphs[i * size ..][0..size];
    }

    /// Is pixel (x, y) of glyph `g` set?
    pub fn pixel(self: Font, g: []const u8, x: u32, y: u32) bool {
        const byte = g[y * self.row_bytes + x / 8];
        return byte & (@as(u8, 0x80) >> @intCast(x % 8)) != 0;
    }

    /// Width in pixels of `text` (one glyph per byte).
    pub fn textWidth(self: Font, text: []const u8) usize {
        return text.len * self.width;
    }
};

const psf1_magic = [2]u8{ 0x36, 0x04 };
const psf2_magic: u32 = 0x864ab572;

pub fn parse(comptime data: []const u8) Font {
    if (data.len >= 4 and data[0] == psf1_magic[0] and data[1] == psf1_magic[1]) {
        const mode = data[2];
        const height: u32 = data[3];
        const count: u32 = if (mode & 0x01 != 0) 512 else 256;
        const end = 4 + count * height;
        if (data.len < end) @compileError("PSF1 font truncated");
        return .{ .width = 8, .height = height, .row_bytes = 1, .count = count, .glyphs = data[4..end] };
    }
    if (data.len >= 32 and std.mem.readInt(u32, data[0..4], .little) == psf2_magic) {
        const header_size = std.mem.readInt(u32, data[8..12], .little);
        const count = std.mem.readInt(u32, data[16..20], .little);
        const glyph_size = std.mem.readInt(u32, data[20..24], .little);
        const height = std.mem.readInt(u32, data[24..28], .little);
        const width = std.mem.readInt(u32, data[28..32], .little);
        const row_bytes = (width + 7) / 8;
        if (glyph_size != row_bytes * height) @compileError("PSF2 glyph size mismatch");
        const end = header_size + count * glyph_size;
        if (data.len < end) @compileError("PSF2 font truncated");
        return .{ .width = width, .height = height, .row_bytes = row_bytes, .count = count, .glyphs = data[header_size..end] };
    }
    @compileError("not a PSF1/PSF2 font");
}

pub const small = parse(@embedFile("fonts/spleen-8x16.psfu"));
pub const large = parse(@embedFile("fonts/spleen-16x32.psfu"));

/// 8x16 for screens up to 1200 lines high, 16x32 above.
pub fn forScreen(height: usize) Font {
    return if (height > 1200) large else small;
}

fn renderAscii(writer: *std.Io.Writer, font: Font, c: u8) !void {
    const g = font.glyph(c);
    var y: u32 = 0;
    while (y < font.height) : (y += 1) {
        var x: u32 = 0;
        while (x < font.width) : (x += 1) try writer.writeByte(if (font.pixel(g, x, y)) '#' else '.');
        try writer.writeByte('\n');
    }
}

test "fonts parse" {
    try std.testing.expectEqual(@as(u32, 8), small.width);
    try std.testing.expectEqual(@as(u32, 16), small.height);
    try std.testing.expectEqual(@as(u32, 16), large.width);
    try std.testing.expectEqual(@as(u32, 32), large.height);
    try std.testing.expectEqual(@as(u32, 2), large.row_bytes);
}

test "ascii glyphs are at their code points" {
    // Space is blank, 'A' and '#' have pixels; 'A' differs from 'B'.
    for ([_]Font{ small, large }) |f| {
        try std.testing.expect(std.mem.allEqual(u8, f.glyph(' '), 0));
        try std.testing.expect(!std.mem.allEqual(u8, f.glyph('A'), 0));
        try std.testing.expect(!std.mem.eql(u8, f.glyph('A'), f.glyph('B')));
    }
    // Non-ASCII falls back to '?'
    try std.testing.expectEqualSlices(u8, small.glyph('?'), small.glyph(0x2603));
}

test "render A" {
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try renderAscii(&w, small, 'A');
    // The 8x16 'A' must have a filled crossbar row somewhere.
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "######") != null);
}
