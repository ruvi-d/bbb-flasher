# DHCP + TFTP server for the flashing LAN, and the toolbox stage.sh runs in
# (mkimage/dumpimage, python3 for the CRC), so the host needs neither.
FROM alpine:3.20

RUN apk add --no-cache dnsmasq tcpdump u-boot-tools python3

# The config is bind-mounted by docker-compose.yml (rendered by setup.sh).
# -k: stay in the foreground under Docker; log to stdout.
ENTRYPOINT ["dnsmasq", "-k", "--log-facility=-", "--conf-file=/etc/dnsmasq.conf"]
