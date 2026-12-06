//
// efibootmgr-style management of load options
//
//   uefimgr boot    [list|create|delete|activate|deactivate|order|set-next|clear-next|timeout]
//   uefimgr driver  [list|create|delete|activate|deactivate|order]
//   uefimgr sysprep [list|create|delete|activate|deactivate|order]
//
// All variables live under the EFI global GUID. Every command that writes
// accepts --dry-run, which prints the decoded value instead of writing it.
//

const std = @import("std");
const Io = std.Io;
const efi_info = @import("info.zig");
const efivar = @import("efivar.zig");
const decode = @import("decode.zig");
const loadopt = @import("loadopt.zig");

pub const usage =
    \\usage:
    \\  uefimgr boot [list] [-v]                 BootCurrent, BootNext, Timeout, BootOrder and entries
    \\  uefimgr boot create --label TEXT --loader PATH --disk DEV [--part N]
    \\                      [--args TEXT | --args-file FILE] [--num XXXX]
    \\                      [--first | --last] [--inactive]
    \\  uefimgr boot delete XXXX                 delete Boot#### and remove it from BootOrder
    \\  uefimgr boot activate XXXX               set LOAD_OPTION_ACTIVE
    \\  uefimgr boot deactivate XXXX             clear LOAD_OPTION_ACTIVE (firmware skips it)
    \\  uefimgr boot order [XXXX,XXXX,... | --clear]
    \\  uefimgr boot set-next XXXX               boot this entry once, then return to BootOrder
    \\  uefimgr boot clear-next
    \\  uefimgr boot timeout [SECONDS | --clear]
    \\
    \\  uefimgr driver  ...                      same, for Driver#### / DriverOrder
    \\  uefimgr sysprep ...                      same, for SysPrep#### / SysPrepOrder
    \\                                           (no set-next, clear-next or timeout)
    \\
    \\options:
    \\  --label TEXT      description shown in the firmware boot menu
    \\  --loader PATH     EFI file on the partition, e.g. /EFI/bootx64/bootx64.efi
    \\  --disk DEV        disk holding the EFI partition, e.g. /dev/nvme0n1 (or an image file)
    \\  --part N          partition number on DEV (default 1)
    \\  --args TEXT       optional data, as UTF-16 (kernel command line, app arguments)
    \\  --args-file FILE  optional data, raw bytes from FILE
    \\  --num XXXX        entry number to create (default: first unused)
    \\  --first, --last   also add the new entry to the front/end of the order
    \\                    (default: the order is not changed)
    \\  --inactive        create the entry without LOAD_OPTION_ACTIVE
    \\  --reconnect       driver create: set LOAD_OPTION_FORCE_RECONNECT
    \\  --force           order/set-next: allow numbers with no entry
    \\  --dry-run         show what would be written, change nothing
    \\  --efivars DIR     variable directory (default /sys/firmware/efi/efivars)
    \\  -v                list: show device paths and optional data
    \\
    \\Numbers are hex: 5, 0005 and Boot0005 are the same entry.
    \\
;

pub const Group = enum {
    boot,
    driver,
    sysprep,

    fn prefix(g: Group) []const u8 {
        return switch (g) {
            .boot => "Boot",
            .driver => "Driver",
            .sysprep => "SysPrep",
        };
    }
    fn orderName(g: Group) []const u8 {
        return switch (g) {
            .boot => "BootOrder",
            .driver => "DriverOrder",
            .sysprep => "SysPrepOrder",
        };
    }
};

const Action = enum { list, create, delete, activate, deactivate, order, @"set-next", @"clear-next", timeout };

const Options = struct {
    action: Action = .list,
    positional: ?[]const u8 = null,
    label: ?[]const u8 = null,
    loader: ?[]const u8 = null,
    disk: ?[]const u8 = null,
    part: u32 = 1,
    args: ?[]const u8 = null,
    args_file: ?[]const u8 = null,
    num: ?u16 = null,
    first: bool = false,
    last: bool = false,
    inactive: bool = false,
    reconnect: bool = false,
    clear: bool = false,
    force: bool = false,
    dry_run: bool = false,
    verbose: bool = false,
    efivars: []const u8 = efivar.default_path,
};

