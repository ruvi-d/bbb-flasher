# Troubleshooting

Start with `./setup.sh status`, which shows the containers, the DHCP leases and
the last ten results. The board's serial console (J1, 115200 8N1) has the most
detail.

## The USB station

Its log is `docker logs bbb-flasher-usb-station`, also in `run/logs/usb-station.log`.
snagrecover's own log is `run/logs/snagrecover.log`, written when each run ends. Both
name the board's USB port, such as `7-1.4.4`; `lsusb -t` shows where that is.

- **No `ROM gadget appeared` line.** The board isn't in USB boot mode: S2 wasn't
  held at power-on, or the eMMC still boots. Look at the serial console, and check
  `lsusb` for `0451:6141`.
- **`WARNING: board is already in SPL`.** The station was started while the board was
  half-way through recovery, and can only start from the ROM. Power-cycle the board
  with S2.
- **`the board's ROM never asked for the SPL, trying again`.** The board is in USB boot
  mode but sent no request for 30 s. If the message repeats, power-cycle the board with
  S2, and try another cable or port.
- **Boards reset or drop off when several are connected.** The USB powers them: use a
  powered hub.
- **`FAILED: SPL delivered, but it never asked for U-Boot over USB`.** Retry with S2.
  - If it happens only with several boards, another board blocked the USB hub: look for
    `device descriptor read/64, error -110` in `journalctl -k`. Don't boot finished
    boards while others are in recovery. If the errors are on the port of a board that
    was just `RECOVERED`, the recovery U-Boot is too old: rebuild it with
    `bitbake bbb-recovery` and run `stage.sh` again.
  - If it always happens, the recovery SPL tried to boot over the RJ45 port instead of
    USB. It got `netflash.scr` from dnsmasq and halted with `Error: -22 … Unsupported
    Boot Device`. Build the recovery U-Boot
    [without SPL Ethernet](how-it-works.md#the-recovery-u-boot).
- **`ERROR: could not set up network namespace`.** The station keeps trying. If the
  message repeats, read the lines just before it in `docker logs`.

## The board

- **`BOOTP broadcast n` repeats, or the board never gets a lease.** Check the
  Ethernet cable and `docker logs bbb-flasher-dhcp-tftp`. In `./setup.sh status`, the
  NIC must have 192.168.77.1. The firewall rules must be present:
  `sudo iptables -S INPUT | grep <iface>`. The board keeps retrying, and continues
  once DHCP is back.
- **`NETFLASH-FAIL … could not fetch or boot the flasher`.** The recovery U-Boot
  couldn't download `flasher/*`, or `bootz` failed: see the lines before it. Run
  `stage.sh` again with the flasher directory.
- **`netflash: fetching http://… failed, retrying`, then `NETFLASH-FAIL`.** The
  flasher booted but can't get its flash script. Check that `bbb-flasher-http` runs,
  and that the firewall rule for TCP 8080 is present. If you changed
  `BBB_HTTP_PORT`, run `stage.sh` again and then `sudo ./setup.sh restart`. This
  also happens if you ran `stage.sh` while the board was starting up: retry it.
- **`this flasher has no bmaptool` (or `blkdiscard`, or `conv=fsync`).** The flasher
  is too old. Rebuild it with `bitbake bbb-recovery` and run `stage.sh` again.
- **`this eMMC can't zero blocks with TRIM`.** The board's
  `/sys/block/mmcblkN/queue/write_zeroes_max_bytes` is 0. This tool can't flash it.
- **`no eMMC found`.** The flasher kernel saw no `mmcblk` of type `MMC`. Look for
  `mmcblk` lines in the kernel log on the console.
- **The LEDs don't show the result.** The flasher kernel lacks LED support, which
  `flasher.cfg` in `meta-hockey` builds in. The result is still on the console and in
  `run/logs/flash-reports.log`.

After a `NETFLASH-FAIL`, the board stays halted until you power-cycle it. Retry with
S2. If the failure came after writing began, the board normally goes to USB boot
without S2 too, because the script clears the eMMC's boot area. The message says if
it couldn't.

A board that stalls before the recovery U-Boot runs is reset by the ROM watchdog after
about 4 minutes, and tries again.

## The host

- **Cleaning up after a crash.** `sudo ./setup.sh stop` removes the containers, the
  firewall rules and the IP. If the host has rebooted since `start`, name the NIC:
  `sudo ./setup.sh stop <iface>`.
- **`start` ends with `ERROR: the … container isn't running`.** The container's last
  output is printed below it. A common cause is that another program uses its port:
  UDP 67 or 69 for `dhcp-tftp`, TCP 8080 for `http` (`sudo ss -lnptu` shows which).
  Fix it, then run `sudo ./setup.sh restart`.
- **You deleted `run/tftproot/`.** The containers still have the old directory
  mounted. Run `stage.sh`, then `sudo ./setup.sh restart`.
- **`.stage exists`.** Another `stage.sh` is running, or one was killed. If none is
  running, remove the directory that the message names.
