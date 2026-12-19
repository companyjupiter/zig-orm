"""Local teaching example. Run from repository root after zig build board."""
from http.client import HTTPConnection
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from tempfile import TemporaryDirectory
from threading import Thread
import json
import re
import subprocess
import sys


class Handler(BaseHTTPRequestHandler):
    def handle_item(self):
        match = re.fullmatch(r"/(users|posts)/([1-9][0-9]{0,17})", self.path)
        if not match:
            return self.send_error(404)
        resource, key = match.groups()
        args = [str(Path("zig-out/bin/board").resolve()), self.server.db,
                resource, self.command, key]
        if self.command == "PUT":
            try:
                size = int(self.headers.get("Content-Length", "0"))
                if not 0 < size <= 8192:
                    return self.send_error(413)
                value = json.loads(self.rfile.read(size))["value"]
                if not isinstance(value, str) or not value.strip() or "\0" in value:
                    return self.send_error(400)
                value.encode("utf-8")
                args.append(value)
            except (KeyError, TypeError, ValueError, RecursionError):
                return self.send_error(400)
        result = subprocess.run(args, capture_output=True)
        if result.returncode:
            return self.send_error(404 if b"error: NotFound" in result.stderr else 500)
        body = b"" if self.command == "DELETE" else json.dumps(
            {"id": int(key), "value": result.stdout.decode()}).encode()
        self.send_response(200 if body else 204)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    do_GET = do_PUT = do_DELETE = handle_item


def check(server):
    def call(method, path, status, data=None):
        client = HTTPConnection(*server.server_address, timeout=10)
        try:
            client.request(method, path, data)
            response = client.getresponse()
            body = response.read()
            assert response.status == status, (response.status, body)
            return json.loads(body)["value"] if status == 200 else None
        finally:
            client.close()
    call("GET", "/users/1", 404)
    call("PUT", "/users/1", 400, "{}")
    for path in ("/users/1", "/posts/1"):
        for value in ["Ada", "별'); DELETE FROM users; --"]:
            assert call("PUT", path, 200, json.dumps({"value": value})) == value
            assert call("GET", path, 200) == value
        call("DELETE", path, 204)
        call("GET", path, 404)


if __name__ == "__main__":
    test = "--test" in sys.argv
    with HTTPServer(("127.0.0.1", 0 if test else 8090), Handler) as server:
        if test:
            with TemporaryDirectory() as directory:
                server.db = str(Path(directory) / "board.sqlite")
                thread = Thread(target=server.serve_forever)
                thread.start()
                try:
                    check(server)
                finally:
                    server.shutdown()
                    thread.join()
        else:
            server.db = "zig-out/board.sqlite"
            print("Open http://127.0.0.1:8090/users/1 after creating a user")
            server.serve_forever()