/// EFI_GLOBAL_VARIABLE
pub const global_guid: efi_info.EfiGuid = .{
    .data1 = 0x8be4df61,
    .data2 = 0x93ca,
    .data3 = 0x11d2,
    .data4 = .{ 0xaa, 0x0d, 0x00, 0xe0, 0x98, 0x03, 0x2b, 0x8c },
};

pub fn run(io: Io, gpa: std.mem.Allocator, group: Group, argv: []const [:0]const u8) !void {
    const opts = parse(group, argv) catch |err| {
        if (err == error.Help) {
            std.debug.print("{s}", .{usage});
            return;
        }
        std.debug.print("see: uefimgr {t} --help\n", .{group});
        return error.Usage;
    };

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer = Io.File.stdout().writer(io, &stdout_buffer);
    const out = &stdout_writer.interface;
    defer out.flush() catch {};

    var store = try efivar.Store.open(io, opts.efivars);
    defer store.close();

    var ctx: Ctx = .{ .io = io, .gpa = gpa, .store = &store, .group = group, .opts = opts, .out = out };
    switch (opts.action) {
        .list => try ctx.list(),
        .create => try ctx.create(),
        .delete => try ctx.delete(),
        .activate => try ctx.setActive(true),
        .deactivate => try ctx.setActive(false),
        .order => try ctx.order(),
        .@"set-next" => try ctx.setNext(),
        .@"clear-next" => try ctx.removeVar("BootNext"),
        .timeout => try ctx.timeout(),
    }
}

// ---------------------------------------------------------------------------
// Argument parsing
// ---------------------------------------------------------------------------

fn parse(group: Group, argv: []const [:0]const u8) !Options {
    var o: Options = .{};
    var i: usize = 0;
    if (argv.len > 0 and argv[0].len > 0 and argv[0][0] != '-') {
        o.action = std.meta.stringToEnum(Action, argv[0]) orelse {
            std.debug.print("unknown {t} command '{s}'\n", .{ group, argv[0] });
            return error.Usage;
        };
        i = 1;
    }
    if (group != .boot and (o.action == .@"set-next" or o.action == .@"clear-next" or o.action == .timeout)) {
        std.debug.print("'{t}' only applies to boot entries\n", .{o.action});
        return error.Usage;
    }

    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (eql(a, "-h") or eql(a, "--help")) return error.Help;
        if (eql(a, "-v") or eql(a, "--verbose")) {
            o.verbose = true;
        } else if (eql(a, "--label")) {
            o.label = try value(argv, &i);
        } else if (eql(a, "--loader")) {
            o.loader = try value(argv, &i);
        } else if (eql(a, "--disk")) {
            o.disk = try value(argv, &i);
        } else if (eql(a, "--part")) {
            const v = try value(argv, &i);
            o.part = std.fmt.parseInt(u32, v, 10) catch return bad("--part", v);
        } else if (eql(a, "--args")) {
            o.args = try value(argv, &i);
        } else if (eql(a, "--args-file")) {
            o.args_file = try value(argv, &i);
        } else if (eql(a, "--num")) {
            const v = try value(argv, &i);
            o.num = parseNum(group, v) catch return bad("--num", v);
        } else if (eql(a, "--efivars")) {
            o.efivars = try value(argv, &i);
        } else if (eql(a, "--first")) {
            o.first = true;
        } else if (eql(a, "--last")) {
            o.last = true;
        } else if (eql(a, "--inactive")) {
            o.inactive = true;
        } else if (eql(a, "--reconnect")) {
            o.reconnect = true;
        } else if (eql(a, "--clear")) {
            o.clear = true;
        } else if (eql(a, "--force")) {
            o.force = true;
        } else if (eql(a, "--dry-run")) {
            o.dry_run = true;
        } else if (a.len > 1 and a[0] == '-') {
            std.debug.print("unknown option '{s}'\n", .{a});
            return error.Usage;
        } else if (o.positional == null) {
            o.positional = a;
        } else {
            std.debug.print("unexpected argument '{s}'\n", .{a});
            return error.Usage;
        }
    }

    // Per-action requirements
    switch (o.action) {
        .create => {
            if (o.label == null) return missing("--label");
            if (o.loader == null) return missing("--loader");
            if (o.disk == null) return missing("--disk");
            if (o.args != null and o.args_file != null) {
                std.debug.print("use only one of --args and --args-file\n", .{});
                return error.Usage;
            }
            if (o.first and o.last) {
                std.debug.print("use only one of --first and --last\n", .{});
                return error.Usage;
            }
            if (o.reconnect and group != .driver) {
                std.debug.print("--reconnect only applies to driver entries\n", .{});
                return error.Usage;
            }
        },
        .delete, .activate, .deactivate, .@"set-next" => {
            if (o.positional == null) {
                std.debug.print("'{t}' needs an entry number, e.g. 0005\n", .{o.action});
                return error.Usage;
            }
        },
        .timeout => if (o.positional != null and o.clear) {
            std.debug.print("give SECONDS or --clear, not both\n", .{});
            return error.Usage;
        },
        .order => if (o.positional != null and o.clear) {
            std.debug.print("give a new order or --clear, not both\n", .{});
            return error.Usage;
        },
        .list, .@"clear-next" => {},
    }
    return o;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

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

