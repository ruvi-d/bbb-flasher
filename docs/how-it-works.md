# How it works

A board starts over USB and is flashed over Ethernet:

```
Host PC
 ├─ usb-station container (snagrecover)
 ├─ dhcp-tftp container (dnsmasq)
 └─ http container (httpd.py)

BBB: boot ROM, in USB boot mode
          │ 1. USB: recovery u-boot-spl.bin, then u-boot.img
          ▼
BBB: recovery U-Boot in RAM
          │ 2. DHCP, then TFTP: netflash.scr
          │ 3. TFTP: flasher kernel, DTB and initramfs → bootz
          ▼
BBB: flasher Linux in RAM
          │ 4. HTTP: flash-<crc32>.sh → run it
          │ 5. HTTP: fetch the bmap and the post-install script, if any
          │ 6. zero the image's area of the eMMC with TRIM
          │ 7. HTTP: image | zstd -d | bmaptool → eMMC
          │ 8. read back → MD5
          │ 9. zero the eMMC boot partitions, run the post-install script
          │ 10. POST /report → run/logs/flash-reports.log
          ▼
NETFLASH-OK: reset into the new image, or wait for a power-cycle
```

The image is streamed, so its size isn't limited by the board's RAM.

## Why USB, then Ethernet

**USB for the first stage**, because it needs no SD card and no change to the board. The
AM335x ROM supports Ethernet boot too, but the BBB's SYSBOOT strapping doesn't select it
without board rework.

**Ethernet for the rest**, because each board then pulls what it needs by itself, from
ordinary servers that handle many boards at once. USB is needed for only about 10 s per
board. If the image went over USB too, for example by exposing the eMMC to the host with
U-Boot's `ums` command, the host would have to find and write each board's disk.

The cost is a dedicated NIC and switch, and DHCP, TFTP and HTTP servers on the host.

**Linux on the board**, and not only U-Boot, because it has the tools for the job:
`bmaptool`, TRIM, access to the eMMC's boot partitions, and post-install scripts that
can run the image's own ARM programs.

## The parts

### The USB station

snagrecover has fixed IPs and ports, so one run can serve only one board. The station
(`containers/usb-station/station.sh`) gives each board a network namespace and a
snagrecover run of its own, so that any number can start at once.

It tells boards apart by USB port, such as `7-1.4.4`. The ROM and the SPL each show up as
a new USB network interface, with a name that can change, but on the same port. The
station starts a run when a ROM appears on a port, moves both interfaces into that run's
namespace (`bbb-7-1.4.4`), and deletes the namespace when the run is over. If a board is
reset or swapped during a run, the station starts over with a new one.

The boards still share the host's USB. Linux handles the ports of a hub one after the
other, and waits about 20 s, several times over, for a device that is connected but
doesn't answer. Meanwhile it doesn't notice other boards, and an SPL that isn't noticed
within seconds gives up. U-Boot is such a device if it connects its USB network gadget
without using it, which it does by default on the BBB. The recovery U-Boot is patched
not to. The U-Boot on the eMMC usually isn't, so a board that boots from its eMMC can
still make others fail.

### The recovery U-Boot

It is loaded into RAM and never written to the eMMC. Production boards run a stock
U-Boot, so every re-flash goes through recovery.

It must be built **without SPL Ethernet** (`# CONFIG_SPL_ETH is not set` in
`recovery.cfg`). Otherwise the SPL boots over the RJ45 port, gets `netflash.scr`
instead of U-Boot, and halts. On the serial console its banners read
`U-Boot SPL 2026.01-recovery` and `U-Boot 2026.01-recovery`; the production
bootloader prints plain `2026.01`.

