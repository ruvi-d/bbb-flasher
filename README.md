# bbb-flasher

Flashes a disk image onto the eMMC of BeagleBone Black boards over USB and
Ethernet, with no SD card. You stage an image on a Linux host once, then plug in
boards, several at once if you like.

> [!WARNING]
> Use a dedicated NIC and switch with nothing but BeagleBones on them. The host
> answers every DHCP request on that network, any board in USB boot mode is
> erased without asking, and our images allow root SSH with an empty password.

The switch and USB hub are a programming station: a board is flashed there,
unplugged, and taken elsewhere to be used. **Don't power a flashed board on again
at the station.** As it boots from its eMMC, it can block the USB hub and make other
boards fail (see [The USB station](docs/how-it-works.md#the-usb-station)).

## Quick start

You need a Linux host with Docker (see [Prerequisites](#prerequisites)), and
three things from a Yocto build: the image, a recovery U-Boot and a flasher.
In [yocto-hockey-poky](https://github.com/ruvi-d/yocto-hockey-poky),
`bitbake bbb-recovery` builds the last two.

**1. Stage the image**, with the recovery and flasher directories:

```sh
D=~/projects/yocto-hockey-poky/bitbake-builds/hockey-bbb/build/tmp/deploy/images/beaglebone-yocto
./stage.sh $D/bbb-recovery/recovery $D/bbb-recovery/flasher \
    $D/core-image-minimal-beaglebone-yocto.rootfs.wic.zst
```

**2. Start the servers** on the NIC of the flashing network. The first start
builds the containers, which takes a while.

```sh
ip -br link                     # find the NIC, for example enp9s0u1u4u4
sudo ./setup.sh start <iface>
docker logs -f bbb-flasher-usb-station
```

**3. Flash a board.** Connect its Ethernet to the flashing switch. Hold **S2**
(the button near the SD slot), plug its mini-USB into the host, and release S2
after a second. The station logs `RECOVERED` within about 10 s.

**4. Wait for all four USR LEDs to stay on**, about 2 minutes. Then unplug the
board and take it away: it boots the new image the next time it gets power. You
don't have to wait for one board to finish before starting the next.

If USR0 blinks instead, the flash failed: `./setup.sh status` shows why.

**5. Stop** when you're done. This also undoes the network and firewall changes.

```sh
sudo ./setup.sh stop
```

## Prerequisites

- Linux with Docker and the Compose v2 plugin, and your user in the `docker`
  group.
- `iproute2` and `iptables`. `setup.sh` opens the firewall for iptables, ufw and
  firewalld. If you wrote your own nftables rules, allow UDP 67 and 69 and TCP
  8080 on the flashing NIC yourself.
- A dedicated NIC and switch for the flashing network.
- Internet access the first time, to build the containers.
- For each board, an Ethernet cable to the switch and a mini-USB cable to the
  host. The USB also powers the board, so use a powered hub for several boards.
- Optional: a 3.3 V USB-serial cable on J1 (115200 8N1), to watch the console.

## Stage an image

```sh
./stage.sh <recovery-dir> <flasher-dir> <image> [post-install]
```

| Argument | What it is |
|---|---|
| `<recovery-dir>` | Holds `u-boot-spl.bin` and `u-boot.img` |
| `<flasher-dir>` | Holds `zImage`, `am335x-boneblack.dtb` and `initramfs.cpio.zst` |
| `<image>` | A whole-disk image, compressed with zstd: the `.wic.zst` that Yocto deploys |
| `[post-install]` | Optional script that the board runs after flashing: see [Post-install scripts](docs/post-install.md) |

The recovery and flasher directories don't depend on the image.

The image must:
- **fit on the eMMC** when decompressed: about 3.5 GiB on a 4 GB board, half that
  on the 2 GB rev B;
- **have its bmap next to it**, which lists the blocks that hold data. Yocto
  deploys it as `.wic.bmap`. For any other image, make it before compressing:

  ```sh
  bmaptool create -o disk.img.bmap disk.img
  zstd disk.img
  ```

To switch images, run `stage.sh` again. `setup.sh` needs no restart. It's best to
do this when no board is flashing: one that is still starting up may fail and need
another try.

## Flash boards

You can connect any number of boards at once, in any order. They all get the image
that is staged. The station's log names each board by the USB port it is on, such as
`7-1.4.4`. After `RECOVERED`, a board carries on over Ethernet, but leave its USB
connected: it is the board's power.

### With the S2 button

This works for any board, whatever is on its eMMC. Follow steps 3 and 4 of the
[quick start](#quick-start). A board with a blank eMMC doesn't need S2: just plug
it in.

### Without the button

If you can log in to the board, erase the start of its eMMC and reboot. It then
falls back to USB boot.

These commands stop the current install from booting. Check that the first line
prints `MMC`; if it prints `SD`, `mmcblk1` is an SD card and not the eMMC.

```sh
cat /sys/block/mmcblk1/device/type
```

On BeagleBoard.org Debian (login `debian`/`temppwd`):

```sh
sudo dd if=/dev/zero of=/dev/mmcblk1 bs=1M count=1 conv=fsync && sudo reboot -f
```

On our Yocto images, as root:

```sh
dd if=/dev/zero of=/dev/mmcblk1 bs=1M count=1 && sync && reboot -f
```

For SSH over the flashing network, `./setup.sh status` lists the boards'
addresses. The session hangs when the board reboots; that's expected.

### What the board shows

| LEDs | Console | Meaning |
|---|---|---|
| USR0 on | `netflash: …` | Flashing. Don't unplug it. |
| USR0–3 on | `NETFLASH-OK` | Done and verified. Unplug the board and take it away. One started without S2 resets into the new image instead. |
| USR0 blinking | `NETFLASH-FAIL` | Failed. The line before it says why. Retry with S2. |

If a board loses power while flashing, it may boot a half-written image. Flash it
again with S2.

For anything else, see [Troubleshooting](docs/troubleshooting.md).

## Check on it

```sh
./setup.sh status                        # network, containers, last ten results
docker logs -f bbb-flasher-usb-station   # boards recovered over USB
docker logs -f bbb-flasher-dhcp-tftp     # DHCP and TFTP
docker logs -f bbb-flasher-http          # downloads and results
```

`run/logs/flash-reports.log` gets a line for each result, with the board's MAC
address.

After a host reboot, run `sudo ./setup.sh start <iface>` again: nothing that
`setup.sh` sets up survives one.

## Why not snagfactory?

The first stage uses snagrecover, from [snagboot](https://github.com/bootlin/snagboot).
Snagboot also has snagfactory, which recovers and flashes several boards at once, but
as of version 3.1.0 it can't recover a BeagleBone Black:

- Its recovery step fails right away on the AM335x. snagrecover's AM335x code needs
  options that snagfactory doesn't pass.
- Fixing that would not be enough for several boards. The AM335x ROM loads its
  bootloader over a USB *network* link, and snagrecover uses the same IP addresses and
  ports for every board. Snagfactory runs all boards in one network namespace, where
  they would clash.

So the USB station here runs snagrecover itself, once per board, each in a network
namespace of its own. That needs no changes to snagboot. See
[The USB station](docs/how-it-works.md#the-usb-station) for how it works.

Snagfactory also writes the image over USB, with fastboot. Here, USB only starts the
board, and Linux on the board does the rest over Ethernet. That is what allows writing
only the blocks that hold data, verifying them on the board, and running post-install
scripts: see [Why USB, then Ethernet](docs/how-it-works.md#why-usb-then-ethernet).

## What's here

| Path | What it is |
|---|---|
| `setup.sh` | Sets up the flashing network, and starts and stops the containers (needs sudo) |
| `stage.sh` | Prepares an image for flashing |
| `bbb-flasher.conf` | Settings: addresses, HTTP port, directory to serve, snagboot version |
| `stage/` | What `stage.sh` uses, including `flash.sh.in`, the script that flashes the board |
| `containers/` | The DHCP/TFTP, HTTP and USB station containers |
| `run/` | Generated: staged files, state and logs |

More documentation:
- [How it works](docs/how-it-works.md): the boot sequence, what gets written and
  verified, and how to change it
- [Post-install scripts](docs/post-install.md): per-board setup, such as SSH host
  keys
- [Troubleshooting](docs/troubleshooting.md)