fn bad(option: []const u8, v: []const u8) error{Usage} {
    std.debug.print("invalid value for {s}: '{s}'\n", .{ option, v });
    return error.Usage;
}

/// "5", "0005", "Boot0005" (case-insensitive prefix) -> 0x0005
fn parseNum(group: Group, text: []const u8) !u16 {
    var t = text;
    const p = group.prefix();
    if (t.len > p.len and std.ascii.startsWithIgnoreCase(t, p)) t = t[p.len..];
    if (t.len == 0 or t.len > 4) return error.InvalidNumber;
    return std.fmt.parseInt(u16, t, 16);
}

/// Parse a comma-separated order list.
fn parseOrder(gpa: std.mem.Allocator, group: Group, text: []const u8) ![]u16 {
    var nums: std.ArrayList(u16) = .empty;
    errdefer nums.deinit(gpa);
    var it = std.mem.tokenizeAny(u8, text, ", ");
    while (it.next()) |tok| {
        const n = parseNum(group, tok) catch {
            std.debug.print("invalid entry number '{s}'\n", .{tok});
            return error.Usage;
        };
        try nums.append(gpa, n);
    }
    if (nums.items.len == 0) return error.Usage;
    return nums.toOwnedSlice(gpa);
}

// ---------------------------------------------------------------------------
// Commands
// ---------------------------------------------------------------------------

