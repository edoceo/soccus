//
// Boot configuration: soccus-config.zon on the boot volume.
//
// The file is ZON (Zig Object Notation, the syntax of build.zig.zon) and is
// parsed with std.zon straight into the `Config` struct below, so the struct
// *is* the schema. Unknown fields, wrong types and missing required fields
// are reported with line:column. See soccus-config.zon for an example.
//
// Search order (first found wins):
//   \EFI\BOOT\soccus-config.zon
//   \soccus-config.zon
//
// No file: the built-in `fallback` config. A broken file: the errors are
// shown, then the fallback is used so the machine still has a menu.
//
// `parse` has no UEFI dependencies and is tested on the host (`zig build test`).
//

const std = @import("std");

pub const Config = struct {
    /// Menu title.
    title: []const u8 = "soccus",
    /// `name` of the entry highlighted when the menu opens (first if null).
    default: ?[]const u8 = null,
    /// Add a "Tools..." item that opens the built-in tools (test console,
    /// system information, reboot, ...) as a sub-menu.
    tools: bool = true,
    entries: []const Entry,
};

pub const Entry = struct {
    /// Menu label.
    name: []const u8,
    /// One line shown under the menu while the entry is highlighted.
    /// Generated from the entry if empty.
    help: []const u8 = "",
    boot: Boot,
};

/// What an entry boots. In ZON: `.boot = .{ .linux = .{ ... } }`.
pub const Boot = union(enum) {
    /// Linux kernel with an EFI stub (CONFIG_EFI_STUB).
    linux: Linux,
    /// Any EFI application: Windows Boot Manager, UEFI Shell, memtest86+,
    /// a Unified Kernel Image, another boot loader, ...
    efi: Efi,
    /// A firmware boot option (Boot####, see `efibootmgr` / `uefimgr`):
    /// set BootNext to it and reboot. Good for PXE or a USB stick option.
    boot_next: u16,
};

pub const Linux = struct {
    /// Kernel path on the boot volume, '/' or '\' separated.
    kernel: []const u8,
    /// Initrds, loaded in order and concatenated (e.g. CPU microcode first,
    /// then the main initramfs), as syslinux `INITRD a,b` does.
    initrd: []const []const u8 = &.{},
    /// Kernel command line.
    cmdline: []const u8 = "",
};

pub const Efi = struct {
    /// Image path on the boot volume, '/' or '\' separated.
    path: []const u8,
    /// Load options (command line) passed to the image, UTF-16 encoded.
    options: []const u8 = "",
};

/// Used when there is no config file, or it can't be parsed.
pub const fallback: Config = .{
    .entries = &.{.{
        .name = "Linux",
        .boot = .{ .linux = .{
            .kernel = "/vmlinuz",
            .initrd = &.{"/initrd.img"},
            .cmdline = "console=tty0 console=ttyS0,115200 ro",
        } },
    }},
};

pub const search_paths = [_][]const u8{
    "\\EFI\\BOOT\\soccus-config.zon",
    "\\soccus-config.zon",
};

pub const ParseError = error{ OutOfMemory, ParseZon, NoEntries };

/// Parse `source` and check it has entries (see also `defaultIndex`). Strings and slices in the result point into
/// `arena`. On `error.ParseZon` the details are in `diag`.
pub fn parse(gpa: std.mem.Allocator, arena: std.mem.Allocator, source: [:0]const u8, diag: *std.zon.parse.Diagnostics) ParseError!Config {
    const cfg = try std.zon.parse.fromSlice(Config, .{
        .gpa = gpa,
        .arena = arena,
        .source = source,
        .diagnostics = diag,
    });
    if (cfg.entries.len == 0) return error.NoEntries;
    return cfg;
}

/// Index of the `default` entry (0 if none is set).
pub fn defaultIndex(cfg: Config) error{UnknownDefault}!usize {
    const name = cfg.default orelse return 0;
    for (cfg.entries, 0..) |e, i| {
        if (std.mem.eql(u8, e.name, name)) return i;
    }
    return error.UnknownDefault;
}

/// Help line for an entry: its `help`, else a summary of what it boots.
pub fn describe(arena: std.mem.Allocator, e: Entry) ![]const u8 {
    if (e.help.len > 0) return e.help;
    return switch (e.boot) {
        .linux => |l| std.fmt.allocPrint(arena, "Linux {s}", .{l.kernel}),
        .efi => |x| std.fmt.allocPrint(arena, "EFI {s}", .{x.path}),
        .boot_next => |n| std.fmt.allocPrint(arena, "Firmware boot option Boot{X:0>4} (reboots)", .{n}),
    };
}

// ---------------------------------------------------------------------------
// Loading from the boot volume (UEFI only)
// ---------------------------------------------------------------------------

pub const Loaded = struct {
    config: Config,
    /// Where it came from, or null for the built-in fallback.
    path: ?[]const u8,
};

