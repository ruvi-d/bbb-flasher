# bbb-flasher

Flashes a disk image onto the **eMMC of BeagleBone Black boards over
Ethernet**, with no SD card. Any whole-disk image that boots a BBB from
its eMMC works, such as our Yocto `core-image-minimal` build, as long as
it fits on the eMMC (see [Stage an image](#stage-an-image)). The board
streams the image and writes it as it arrives, so its size isn't limited by
the board's RAM.

The AM335x ROM can't boot from Ethernet, so the first stage goes over USB:

```
Host PC
 ├─ server container (dnsmasq): DHCP + TFTP on the flashing NIC
 │     tftproot/netflash.scr          U-Boot script made by stage.sh
 │     tftproot/flasher/              flasher kernel, DTB and initramfs
 ├─ http container (httpd.py): HTTP on the flashing NIC's address
 │     tftproot/flash-<crc32>.sh      flash script made by stage.sh
 │     tftproot/bbb-<crc32>.img.zst   the image, named by its CRC
 │     POST /report → logs/flash-reports.log
 └─ usb-station container (snagrecover)
          │ 1. board ROM (USB boot) ← recovery u-boot-spl.bin ← recovery u-boot.img
          ▼
BBB: recovery U-Boot in RAM
          │ 2. dhcp → tftp netflash.scr → source       (over the RJ45 port)
          │ 3. tftp flasher kernel + DTB + initramfs → bootz
          ▼
BBB: flasher Linux in RAM (busybox initramfs)
          │ 4. wget flash-<crc32>.sh → run it
          │ 5. clear the eMMC boot area
          │    wget bbb-<crc32>.img.zst | zstd -d → first MiB to RAM, rest to eMMC
          │    read back → md5 → write the first MiB (boot area) last
          │ 6. NETFLASH-OK → report → reset into the new image  (any failure: NETFLASH-FAIL, halt)
          ▼
eMMC: MLO, U-Boot, kernel, rootfs
```

You give `stage.sh` the image and a **`bbb-recovery` folder**, which holds
two parts that don't depend on the image (the same ones flash any image):
- `recovery/`: the recovery U-Boot (`u-boot-spl.bin` and `u-boot.img`),
  which the USB station loads into RAM;
- `flasher/`: the flasher (`zImage`, `am335x-boneblack.dtb` and
  `initramfs.cpio.zst`), which the recovery U-Boot boots to write the eMMC.

Ours comes from `meta-hockey` in
[yocto-hockey-poky](https://github.com/ruvi-d/yocto-hockey-poky):
`bitbake bbb-recovery` builds it, independently of any image, into
`tmp/deploy/images/beaglebone-yocto/bbb-recovery/`.

The flasher is its own kernel (`linux-yocto-flasher`: linux-yocto plus
`flasher.cfg`, which builds in what the flasher needs and pins the watchdog
handling it relies on) with a busybox + zstd initramfs
(`bbb-flasher-initramfs`). Its `/init` only fetches the flash script named
on the kernel command line and runs it. All the flash logic is in that
script, rendered by `stage.sh` from `flash.sh.in`, so changing how boards
are flashed needs no Yocto rebuild.
Production boards run a stock U-Boot, so every re-flash goes through
recovery: S2 at power-on, or the no-button wipe below.

The recovery U-Boot must be built **without SPL Ethernet**
(`# CONFIG_SPL_ETH is not set` in `recovery.cfg`). Otherwise the SPL boots
over the RJ45 port, gets `netflash.scr` from dnsmasq instead of U-Boot, and
halts (see Troubleshooting). On the serial console its banners read
`U-Boot SPL 2026.01-recovery` and `U-Boot 2026.01-recovery`; the production
bootloader on the eMMC prints plain `2026.01`.

## What's here

| File | What it does | Root? |
|---|---|---|
| `setup.sh` | Static IP on the flashing NIC, firewall opening, start/stop of the DHCP/TFTP and HTTP containers | **sudo** |
| `stage.sh` | Puts an image, the recovery U-Boot and the flasher into `tftproot/`, with a `netflash.scr` and a flash script made for that image | no |
| `prepare-image.py` | Run by `stage.sh` in the server container: converts the image to zstd (copied if it already is) and computes its CRC32 and MD5 | |
| `usb-station.sh` | Runs snagrecover in a container: loads the recovery U-Boot into boards in USB boot mode | no (docker group) |
| `bbb-flasher.conf` | Shared settings: LAN addresses, HTTP port, TFTP root, snagboot version. Not the NIC (an argument to `setup.sh start`), nor the image, recovery U-Boot and flasher (arguments to `stage.sh`). | |
| `netflash.cmd.in` | Template for the U-Boot script that boots the flasher | |
| `flash.sh.in` | Template for the flash script the flasher runs: stream, write, verify, report | |
| `recovery.yaml` | snagrecover firmware config, staged next to the binaries | |
| `server/httpd.py` | The HTTP server: serves `tftproot/` to the flasher and logs each board's result | |
| `server/`, `usb-station/`, `docker-compose.yml` | The three containers (`server` and `http` share one image) | |

Runtime output is gitignored: `tftproot/`, `state/` (rendered dnsmasq config
and DHCP leases) and `logs/` (station logs, and `flash-reports.log` with one
line per flashed board).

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
ip -br link                  # find the flashing LAN NIC, e.g. enp9s0u1u4u4
sudo ./setup.sh start <iface>  # 192.168.77.1/24 on it, DHCP .100-.199, start dnsmasq + HTTP
./setup.sh status            # interface, containers, leases, TFTP root, last results
docker logs -f bbb-flash-server  # DHCP and TFTP
docker logs -f bbb-flash-http    # flash script and image downloads, results
sudo ./setup.sh stop         # undo everything (IP, firewall rules, containers)
```

`setup.sh start <iface>` does the following:
- sets the static IP and tells NetworkManager to leave the NIC alone;
- inserts `INPUT` accepts for UDP 67/69, TCP 8080 (`BBB_HTTP_PORT`) and
  established traffic on that NIC only, ahead of ufw;
- moves the NIC to firewalld's `trusted` zone if firewalld runs;
- renders `server/dnsmasq.conf.template` into `state/dnsmasq.conf`, then
  starts the `bbb-flash-server` (dnsmasq) and `bbb-flash-http` containers
  with host networking. The HTTP server listens on 192.168.77.1 only, not on
  the host's other networks.

Nothing is routed or NATed. Boards get no default route and no DNS.

Nothing survives a host reboot: the IP, the firewall openings and the
NetworkManager setting are runtime-only, and the server container has no
restart policy, so dnsmasq and the HTTP server don't come back on their own
either. After a
reboot, run `sudo ./setup.sh start <iface>` again.

`start` and `stop` also hand `state/` and `logs/` back to the user who ran
sudo, since the containers write there as root.

## Stage an image

```sh
./stage.sh <bbb-recovery-dir> <image>
./stage.sh <recovery-dir> <flasher-dir> <image>   # the same, with the two parts given separately
```

For example, our Yocto build:

```sh
D=~/projects/yocto-hockey-poky/bitbake-builds/hockey-bbb/build/tmp/deploy/images/beaglebone-yocto
./stage.sh $D/bbb-recovery $D/core-image-minimal-beaglebone-yocto.rootfs.wic.zst
```

or any other image, with the same `bbb-recovery` folder:

```sh
./stage.sh $D/bbb-recovery ~/Downloads/some-bbb-image.img.xz
```

- `<bbb-recovery-dir>` must hold `recovery/` and `flasher/`; it is the first
  form whenever the first argument has both.
- `<recovery-dir>` (`bbb-recovery/recovery`) must hold `u-boot-spl.bin` and
  `u-boot.img`, copied to `tftproot/recovery/` with `recovery.yaml`. The USB
  station mounts only this directory.
- `<flasher-dir>` (`bbb-recovery/flasher`) must hold `zImage`,
  `am335x-boneblack.dtb` and `initramfs.cpio.zst`, copied to
  `tftproot/flasher/`.
- `<image>` is written to the eMMC from sector 0, so it must be a
  whole-disk image (MBR, bootloader, partitions), not a rootfs or a
  tarball. It can be raw (`.img`, `.wic`, ...), zstd, gzip, xz or bzip2, or
  a zip holding just the image. The format is detected from the contents,
  and symlinks are followed. qcow2, VMDK, Android sparse and lz4 images are
  refused with the command to convert them.

The board decompresses with zstd as it writes, so a zstd image (such as
Yocto's `.wic.zst`) is copied as is, in seconds, and anything else is
recompressed to zstd, which takes a while for a large image. The result is
`tftproot/bbb-<crc32>.img.zst`, named by the CRC32 of the raw image, next to
`tftproot/flash-<crc32>.sh`, the flash script for it, which holds the raw
size and MD5. `netflash.scr` names that flash script. The conversion,
digests and `mkimage` run inside the server image, so the host needs no
`u-boot-tools`, `xz` or `zstd`. The image is rebuilt if its Dockerfile
changed.

The only limit is the eMMC: the **raw image must fit on it** (about 3.5 GiB
on a 4 GB BBB, half that on the 2 GB rev B). `stage.sh` warns above
3.5 GiB, and the flash script refuses an image bigger than the board's
eMMC before writing anything (`NETFLASH-FAIL`). `stage.sh` also refuses an
image of 1 MiB or less, since that can't be a whole-disk image.

`stage.sh` can run while boards are flashing. Every file is renamed into
place, the image first, then the flash script, then `netflash.scr`, so
nothing is ever served half-copied or names a file that isn't there yet.
The image and flash script the previous `netflash.scr` named are kept, so a
board that fetched the old script just before still finds them. Older ones
are removed.

### Changing how boards are flashed

Edit `flash.sh.in` and run `stage.sh` again. It is a busybox `sh` script,
filled in with the image's name, size and digests (`@...@`), and the next
board that enters recovery runs it. The flasher's busybox is minimal: no
`blockdev`, `devmem`, `head -c` or `dd` flags beyond `bs`, `count`, `skip`
and `seek`. It halts on any failure and must never return or reboot after a
partial write.

Keep the write order: the script zeroes the eMMC's first MiB (the MBR and
the four raw-boot slots the AM335x ROM checks, at 0, 128, 256 and 384 KiB)
before writing anything else, keeps the image's first MiB in RAM, writes
the rest from 1 MiB, verifies the whole image (the first MiB from RAM, the
rest read back from the eMMC), and only then writes the first MiB. Until
that last step the eMMC doesn't boot, so whatever interrupts a flash (a
failure, power loss, a watchdog reset) leaves the board falling through to
USB boot instead of booting a half-written image.

## Flash boards

Start the station and leave it running:

```sh
./usb-station.sh             # foreground, Ctrl-C to stop
./usb-station.sh -d          # or detached: docker logs -f bbb-flash-usb-station
```

It logs one line per event to `logs/usb-station.log`, and snagrecover's own
log goes to `logs/snagrecover.log`. Both are rotated at 5 MiB, keeping one
old copy (`*.1`). **Only one board may be in USB boot mode at a time.**
snagrecover uses fixed IPs and ports, so connect the next board after the
station logs `RECOVERED`. The station logs a `WARNING` if it sees two.

Then put the board into USB boot mode in one of two ways.

**S2 + USB.** Use this for any board, whatever is on its eMMC:
1. Connect Ethernet.
2. Hold S2, the button near the SD slot, and plug the mini-USB into the
   host. Release S2 after a second.
3. The station logs `RECOVERED` within about 10 s. The recovery U-Boot then
   fetches the flasher over TFTP (about 12 MiB at about 3 MiB/s) and boots
   it, and the flasher streams, writes and verifies the image. Measured on a
   4 GB BBB: about 30 s from `RECOVERED` to `NETFLASH-OK` for our 75 MiB
   core-image-minimal (24 MiB as zstd), and about 2.5 minutes for a 675 MiB
   image that didn't compress (624 MiB as zstd, written in 119 s, verified
   in 27 s). The flash script prints progress every 15 s.
4. At `NETFLASH-OK`, with all four USR LEDs on, **unplug and replug USB** to
   boot the eMMC. The board was strapped for USB boot, so it doesn't reset
   by itself. `logs/flash-reports.log` gets a line for the board.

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
after 60 s; by then the eMMC boot area is clear unless the image was
already verified, so the board falls through to USB boot rather than
booting a half-written image.

A board with a truly blank eMMC behaves like the no-button case: just plug
it in.

### What the board shows

| LEDs / console | Meaning |
|---|---|
| USR0 on, `== netflash <image> <date> ==` | netflash running in the recovery U-Boot: fetching the flasher |
| USR0 on, kernel log, then `== netflash <image> <date> (flasher) ==` | the flasher booted and runs the flash script |
| USR0 on, `netflash: clearing the eMMC boot area` | from here until the boot area is written last, the eMMC doesn't boot |
| USR0 on, `netflash: <n> MiB of <size> written` | writing, every 15 s |
| USR0 on, `netflash: verified, writing the boot area` | the image is verified; its first MiB goes in last |
| USR0–3 on, `NETFLASH-OK <image> crc32 <crc>` | written and verified (MD5 read back from the eMMC); resets by itself, or asks for a power-cycle (S2 path) |
| USR0 blinking, `NETFLASH-FAIL` | the flasher couldn't be fetched or booted, or the download, write or verify failed, or the image doesn't fit the eMMC. The line before says which. The board halts on purpose. If anything was written, the eMMC boot area is clear (the message says so), so a power-cycle without S2 also lands in USB boot; otherwise power-cycle into recovery (S2 + USB) to retry. |
| `BOOTP broadcast n` repeating | recovery U-Boot gets no DHCP answer: dnsmasq isn't running or the cable is out. It keeps retrying and continues on its own once DHCP is back. |

In the flasher, the LEDs need the kernel's LED class, which `meta-hockey`'s
`flasher.cfg` builds into the flasher kernel. With another flasher kernel
that lacks it, the U-Boot steps still light USR0, but `NETFLASH-OK` and
`NETFLASH-FAIL` show only on the console and in `logs/flash-reports.log`.

Every flasher result, OK or FAIL, is also POSTed to the host and appended
to `logs/flash-reports.log`, one line per board with its MAC, image, CRC,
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
  `logs/usb-station.log` and `docker logs bbb-flash-usb-station`.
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
  `bbb-recovery` folder), or `bootz` failed (see the lines before it).
- **`no eMMC found`.** The flasher kernel saw no `mmcblk` of type `MMC`. Look
  for `mmcblk` lines in the kernel log on the console.
- **The board never gets a lease.** Check `docker logs bbb-flash-server` and
  `./setup.sh status`. The NIC must have 192.168.77.1, and the firewall rules
  must be present (`sudo iptables -S INPUT | grep <iface>`).
- **Clean up after a crash:** `sudo ./setup.sh stop` removes the containers,
  firewall rules and IP. If the host rebooted since `start` (the record in
  `/run` is gone), name the NIC: `sudo ./setup.sh stop <iface>`. The
  station's network namespace disappears with its container.

## Security

Our Yocto image allows **root SSH with an empty password**, and dnsmasq
answers every DHCP client on the flashing NIC. Whoever controls DHCP, TFTP
or HTTP on that LAN controls what gets written to a board in recovery: the
flasher runs whatever flash script it is served, as root. The HTTP server
listens only on the flashing NIC's address and serves only `tftproot/`. Keep the
flashing LAN physically separate from every other network. `setup.sh`
refuses to run on the NIC that carries the host's default route.
