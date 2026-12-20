"""Check a native RDS IAM login against an independent TLS wire fixture."""
import hashlib
import hmac
import os
import socket
import ssl
import struct
import subprocess
import sys
import tempfile
from pathlib import Path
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


def check(raw, port, access):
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
        "X-Amz-Credential": access + "/" + scope,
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


def login(sock, ctx, port, access):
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
            check(pg_packet(conn), port, access)
            conn.sendall(b"R" + struct.pack("!II", 8, 0) + b"Z" + struct.pack("!I", 5) + b"I")
        elif direct:
            reply = receive(conn, 2)
            assert reply[32:41] == b"fixture\0\xfc"
            size = int.from_bytes(reply[41:43], "little")
            check(reply[43:43 + size], port, access)
            assert reply[43 + size:] == b"fixture\0mysql_clear_password\0"
            send(conn, 3, b"\0\0\0\x02\0\0\0")
        else:
            receive(conn, 2)
            send(conn, 3, b"\xfemysql_clear_password\0")
            check(receive(conn, 4), port, access)
            send(conn, 5, b"\0\0\0\x02\0\0\0")


def cli_fixture(ctx):
    with tempfile.TemporaryDirectory() as tmp, socket.create_server(("127.0.0.1", 0)) as server:
        # A deterministic AWS CLI stand-in. No host credentials or external calls.
        cli = Path(tmp) / "aws"
        cli.write_text("""#!/usr/bin/env python3
import json, sys
from pathlib import Path
if sys.argv[1:5] != ["configure", "export-credentials", "--format", "process"]:
    sys.exit(2)
counter = Path(__file__).with_name("count")
n = int(counter.read_text()) if counter.exists() else 0
if n >= 2:
    sys.exit(1)
counter.write_text(str(n+1))
print(json.dumps(dict(Version=1, AccessKeyId=["FIRST","SECOND"][n],
                      SecretAccessKey="example-secret", SessionToken="/"*2048)))
""")
        cli.chmod(0o700)
        server.settimeout(15)
        port = server.getsockname()[1]
        env = dict(os.environ, PATH=tmp + os.pathsep + os.environ["PATH"], ORM_PORT=str(port), ORM_IAM_FIXTURE="1")
        with subprocess.Popen([sys.argv[1]], env=env) as child:
            try:
                for access in ("FIRST", "SECOND"):
                    sock, _ = server.accept()
                    with sock:
                        sock.settimeout(10)
                        login(sock, ctx, port, access)
                if child.wait(timeout=10):
                    raise RuntimeError("IAM login failed")
            finally:
                if child.poll() is None:
                    child.kill()
        print("IAM TLS signature verified")


def issue(sts, ctx, access):
    sock, _ = sts.accept()
    sock.settimeout(12)
    with ctx.wrap_socket(sock, server_side=True) as conn:
        from http.client import parse_headers
        with conn.makefile("rb") as stream:
            assert stream.readline() == b"POST / HTTP/1.1\r\n"
            headers = parse_headers(stream)
            body = stream.read(int(headers["content-length"]))
        fields = dict(parse_qsl(body.decode(), strict_parsing=True))
        assert fields["Version"] == "2011-06-15"
        assert fields["DurationSeconds"] == "3600"
        assert headers["Host"] == f"127.0.0.1:{sts.getsockname()[1]}"
        names = "content-type;host;x-amz-date"
        if access == "FIRST":
            assert fields["Action"] == "GetSessionToken"
        else:
            assert fields["Action"] == "AssumeRole"
            assert fields["RoleArn"] == "arn:aws:iam::123456789012:role/fixture"
            assert headers["X-Amz-Security-Token"] == "temporary/+="
            names += ";x-amz-security-token"
        stamp = headers["X-Amz-Date"]
        scope = f"{stamp[:8]}/us-east-1/sts/aws4_request"
        lines = "".join(f"{k}:{headers[k]}\n" for k in names.split(";"))
        canonical = f"POST\n/\n\n{lines}\n{names}\n{hashlib.sha256(body).hexdigest()}"
        message = f"AWS4-HMAC-SHA256\n{stamp}\n{scope}\n{hashlib.sha256(canonical.encode()).hexdigest()}"
        key = b"AWS4example-secret"
        for part in scope.split("/"):
            key = hmac.digest(key, part.encode(), "sha256")
        sig = hmac.digest(key, message.encode(), "sha256").hex()
        assert headers["Authorization"] == (
            f"AWS4-HMAC-SHA256 Credential=BOOTSTRAP/{scope}, SignedHeaders={names}, Signature={sig}")
        status = "200 OK" if access else "403 Forbidden"
        response = (f"<Credentials><AccessKeyId>{access}</AccessKeyId>"
                    "<SecretAccessKey>example-secret</SecretAccessKey>"
                    f"<SessionToken>{'/' * 2048}</SessionToken>"
                    "<Expiration>2099-01-01T00:00:00Z</Expiration></Credentials>").encode() if access else b""
        conn.sendall(f"HTTP/1.1 {status}\r\nContent-Length: {len(response)}\r\nConnection: close\r\n\r\n".encode() + response)


def native(ctx):
    with socket.create_server(("127.0.0.1", 0)) as db, socket.create_server(("127.0.0.1", 0)) as sts:
        db.settimeout(15)
        sts.settimeout(15)
        port = db.getsockname()[1]
        env = dict(os.environ, PATH="/nonexistent", ORM_PORT=str(port), ORM_IAM_FIXTURE="1",
                   ORM_STS_PORT=str(sts.getsockname()[1]), AWS_SHARED_CREDENTIALS_FILE="/dev/null")
        with subprocess.Popen([sys.argv[1]], env=env) as child:
            try:
                for access in ("FIRST", "SECOND"):
                    issue(sts, ctx, access)
                    sock, _ = db.accept()
                    with sock:
                        sock.settimeout(10)
                        login(sock, ctx, port, access)
                issue(sts, ctx, None)
                if child.wait(timeout=10):
                    raise RuntimeError("native STS refresh failed")
            finally:
                if child.poll() is None:
                    child.kill()
        print("Native STS and RDS signatures verified")


if __name__ == "__main__":
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(sys.argv[2], sys.argv[3])
    if os.getenv("ORM_TLS12"):
        ctx.maximum_version = ssl.TLSVersion.TLSv1_2
    cli_fixture(ctx)
    native(ctx)
