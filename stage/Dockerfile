# The tools stage-inner.sh needs (mkimage/dumpimage, python3 and zstd), so that
# the host needs none of them. Built and run by stage.sh, which mounts the
# scripts: they aren't in the image.
FROM alpine:3.25

RUN apk add --no-cache u-boot-tools python3 zstd
