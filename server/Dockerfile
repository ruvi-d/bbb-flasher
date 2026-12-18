# DHCP + TFTP server for the flashing LAN, and the toolbox stage.sh runs in
# (mkimage/dumpimage, python3 for the image conversion and CRCs, zstd for
# .zst images), so the host needs none of them.
FROM alpine:3.20

RUN apk add --no-cache dnsmasq tcpdump u-boot-tools python3 zstd

# The config is bind-mounted by docker-compose.yml (rendered by setup.sh).
# -k: stay in the foreground under Docker; log to stdout.
ENTRYPOINT ["dnsmasq", "-k", "--log-facility=-", "--conf-file=/etc/dnsmasq.conf"]
