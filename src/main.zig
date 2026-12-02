///
///
///
///
///
///
const std = @import("std");
// const io = @import("io");
const uefi = std.os.uefi;
// const uefi_table = uefi.table;

// fn puts(msg: []const u8) void {
//     for (msg) |c| {
//         const c_ = [2]u16{ c, 0 }; // work around https://github.com/ziglang/zig/issues/4372
//         _ = console_out.outputString(@ptrCast(*const [1:0]u16, &c_));
//     }
// }

// pub fn main(image_handle: uefi.Handle, system_table: *uefi.Table) uefi.Status {
pub fn main() void { // image_handle: uefi.Handle, system_table: *uefi.Table) uefi.Status {
    // _ = image_handle;

    // Text Output
    const console_out = uefi.system_table.con_out.?; // orelse return; //  uefi.Status.device_error;
    console_out.reset(false) catch {};

    const x = std.unicode.utf8ToUtf16LeStringLiteral("Reading UEFI Data\r\n");
    _ = console_out.outputString(x) catch {};

    // const x2 = uefi.system_table.firmware_vendor;
    // _ = console_out.outputString(x2) catch {};
    // x = std.unicode.utf8ToUtf16LeStringLiteral("Testing Line Ending: R\r");
    // console_out.outputString(x);
    // _ = console_out.outputString("Testing Line Ending: N\n");

    // Reading UEFI Vars
    var data_buffer: [256]u8 = undefined;
    // // var data_buffer_size: usize = data_buffer.len;

    // // Build a well-known UEFI GUID?
    var var_guid = uefi.Guid{ .time_low = 0x8be4df61, .time_mid = 0x93ca, .time_high_and_version = 0x11d2, .clock_seq_high_and_reserved = 0xaa, .clock_seq_low = 0x00, .node = [_]u8{ 0xb0, 0x62, 0x0b, 0x0c, 0x00, 0x00 } };

    const var_name: [*:0]const u16 = std.unicode.utf8ToUtf16LeStringLiteral("BootOrder");
    // var guid = Guid{ ... }; // Define your vendor GUID
    _ = uefi.system_table.runtime_services.getVariable(
        var_name,
        &var_guid,
        &data_buffer,
    ) catch {};

    _ = console_out.outputString(std.unicode.utf8ToUtf16LeStringLiteral("Boot Order Read Success\r\n")) catch {};
    _ = console_out.outputString(var_name) catch {};
    _ = console_out.outputString(std.unicode.utf8ToUtf16LeStringLiteral("\r\n")) catch {};
    // for (data_buffer) |c| {
    //     // const c_ = [*:0]u16{ c, 0 }; // work around https://github.com/ziglang/zig/issues/4372
    //     _ = console_out.outputString(@as(u16, c)) catch {};
    // }
    // _ = console_out.outputString(std.unicode.utf8ToUtf16LeStringLiteral(data_buffer)) catch {};
    // } else {
    // _ = console_out.outputString(console_out, "Boot Order Read Failure");
    // }
    // ?    const line48 =

    while (true) {
        asm volatile ("hlt");
    }

    return uefi.Status.Success;
}