It must also **stay off USB once the SPL has loaded it**, or it blocks the other boards
(see [The USB station](#the-usb-station)). `meta-hockey` patches
`arch_misc_init()` so that only the SPL sets up the USB network gadget.

### The flasher

The flasher is its own kernel (`linux-yocto-flasher`: linux-yocto plus `flasher.cfg`)
with a busybox, zstd and bmaptool initramfs (`bbb-flasher-initramfs`). Its `/init`
only fetches the flash script named on the kernel command line and runs it. All the
flash logic is in that script, so changing it needs no Yocto rebuild.

Both come from `meta-hockey` in
[yocto-hockey-poky](https://github.com/ruvi-d/yocto-hockey-poky).
`bitbake bbb-recovery` builds them, independently of any image, into
`tmp/deploy/images/beaglebone-yocto/bbb-recovery/{recovery,flasher}`.

### The host

`sudo ./setup.sh start <iface>` refuses to run until an image is staged, or on the
NIC that carries the default route. Then it:

- builds the container images;
- sets the static IP (192.168.77.1/24) and tells NetworkManager to leave the NIC
  alone;
- accepts UDP 67 and 69, TCP 8080 and established traffic on that NIC, ahead of ufw,
  and moves the NIC to firewalld's `trusted` zone if firewalld runs;
- renders `containers/dhcp-tftp/dnsmasq.conf.in` into `run/state/dnsmasq.conf`;
- starts the three containers with host networking.

Nothing is routed or NATed, and boards get no default route and no DNS. Nothing
survives a host reboot, and the containers have no restart policy, so that DHCP never
comes back without the rest of the setup.

The containers write to `run/state/` and `run/logs/` as root. `start` and `stop` hand
those files back to the user who ran sudo. The USB station rotates its logs at 5 MiB,
keeping one old copy.

Settings are in `bbb-flasher.conf`. Environment variables override them for `stage.sh`
only, since sudo drops them for `setup.sh`. So to serve another directory than
`run/tftproot/`, set `BBB_TFTP_ROOT` in the file.

## Staging

`stage.sh` does its work in a container of its own (`stage/Dockerfile`), so the host
needs no `zstd` or `u-boot-tools`. It fills `run/tftproot/`, which is served over both TFTP and
HTTP:

| File | What it is |
|---|---|
| `recovery/` | The recovery U-Boot and `recovery.yaml`. The USB station mounts only this directory. |
| `flasher/` | The flasher kernel, DTB and initramfs |
| `bbb-<crc32>.img.zst` | The image, named by the CRC32 of its raw contents |
| `bbb-<crc32>-<crc32>.bmap` | Its bmap, named by the CRC32s of the image and the bmap |
| `post-<crc32>-<crc32>.sh` | The post-install script, if any, named the same way |
| `flash-<crc32>.sh` | The flash script, `stage/flash.sh.in` filled in for this image |
| `netflash.scr` | The U-Boot script, from `stage/netflash.cmd.in` |

### Staging while boards are flashing

Every file is renamed into place, so none is served half-copied. The recovery and
flasher files go first, then the image, its bmap and the post-install script, then the
flash script, and `netflash.scr` last. The files of earlier images are then removed.

- A board that is already downloading its image finishes normally.
- A board that has the old `netflash.scr` but hasn't got that far ends in
  `NETFLASH-FAIL` if you staged a different image.
- The recovery and flasher files keep their names. A board that is downloading them
  while you stage *different* ones can get a mix of old and new.

Retry a board that fails this way with S2.

## Writing the eMMC

### Only the blocks that hold data

Most of a disk image can be empty: our OTA image is 2208 MiB, of which 134 MiB hold
data. The bmap lists those blocks. The board:

1. zeroes the image's area of the eMMC with TRIM (`blkdiscard -z`);
2. writes only the blocks in the bmap, with `bmaptool`;
3. reads those blocks back, and checks their MD5.

The zeroing matters: the image relies on its empty blocks being zeros, and a reflashed
board would otherwise keep the previous install's data there. `stage.sh` checks that
every block the bmap leaves out is zero in the image, so the eMMC ends up with exactly
the image.

There is no fallback. `stage.sh` refuses an image without a matching bmap. The flash
script refuses an image bigger than the eMMC, a flasher without the tools it needs, or
an eMMC that can't zero blocks with TRIM. It does so before writing anything.

### When a flash fails

If anything fails after writing begins, the script zeroes the eMMC's first MiB. That
holds the MBR and the four places where the ROM looks for a bootloader (0, 128, 256 and
384 KiB), so the board falls through to USB boot instead of booting a bad image.

A flash cut short by power loss, a reset or a kernel panic gets no such cleanup. The
eMMC may hold a half-written image that boots, so recover that board with S2.

### The eMMC boot partitions

The image covers only the eMMC's user area. The OTA build keeps its U-Boot environment
in the separate `boot1` hardware partition, and with it the A/B slot and update state.
A reflashed board would keep that state and could boot the wrong slot, or try to finish
an update that no longer exists.

So once the image is verified, the script zeroes `boot0` and `boot1` and reads them
back:

- On the first boot, U-Boot then reports a bad environment CRC and uses its default
  environment. That is expected.
- A partition that doesn't exist or can't be made writable is skipped with a message.
- One that can be made writable but not zeroed fails the flash.

The non-OTA image keeps its environment in a file on its FAT partition, and isn't
affected.

### Reset or power-cycle

U-Boot reads the SYSBOOT pins and passes them to the flasher as `bbbflash.sysboot`. A
board that was strapped to boot from its eMMC resets straight into the new image. One
started with S2 is still strapped for USB boot, so it waits for a power-cycle.

### The watchdog

The recovery U-Boot starts the watchdog (60 s), and the flasher kernel feeds it for as
long as it runs. So a `NETFLASH-FAIL` halt lasts until you power-cycle the board, but a
kernel panic resets it after 60 s. `flasher.cfg` pins the options for this:
`CONFIG_WATCHDOG_HANDLE_BOOT_ENABLED` with no open timeout, and
`CONFIG_PANIC_TIMEOUT=0`.

### How long it takes

Measured on a 4 GB board with the OTA image (134 MiB of data in 2208 MiB) and its
post-install script: 111 to 128 s from `RECOVERED` to `NETFLASH-OK`, over five flashes.
Of that, 89 to 106 s were the flash script.

## Changing how boards are flashed

Edit `stage/flash.sh.in` and run `stage.sh` again. The next board that enters recovery
runs the new script.

- It is a busybox `sh` script. `stage.sh` fills in the `@...@` values.
- The flasher's busybox is minimal: no `blockdev`, `devmem` or `head -c`. Its `dd` is
  the one from coreutils, so `conv=fsync` works.
- The script must halt on any failure, and never return or reboot after a partial
  write.
