# Running bootx64 in QEMU with OVMF

This guide builds a FAT disk image holding the bootloader, a Linux kernel and
a tiny BusyBox initramfs, then boots it in QEMU with the OVMF UEFI firmware.
You go from firmware, to the bootx64 menu, to the kernel, to a shell prompt.

```
OVMF firmware ──► \EFI\BOOT\BOOTX64.EFI (bootx64 menu)
                      │  "Boot Linux"
                      ▼
                  /vmlinuz  +  /initrd.img (via LoadFile2)
                      │
                      ▼
                  /init (BusyBox) ──► sh on the serial console
```

Everything here runs as a normal user. No `sudo`, loop devices or mounting
is needed.

## What bootx64 expects

The bootloader doesn't read a config file yet. Its one Linux entry is fixed
in `src/bootx64/linux.zig` (`default_entry`):

| Setting | Value |
|---|---|
| Kernel | `/vmlinuz` at the root of the boot volume |
| Initrd | `/initrd.img` at the root of the boot volume |
| Command line | `console=tty0 console=ttyS0,115200 ro` |

There's no `root=`, so the kernel runs `/init` from the initramfs, and the
last `console=` (the serial port) becomes `/dev/console`. That's where the
shell appears.

The kernel must be built with `CONFIG_EFI_STUB` (standard on x86_64 distro
kernels) and be **Linux 5.8 or newer**, because bootx64 hands over the initrd
using the `LoadFile2` protocol.

## 1. Install the tools

| Distro | Packages |
|---|---|
| Gentoo | `app-emulation/qemu` `sys-firmware/edk2-bin` (older name: `edk2-ovmf-bin`) `sys-fs/dosfstools` `sys-fs/mtools` `sys-apps/busybox` (with `USE=static`) `app-alternatives/cpio` |
| Debian / Ubuntu | `qemu-system-x86` `ovmf` `dosfstools` `mtools` `busybox-static` `cpio` |
| Fedora | `qemu-system-x86` `edk2-ovmf` `dosfstools` `mtools` `busybox` `cpio` |
| Arch | `qemu-system-x86` `edk2-ovmf` `dosfstools` `mtools` `busybox` `cpio` |

BusyBox **must be statically linked**, because the initramfs has no C
library. Check it:

```bash
file "$(command -v busybox)"     # should say "statically linked"
```

## 2. Find the OVMF firmware files

OVMF comes as two files: `OVMF_CODE` (the firmware, read-only) and
`OVMF_VARS` (a template for the UEFI variable store). The paths differ by
distro and package version:

```bash
find /usr/share -iname 'OVMF_CODE*.fd' -o -iname 'OVMF_VARS*.fd' 2>/dev/null
```

Typical results:

| Distro | CODE | VARS |
|---|---|---|
| Gentoo | `/usr/share/edk2/OvmfX64/OVMF_CODE.fd` | `/usr/share/edk2/OvmfX64/OVMF_VARS.fd` |
| Debian / Ubuntu | `/usr/share/OVMF/OVMF_CODE_4M.fd` | `/usr/share/OVMF/OVMF_VARS_4M.fd` |
| Fedora | `/usr/share/edk2/ovmf/OVMF_CODE.fd` | `/usr/share/edk2/ovmf/OVMF_VARS.fd` |
| Arch | `/usr/share/edk2/x64/OVMF_CODE.4m.fd` | `/usr/share/edk2/x64/OVMF_VARS.4m.fd` |

Use the **plain** files, not ones with `secboot`, `ms` or `.secboot` in the
name. Those enable Secure Boot, which rejects the unsigned bootloader and
kernel. The CODE and VARS files must come from the same set (same size,
e.g. both `_4M`).

Set them for the rest of this guide:

```bash
export OVMF_CODE=/usr/share/edk2/OvmfX64/OVMF_CODE.fd
export OVMF_VARS=/usr/share/edk2/OvmfX64/OVMF_VARS.fd
```

## 3. Build the bootloader (and uefimgr)

```bash
zig build
ls zig-out/bin/bootx64.efi zig-out/bin/uefimgr
```

Work in a scratch directory for the VM files:

```bash
mkdir -p qemu && cd qemu
echo 'qemu/' >> ../.gitignore      # once, to keep images out of git
```

## 4. Get a kernel

### Option A: use your host's kernel (quickest)

```bash
cp /boot/vmlinuz-"$(uname -r)" vmlinuz      # Gentoo may name it /boot/kernel-*
head -c 2 vmlinuz; echo                     # must print "MZ" (EFI stub present)
```

Distro kernels have the serial console, initramfs, devtmpfs and EFI support
built in. Module-only drivers aren't available in this initramfs, but none
are needed to reach a shell.

### Option B: build a small kernel from source

```bash
git clone --depth 1 https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git
cd linux
make x86_64_defconfig
scripts/config --enable EFI --enable EFI_STUB \
               --enable DEVTMPFS --enable DEVTMPFS_MOUNT \
               --enable EFIVAR_FS \
               --enable SERIAL_8250 --enable SERIAL_8250_CONSOLE \
               --enable BLK_DEV_INITRD --enable RD_GZIP
make olddefconfig
make -j"$(nproc)" bzImage
cp arch/x86/boot/bzImage ../vmlinuz
cd ..
```

