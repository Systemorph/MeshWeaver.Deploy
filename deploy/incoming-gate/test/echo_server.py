"""The e2e test's receiver: an HTTPS server on a member of the private network that records every request it
gets (path, headers in order, body) as one JSON line, and answers 503 to the FIRST one (so the gate's retry
over the network is exercised) and 202 after that.

    python3 echo_server.py <cert> <key> <record file>
"""

import base64
import json
import ssl
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

cert, key, record = sys.argv[1:4]
seen = {"n": 0}


class Echo(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        seen["n"] += 1
        with open(record, "a") as f:
            f.write(json.dumps({"path": self.path, "headers": [[k, v] for k, v in self.headers.items()],
                                "body": base64.b64encode(body).decode(), "answered": 503 if seen["n"] == 1 else 202}) + "\n")
        self.send_response(503 if seen["n"] == 1 else 202)
        self.send_header("Content-Length", "0")
        self.end_headers()


srv = ThreadingHTTPServer(("0.0.0.0", 443), Echo)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(cert, key)
srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
srv.serve_forever()
