# bbb-flasher

Flashes a disk image onto the **eMMC of BeagleBone Black boards over
Ethernet**, with no SD card. Any whole-disk image that boots a BBB from
its eMMC works, such as our Yocto `core-image-minimal` build, as long as
it fits on the eMMC (see [Stage an image](#stage-an-image)). The board
streams the image and writes it as it arrives, so its size isn't limited by
the board's RAM.

The AM335x ROM supports Ethernet boot, but the BBB's SYSBOOT strapping
doesn't select it without board rework, so the first stage goes over USB:

```
Host PC
 ├─ dhcp-tftp container (dnsmasq): DHCP + TFTP on the flashing NIC
 │     run/tftproot/netflash.scr               U-Boot script made by stage.sh
 │     run/tftproot/flasher/                   flasher kernel, DTB and initramfs
 ├─ http container (httpd.py): HTTP on the flashing NIC's address
 │     run/tftproot/flash-<crc32>.sh           flash script made by stage.sh
 │     run/tftproot/bbb-<crc32>.img.zst        the image, named by its CRC
 │     run/tftproot/bbb-<crc32>-<crc32>.bmap   the image's bmap
 │     run/tftproot/post-<crc32>-<crc32>.sh    the post-install script, if any
 │     POST /report → run/logs/flash-reports.log
 └─ usb-station container (snagrecover)
          │ 1. board ROM (USB boot) ← recovery u-boot-spl.bin ← recovery u-boot.img
          ▼
BBB: recovery U-Boot in RAM
          │ 2. dhcp → tftp netflash.scr → source       (over the RJ45 port)
          │ 3. tftp flasher kernel + DTB + initramfs → bootz
          ▼
BBB: flasher Linux in RAM (busybox initramfs)
          │ 4. wget flash-<crc32>.sh → run it
          │ 5. zero the image's area with TRIM
          │    wget bbb-<crc32>.img.zst | zstd -d | bmaptool → eMMC
          │    read back → md5   (any failure: clear the eMMC boot area)
          │    zero eMMC boot0/boot1 (old U-Boot environment, OTA state)
          │    run the image's post-install script, if stage.sh was given one
          │ 6. NETFLASH-OK → report → reset into the new image  (any failure: NETFLASH-FAIL, halt)
          ▼
eMMC: MLO, U-Boot, kernel, rootfs
```

You give `stage.sh` the image and two directories that don't depend on the
image (the same ones flash any image):
- the recovery dir: the recovery U-Boot (`u-boot-spl.bin` and `u-boot.img`),
  which the USB station loads into RAM;
- the flasher dir: the flasher (`zImage`, `am335x-boneblack.dtb` and
  `initramfs.cpio.zst`), which the recovery U-Boot boots to write the eMMC.

Ours comes from `meta-hockey` in
[yocto-hockey-poky](https://github.com/ruvi-d/yocto-hockey-poky):
`bitbake bbb-recovery` builds both, independently of any image, into
`tmp/deploy/images/beaglebone-yocto/bbb-recovery/{recovery,flasher}`.

The flasher is its own kernel (`linux-yocto-flasher`: linux-yocto plus
`flasher.cfg`, which builds in what the flasher needs and pins the watchdog
handling it relies on) with a busybox + zstd + bmaptool initramfs
(`bbb-flasher-initramfs`). Its `/init` only fetches the flash script named
on the kernel command line and runs it. All the flash logic is in that
script, rendered by `stage.sh` from `stage/flash.sh.in`, so changing how
boards are flashed needs no Yocto rebuild.
Production boards run a stock U-Boot, so every re-flash goes through
recovery: S2 at power-on, or the no-button wipe below.

The recovery U-Boot must be built **without SPL Ethernet**
(`# CONFIG_SPL_ETH is not set` in `recovery.cfg`). Otherwise the SPL boots
over the RJ45 port, gets `netflash.scr` from dnsmasq instead of U-Boot, and
halts (see Troubleshooting). On the serial console its banners read
`U-Boot SPL 2026.01-recovery` and `U-Boot 2026.01-recovery`; the production
bootloader on the eMMC prints plain `2026.01`.

## What's here

At the top level is only what you run or edit:

| File | What it does | Root? |
|---|---|---|
| `setup.sh` | Static IP on the flashing NIC, firewall opening, start/stop of the three containers: DHCP/TFTP, HTTP and the USB station | **sudo** |
| `stage.sh` | Puts an image, the recovery U-Boot and the flasher into `run/tftproot/`, with a `netflash.scr` and a flash script made for that image | no |
| `bbb-flasher.conf` | Shared settings: LAN addresses, HTTP port, TFTP root, snagboot version. Not the NIC (an argument to `setup.sh start`), nor the image, recovery U-Boot and flasher (arguments to `stage.sh`). | |

`stage/` holds what `stage.sh` uses:

| File | What it does |
|---|---|
| `stage-inner.sh` | The half of `stage.sh` that runs in a container, from the `dhcp-tftp` image: makes the files and puts them into `run/tftproot/` |
| `check_bmap.py` | Run by `stage-inner.sh`: checks that the image's bmap matches it, and works out the CRC32, MD5 and block ranges for the flash script |
| `flash.sh.in` | Template for the flash script the flasher runs: stream, write, verify, clear the eMMC boot partitions, run the post-install script, report |
| `netflash.cmd.in` | Template for the U-Boot script that boots the flasher |
| `recovery.yaml` | snagrecover firmware config, staged next to the binaries |

`containers/` holds the three containers `setup.sh` runs:

| File | What it does |
|---|---|
| `docker-compose.yml` | How the containers are built and run |
| `dhcp-tftp/` | dnsmasq, with the template for its config. `stage.sh` also uses this image for its tools |
| `http/` | `httpd.py`, the HTTP server: serves `run/tftproot/` to the flasher and logs each board's result |
| `usb-station/` | `station.sh`, the USB station: runs snagrecover to load the recovery U-Boot into boards in USB boot mode |

`run/` is generated and gitignored:

| Directory | What's in it |
|---|---|
| `tftproot/` | What `stage.sh` staged, served over TFTP and HTTP |
| `state/` | The rendered dnsmasq config and the DHCP leases |
| `logs/` | Station logs, and `flash-reports.log` with one line per flashed board |

## Prerequisites

- Linux host with Docker and the Compose v2 plugin, with your user in the
  `docker` group. The buildx plugin isn't needed.
- `iproute2` and `iptables` on the host, for `setup.sh`. It opens the
  firewall with `iptables` rules (which also covers ufw) and with firewalld's
  `trusted` zone. A host firewall written directly in nftables isn't
  handled: an accept in the iptables table doesn't override a drop in
  another nftables table, so allow UDP 67 and 69 and TCP 8080
  (`BBB_HTTP_PORT`) on the flashing NIC there yourself.
- A **dedicated NIC and switch** for the flashing LAN, with only BBBs on it.
  You name that NIC when starting `setup.sh`; there is no default.
- Internet access for the first image build. snagboot is installed from
  PyPI into the station image, pinned by `SNAGBOOT_VERSION` in
  `bbb-flasher.conf` (default 3.1.0). Nothing is installed on the host.
- Each board: Ethernet to the flashing switch, and its mini-USB to the host.
  The USB both powers the board and carries the first stage.
- Optional: a 3.3 V USB-serial cable on J1 (115200 8N1) to watch progress.

## One-time setup, and each session

```sh
./stage.sh <recovery-dir> <flasher-dir> <image>  # first: see "Stage an image"
ip -br link                  # find the flashing LAN NIC, e.g. enp9s0u1u4u4
sudo ./setup.sh start <iface>  # 192.168.77.1/24 on it, DHCP .100-.199, start the containers
./setup.sh status            # interface, containers, leases, TFTP root, last results
docker logs -f bbb-flash-usb-station  # boards recovered over USB
docker logs -f bbb-flash-dhcp-tftp  # DHCP and TFTP
docker logs -f bbb-flash-http    # flash script and image downloads, results
sudo ./setup.sh stop         # undo everything (IP, firewall rules, containers)
```

`setup.sh start <iface>` refuses to run until `stage.sh` has staged an image.
It then does the following:
- builds the container images, which takes a while the first time;
- sets the static IP and tells NetworkManager to leave the NIC alone;
- inserts `INPUT` accepts for UDP 67/69, TCP 8080 (`BBB_HTTP_PORT`) and
  established traffic on that NIC only, ahead of ufw;
- moves the NIC to firewalld's `trusted` zone if firewalld runs;
- renders `containers/dhcp-tftp/dnsmasq.conf.template` into
  `run/state/dnsmasq.conf`, then starts the `bbb-flash-dhcp-tftp` (dnsmasq),
  `bbb-flash-http` and `bbb-flash-usb-station` containers with host
  networking. The HTTP server listens on 192.168.77.1 only, not on the host's
  other networks.

Nothing is routed or NATed. Boards get no default route and no DNS.

Nothing survives a host reboot: the IP, the firewall openings and the
NetworkManager setting are runtime-only, and the containers have no restart
policy, so they don't come back on their own either. After a reboot, run
`sudo ./setup.sh start <iface>` again.

`start` and `stop` also hand `run/state/` and `run/logs/` back to the user who ran
sudo, since the containers write there as root.

## Stage an image

```sh
./stage.sh <recovery-dir> <flasher-dir> <image> [post-install]
```

For example, our Yocto build:

```sh
D=~/projects/yocto-hockey-poky/bitbake-builds/hockey-bbb/build/tmp/deploy/images/beaglebone-yocto
./stage.sh $D/bbb-recovery/recovery $D/bbb-recovery/flasher \
    $D/core-image-minimal-beaglebone-yocto.rootfs.wic.zst
```

- `<recovery-dir>` (`bbb-recovery/recovery`) must hold `u-boot-spl.bin` and
  `u-boot.img`, copied to `run/tftproot/recovery/` with `recovery.yaml`. The USB
  station mounts only this directory.
- `<flasher-dir>` (`bbb-recovery/flasher`) must hold `zImage`,
  `am335x-boneblack.dtb` and `initramfs.cpio.zst`, copied to
  `run/tftproot/flasher/`.
- `<image>` is written to the eMMC from sector 0, so it must be a
  whole-disk image (MBR, bootloader, partitions), not a rootfs or a
  tarball, and it must be zstd-compressed: the `.wic.zst` Yocto deploys.
  Anything else is refused (compress a raw image with `zstd <image>`
  first). Symlinks are followed. Its bmap must be next to it (the
  `.wic.bmap` Yocto deploys): see
  [Writing only the blocks that hold data](#writing-only-the-blocks-that-hold-data).
- `[post-install]` is an optional script that the board runs once the image is
  written and verified (see [Post-install scripts](#post-install-scripts)).
  `stage.sh` prints its name, or `Post-install: none`.

To stage into another directory than `run/tftproot/`, set `BBB_TFTP_ROOT` in
`bbb-flasher.conf`. Setting it in the environment works for `stage.sh` only:
sudo drops it, so `setup.sh` would still serve the directory in the conf file.

The board decompresses with zstd as it writes, so the image is copied as
is, to `run/tftproot/bbb-<crc32>.img.zst`, named by the CRC32 of the raw image,
next to `run/tftproot/flash-<crc32>.sh`, the flash script for it, which holds
the raw size, which blocks to write and their MD5. `netflash.scr` names that
flash script. The digests
and `mkimage` run inside the `dhcp-tftp` image, so the host needs no
`u-boot-tools` or `zstd`. The image is rebuilt if its Dockerfile
changed.

The only limit is the eMMC: the **raw image must fit on it** (about 3.5 GiB
on a 4 GB BBB, half that on the 2 GB rev B). `stage.sh` warns above
3.5 GiB, and the flash script refuses an image bigger than the board's
eMMC before writing anything (`NETFLASH-FAIL`). `stage.sh` also refuses an
image of 1 MiB or less, since that can't be a whole-disk image.

To switch to another image, run `stage.sh` again. `setup.sh` needs no restart,
unless you deleted `run/tftproot/` itself: the containers then still have the old
directory mounted, so run `sudo ./setup.sh restart` after staging.

`stage.sh` can run while boards are flashing. Every file is renamed into
place, the image first, then the flash script, then `netflash.scr`, so
nothing is ever served half-copied or names a file that isn't there yet.
It then removes the images and scripts of earlier runs. A board that is
already downloading its image finishes normally. One that has fetched the old
`netflash.scr` but not got that far (it is still booting the flasher) ends in
`NETFLASH-FAIL`: power-cycle it into recovery to flash the new image.

### Writing only the blocks that hold data

Most of a disk image can be empty: our OTA image is 2208 MiB, of which 134 MiB
hold data. Yocto lists the blocks that do in a bmap, `<image>.wic.bmap`, next
to `<image>.wic.zst`. `stage.sh` takes it from there (after following
symlinks) and prints `Bmap: the board writes only the 134 MiB that hold data`.
The board still streams the image, with nothing image-sized held in RAM, but
it:

1. zeroes the image's area of the eMMC with TRIM (`blkdiscard -z`);
2. writes only the blocks in the bmap, with `bmaptool`;
3. reads back only those blocks, and checks their MD5.

The zeroing matters: the image relies on its empty blocks being zeros, and on a
reflashed board they would otherwise hold the previous install's data.
`stage.sh` checks that every block the bmap leaves out is zero in the image, so
the eMMC ends up with exactly the image.

There is no other way to write an image:
- `stage.sh` refuses an image that has no bmap next to it, or whose bmap
  doesn't match it. For an image that isn't from Yocto, make the bmap before
  compressing it: `bmaptool create -o disk.img.bmap disk.img`, then
  `zstd disk.img`.
- A flasher without `bmaptool` or `blkdiscard` ends in `NETFLASH-FAIL` before
  it writes anything. Rebuild it with `bitbake bbb-recovery` and run `stage.sh`
  again.
- An eMMC that can't zero blocks with TRIM (its
  `/sys/block/mmcblkN/queue/write_zeroes_max_bytes` is 0) also ends in
  `NETFLASH-FAIL` before anything is written.

### Post-install scripts

Some setup can't be in the image because it differs per board, such as SSH
host keys. A post-install script does it at flash time. It is made for one
image, whose partition layout it knows, so it belongs with that image and not
in this repo. Our OTA build (`bbb-ota` in yocto-hockey-poky) deploys one next
to its image, which generates the board's SSH host key on the data partition:

```sh
D=~/projects/yocto-hockey-poky/bitbake-builds/hockey-bbb-ota/build/tmp/deploy/images/beaglebone-yocto
./stage.sh $D/bbb-recovery/recovery $D/bbb-recovery/flasher \
    $D/hockey-ota-image-beaglebone-yocto.rootfs.wic.zst \
    $D/hockey-ota-image-beaglebone-yocto.rootfs.post-install.sh
```

`stage.sh` copies the script to `run/tftproot/post-<crc32>-<crc32>.sh`, named by
the CRC32s of the image and of the script, and puts that name and the script's
MD5 in the flash script. Run `stage.sh` again after changing it: the board
refuses a copy edited in `run/tftproot/`.

The board fetches and checks the script before it writes anything, so a missing
or damaged one is a `NETFLASH-FAIL` that leaves the eMMC as it was. It runs it
last, after the verify and the clearing of the boot partitions:

- The script runs as a separate process, with the flasher's busybox `sh` (see
  the limits [below](#changing-how-boards-are-flashed)), as root and with no
  input. Its output goes to the console.
- `BBBFLASH_EMMC` is the eMMC, for example `/dev/mmcblk1`, and the new image's
  partitions are `${BBBFLASH_EMMC}p1` and so on. The flasher kernel mounts ext4
  and vfat.
- To use the image's own programs, mount its root filesystem and `chroot` into
  it, instead of adding them to the flasher.
- Whatever it leaves mounted is unmounted for it.
- Exit status 0 is success. Anything else is a `NETFLASH-FAIL`, and the eMMC's
  boot area is cleared, as for a failed verify. A script whose work is
  optional should end with `exit 0`.
- There is no time limit: a script that hangs leaves the board waiting.

### Changing how boards are flashed

Edit `stage/flash.sh.in` and run `stage.sh` again. It is a busybox `sh` script,
filled in with the image's name, size and digests (`@...@`), and the next
board that enters recovery runs it. The flasher's busybox is minimal: no
`blockdev`, `devmem` or `head -c`. `dd` is the one from coreutils, which
bmaptool needs, so `conv=fsync` works. The script halts on any failure and
must never return or reboot after a partial write.

The script streams the image straight to the eMMC, then reads back what it
wrote and checks its MD5. If the write or the verify fails, it zeroes the
eMMC's first MiB (the MBR and the four raw-boot slots the AM335x ROM checks,
at 0, 128, 256 and 384 KiB), so the board falls through to USB boot instead
of booting a bad image. A flash cut short by power loss or a reset gets no
such cleanup: the eMMC may hold a half-written image that boots, so recover
that board with S2 + USB.

Once the image is verified, the script also zeroes the eMMC's **boot
hardware partitions**, `mmcblk1boot0` and `mmcblk1boot1` (named after
whichever `mmcblk` is the eMMC), whole, and reads them back. The image only
covers the eMMC's user area, and the OTA build (`bbb-ota` in
yocto-hockey-poky) keeps its U-Boot environment, and with it the A/B slot
and update state, in `boot1`. Without this a reflashed board would keep the
previous install's state: boot slot B, or try to finish or roll back an
update that no longer exists. After the clear, U-Boot reports a bad
environment CRC on the first boot and uses its default one; that is
expected. The non-OTA image keeps its environment in a file on its FAT
partition and isn't affected. A device without boot partitions, or whose
`force_ro` can't be cleared, is skipped with a message. If a partition can
be unlocked but not zeroed, the flash fails (`NETFLASH-FAIL`) and the user
area's boot area is cleared as above, since the board would otherwise boot
the new image with the old state.

## Flash boards

The USB station runs from `sudo ./setup.sh start <iface>` until `stop`, and
loads the recovery U-Boot into any board that shows up in USB boot mode. Watch
it with:

```sh
docker logs -f bbb-flash-usb-station
```

It logs one line per event to `run/logs/usb-station.log`, and snagrecover's own
log goes to `run/logs/snagrecover.log`. Both are rotated at 5 MiB, keeping one
old copy (`*.1`). **Only one board may be in USB boot mode at a time.**
snagrecover uses fixed IPs and ports, so connect the next board after the
station logs `RECOVERED`. The station logs a `WARNING` if it sees two.

Then put the board into USB boot mode in one of two ways.

**S2 + USB.** Use this for any board, whatever is on its eMMC:
1. Connect Ethernet.
2. Hold S2, the button near the SD slot, and plug the mini-USB into the
   host. Release S2 after a second.
3. The station logs `RECOVERED` within about 10 s. The recovery U-Boot then
   fetches the flasher over TFTP (about 28 MiB at about 3 MiB/s) and boots
   it, and the flasher streams, writes and verifies the image. Measured on a
   4 GB BBB before bmap support, when the whole image was written (and the
   flasher was 12 MiB): about 30 s from `RECOVERED` to `NETFLASH-OK` for a 75 MiB
   image (24 MiB as zstd), and about 2.5 minutes for a 675 MiB
   image that didn't compress (624 MiB as zstd, written in 119 s, verified
   in 27 s). The flash script prints progress every 15 s.
4. At `NETFLASH-OK`, with all four USR LEDs on, **unplug and replug USB** to
   boot the eMMC. The board was strapped for USB boot, so it doesn't reset
   by itself. `run/logs/flash-reports.log` gets a line for the board.

**No button: wipe the boot area from Linux.** Use this when you can log in
to the board. Check that `mmcblk1` is the eMMC first.

On BeagleBoard.org Debian (serial console, login `debian`/`temppwd`):

```sh
cat /sys/block/mmcblk1/device/type        # must print MMC
sudo dd if=/dev/zero of=/dev/mmcblk1 bs=1M count=1 conv=fsync && sudo reboot -f
```

On our Yocto image, over the flashing LAN (`./setup.sh status` lists the leases).
The ssh command hangs when the board reboots; that's expected.

```sh
ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@192.168.77.1xx \
  'cat /sys/block/mmcblk1/device/type; dd if=/dev/zero of=/dev/mmcblk1 bs=1M count=1 && sync && reboot -f'
```

With no MLO and no partition table, the ROM falls through UART0 and then
USB0, and the running station picks the board up. Netflash sees the
eMMC-first strapping (U-Boot reads SYSBOOT and passes it to the flasher as
`bbbflash.sysboot`) and resets straight into the new image. If anything
fails, the board is still recoverable with S2 + USB.

A board that stalls **before** the recovery U-Boot runs (for example in
SPL) is reset by the ROM watchdog after about 4 minutes, which retries the
whole sequence. A `NETFLASH-FAIL` halt is different: the recovery U-Boot
starts the watchdog (60 s) and feeds it, and the flasher kernel keeps
feeding it for as long as it runs (`meta-hockey`'s `flasher.cfg` pins
`CONFIG_WATCHDOG_HANDLE_BOOT_ENABLED` with no open timeout, and
`CONFIG_PANIC_TIMEOUT=0`), so the board stays halted until you power-cycle
it. If the kernel itself dies (a panic), the watchdog does reset the board
after 60 s, and the eMMC may hold a half-written image: recover the
board with S2 + USB.

A board with a truly blank eMMC behaves like the no-button case: just plug
it in.

### What the board shows

| LEDs / console | Meaning |
|---|---|
| USR0 on, `== netflash <image> <date> ==` | netflash running in the recovery U-Boot: fetching the flasher |
| USR0 on, kernel log, then `== netflash <image> <date> (flasher) ==` | the flasher booted and runs the flash script |
| USR0 on, `netflash: <n> MiB of <size> written` | writing, every 15 s; `<size>` is only the blocks that hold data |
| USR0–3 on, `NETFLASH-OK <image> crc32 <crc>` | written and verified (MD5 read back from the eMMC), the eMMC boot partitions zeroed, and the post-install script (if any) done; resets by itself, or asks for a power-cycle (S2 path) |
| USR0 blinking, `NETFLASH-FAIL` | the flasher couldn't be fetched or booted, or the download, write or verify failed, or the eMMC boot partitions couldn't be zeroed, or the post-install script failed, or the image doesn't fit the eMMC. The line before says which. The board halts on purpose. If the write, verify, boot-partition clear or post-install script failed, the eMMC boot area is cleared, so a power-cycle without S2 also lands in USB boot (unless the message says that it could NOT be cleared); otherwise power-cycle into recovery (S2 + USB) to retry. |
| `BOOTP broadcast n` repeating | recovery U-Boot gets no DHCP answer: dnsmasq isn't running or the cable is out. It keeps retrying and continues on its own once DHCP is back. |

In the flasher, the LEDs need the kernel's LED class, which `meta-hockey`'s
`flasher.cfg` builds into the flasher kernel. With another flasher kernel
that lacks it, the U-Boot steps still light USR0, but `NETFLASH-OK` and
`NETFLASH-FAIL` show only on the console and in `run/logs/flash-reports.log`.

Every flasher result, OK or FAIL, is also POSTed to the host and appended
to `run/logs/flash-reports.log`, one line per board with its MAC, image, CRC,
duration, eMMC size and message. `./setup.sh status` shows the last ten.

## Troubleshooting

- **Station logs `FAILED: SPL delivered, but it never asked for U-Boot over
  USB`.** The recovery SPL tried to boot over the RJ45 port (CPSW) instead
  of USB. dnsmasq answered it with `netflash.scr`, and the SPL halted with
  `Error: -22 … Unsupported Boot Device`. The recovery U-Boot must be built
  without SPL Ethernet (`# CONFIG_SPL_ETH is not set` in `meta-hockey`'s
  `recovery.cfg`).
- **Station logs `WARNING: 2 boards in USB boot mode at once`.** Both
  boards share snagrecover's fixed IPs, so neither recovers reliably.
  Unplug all but one, and plug the others in one at a time after each
  `RECOVERED`.
- **Station logs `ERROR: gadget poller exited`.** It restarts the poller
  by itself. If the message repeats, read the lines just before it in
  `run/logs/usb-station.log` and `docker logs bbb-flash-usb-station`.
- **No `ROM gadget appeared` line.** The board isn't in USB boot mode: S2
  wasn't held at power-on, or the eMMC still boots. Look at the serial
  console, and check `lsusb` for `0451:6141`.
- **`netflash: fetching http://… failed, retrying`, then `NETFLASH-FAIL`.**
  The flasher booted but can't reach the HTTP server. Check that
  `bbb-flash-http` runs (`./setup.sh status`, `docker logs bbb-flash-http`)
  and that the firewall rule for TCP 8080 is present
  (`sudo iptables -S INPUT | grep <iface>`). After changing
  `BBB_HTTP_PORT`, run `stage.sh` again: the port is in `netflash.scr`.
- **`NETFLASH-FAIL … could not fetch or boot the flasher`.** The recovery
  U-Boot couldn't TFTP `flasher/*` (run `stage.sh` again with the
  flasher dir), or `bootz` failed (see the lines before it).
- **`no eMMC found`.** The flasher kernel saw no `mmcblk` of type `MMC`. Look
  for `mmcblk` lines in the kernel log on the console.
- **The board never gets a lease.** Check `docker logs bbb-flash-dhcp-tftp` and
  `./setup.sh status`. The NIC must have 192.168.77.1, and the firewall rules
  must be present (`sudo iptables -S INPUT | grep <iface>`).
- **Clean up after a crash:** `sudo ./setup.sh stop` removes the containers,
  firewall rules and IP. If the host rebooted since `start` (the record in
  `/run/bbb-flasher.state` is gone), name the NIC: `sudo ./setup.sh stop <iface>`. The
  station's network namespace disappears with its container.
