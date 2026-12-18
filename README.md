# bbb-flasher

Flashes the Yocto `core-image-minimal` image onto the **eMMC of BeagleBone
Black boards over Ethernet**, with no SD card.

The AM335x ROM can't boot from Ethernet, so the first stage goes over USB:

```
Host PC
 ├─ server container (dnsmasq): DHCP + TFTP on the flashing NIC
 │     tftproot/netflash.scr          U-Boot script made by stage.sh
 │     tftproot/bbb-<crc32>.wic.gz    the image, named by its CRC
 └─ usb-station container (snagrecover)
          │ 1. board ROM (USB boot) ← recovery u-boot-spl.bin ← recovery u-boot.img
          ▼
BBB: recovery U-Boot in RAM
          │ 2. dhcp → tftp netflash.scr → source       (over the RJ45 port)
          │ 3. tftp bbb-<crc32>.wic.gz → gzwrite eMMC → read back → crc32 -v
          │ 4. NETFLASH-OK → reset into the new image  (any failure: NETFLASH-FAIL, halt)
          ▼
eMMC: MLO, U-Boot, kernel, rootfs
```

The design and the hardware facts confirmed on a real board are in
`yocto-hockey-poky/docs/bbb-netflash-host-plan.md`. The Yocto side
(`meta-hockey`) provides `recovery/u-boot-spl.bin`, `recovery/u-boot.img` and
the `.wic.gz` image. Production boards run a stock U-Boot, so every re-flash
goes through recovery: S2 at power-on, or the no-button wipe below.

The recovery U-Boot must be built **without SPL Ethernet**
(`# CONFIG_SPL_ETH is not set` in `recovery.cfg`). Otherwise the SPL boots
over the RJ45 port, gets `netflash.scr` from dnsmasq instead of U-Boot, and
halts (see Troubleshooting). On the serial console its banners read
`U-Boot SPL 2026.01-recovery` and `U-Boot 2026.01-recovery`; the production
bootloader on the eMMC prints plain `2026.01`.

## What's here

| File | What it does | Root? |
|---|---|---|
| `setup.sh` | Static IP on the flashing NIC, firewall opening, start/stop of the DHCP/TFTP container | **sudo** |
| `stage.sh` | Puts one Yocto build into `tftproot/`: image, `netflash.scr` with size and CRC, recovery binaries | no |
| `usb-station.sh` | Runs snagrecover in a container: loads the recovery U-Boot into boards in USB boot mode | no (docker group) |
| `bbb-flasher.conf` | Shared settings: LAN addresses, TFTP root, image name, snagboot version. Not the NIC: that is an argument to `setup.sh start`. | |
| `netflash.cmd.in` | Template for the U-Boot flashing script | |
| `recovery.yaml` | snagrecover firmware config, staged next to the binaries | |
| `server/`, `usb-station/`, `docker-compose.yml` | The two containers | |

Runtime output is gitignored: `tftproot/`, `state/` (rendered dnsmasq config
and DHCP leases) and `logs/`.

## Prerequisites

- Linux host with Docker and the Compose v2 plugin, with your user in the
  `docker` group. The buildx plugin isn't needed.
