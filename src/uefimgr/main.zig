//
// Read and Write the UEFI Variables
//
// See `usage` below.
//

const std = @import("std");
const efi_attr = @import("attr.zig");
const efi_info = @import("info.zig");
const decode = @import("decode.zig");
const transfer = @import("transfer.zig");
const delete = @import("delete.zig");
const inode = @import("inode.zig");

const EFI_VARS = transfer.EFI_VARS;

const usage =
    \\usage:
    \\  uefimgr [list] [-v] [NAME...]
    \\  uefimgr export --name NAME [--guid GUID] --output FILE
    \\  uefimgr import --name NAME [--guid GUID] --source FILE [--attr HEX] [--dry-run]
    \\  uefimgr delete --name NAME [--guid GUID] [--yes] [--dry-run]
    \\
    \\list (default)
    \\  NAME          only show variables whose name contains NAME (case-insensitive)
    \\  -v            verbose: long attribute descriptions, every Linux inode
    \\                flag (set or not), and full hexdumps
    \\
    \\export          write a variable's raw data (no attribute header) to a file
    \\import          write a file's bytes into a variable (needs root)
    \\delete          remove a variable (needs root; asks first unless --yes)
    \\  --name NAME   variable name, e.g. BootOrder, Boot0001
    \\  --guid GUID   vendor GUID (default: EFI global 8be4df61-93ca-11d2-aa0d-00e098032b8c)
    \\  --output FILE export destination, "-" for stdout
    \\  --source FILE import source, "-" for stdin
    \\  --attr HEX    import attributes, e.g. 0x7 (default: keep existing, else 0x7 NV BS RT)
    \\  --dry-run     import/delete: show what would happen without doing it
    \\  --yes         delete: do not ask for confirmation
    \\
;

/// EFI_GLOBAL_VARIABLE
const global_guid: efi_info.EfiGuid = .{
    .data1 = 0x8be4df61,
    .data2 = 0x93ca,
    .data3 = 0x11d2,
    .data4 = .{ 0xaa, 0x0d, 0x00, 0xe0, 0x98, 0x03, 0x2b, 0x8c },
};

const Command = enum { list, @"export", import, delete };

const Args = struct {
    command: Command = .list,
    verbose: bool = false,
    filters: []const []const u8 = &.{},
    name: ?[]const u8 = null,
    guid: efi_info.EfiGuid = global_guid,
    output: ?[]const u8 = null,
    source: ?[]const u8 = null,
    attributes: ?u32 = null,
    dry_run: bool = false,
    assume_yes: bool = false,
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);

    const args = parseArgs(arena, argv[1..]) catch |err| {
        if (err != error.Help) std.debug.print("\n", .{});
        std.debug.print("{s}", .{usage});
        std.process.exit(if (err == error.Help) 0 else 2);
    };

    switch (args.command) {
        .list => try list(init.io, init.gpa, args),
        .@"export" => try transfer.exportVar(init.io, init.gpa, .{
            .name = args.name.?,
            .guid = args.guid,
            .output = args.output.?,
        }),
        .import => try transfer.importVar(init.io, init.gpa, .{
            .name = args.name.?,
            .guid = args.guid,
            .source = args.source.?,
            .attributes = args.attributes,
            .dry_run = args.dry_run,
        }),
        .delete => try delete.deleteVar(init.io, init.gpa, .{
            .name = args.name.?,
            .guid = args.guid,
            .dry_run = args.dry_run,
            .assume_yes = args.assume_yes,
        }),
    }
}

