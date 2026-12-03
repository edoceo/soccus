//
// File access on the volume (EFI System Partition) we were loaded from.
//

const std = @import("std");
const uefi = std.os.uefi;
const console = @import("console.zig");
const print = console.print;
const L = std.unicode.utf8ToUtf16LeStringLiteral;

const File = uefi.protocol.File;

const max_depth = 8;

/// Open the root directory of the volume this image was loaded from:
/// LoadedImage(uefi.handle).device_handle -> SimpleFileSystem -> openVolume.
pub fn openBootVolume() !*File {
    const bs = uefi.system_table.boot_services orelse return error.NoBootServices;
    const image = (try bs.handleProtocol(uefi.protocol.LoadedImage, uefi.handle)) orelse
        return error.NoLoadedImage;
    const device = image.device_handle orelse return error.NoDeviceHandle;
    const fs = (try bs.handleProtocol(uefi.protocol.SimpleFileSystem, device)) orelse
        return error.NoFileSystem;
    return fs.openVolume();
}

/// Recursively list every file and directory on the boot volume, with sizes.
pub fn listBootVolume() void {
    const root = openBootVolume() catch |err| {
        print("Boot volume: cannot open: {t}\n", .{err});
        return;
    };
    defer root.close() catch {};

    print("Files on boot volume:\n", .{});
    var pager: console.Pager = .init();
    pager.line();
    listDir(root, 0, &pager);
}

fn isDotEntry(name: []const u16) bool {
    return std.mem.eql(u16, name, L(".")) or std.mem.eql(u16, name, L(".."));
}

fn indent(depth: usize) void {
    var i: usize = 0;
    while (i <= depth) : (i += 1) print("  ", .{});
}

fn listDir(dir: *File, depth: usize, pager: *console.Pager) void {
    // EFI_FILE_INFO is ~80 bytes plus the UTF-16 name (FAT: max 255 chars).
    var buf: [1024]u8 align(8) = undefined;

    while (!pager.stopped) {
        const n = dir.read(&buf) catch |err| {
            indent(depth);
            print("<read error: {t}>\n", .{err});
            pager.line();
            return;
        };
        if (n == 0) return; // end of directory

        const info: *const File.Info.File = @ptrCast(&buf);
        const name_z = info.getFileName();
        const name = std.mem.span(name_z);
        if (isDotEntry(name)) continue;

        indent(depth);
        console.puts16(name_z);
        if (info.attribute.directory) {
            print("/\n", .{});
            pager.line();
            if (depth + 1 >= max_depth) continue;
            const sub = dir.open(name_z, .read, .{}) catch |err| {
                indent(depth + 1);
                print("<open error: {t}>\n", .{err});
                pager.line();
                continue;
            };
            defer sub.close() catch {};
            listDir(sub, depth + 1, pager);
        } else {
            print("  ({d} bytes)\n", .{info.file_size});
            pager.line();
        }
    }
}

/// Convert a UTF-8 path to a NUL-terminated UTF-16 EFI path in `buf`:
/// '/' becomes '\', and a leading '\' is added if missing.
pub fn toEfiPath(buf: []u16, path: []const u8) ![:0]u16 {
    var n: usize = 0;
    if (path.len == 0 or (path[0] != '/' and path[0] != '\\')) {
        if (buf.len < 2) return error.NameTooLong;
        buf[0] = '\\';
        n = 1;
    }
    var it = std.unicode.Utf8View.init(path) catch return error.InvalidUtf8;
    var cps = it.iterator();
    while (cps.nextCodepoint()) |cp| {
        if (cp > 0xffff) return error.InvalidUtf8; // UCS-2 only
        if (n + 1 >= buf.len) return error.NameTooLong;
        buf[n] = if (cp == '/') '\\' else @intCast(cp);
        n += 1;
    }
    buf[n] = 0;
    return buf[0..n :0];
}

/// Read a whole file from `dir` into memory allocated with `gpa`.
/// `path` is UTF-8, '/' or '\' separated, relative to `dir` (normally the volume root).
pub fn readFile(gpa: std.mem.Allocator, dir: *File, path: []const u8) ![]u8 {
    var name_buf: [512]u16 = undefined;
    const name = try toEfiPath(&name_buf, path);

    const file = try dir.open(name, .read, .{});
    defer file.close() catch {};

    var info_buf: [1024]u8 align(@alignOf(File.Info.File)) = undefined;
    const info = try file.getInfo(.file, &info_buf);
    if (info.attribute.directory) return error.IsDir;

    const size: usize = @intCast(info.file_size);
    const data = try gpa.alloc(u8, size);
    errdefer gpa.free(data);

    var got: usize = 0;
    while (got < size) {
        const n = try file.read(data[got..]);
        if (n == 0) return error.UnexpectedEndOfFile;
        got += n;
    }
    return data;
}
