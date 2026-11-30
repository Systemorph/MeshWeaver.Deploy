"""The e2e test's receiver: an HTTPS server on a member of the private network that records every request it
gets (method, path, headers in order, body) as one JSON line. A POST (a queued webhook delivery) is answered 503
the FIRST time (so the gate's retry over the network is exercised) and 202 after that; a GET (a proxied call) is
answered 200 with a JSON body, a Server banner and a Set-Cookie the gate must drop; a PUT 201 with the SHA-256 of
the body it received.

    python3 echo_server.py <cert> <key> <record file>
"""

import base64
import hashlib
import json
import ssl
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

cert, key, record = sys.argv[1:4]
seen = {"n": 0}


class Echo(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    server_version = "receiver-banner/1.0"

    def _record(self, answered):
        body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        with open(record, "a") as f:
            f.write(json.dumps({"method": self.command, "path": self.path, "headers": [[k, v] for k, v in self.headers.items()],
                                "body": base64.b64encode(body).decode(), "answered": answered}) + "\n")
        return body

    def do_POST(self):
        seen["n"] += 1
        self._record(503 if seen["n"] == 1 else 202)
        self.send_response(503 if seen["n"] == 1 else 202)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def do_GET(self):
        self._record(200)
        out = b'{"version":"e2e"}'
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Set-Cookie", "session=must-not-travel")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

    def do_PUT(self):
        body = self._record(201)
        out = hashlib.sha256(body).hexdigest().encode()
        self.send_response(201)
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)


srv = ThreadingHTTPServer(("0.0.0.0", 443), Echo)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(cert, key)
srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
srv.serve_forever()
