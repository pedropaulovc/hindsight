"""Stands in for cloud.stencil.so and api.typesafe.ai, told apart by Host.

The request's state says how each one behaves: {"stencil": 429, "typesafe": 200}.
A status is answered with an echo of what arrived; "hang" never answers and
"drop" closes the connection.
"""

import json
import ssl
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PROVIDERS = {"cloud.stencil.so": "stencil", "api.typesafe.ai": "typesafe"}


class Provider(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        provider = PROVIDERS[self.headers["Host"]]
        behaviour = body["state"][provider]
        if behaviour == "hang":
            time.sleep(60)
            return
        if behaviour == "drop":
            self.close_connection = True
            return
        payload = json.dumps(
            {
                "provider": provider,
                "path": self.path,
                "authorization": self.headers["Authorization"],
                "user_agent": self.headers["User-Agent"],
                "connection": self.headers["Connection"],
                "http_version": self.request_version,
                "trace_headers": [h for h in ("traceparent", "tracestate", "baggage") if h in self.headers],
                "body": body,
            }
        ).encode()
        self.send_response(behaviour)
        self.send_header("Content-Type", "application/json")
        if behaviour == 429:
            self.send_header("Retry-After", {"stencil": "214", "typesafe": "7"}[provider])
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def log_message(self, *_):
        pass


context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain("/certs/server.crt", "/certs/server.key")
server = ThreadingHTTPServer(("0.0.0.0", 443), Provider)
server.socket = context.wrap_socket(server.socket, server_side=True)
server.serve_forever()
