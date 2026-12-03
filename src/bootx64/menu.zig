//
// Text menu: a title bar, a list of entries and a help line.
//
// Keys: Up/Down (or k/j) move, Home/End jump, Enter selects,
// 1-9 select directly, Esc returns null.
//

const std = @import("std");
const console = @import("console.zig");
const print = console.print;

pub const Item = struct {
    label: []const u8,
    /// One line shown at the bottom while the item is highlighted.
    help: []const u8 = "",
};

// EFI scan codes
const scan_up: u16 = 0x01;
const scan_down: u16 = 0x02;
const scan_home: u16 = 0x05;
const scan_end: u16 = 0x06;

/// Show the menu and return the index of the chosen item, or null on Esc.
pub fn run(title: []const u8, items: []const Item, initial: usize) ?usize {
    std.debug.assert(items.len > 0);
    var selected: usize = @min(initial, items.len - 1);

    console.showCursor(false);
    defer console.showCursor(true);
    console.setAttribute(console.normal);
    console.clear();

    while (true) {
        draw(title, items, selected);

        const key = console.waitForKey() orelse continue;
        switch (key.scan_code) {
            scan_up => selected = if (selected == 0) items.len - 1 else selected - 1,
            scan_down => selected = (selected + 1) % items.len,
            scan_home => selected = 0,
            scan_end => selected = items.len - 1,
            console.scan_esc => return finish(null),
            else => switch (key.unicode_char) {
                '\r', '\n' => return finish(selected),
                'k' => selected = if (selected == 0) items.len - 1 else selected - 1,
                'j' => selected = (selected + 1) % items.len,
                '1'...'9' => {
                    const n: usize = key.unicode_char - '1';
                    if (n < items.len) return finish(n);
                },
                else => {},
            },
        }
    }
}

fn finish(result: ?usize) ?usize {
    console.setAttribute(console.normal);
    console.clear();
    return result;
}

fn draw(title: []const u8, items: []const Item, selected: usize) void {
    const width = console.columns();
    const rows = console.rows();
    const box_w = @min(width - 4, 60);
    const left = (width - box_w) / 2;
    const top: usize = 3;

    // Title bar across the full width
    console.setCursor(0, 0);
    console.setAttribute(console.title);
    const pad = (width -| title.len) / 2;
    var i: usize = 0;
    while (i < pad) : (i += 1) print(" ", .{});
    console.printPadded(title, width - pad - 1);

    // Entries
    for (items, 0..) |item, idx| {
        console.setCursor(left, top + idx);
        console.setAttribute(if (idx == selected) console.highlight else console.normal);
        var label_buf: [128]u8 = undefined;
        const label = if (idx < 9)
            std.fmt.bufPrint(&label_buf, " {d}. {s}", .{ idx + 1, item.label }) catch item.label
        else
            std.fmt.bufPrint(&label_buf, "    {s}", .{item.label}) catch item.label;
        console.printPadded(label, box_w);
    }

    // Help for the highlighted entry, then key help on the last line
    console.setAttribute(console.normal);
    console.setCursor(left, top + items.len + 1);
    console.printPadded(items[selected].help, box_w);
    console.setCursor(0, rows - 1);
    console.printPadded("  Up/Down: move   Enter: select   1-9: choose   Esc: back", width - 1);
}
