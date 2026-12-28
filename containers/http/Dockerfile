# HTTP server for the flashing LAN: the flasher streams images from it and
# posts its results to it. httpd.py needs only the Python standard library.
FROM alpine:3.25

RUN apk add --no-cache python3

COPY httpd.py /usr/local/bin/bbb-httpd.py

# The root and the log directory are bind-mounted by docker-compose.yml.
ENTRYPOINT ["python3", "-I", "/usr/local/bin/bbb-httpd.py", "/srv/bbb-flash", "/logs/flash-reports.log"]