## 5. Build a minimal initramfs

The initramfs is a gzip'd `cpio` archive containing BusyBox and an `/init`
script. It also includes `uefimgr`, so you can look at the VM's UEFI
variables from inside it.

```bash
rm -rf initramfs
mkdir -p initramfs/{bin,sbin,usr/bin,usr/sbin,proc,sys,dev,tmp,root}
cp "$(command -v busybox)" initramfs/bin/busybox
cp ../zig-out/bin/uefimgr initramfs/bin/uefimgr

cat > initramfs/init <<'EOF'
#!/bin/busybox sh

# installs all the cli tools
# /bin/busybox --install -s

mount -t proc proc /proc
ln -sf /proc/mounts /etc/mtab

mount -t sysfs    sysfs    /sys
mount -t devtmpfs devtmpfs /dev
mount -t efivarfs efivarfs /sys/firmware/efi/efivars 2>/dev/null

echo
echo "Booted by bootx64 -- kernel $(uname -r)"
echo "Command line: $(cat /proc/cmdline)"
echo "Try: uefimgr    (poweroff -f to quit)"
echo

# setsid + cttyhack give the shell a controlling terminal, so Ctrl-C works
exec setsid cttyhack sh
EOF

chmod +x initramfs/init

(cd initramfs && find . | cpio -o -H newc --quiet | gzip -9) > initrd.img
ls -l initrd.img
```

`uefimgr` built by `zig build` is a static executable with no libc
dependency, so it runs in the initramfs as-is.

## 6. Create the FAT boot image

The image is a plain FAT32 filesystem with no partition table. OVMF treats
it as a removable disk and runs `\EFI\BOOT\BOOTX64.EFI`, the default
fallback path for x86_64. `mtools` writes files into the image without
mounting it.

```bash
dd if=/dev/zero of=boot.img bs=1M count=128 status=none
mkfs.vfat -F 32 -n BOOTX64 boot.img

mmd    -i boot.img ::/EFI ::/EFI/BOOT
mcopy  -i boot.img -o ../zig-out/bin/bootx64.efi ::/EFI/BOOT/BOOTX64.EFI
mcopy  -i boot.img -o vmlinuz    ::/vmlinuz
mcopy  -i boot.img -o initrd.img ::/initrd.img

mdir -/ -i boot.img ::/            # check the layout
```

Expected layout:

```
::/
├── EFI/BOOT/BOOTX64.EFI
├── vmlinuz
└── initrd.img
```

128 MiB leaves plenty of room for a distro kernel. Make it bigger if your
kernel and initramfs together are over about 100 MiB.

## 7. Boot it

Each VM needs its own writable copy of the variable store. Keep it between
runs, because that's where `BootOrder` and other variables persist.

```bash
[ -f ovmf-vars.fd ] || cp "$OVMF_VARS" ovmf-vars.fd
```

### With a window plus a serial terminal

The bootx64 menu and graphics tests appear in the QEMU window. Kernel
messages and the shell appear in your terminal through the serial port.

```bash
qemu-system-x86_64 \
    -machine q35 -m 1G \
    -drive if=pflash,format=raw,readonly=on,file="$OVMF_CODE" \
    -drive if=pflash,format=raw,file=ovmf-vars.fd \
    -drive format=raw,file=boot.img \
    -serial stdio
```

Add `-enable-kvm -cpu host` if `/dev/kvm` is available; it's much faster.

### Terminal only

`-nographic` sends the firmware console, the menu, the kernel and the shell
to your terminal. The graphics test menu entry has nothing to draw on.

```bash
qemu-system-x86_64 \
    -machine q35 -m 1G -nographic \
    -drive if=pflash,format=raw,readonly=on,file="$OVMF_CODE" \
    -drive if=pflash,format=raw,file=ovmf-vars.fd \
    -drive format=raw,file=boot.img
```

Quit with **Ctrl-A** then **X**.

### What you should see

1. The OVMF/TianoCore splash, then the **bootx64 menu**.
2. Choose **1. Boot Linux** (press `1`, or Enter on the first entry). The bootloader prints:
   ```
   Loading kernel /vmlinuz ... 12345678 bytes
   Loading initrd /initrd.img ... 1234567 bytes
   Command line: console=tty0 console=ttyS0,115200 ro
   Starting kernel...
   ```
3. Kernel boot messages on the serial console, then:
   ```
   Booted by bootx64 -- kernel 6.x.y
   Command line: console=tty0 console=ttyS0,115200 ro
   Try: uefimgr    (poweroff -f to quit)

   ~ #
   ```

Things to try at the prompt:

```sh
uefimgr                      # the VM's UEFI variables (BootOrder, Boot0000, ...)
uefimgr -l Boot              # decoded boot entries, OVMF's own included
ls /sys/firmware/efi         # proof the kernel came up through UEFI
dmesg | grep -i efi
poweroff -f                  # leave the VM
```

## 8. Iterating on the bootloader

After changing bootx64, rebuild and replace just the `.efi` file in the
image, without rebuilding anything else:

