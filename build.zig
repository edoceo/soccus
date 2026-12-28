const std = @import("std");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});

    // --- Bootloader: x86_64 UEFI application ---------------------------------
    const uefi_target = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .uefi,
    });

    const bootloader = b.addExecutable(.{
        .name = "bootx64", // 'bootx64' matches the default UEFI fallback path
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bootx64/main.zig"),
            .target = uefi_target,
            .optimize = optimize,
        }),
    });
    b.installArtifact(bootloader);

    // --- uefimgr: command line tool for the host (default: native) -----------
    // Override with e.g. `zig build -Dtarget=x86_64-linux-musl`
    const host_target = b.standardTargetOptions(.{});

    const uefimgr_mod = b.createModule(.{
        .root_source_file = b.path("src/uefimgr/main.zig"),
        .target = host_target,
        .optimize = optimize,
    });

    const uefimgr = b.addExecutable(.{
        .name = "uefimgr",
        .root_module = uefimgr_mod,
    });
    b.installArtifact(uefimgr);

    // `zig build run -- [-v] [NAME...]`
    const run_cmd = b.addRunArtifact(uefimgr);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run uefimgr");
    run_step.dependOn(&run_cmd.step);

    // `zig build test`
    const uefimgr_tests = b.addTest(.{ .root_module = uefimgr_mod });
    const test_step = b.step("test", "Run host unit tests (uefimgr, bootx64 font)");
    test_step.dependOn(&b.addRunArtifact(uefimgr_tests).step);

    // bootx64 modules without UEFI dependencies can be tested on the host.
    const font_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/bootx64/font.zig"),
        .target = host_target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(font_tests).step);

    // Config schema and parser, including the example soccus-config.zon.
    const config_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/bootx64/config.zig"),
        .target = host_target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(config_tests).step);
}
