"""Check a native RDS IAM login against an independent TLS wire fixture."""
import hashlib
import hmac
import os
import socket
import ssl
import struct
import subprocess
import sys
from datetime import datetime, timezone
from urllib.parse import parse_qsl, quote, urlencode


def read(conn, n):
    out = bytearray()
    while len(out) < n:
        part = conn.recv(n - len(out))
        if not part:
            raise EOFError
        out.extend(part)
    return bytes(out)


def check(raw, port):
    assert raw.endswith(b"\0")
    host, query = raw[:-1].decode().split("/?")
    assert host == f"localhost:{port}"
    fields = dict(parse_qsl(query, strict_parsing=True))
    stamp = fields["X-Amz-Date"]
    now = datetime.now(timezone.utc)
    dt = datetime.strptime(stamp, "%Y%m%dT%H%M%SZ").replace(tzinfo=timezone.utc)
    assert abs((now - dt).total_seconds()) < 120
    scope = f"{stamp[:8]}/us-east-1/rds-db/aws4_request"
    signature = fields.pop("X-Amz-Signature")
    assert fields == {
        "Action": "connect", "DBUser": "fixture", "X-Amz-Date": stamp,
        "X-Amz-Algorithm": "AWS4-HMAC-SHA256", "X-Amz-Expires": "900",
        "X-Amz-Credential": "EXAMPLEONLY/" + scope,
        "X-Amz-SignedHeaders": "host", "X-Amz-Security-Token": "/" * 2048,
    }
    canonical = urlencode(sorted(fields.items()), quote_via=quote)
    request = f"GET\n/\n{canonical}\nhost:{host}\n\nhost\n{hashlib.sha256(b'').hexdigest()}"
    message = f"AWS4-HMAC-SHA256\n{stamp}\n{scope}\n{hashlib.sha256(request.encode()).hexdigest()}"
    key = b"AWS4example-secret"
    for part in scope.split("/"):
        key = hmac.digest(key, part.encode(), "sha256")
    assert hmac.compare_digest(hmac.digest(key, message.encode(), "sha256").hex(), signature)


def pg_packet(conn):
    return read(conn, int.from_bytes(read(conn, 4), "big") - 4)


def send(conn, seq, body):
    conn.sendall(len(body).to_bytes(3, "little") + bytes([seq]) + body)


def receive(conn, seq):
    header = read(conn, 4)
    assert header[3] == seq
    return read(conn, int.from_bytes(header[:3], "little"))


def login(sock, ctx, port):
    pg = os.environ["ORM_ENGINE"] == "postgres"
    direct = os.environ["ORM_ENGINE"] == "mariadb"
    if pg:
        assert pg_packet(sock) == struct.pack("!I", 80877103)
        sock.sendall(b"S")
    else:
        send(sock, 0, b"\x0a8.4.5\0" + struct.pack("<I", 1) + b"12345678\0" +
             struct.pack("<HBHHB", 0x8a09, 45, 2, 0x28, 21) + bytes(10) +
             b"123456789abc\0" + (b"mysql_clear_password\0" if direct else b"mysql_native_password\0"))
        assert len(receive(sock, 1)) == 32
    with ctx.wrap_socket(sock, server_side=True) as conn:
        if pg:
            pg_packet(conn)
            conn.sendall(b"R" + struct.pack("!II", 8, 3))
            assert read(conn, 1) == b"p"
            check(pg_packet(conn), port)
            conn.sendall(b"R" + struct.pack("!II", 8, 0) + b"Z" + struct.pack("!I", 5) + b"I")
        elif direct:
            reply = receive(conn, 2)
            assert reply[32:41] == b"fixture\0\xfc"
            size = int.from_bytes(reply[41:43], "little")
            check(reply[43:43 + size], port)
            assert reply[43 + size:] == b"fixture\0mysql_clear_password\0"
            send(conn, 3, b"\0\0\0\x02\0\0\0")
        else:
            receive(conn, 2)
            send(conn, 3, b"\xfemysql_clear_password\0")
            check(receive(conn, 4), port)
            send(conn, 5, b"\0\0\0\x02\0\0\0")


if __name__ == "__main__":
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(sys.argv[2], sys.argv[3])
    if os.getenv("ORM_TLS12"):
        ctx.maximum_version = ssl.TLSVersion.TLSv1_2
    with socket.create_server(("127.0.0.1", 0)) as server:
        server.settimeout(15)
        port = server.getsockname()[1]
        env = dict(os.environ, ORM_PORT=str(port), ORM_IAM_FIXTURE="1")
        with subprocess.Popen([sys.argv[1]], env=env) as child:
            try:
                sock, _ = server.accept()
                with sock:
                    sock.settimeout(10)
                    login(sock, ctx, port)
                if child.wait(timeout=10):
                    raise RuntimeError("IAM login failed")
            finally:
                if child.poll() is None:
                    child.kill()
        print("IAM TLS signature verified")
