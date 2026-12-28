# Soccus

This is a UEFI Toolkit written in Zig.
I started it as an experiment, to learn Zig and was excited when it worked!
Since then I've been assisted by various AI tools to extend features.

My previous favourite bootloader was [Syslinux](https://wiki.syslinux.org/wiki/index.php?title=The_Syslinux_Project) but it's been discontinued.
That preference also required to use [efibootmgr](https://github.com/rhboot/efibootmgr) and [efivar](https://github.com/rhboot/efivar)

This Soccus project aims to replace these tools into one application.

We can manipulate the EFI variables (on Linux) with the `soccus` command line tool.

##

- how to read the UEFI vars from Linux

- https://github.com/nrdmn/uefi-examples
- https://hv.smallkirby.com/en/bootloader/hello_uefi
- https://hv.smallkirby.com/en/vmm/linux_boot
- https://github.com/luna2718/qboot
- https://github.com/stakach/uefi-bootstrap
- https://codeberg.org/hi7/LunaOS
- https://codeberg.org/hi7/LunaOS/src/branch/main/src/boot.zig

## Building

Requires Zig 0.17.0.

```bash
zig build                 # zig-out/bin/bootx64.efi and zig-out/bin/uefimgr
zig build test            # uefimgr unit tests
zig build run -- -v Boot  # run uefimgr with arguments
```

- https://github.com/ziglang/zig/tree/master/lib/std/os/uefi
- https://github.com/ziglang/zig/blob/master/lib/std/os/uefi.zig
- https://www.reddit.com/r/Zig/comments/1bs47xw/i_made_the_zig_compiler_compile_to_uefi/


## A UEFI Bootloader

### From QEMU

locate OVMF_CODE.fd OVMF_VARS.fd
/usr/share/edk2/OvmfX64/Shell.efi

### Create FAT Image

Create 64 MB FAT Image and create the directories and stuff

```
dd if=/dev/zero of=fat32.img bs=1M count=64
mkfs.vfat -F32 -n BOOT fat32.img
mmd -i fat32.img ::/EFI
mmd -i fat32.img ::/EFI/BOOT
mcopy -o -i fat32.img BOOTX64.EFI ::/EFI/BOOT/
```

```
qemu-system-x86_64 \
    -bios /usr/share/edk2/OvmfX64/OVMF_CODE.fd \
    -drive format=raw,file=fat32.img
```

```
cp /usr/share/OVMF/OVMF_VARS.fd .
qemu-system-x86_64 \
    -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE.fd \
    -drive if=pflash,format=raw,file=OVMF_VARS.fd \
    -drive format=raw,file=fat32.img
```


5. Use the default fallback path

UEFI automatically searches for

EFI/BOOT/BOOTX64.EFI

---

To test a UEFI bootloader in QEMU, you need two things:

1. A UEFI firmware (typically OVMF)
2. A disk image (or ISO) containing your EFI executable

---

## 2. Create an EFI System Partition

A UEFI firmware expects a FAT-formatted EFI System Partition.

Example directory structure:

```text
esp/
└── EFI
    └── BOOT
        └── BOOTX64.EFI
```

`BOOTX64.EFI` should be your compiled bootloader.

---

## 3. Create a FAT image

The easiest method is:

```bash
dd if=/dev/zero of=esp.img bs=1M count=64

mkfs.vfat esp.img

mmd -i esp.img ::/EFI
mmd -i esp.img ::/EFI/BOOT

mcopy -i esp.img BOOTX64.EFI ::/EFI/BOOT/
```

(`mmd` and `mcopy` come from the `mtools` package.)

---

## 4. Launch QEMU

The minimal command is:

```bash
qemu-system-x86_64 \
    -bios /usr/share/OVMF/OVMF_CODE.fd \
    -drive format=raw,file=esp.img
```

or, more commonly:

```bash
qemu-system-x86_64 \
    -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE.fd \
    -drive if=pflash,format=raw,file=OVMF_VARS.fd \
    -drive format=raw,file=esp.img
```

Copy the variable store first:

```bash
cp /usr/share/OVMF/OVMF_VARS.fd .
```

This gives each VM its own NVRAM.

---

## 5. Use the default fallback path

UEFI automatically searches for

```text
EFI/BOOT/BOOTX64.EFI
```

so placing your bootloader there means you don't have to register a boot entry.

---

## 6. Useful debugging options

Serial output:

```bash
qemu-system-x86_64 \
    -serial stdio \
    ...
```

Enable GDB:

```bash
qemu-system-x86_64 \
    -S -s \
    ...
```

Then connect:

```bash
gdb
(gdb) target remote localhost:1234
```

---

## 7. A complete example

```bash
cp /usr/share/OVMF/OVMF_VARS.fd .

qemu-system-x86_64 \
    -machine q35 \
    -m 512M \
    -cpu qemu64 \
    -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE.fd \
    -drive if=pflash,format=raw,file=OVMF_VARS.fd \
    -drive file=esp.img,format=raw \
    -serial stdio
```

## If you're using GRUB or Limine

If your goal is to test your own kernel rather than writing a UEFI application directly, you can instead create a bootable ISO or disk image using GRUB or Limine and boot it with the same OVMF firmware. If you're writing the UEFI bootloader itself (an `.efi` executable), placing it at `EFI/BOOT/BOOTX64.EFI` on a FAT EFI System Partition is the standard approach.


##
