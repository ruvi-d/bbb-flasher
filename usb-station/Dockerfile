# snagrecover USB station for AM335x (BeagleBone Black) first stage.
# snagboot comes from PyPI, pinned by SNAGBOOT_VERSION (bbb-flasher.conf,
# passed in as a build arg by docker-compose.yml).
FROM python:3.12-slim

ARG SNAGBOOT_VERSION=3.1.0

RUN apt-get update \
 && apt-get install -y --no-install-recommends iproute2 iptables libusb-1.0-0 \
 && rm -rf /var/lib/apt/lists/*

# pylibfdt (a snagboot dependency) has no wheel for every Python: build it,
# then drop the compiler.
RUN apt-get update \
 && apt-get install -y --no-install-recommends gcc libc6-dev \
 && pip install --no-cache-dir "snagboot==${SNAGBOOT_VERSION}" \
 && apt-get purge -y --auto-remove gcc libc6-dev \
 && rm -rf /var/lib/apt/lists/* \
 && snagrecover --version

COPY station.sh /usr/local/bin/station.sh
ENTRYPOINT ["/usr/local/bin/station.sh"]