const Ctx = struct {
    io: Io,
    gpa: std.mem.Allocator,
    store: *efivar.Store,
    group: Group,
    opts: Options,
    out: *Io.Writer,

    /// "Boot0005" etc.
    fn entryName(c: *Ctx, buf: []u8, num: u16) []const u8 {
        return std.fmt.bufPrint(buf, "{s}{X:0>4}", .{ c.group.prefix(), num }) catch unreachable;
    }

    fn get(c: *Ctx, name: []const u8) !?efivar.Variable {
        return c.store.get(c.gpa, name, global_guid);
    }

    /// Write a variable, or with --dry-run show it decoded.
    fn writeVar(c: *Ctx, name: []const u8, data: []const u8) !void {
        // Keep the attributes of an existing variable
        const attr = if (try c.get(name)) |v| blk: {
            defer v.deinit(c.gpa);
            break :blk v.attr;
        } else efivar.default_attributes;

        if (c.opts.dry_run) {
            try c.out.print("would write {s}\n", .{name});
            try decode.writeValue(c.out, name, data, .{});
            return;
        }
        try c.store.set(c.gpa, name, global_guid, attr, data);
        try c.out.print("wrote {s}: ", .{name});
        var buf: [256]u8 = undefined;
        const b = decode.brief(&buf, name, data, 70);
        try c.out.print("{s}\n", .{if (b.len > 0) b else "(binary)"});
    }

    fn removeVar(c: *Ctx, name: []const u8) !void {
        if (!c.store.exists(name, global_guid)) {
            try c.out.print("{s} is not set\n", .{name});
            return;
        }
        if (c.opts.dry_run) {
            try c.out.print("would delete {s}\n", .{name});
            return;
        }
        _ = try c.store.remove(name, global_guid);
        try c.out.print("deleted {s}\n", .{name});
    }

    /// The current order list (empty if the variable does not exist).
    fn readOrder(c: *Ctx) ![]u16 {
        const v = (try c.get(c.group.orderName())) orelse return c.gpa.alloc(u16, 0);
        defer v.deinit(c.gpa);
        const nums = try c.gpa.alloc(u16, v.data.len / 2);
        for (nums, 0..) |*n, i| n.* = std.mem.readInt(u16, v.data[i * 2 ..][0..2], .little);
        return nums;
    }

    fn writeOrder(c: *Ctx, nums: []const u16) !void {
        if (nums.len == 0) return c.removeVar(c.group.orderName());
        const data = try c.gpa.alloc(u8, nums.len * 2);
        defer c.gpa.free(data);
        for (nums, 0..) |n, i| std.mem.writeInt(u16, data[i * 2 ..][0..2], n, .little);
        try c.writeVar(c.group.orderName(), data);
    }

    /// Entry numbers present in the store, sorted.
    fn entries(c: *Ctx) ![]u16 {
        var nums: std.ArrayList(u16) = .empty;
        errdefer nums.deinit(c.gpa);
        var it = c.store.dir.iterate();
        while (try it.next(c.io)) |e| {
            const info = efi_info.parseEfiVarFilename(e.name) catch continue;
            if (!info.guid.eql(global_guid)) continue;
            const p = c.group.prefix();
            if (info.name.len != p.len + 4 or !std.mem.startsWith(u8, info.name, p)) continue;
            const n = std.fmt.parseInt(u16, info.name[p.len..], 16) catch continue;
            try nums.append(c.gpa, n);
        }
        std.mem.sort(u16, nums.items, {}, std.sort.asc(u16));
        return nums.toOwnedSlice(c.gpa);
    }

    fn requireEntry(c: *Ctx, num: u16) !void {
        var buf: [16]u8 = undefined;
        const name = c.entryName(&buf, num);
        if (c.store.exists(name, global_guid)) return;
        if (c.opts.force) {
            std.debug.print("warning: {s} does not exist (--force)\n", .{name});
            return;
        }
        std.debug.print("{s} does not exist (use --force to allow it)\n", .{name});
        return error.NoSuchEntry;
    }

    // --- list ---------------------------------------------------------------

    fn list(c: *Ctx) !void {
        const w = c.out;
        if (c.group == .boot) {
            if (try c.get("BootCurrent")) |v| {
                defer v.deinit(c.gpa);
                if (v.data.len == 2) try w.print("BootCurrent: {X:0>4}\n", .{std.mem.readInt(u16, v.data[0..2], .little)});
            }
            if (try c.get("BootNext")) |v| {
                defer v.deinit(c.gpa);
                if (v.data.len == 2) try w.print("BootNext: {X:0>4}\n", .{std.mem.readInt(u16, v.data[0..2], .little)});
            }
            if (try c.get("Timeout")) |v| {
                defer v.deinit(c.gpa);
                if (v.data.len == 2) try w.print("Timeout: {d} seconds\n", .{std.mem.readInt(u16, v.data[0..2], .little)});
            }
        }

        const order_nums = try c.readOrder();
        defer c.gpa.free(order_nums);
        try w.print("{s}: ", .{c.group.orderName()});
        for (order_nums, 0..) |n, i| try w.print("{s}{X:0>4}", .{ if (i == 0) "" else ",", n });
        try w.writeAll("\n");

        const nums = try c.entries();
        defer c.gpa.free(nums);
        for (nums) |n| {
            var buf: [16]u8 = undefined;
            const name = c.entryName(&buf, n);
            const v = (try c.get(name)) orelse continue;
            defer v.deinit(c.gpa);
            try c.listEntry(name, v.data);
        }
    }

    /// "Boot0001* Linux Boot Manager" (+ "\tHD(...)/\EFI\..." with -v), like efibootmgr.
    fn listEntry(c: *Ctx, name: []const u8, data: []const u8) !void {
        const w = c.out;
        if (data.len < 6) {
            try w.print("{s}  <invalid load option>\n", .{name});
            return;
        }
        const attrs = std.mem.readInt(u32, data[0..4], .little);
        const path_len = std.mem.readInt(u16, data[4..6], .little);
        const rest = data[6..];
        const desc_len = decode.utf16Len(rest) orelse {
            try w.print("{s}  <invalid load option>\n", .{name});
            return;
        };

        try w.print("{s}{s} ", .{ name, if (attrs & loadopt.LOAD_OPTION_ACTIVE != 0) "*" else " " });
        try decode.writeUtf16(w, rest[0..desc_len]);
        if (attrs & loadopt.LOAD_OPTION_HIDDEN != 0) try w.writeAll(" [hidden]");
        if (attrs & loadopt.LOAD_OPTION_FORCE_RECONNECT != 0) try w.writeAll(" [reconnect]");

        if (c.opts.verbose) {
            const path_start = desc_len + 2;
            if (path_start + path_len <= rest.len) {
                try w.writeAll("\t");
                try decode.writeDevicePath(w, rest[path_start..][0..path_len]);
                const optional = rest[path_start + path_len ..];
                if (optional.len > 0) {
                    if (decode.utf16AsciiText(optional)) |t| {
                        try w.writeAll(" \"");
                        try decode.writeUtf16(w, t);
                        try w.writeAll("\"");
                    } else if (decode.asciiText(optional)) |t| {
                        try w.print(" \"{s}\"", .{t});
                    } else {
                        try w.print(" [{d} bytes data]", .{optional.len});
                    }
                }
            }
        }
        try w.writeAll("\n");
    }

    // --- create -------------------------------------------------------------

    fn create(c: *Ctx) !void {
        const o = c.opts;

        // Pick the number
        const existing = try c.entries();
        defer c.gpa.free(existing);
        const num = o.num orelse firstFree(existing) orelse return error.NoFreeEntryNumber;
        var name_buf: [16]u8 = undefined;
        const name = c.entryName(&name_buf, num);
        if (std.mem.indexOfScalar(u16, existing, num) != null) {
            std.debug.print("{s} already exists; delete it first or pick another --num\n", .{name});
            return error.EntryExists;
        }

        // Device path from the partition table
        const part = try loadopt.findPartition(c.io, o.disk.?, o.part);
        const dp = try loadopt.devicePath(c.gpa, part, o.loader.?);
        defer c.gpa.free(dp);

        // Optional data
        const optional: []u8 = if (o.args) |a|
            try loadopt.utf16Args(c.gpa, a)
        else if (o.args_file) |f|
            try Io.Dir.cwd().readFileAlloc(c.io, f, c.gpa, .limited(efivar.max_var_size))
        else
            try c.gpa.alloc(u8, 0);
        defer c.gpa.free(optional);

        var attrs: u32 = if (o.inactive) 0 else loadopt.LOAD_OPTION_ACTIVE;
        if (o.reconnect) attrs |= loadopt.LOAD_OPTION_FORCE_RECONNECT;

        const option = try loadopt.encode(c.gpa, attrs, o.label.?, dp, optional);
        defer c.gpa.free(option);
        try c.writeVar(name, option);

        // Order: unchanged unless asked
        if (o.first or o.last) {
            const cur = try c.readOrder();
            defer c.gpa.free(cur);
            const new = try c.gpa.alloc(u16, cur.len + 1);
            defer c.gpa.free(new);
            if (o.first) {
                new[0] = num;
                @memcpy(new[1..], cur);
            } else {
                @memcpy(new[0..cur.len], cur);
                new[cur.len] = num;
            }
            try c.writeOrder(new);
        } else {
            try c.out.print("{s} was not changed; boot it once with: uefimgr {t} set-next {X:0>4}\n", .{
                c.group.orderName(), c.group, num,
            });
        }
    }

    // --- delete -------------------------------------------------------------

    fn delete(c: *Ctx) !void {
        const num = parseNum(c.group, c.opts.positional.?) catch return bad("entry number", c.opts.positional.?);
        var buf: [16]u8 = undefined;
        const name = c.entryName(&buf, num);
        if (!c.store.exists(name, global_guid)) {
            std.debug.print("{s} does not exist\n", .{name});
            return error.NoSuchEntry;
        }
        try c.removeVar(name);

        // Remove it from the order, as efibootmgr -B does
        const cur = try c.readOrder();
        defer c.gpa.free(cur);
        var kept: std.ArrayList(u16) = .empty;
        defer kept.deinit(c.gpa);
        for (cur) |n| if (n != num) try kept.append(c.gpa, n);
        if (kept.items.len != cur.len) try c.writeOrder(kept.items);

        // And BootNext if it pointed at it
        if (c.group == .boot) {
            if (try c.get("BootNext")) |v| {
                defer v.deinit(c.gpa);
                if (v.data.len == 2 and std.mem.readInt(u16, v.data[0..2], .little) == num) try c.removeVar("BootNext");
            }
        }
    }

    // --- activate / deactivate ---------------------------------------------

    fn setActive(c: *Ctx, active: bool) !void {
        const num = parseNum(c.group, c.opts.positional.?) catch return bad("entry number", c.opts.positional.?);
        var buf: [16]u8 = undefined;
        const name = c.entryName(&buf, num);
        const v = (try c.get(name)) orelse {
            std.debug.print("{s} does not exist\n", .{name});
            return error.NoSuchEntry;
        };
        defer v.deinit(c.gpa);

        const data = try c.gpa.dupe(u8, v.data);
        defer c.gpa.free(data);
        if (active) {
            try loadopt.setAttributes(data, loadopt.LOAD_OPTION_ACTIVE, 0);
        } else {
            try loadopt.setAttributes(data, 0, loadopt.LOAD_OPTION_ACTIVE);
        }
        if (std.mem.eql(u8, data, v.data)) {
            try c.out.print("{s} is already {s}\n", .{ name, if (active) "active" else "inactive" });
            return;
        }
        try c.writeVar(name, data);
    }

    // --- order --------------------------------------------------------------

    fn order(c: *Ctx) !void {
        if (c.opts.clear) return c.removeVar(c.group.orderName());

        const text = c.opts.positional orelse {
            // Just show it
            const cur = try c.readOrder();
            defer c.gpa.free(cur);
            try c.out.print("{s}: ", .{c.group.orderName()});
            for (cur, 0..) |n, i| try c.out.print("{s}{X:0>4}", .{ if (i == 0) "" else ",", n });
            try c.out.writeAll("\n");
            return;
        };

        const nums = try parseOrder(c.gpa, c.group, text);
        defer c.gpa.free(nums);
        for (nums, 0..) |n, i| {
            if (std.mem.indexOfScalar(u16, nums[0..i], n) != null) {
                std.debug.print("{X:0>4} is listed twice\n", .{n});
                return error.Usage;
            }
            try c.requireEntry(n);
        }
        try c.writeOrder(nums);
    }

    // --- BootNext / Timeout -------------------------------------------------

    fn setNext(c: *Ctx) !void {
        const num = parseNum(c.group, c.opts.positional.?) catch return bad("entry number", c.opts.positional.?);
        try c.requireEntry(num);
        var data: [2]u8 = undefined;
        std.mem.writeInt(u16, &data, num, .little);
        try c.writeVar("BootNext", &data);
    }

    fn timeout(c: *Ctx) !void {
        if (c.opts.clear) return c.removeVar("Timeout");
        const text = c.opts.positional orelse {
            if (try c.get("Timeout")) |v| {
                defer v.deinit(c.gpa);
                if (v.data.len == 2) return c.out.print("Timeout: {d} seconds\n", .{std.mem.readInt(u16, v.data[0..2], .little)});
            }
            return c.out.writeAll("Timeout is not set\n");
        };
        const secs = std.fmt.parseInt(u16, text, 10) catch return bad("SECONDS", text);
        var data: [2]u8 = undefined;
        std.mem.writeInt(u16, &data, secs, .little);
        try c.writeVar("Timeout", &data);
    }
};

