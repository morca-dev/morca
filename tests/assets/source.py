"""An HTTP source for tests/assets.sh: /model.bin redirects to the file, as
Hugging Face does; every request is a line of the log. Usage: source.py LOG"""

import http.server
import sys

BODY = bytes(range(256)) * 40_000  # 10 MB: over S3's multipart threshold


class Source(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        with open(sys.argv[1], "a") as f:
            f.write(self.path + "\n")
        if self.path == "/model.bin?sig=hush":
            self.send_response(302)
            self.send_header("Location", "/cdn/model.bin")
            self.send_header("Content-Length", "0")
            self.end_headers()
        elif self.path == "/cdn/model.bin":
            self.send_response(200)
            self.send_header("Content-Length", str(len(BODY)))
            self.end_headers()
            self.wfile.write(BODY)
        else:
            self.send_error(404)

    def log_message(self, *args):
        pass


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Source)
print(server.server_address[1], flush=True)
server.serve_forever()
