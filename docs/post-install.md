# Post-install scripts

Some setup can't be in the image because it differs per board, such as SSH host
keys. A post-install script does it at flash time. It is written for one image,
whose partition layout it knows, so keep it with that image and not in this repo.

Pass it to `stage.sh` as the fourth argument. The OTA build (`bbb-ota` in
[yocto-hockey-poky](https://github.com/ruvi-d/yocto-hockey-poky)) deploys one next
to its image, which generates the board's SSH host key on the data partition:

```sh
D=~/projects/yocto-hockey-poky/bitbake-builds/hockey-bbb-ota/build/tmp/deploy/images/beaglebone-yocto
./stage.sh $D/bbb-recovery/recovery $D/bbb-recovery/flasher \
    $D/hockey-ota-image-beaglebone-yocto.rootfs.wic.zst \
    $D/hockey-ota-image-beaglebone-yocto.rootfs.post-install.sh
```

Run `stage.sh` again after changing the script. The board checks its MD5, so it
refuses a copy edited in `run/tftproot/`.

## Writing one

- The script runs last, once the image is written and verified and the eMMC boot
  partitions are cleared.
- It runs as root in the flasher's busybox `sh`, with no input. Its output goes to
  the console. See [the flasher's limits](how-it-works.md#changing-how-boards-are-flashed).
- `BBBFLASH_EMMC` is the eMMC, for example `/dev/mmcblk1`. The new image's
  partitions are `${BBBFLASH_EMMC}p1` and so on. The flasher kernel mounts ext4
  and vfat.
- To use the image's own programs, mount its root filesystem and `chroot` into it,
  instead of adding them to the flasher.
- Whatever it leaves mounted is unmounted for it.
- There is no time limit: a script that hangs leaves the board waiting.

## If it fails

Exit status 0 is success. Anything else ends in `NETFLASH-FAIL`, and the eMMC's
boot area is cleared, as for a failed verify. A script whose work is optional
should end with `exit 0`.

The board fetches and checks the script before it writes anything. If it is
missing or damaged, the flash fails and the eMMC is left as it was.