fn firstFree(used: []const u16) ?u16 {
    var n: u16 = 0;
    while (true) : (n += 1) {
        if (std.mem.indexOfScalar(u16, used, n) == null) return n;
        if (n == 0xffff) return null;
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test parseNum {
    try std.testing.expectEqual(@as(u16, 5), try parseNum(.boot, "5"));
    try std.testing.expectEqual(@as(u16, 0x1a), try parseNum(.boot, "001A"));
    try std.testing.expectEqual(@as(u16, 5), try parseNum(.boot, "Boot0005"));
    try std.testing.expectEqual(@as(u16, 2), try parseNum(.driver, "driver0002"));
    try std.testing.expectError(error.InvalidNumber, parseNum(.boot, "12345"));
}

test firstFree {
    try std.testing.expectEqual(@as(?u16, 0), firstFree(&.{}));
    try std.testing.expectEqual(@as(?u16, 2), firstFree(&.{ 0, 1, 3 }));
}

test "parse create" {
    const o = try parse(.boot, &.{ "create", "--label", "x", "--loader", "/EFI/x.efi", "--disk", "/dev/sda", "--part", "2", "--first" });
    try std.testing.expectEqual(Action.create, o.action);
    try std.testing.expectEqual(@as(u32, 2), o.part);
    try std.testing.expect(o.first);
    try std.testing.expectError(error.Usage, parse(.driver, &.{"set-next"}));
}