- `iproute2` and `iptables` on the host, for `setup.sh`. It opens the
  firewall with `iptables` rules (which also covers ufw) and with firewalld's
  `trusted` zone. A host firewall written directly in nftables isn't
  handled: an accept in the iptables table doesn't override a drop in
  another nftables table, so allow UDP 67 and 69 on the flashing NIC there
  yourself.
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
sudo ./setup.sh start <iface>  # 192.168.77.1/24 on it, DHCP .100-.199, start dnsmasq
./setup.sh status            # interface, containers, leases, TFTP root
docker logs -f bbb-flash-server
sudo ./setup.sh stop         # undo everything (IP, firewall rules, containers)
```

`setup.sh start <iface>` does the following:
- sets the static IP and tells NetworkManager to leave the NIC alone;
- inserts `INPUT` accepts for UDP 67/69 plus established traffic on that NIC
  only, ahead of ufw;
- moves the NIC to firewalld's `trusted` zone if firewalld runs;
- renders `server/dnsmasq.conf.template` into `state/dnsmasq.conf`, then
  starts the `bbb-flash-server` container with host networking.

Nothing is routed or NATed. Boards get no default route and no DNS.

Nothing survives a host reboot: the IP, the firewall openings and the
NetworkManager setting are runtime-only, and the server container has no
restart policy, so dnsmasq doesn't come back on its own either. After a
reboot, run `sudo ./setup.sh start <iface>` again.

`start` and `stop` also hand `state/` and `logs/` back to the user who ran
sudo, since the containers write there as root.

## Stage each build

```sh
./stage.sh ~/projects/yocto-hockey-poky/bitbake-builds/hockey-bbb/build/tmp/deploy/images/beaglebone-yocto
```

This copies the latest `core-image-minimal-beaglebone-yocto.rootfs.wic.gz`
(symlink followed) to `tftproot/bbb-<crc32>.wic.gz`, named by the CRC32 of
the decompressed image. It fills that name, the raw size and the CRC into
`netflash.scr`. It also copies the recovery binaries and `recovery.yaml` to
`tftproot/recovery/`. `mkimage` runs inside the server image, so the host
needs no `u-boot-tools`.

`stage.sh` can run while boards are flashing. Every file is renamed into
place, the image before the script, so nothing is ever served half-copied.
The image the previous `netflash.scr` named is kept, so a board that fetched
the old script just before still finds its image. Older images are removed.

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
3. The station logs `RECOVERED` within about 10 s. Netflash then takes about
   20 s (TFTP of about 25 MB at about 3 MiB/s, then write and verify).
4. At `NETFLASH-OK`, with all four USR LEDs on, **unplug and replug USB** to
   boot the eMMC. The board was strapped for USB boot, so it doesn't reset
   by itself.

**No button: wipe the boot area from Linux.** Use this when you can log in
to the board. Check that `mmcblk1` is the eMMC first.

On BeagleBoard.org Debian (serial console, login `debian`/`temppwd`):

```sh
cat /sys/block/mmcblk1/device/type        # must print MMC
sudo dd if=/dev/zero of=/dev/mmcblk1 bs=1M count=1 conv=fsync && sudo reboot -f
```

On our image, over the flashing LAN (`./setup.sh status` lists the leases).
The ssh command hangs when the board reboots; that's expected.

```sh
ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@192.168.77.1xx \
  'cat /sys/block/mmcblk1/device/type; dd if=/dev/zero of=/dev/mmcblk1 bs=1M count=1 && sync && reboot -f'
```

With no MLO and no partition table, the ROM falls through UART0 and then
USB0, and the running station picks the board up. Netflash sees the
eMMC-first strapping and resets straight into the new image. If anything
fails, the board is still recoverable with S2 + USB.

A board that stalls **before** the recovery U-Boot runs (for example in
SPL) is reset by the ROM watchdog after about 4 minutes, which retries the
whole sequence. A `NETFLASH-FAIL` halt is different: the recovery U-Boot
keeps the watchdog fed, so the board stays halted until you power-cycle it.

A board with a truly blank eMMC behaves like the no-button case: just plug
it in.

### What the board shows

| LEDs / console | Meaning |
|---|---|
| USR0 on, `== netflash <image> <date> ==` | netflash running |
| USR0–3 on, `NETFLASH-OK <image> crc32 <crc>` | written and verified; resets by itself, or asks for a power-cycle (S2 path) |
| USR0 blinking, `NETFLASH-FAIL` | fetch, write or verify failed; the board halts on purpose and the eMMC may be partly written. Power-cycle into recovery (S2 + USB) to retry. |
| `BOOTP broadcast n` repeating | recovery U-Boot gets no DHCP answer: dnsmasq isn't running or the cable is out. It keeps retrying and continues on its own once DHCP is back. |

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
- **The board never gets a lease.** Check `docker logs bbb-flash-server` and
  `./setup.sh status`. The NIC must have 192.168.77.1, and the firewall rules
  must be present (`sudo iptables -S INPUT | grep <iface>`).
- **Clean up after a crash:** `sudo ./setup.sh stop` removes the containers,
  firewall rules and IP. If the host rebooted since `start` (the record in
  `/run` is gone), name the NIC: `sudo ./setup.sh stop <iface>`. The
  station's network namespace disappears with its container.

## Security

The flashed image allows **root SSH with an empty password**, and dnsmasq
answers every DHCP client on the flashing NIC. Whoever controls DHCP/TFTP on
that LAN controls what gets written to a board in recovery. Keep the
flashing LAN physically separate from every other network. `setup.sh`
refuses to run on the NIC that carries the host's default route.