```bash
zig build && mcopy -o -i qemu/boot.img zig-out/bin/bootx64.efi ::/EFI/BOOT/BOOTX64.EFI
```

To rebuild the initramfs (for example after changing `uefimgr` or `/init`),
re-run step 5 and then:

```bash
mcopy -o -i boot.img initrd.img ::/initrd.img
```

### Alternative: a host directory as the disk

For quick edits, QEMU can present a host directory as a FAT disk (`vvfat`).
This needs no image or `mcopy`. Treat it as read-only from the host while the
VM runs:

```bash
mkdir -p esp/EFI/BOOT
cp ../zig-out/bin/bootx64.efi esp/EFI/BOOT/BOOTX64.EFI
cp vmlinuz initrd.img esp/
qemu-system-x86_64 ... -drive format=raw,file=fat:rw:esp   # instead of boot.img
```

### Debugging

- `-s -S` starts QEMU paused with a GDB server on port 1234
  (`gdb -ex 'target remote :1234'`).
- `-d int,cpu_reset -D qemu.log` logs CPU exceptions and resets to `qemu.log`.
- `-debugcon file:ovmf.log -global isa-debugcon.iobase=0x402` captures OVMF's
  debug output, if your OVMF build has it enabled.

## Troubleshooting

| Symptom | Likely cause and fix |
|---|---|
| A `Shell>` prompt or the OVMF boot manager instead of the bootx64 menu | `\EFI\BOOT\BOOTX64.EFI` wasn't found. Check `mdir -/ -i boot.img ::/`. In the UEFI shell, `fs0:` then `\EFI\BOOT\BOOTX64.EFI` runs it by hand. |
| `Access Denied` / `Security Violation` before the menu, or `loadImage failed: SecurityViolation` | A Secure Boot OVMF build. Use the plain `OVMF_CODE`/`OVMF_VARS` and a fresh `ovmf-vars.fd`. |
| `Loading kernel /vmlinuz ... failed: FileNotFound` | The kernel isn't at the root of the image, or has a different name. It must be `/vmlinuz`. |
| `... is not an EFI (PE) image` | The kernel was built without `CONFIG_EFI_STUB`. |
| Kernel panic: `VFS: Unable to mount root fs` | The kernel didn't receive the initrd. It is older than 5.8 (no `LoadFile2` support), or `initrd.img` isn't a valid gzip'd `newc` cpio. |
| Kernel panic: `No working init found` | `/init` isn't executable, or BusyBox isn't static. Check with `file`. |
| Output stops after `EFI stub: ...` | Nothing on the serial port. Use `-serial stdio` or `-nographic`, and check the kernel has `SERIAL_8250_CONSOLE`. In a window, the kernel prints on the screen only if it has a framebuffer console (`FB_EFI`). |
| `uefimgr` says it can't open `/sys/firmware/efi/efivars` | `efivarfs` isn't available. Build the kernel with `CONFIG_EFIVAR_FS`, or check `mount`. |
| `Kernel returned: ...` back at the menu | The kernel's EFI stub failed early, often because of too little memory. Try `-m 2G`. |

## All in one

Run from the repository root after setting `OVMF_CODE`, `OVMF_VARS`, and
`KERNEL` (the path to an EFI-stub kernel, 5.8 or newer):

```bash
set -e
zig build
mkdir -p qemu && cd qemu
cp "$KERNEL" vmlinuz

# '/bin/busybox --install -s'
rm -rf initramfs
mkdir -p initramfs/{bin,dev,etc,proc,root,sbin,sys,tmp,usr/bin,usr/sbin}
cp "$(command -v busybox)" initramfs/bin/busybox
cp ../zig-out/bin/uefimgr initramfs/bin/uefimgr
printf '%s\n' '#!/bin/busybox sh' \
  'mount -t proc proc /proc' 'mount -t sysfs sysfs /sys' \
  'mount -t devtmpfs devtmpfs /dev' \
  'mount -t efivarfs efivarfs /sys/firmware/efi/efivars 2>/dev/null' \
  'exec setsid cttyhack sh' > initramfs/init
chmod +x initramfs/init
(cd initramfs && find . | cpio -o -H newc --quiet | gzip -9) > initrd.img

rm -f boot.img
dd if=/dev/zero of=boot.img bs=1M count=128 status=none
mkfs.vfat -F 32 -n BOOTX64 boot.img >/dev/null
mmd   -i boot.img ::/EFI ::/EFI/BOOT
mcopy -i boot.img ../zig-out/bin/bootx64.efi ::/EFI/BOOT/BOOTX64.EFI
mcopy -i boot.img vmlinuz ::/vmlinuz
mcopy -i boot.img initrd.img ::/initrd.img

[ -f ovmf-vars.fd ] || cp "$OVMF_VARS" ovmf-vars.fd
qemu-system-x86_64 -machine q35 -m 1G \
    -drive if=pflash,format=raw,readonly=on,file="$OVMF_CODE" \
    -drive if=pflash,format=raw,file=ovmf-vars.fd \
    -drive format=raw,file=boot.img \
    -serial stdio
```
