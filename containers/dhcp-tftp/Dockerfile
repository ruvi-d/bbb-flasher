# DHCP + TFTP server for the flashing LAN.
FROM alpine:3.25

RUN apk add --no-cache dnsmasq

# The config is bind-mounted by docker-compose.yml (rendered by setup.sh).
# -k: stay in the foreground under Docker; log to stdout.
ENTRYPOINT ["dnsmasq", "-k", "--log-facility=-", "--conf-file=/etc/dnsmasq.conf"]