fn parseArgs(arena: std.mem.Allocator, argv: []const [:0]const u8) !Args {
    var args: Args = .{};
    var filters: std.ArrayList([]const u8) = .empty;

    var i: usize = 0;
    if (argv.len > 0) {
        if (std.meta.stringToEnum(Command, argv[0])) |cmd| {
            args.command = cmd;
            i = 1;
        }
    }

    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (eql(arg, "-h") or eql(arg, "--help")) return error.Help;

        if (eql(arg, "-v") or eql(arg, "--verbose")) {
            args.verbose = true;
        } else if (eql(arg, "--dry-run")) {
            args.dry_run = true;
        } else if (eql(arg, "-y") or eql(arg, "--yes")) {
            args.assume_yes = true;
        } else if (eql(arg, "--name")) {
            args.name = try value(argv, &i);
        } else if (eql(arg, "--output")) {
            args.output = try value(argv, &i);
        } else if (eql(arg, "--source")) {
            args.source = try value(argv, &i);
        } else if (eql(arg, "--guid")) {
            const text = std.mem.trim(u8, try value(argv, &i), "{}");
            args.guid = efi_info.EfiGuid.parse(text) catch {
                std.debug.print("invalid --guid '{s}' (expected xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx)\n", .{text});
                return error.Usage;
            };
        } else if (eql(arg, "--attr")) {
            const text = try value(argv, &i);
            const digits = if (std.mem.startsWith(u8, text, "0x")) text[2..] else text;
            args.attributes = std.fmt.parseInt(u32, digits, 16) catch {
                std.debug.print("invalid --attr '{s}' (expected hex, e.g. 0x7)\n", .{text});
                return error.Usage;
            };
        } else if (arg.len > 1 and arg[0] == '-' and !eql(arg, "-")) {
            std.debug.print("unknown option '{s}'\n", .{arg});
            return error.Usage;
        } else if (args.command == .list) {
            try filters.append(arena, arg);
        } else {
            std.debug.print("unexpected argument '{s}'\n", .{arg});
            return error.Usage;
        }
    }
    args.filters = filters.items;

    // Required options per command
    switch (args.command) {
        .list => {},
        .@"export", .import, .delete => {
            const name = args.name orelse return missing("--name");
            if (name.len == 0 or std.mem.indexOfScalar(u8, name, '/') != null) {
                std.debug.print("invalid --name '{s}'\n", .{name});
                return error.Usage;
            }
            if (args.command == .@"export" and args.output == null) return missing("--output");
            if (args.command == .import and args.source == null) return missing("--source");
        },
    }
    return args;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// The value following an option, e.g. `--name Boot0001`.
fn value(argv: []const [:0]const u8, i: *usize) ![]const u8 {
    if (i.* + 1 >= argv.len) {
        std.debug.print("option '{s}' needs a value\n", .{argv[i.*]});
        return error.Usage;
    }
    i.* += 1;
    return argv[i.*];
}

fn missing(option: []const u8) error{Usage} {
    std.debug.print("missing required option {s}\n", .{option});
    return error.Usage;
}

// ---------------------------------------------------------------------------
// list
// ---------------------------------------------------------------------------

