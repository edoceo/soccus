# Soccus

This is a UEFI Toolkit written in Zig.
I started it as an experiment, to learn Zig and was excited when it worked!
Since then I've been assisted by various AI tools to extend features.

My previous favourite bootloader was [Syslinux](https://wiki.syslinux.org/wiki/index.php?title=The_Syslinux_Project) but it's been discontinued.
That preference also required to use [efibootmgr](https://github.com/rhboot/efibootmgr) and [efivar](https://github.com/rhboot/efivar)

This Soccus project aims to replace these tools into one application.

We can manipulate the EFI variables (on Linux) with the `soccus` command line tool.

## Read UEFI Examples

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


## Testing From QEMU

locate OVMF_CODE.fd OVMF_VARS.fd
/usr/share/edk2/OvmfX64/Shell.efi

### Create FAT Image

Create 128 MB FAT Image and create the directories and stuff

```shell
dd if=/dev/zero of=fat32.img bs=1M count=128
mkfs.vfat -F32 -n BOOT fat32.img
mmd -i fat32.img ::/EFI
mmd -i fat32.img ::/EFI/BOOT
mcopy -o -i fat32.img zig-out/bin/bootx64.efi ::/EFI/BOOT/
```

Copy in the OVMF_VARS and then start the emulator.
You'll maybe need to adjust the paths for your system.

```shell
cp /usr/share/OVMF/OVMF_VARS.fd ./OVMF_VARS.fd
export OVMF_CODE=$(locate OVMF_CODE.fd)
```

```shell
qemu-system-x86_64 -machine q35 -m 1G \
    -drive if=pflash,format=raw,readonly=on,file="$OVMF_CODE" \
    -drive if=pflash,format=raw,file=OVMF_VARS.fd \
    -drive format=raw,file=boot.img \
    -serial stdio
```
