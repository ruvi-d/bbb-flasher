#!/usr/bin/env python3
"""HTTP side of the flashing LAN, for the flasher that netflash.scr boots.

Usage: httpd.py <root> <report-log>

GET  /<file>   files under <root> (the TFTP root): flash-<crc>.sh and the
               bbb-<crc>.img.zst it streams. No directory listings.
POST /report   one form-encoded result from a board (result, mac, image,
               crc, seconds, emmc, msg), appended to <report-log> as one line
               and printed to stdout (docker logs bbb-flasher-http).

Listens on BBB_HOST_IP:BBB_HTTP_PORT only, so it is reachable from the
flashing LAN and not from the host's other networks. If the address isn't
up yet it waits for it. The report log is chowned to BBB_UID:BBB_GID.
Run by the "http" service in docker-compose.yml, started by setup.sh.
"""
import datetime
import errno
import functools
import http.server
import os
import re
import sys
import threading
import time
import urllib.parse

FIELDS = ("result", "mac", "image", "crc", "seconds", "emmc", "msg")
MAX_BODY = 4096
_lock = threading.Lock()


def clean(v, limit=200):
    """One printable token: no spaces, quotes or control characters."""
    return re.sub(r"[^A-Za-z0-9._:/+-]", "_", v)[:limit] or "-"


class Handler(http.server.SimpleHTTPRequestHandler):
    server_version = "bbb-httpd"
    report_log = None

    def list_directory(self, path):
        self.send_error(404, "No directory listings")
        return None

    def do_POST(self):
        if self.path != "/report":
            self.send_error(404)
            return
        try:
            n = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            n = -1
        if not 0 <= n <= MAX_BODY:
            self.send_error(400, "Bad length")
            return
        body = self.rfile.read(n).decode("ascii", "replace")
        q = urllib.parse.parse_qs(body, keep_blank_values=True)
        f = {k: (q.get(k) or [""])[0] for k in FIELDS}
        stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        # msg is free text: keep spaces and plain punctuation, in quotes.
        msg = re.sub(r"[^A-Za-z0-9 ._:/(),+-]", "_", f["msg"])[:300]
        line = '%s %s %s mac=%s image=%s crc=%s seconds=%s emmc_mib=%s msg="%s"' % (
            stamp, self.client_address[0], clean(f["result"]).upper(), clean(f["mac"]),
            clean(f["image"]), clean(f["crc"]), clean(f["seconds"]), clean(f["emmc"]), msg)
        with _lock:
            new = not os.path.exists(self.report_log)
            with open(self.report_log, "a") as log:
                log.write(line + "\n")
            if new:
                own(self.report_log)
        print("REPORT " + line, flush=True)
        self.send_response(204)
        self.end_headers()


def own(path):
    try:
        os.chown(path, int(os.environ.get("BBB_UID", "0")), int(os.environ.get("BBB_GID", "0")))
    except (OSError, ValueError):
        pass


def main():
    if len(sys.argv) != 3:
        print(__doc__.strip().splitlines()[2], file=sys.stderr)
        return 2
    root, Handler.report_log = sys.argv[1:]
    host = os.environ["BBB_HOST_IP"]
    port = int(os.environ["BBB_HTTP_PORT"])
    handler = functools.partial(Handler, directory=root)
    waited = False
    while True:
        try:
            srv = http.server.ThreadingHTTPServer((host, port), handler)
            break
        except OSError as e:
            if e.errno != errno.EADDRNOTAVAIL:
                raise
            if not waited:
                print("waiting for %s to be configured on the flashing NIC" % host, flush=True)
                waited = True
            time.sleep(2)
    print("serving %s on http://%s:%d/, reports to %s" % (root, host, port, Handler.report_log),
          flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    sys.exit(main())
