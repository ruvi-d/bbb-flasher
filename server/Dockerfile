# DHCP + TFTP server for the flashing LAN, the HTTP server the flasher
# streams images from (httpd.py, the "http" service), and the toolbox
# stage.sh runs in (mkimage/dumpimage, python3 for the image digests, zstd
# to recompress images), so the host needs none of them.
FROM alpine:3.20

RUN apk add --no-cache dnsmasq tcpdump u-boot-tools python3 zstd

COPY httpd.py /usr/local/bin/bbb-httpd.py

# The config is bind-mounted by docker-compose.yml (rendered by setup.sh).
# -k: stay in the foreground under Docker; log to stdout.
ENTRYPOINT ["dnsmasq", "-k", "--log-facility=-", "--conf-file=/etc/dnsmasq.conf"]