/// Find, read and parse the config file. Problems are printed, followed by
/// a key press, and the fallback config is returned. Never fails.
pub fn load() Loaded {
    const files = @import("files.zig");
    const console = @import("console.zig");
    const uefi = std.os.uefi;
    const print = console.print;

    const gpa = uefi.pool_allocator;
    // The config lives as long as the boot loader, so the arena is never freed.
    const arena_state = gpa.create(std.heap.ArenaAllocator) catch return .{ .config = fallback, .path = null };
    arena_state.* = .init(gpa);
    const arena = arena_state.allocator();

    const root = files.openBootVolume() catch return .{ .config = fallback, .path = null };
    defer root.close() catch {};

    for (search_paths) |path| {
        const data = files.readFile(gpa, root, path) catch |err| switch (err) {
            error.NotFound => continue,
            else => {
                print("{s}: cannot read: {t}\n", .{ path, err });
                return failed();
            },
        };
        defer gpa.free(data);
        const source = arena.dupeSentinel(u8, data, 0) catch return failed();

        var diag: std.zon.parse.Diagnostics = .{ .errors = &.{} };
        const cfg = parse(gpa, arena, source, &diag) catch |err| {
            switch (err) {
                error.ParseZon => {
                    var buf: [2048]u8 = undefined;
                    var w: std.Io.Writer = .fixed(&buf);
                    w.print("{f}", .{diag.fmt(path)}) catch {};
                    print("{s}", .{w.buffered()});
                },
                error.NoEntries => print("{s}: no entries\n", .{path}),
                error.OutOfMemory => print("{s}: out of memory\n", .{path}),
            }
            return failed();
        };
        _ = defaultIndex(cfg) catch {
            print("{s}: default \"{s}\" is not the name of an entry\n", .{ path, cfg.default.? });
            return failed();
        };
        return .{ .config = cfg, .path = path };
    }
    return .{ .config = fallback, .path = null };
}

fn failed() Loaded {
    const console = @import("console.zig");
    console.print("Using the built-in configuration. Press any key...\n", .{});
    _ = console.waitForKey();
    return .{ .config = fallback, .path = null };
}

// ---------------------------------------------------------------------------
// Tests (host)
// ---------------------------------------------------------------------------

fn testParse(source: [:0]const u8) !Config {
    var diag: std.zon.parse.Diagnostics = .{ .errors = &.{} };
    // Leaks into the test arena on purpose; the caller's arena owns it all.
    return parse(std.testing.allocator, test_arena.allocator(), source, &diag);
}

var test_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);

test "example soccus-config.zon parses" {
    const cfg = try testParse(@embedFile("soccus-config.zon"));
    try std.testing.expect(cfg.entries.len >= 3);
    _ = try defaultIndex(cfg);
    var kinds: [3]bool = @splat(false);
    for (cfg.entries) |e| kinds[@intFromEnum(e.boot)] = true;
    try std.testing.expect(kinds[0] and kinds[1] and kinds[2]); // shows every kind
}

test "defaults and all boot kinds" {
    const cfg = try testParse(
        \\.{
        \\    .default = "win",
        \\    .entries = .{
        \\        .{ .name = "lin", .boot = .{ .linux = .{ .kernel = "/k", .initrd = .{ "/a", "/b" } } } },
        \\        .{ .name = "win", .boot = .{ .efi = .{ .path = "/EFI/Microsoft/Boot/bootmgfw.efi" } } },
        \\        .{ .name = "pxe", .boot = .{ .boot_next = 0x0003 } },
        \\    },
        \\}
    );
    try std.testing.expectEqualStrings("soccus", cfg.title);
    try std.testing.expect(cfg.tools);
    try std.testing.expectEqual(@as(usize, 1), try defaultIndex(cfg));
    const l = cfg.entries[0].boot.linux;
    try std.testing.expectEqual(@as(usize, 2), l.initrd.len);
    try std.testing.expectEqualStrings("", l.cmdline);
    try std.testing.expectEqualStrings("", cfg.entries[1].boot.efi.options);
    try std.testing.expectEqual(@as(u16, 3), cfg.entries[2].boot.boot_next);
}

test "errors" {
    try std.testing.expectError(error.NoEntries, testParse(".{ .entries = .{} }"));
    try std.testing.expectError(error.UnknownDefault, defaultIndex(try testParse(
        \\.{ .default = "nope", .entries = .{ .{ .name = "a", .boot = .{ .boot_next = 1 } } } }
    )));
    // Unknown field, missing field, wrong type.
    try std.testing.expectError(error.ParseZon, testParse(".{ .entries = .{}, .bogus = 1 }"));
    try std.testing.expectError(error.ParseZon, testParse(".{ .entries = .{ .{ .name = \"a\" } } }"));
    try std.testing.expectError(error.ParseZon, testParse(".{ .entries = .{ .{ .name = 1, .boot = .{ .boot_next = 1 } } } }"));
}

test "diagnostics carry line and column" {
    var diag: std.zon.parse.Diagnostics = .{ .errors = &.{} };
    const src = ".{\n    .entries = .{},\n    .bogus = 1,\n}";
    try std.testing.expectError(error.ParseZon, parse(std.testing.allocator, test_arena.allocator(), src, &diag));
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.print("{f}", .{diag.fmt("x.zon")});
    try std.testing.expect(std.mem.startsWith(u8, w.buffered(), "x.zon:3:"));
}

test "describe" {
    const a = test_arena.allocator();
    try std.testing.expectEqualStrings("hi", try describe(a, .{ .name = "x", .help = "hi", .boot = .{ .boot_next = 1 } }));
    try std.testing.expectEqualStrings("Firmware boot option Boot000A (reboots)", try describe(a, .{ .name = "x", .boot = .{ .boot_next = 10 } }));
}
