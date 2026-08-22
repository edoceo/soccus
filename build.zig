const std = @import("std");

pub fn build(b: *std.Build) void {
    // Explicitly target x86_64 running on the freestanding uefi platform
    const target = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .uefi,
    });

    // Use a small or safe optimization mode depending on intent
    const optimize = b.standardOptimizeOption(.{});

    const bootloader = b.addExecutable(.{
        .name = "bootx64", // The name must be 'bootx64' for default UEFI fallback paths
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    // Direct the build output to a standard location
    b.installArtifact(bootloader);

    // Needs different target, like target of local machine
    const uefimgr = b.addExecutable(.{
        .name = "uefimgr",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/uefimgr/main.zig"),
            .target = b.resolveTargetQuery(.{
                .cpu_arch = .x86_64,
                .os_tag = .linux,
            }), // Set a new Target Here
            .optimize = optimize,
        }),
    });
    b.installArtifact(uefimgr);
}