fn list(io: std.Io, gpa: std.mem.Allocator, args: Args) !void {
    const started = std.Io.Timestamp.now(io, .awake);
    const opts: decode.Options = .{ .verbose = args.verbose };

    // Buffered stdout
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buffer);
    const out = &stdout_writer.interface;
    defer out.flush() catch {};

    var dir = std.Io.Dir.openDirAbsolute(io, EFI_VARS, .{ .iterate = true }) catch |err| {
        std.debug.print("cannot open {s}: {t}\n(is this a UEFI system with efivarfs mounted?)\n", .{ EFI_VARS, err });
        return err;
    };
    defer dir.close(io);

    // Collect the file names
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |item| gpa.free(item);
        names.deinit(gpa);
    }

    var iter = dir.iterate();
    while (try iter.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const info = efi_info.parseEfiVarFilename(entry.name) catch continue;
        if (!matchesFilter(info.name, args.filters)) continue;
        try names.append(gpa, try gpa.dupe(u8, entry.name));
    }

    // Sort by name
    std.mem.sort([]u8, names.items, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);

    for (names.items) |file_name| {
        const info = try efi_info.parseEfiVarFilename(file_name);

        // Header: name, then GUID with its friendly name
        try out.print("{s}\n", .{info.name});
        try out.print("  guid   {f}", .{info.guid});
        if (info.guid.known()) |k| try out.print("  ({s}: {s})", .{ k.name, k.description });
        try out.writeAll("\n");

        const data = dir.readFileAlloc(io, file_name, gpa, .limited(transfer.max_var_size)) catch |err| {
            try out.print("  error  cannot read: {t}\n\n", .{err});
            continue;
        };
        defer gpa.free(data);

        // efivarfs: first 4 bytes are the attributes, the rest is the payload
        if (data.len < 4) {
            try out.print("  error  only {d} bytes, no attribute header\n\n", .{data.len});
            continue;
        }
        const attr = std.mem.readInt(u32, data[0..4], .little);
        const payload = data[4..];

        try out.writeAll("  attr   ");
        try efi_attr.writeShort(out, attr);
        try out.writeAll("\n");
        if (opts.verbose) try efi_attr.writeLong(out, attr, "         ");

        // Linux side: permissions and inode (chattr/lsattr) flags
        if (inode.read(io, dir, file_name)) |linux_info| {
            try out.writeAll("  linux  ");
            try inode.writeShort(out, linux_info);
            try out.writeAll("\n");
            if (opts.verbose) try inode.writeLong(out, linux_info, "         ");
        } else |err| {
            try out.print("  linux  cannot read inode flags: {t}\n", .{err});
        }

        try out.print("  size   {d} bytes\n", .{payload.len});
        try decode.writeValue(out, info.name, payload, opts);
        try out.writeAll("\n");
    }

    const elapsed = started.durationTo(std.Io.Timestamp.now(io, .awake));
    if (names.items.len == 0 and args.filters.len > 0) {
        try out.writeAll("no variables match:");
        for (args.filters) |f| try out.print(" \"{s}\"", .{f});
        try out.writeAll("\n");
    }
    try out.print("{d} variables in {d} ms\n", .{ names.items.len, elapsed.toMilliseconds() });
}

fn matchesFilter(name: []const u8, filters: []const []const u8) bool {
    if (filters.len == 0) return true;
    for (filters) |f| {
        if (std.ascii.indexOfIgnoreCase(name, f) != null) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test {
    _ = efi_info;
    _ = decode;
    _ = transfer;
    _ = delete;
    _ = inode;
}

test "parse delete" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = try parseArgs(arena_state.allocator(), &.{ "delete", "--name", "Test", "--yes" });
    try std.testing.expectEqual(Command.delete, a.command);
    try std.testing.expect(a.assume_yes);
    try std.testing.expectError(error.Usage, parseArgs(arena_state.allocator(), &.{"delete"}));
}

test "parse export" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = try parseArgs(arena_state.allocator(), &.{
        "export", "--name", "Boot0001", "--guid", "{8BE4DF61-93CA-11D2-AA0D-00E098032B8C}", "--output", "b.bin",
    });
    try std.testing.expectEqual(Command.@"export", a.command);
    try std.testing.expectEqualStrings("Boot0001", a.name.?);
    try std.testing.expectEqualStrings("b.bin", a.output.?);
    try std.testing.expect(a.guid.eql(global_guid));
}

test "parse import" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = try parseArgs(arena_state.allocator(), &.{
        "import", "--name", "Test", "--source", "-", "--attr", "0x7", "--dry-run",
    });
    try std.testing.expectEqual(Command.import, a.command);
    try std.testing.expectEqual(@as(?u32, 7), a.attributes);
    try std.testing.expect(a.dry_run);
}

test "parse list (no subcommand)" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = try parseArgs(arena_state.allocator(), &.{ "-v", "Boot" });
    try std.testing.expectEqual(Command.list, a.command);
    try std.testing.expect(a.verbose);
    try std.testing.expectEqual(@as(usize, 1), a.filters.len);
}
