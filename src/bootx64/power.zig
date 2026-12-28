//
// Reboot, power off, and reboot into the firmware setup UI.
//

const std = @import("std");
const uefi = std.os.uefi;
const console = @import("console.zig");
const print = console.print;
const L = std.unicode.utf8ToUtf16LeStringLiteral;

/// EFI_OS_INDICATIONS_BOOT_TO_FW_UI
const boot_to_fw_ui: u64 = 0x1;

pub fn reboot() noreturn {
    uefi.system_table.runtime_services.resetSystem(.cold, .success, null);
}

pub fn powerOff() noreturn {
    uefi.system_table.runtime_services.resetSystem(.shutdown, .success, null);
}

fn readU64Var(name: [*:0]const u16) ?u64 {
    var buf: [8]u8 align(8) = undefined;
    const rs = uefi.system_table.runtime_services;
    const found = (rs.getVariable(name, &uefi.tables.global_variable, &buf) catch return null) orelse return null;
    const data, _ = found;
    if (data.len != 8) return null;
    return std.mem.readInt(u64, data[0..8], .little);
}

/// Is "boot to firmware UI" supported? (OsIndicationsSupported bit 0)
pub fn firmwareSetupSupported() bool {
    const supported = readU64Var(L("OsIndicationsSupported")) orelse return false;
    return supported & boot_to_fw_ui != 0;
}

/// Set BootNext to firmware boot option Boot#### `num` and reset, so the
/// firmware boots that option once. Fails if Boot#### doesn't exist.
pub fn bootNext(num: u16) !noreturn {
    const rs = uefi.system_table.runtime_services;

    var name8: [8]u8 = undefined;
    _ = std.fmt.bufPrint(&name8, "Boot{X:0>4}", .{num}) catch unreachable;
    var name: [8:0]u16 = undefined;
    for (name8, 0..) |c, i| name[i] = c;
    name[8] = 0;
    if (try rs.getVariableSize(&name, &uefi.tables.global_variable) == null) return error.NoSuchBootOption;

    var value: [2]u8 = undefined;
    std.mem.writeInt(u16, &value, num, .little);
    try rs.setVariable(
        L("BootNext"),
        &uefi.tables.global_variable,
        .{ .non_volatile = true, .bootservice_access = true, .runtime_access = true },
        &value,
    );
    reboot();
}

/// Set OsIndications.BOOT_TO_FW_UI and reset. Returns an error if the
/// firmware doesn't support it or the variable can't be written.
pub fn firmwareSetup() !noreturn {
    if (!firmwareSetupSupported()) return error.Unsupported;

    const current = readU64Var(L("OsIndications")) orelse 0;
    var value: [8]u8 = undefined;
    std.mem.writeInt(u64, &value, current | boot_to_fw_ui, .little);

    try uefi.system_table.runtime_services.setVariable(
        L("OsIndications"),
        &uefi.tables.global_variable,
        .{ .non_volatile = true, .bootservice_access = true, .runtime_access = true },
        &value,
    );
    reboot();
}
