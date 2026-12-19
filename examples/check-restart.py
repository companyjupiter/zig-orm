"""Only controls the disposable loopback container created by this test."""
import os
import secrets
import select
import socket
import subprocess
import time


def docker(*args):
    return subprocess.check_output(["docker", *args], text=True, timeout=120).strip()


def ready():
    for _ in range(90):
        try:
            docker("exec", cid, "pg_isready", "-h", "127.0.0.1", "-U", "postgres")
            return
        except subprocess.CalledProcessError:
            time.sleep(1)
    raise TimeoutError("Postgres startup")


with socket.socket() as sock:
    sock.bind(("127.0.0.1", 0))
    port = str(sock.getsockname()[1])
password = secrets.token_hex(24)
cid = docker("run", "-d", "-p", f"127.0.0.1:{port}:5432",
             "-e", f"POSTGRES_PASSWORD={password}", "postgres:17.5-alpine")
try:
    ready()
    docker("exec", cid, "psql", "-U", "postgres", "-v", "ON_ERROR_STOP=1", "-c",
           "CREATE TABLE restart_items(id bigint primary key,value bigint not null);"
           "INSERT INTO restart_items SELECT i,i*2 FROM generate_series(1,1000000) i;")
    with subprocess.Popen(["./zig-out/bin/pg-restart"], stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, env=dict(os.environ, PGPORT=port,
                          PGPASSWORD=password, PGSSLMODE="disable")) as p:
        try:
            for token in (b"D", b"U"):
                if not select.select([p.stdout], [], [], 30)[0] or p.stdout.readline() != token + b"\n":
                    raise RuntimeError("probe not ready")
                if token == b"D":
                    docker("stop", "-t", "10", cid)
                else:
                    docker("start", cid)
                    ready()
                p.stdin.write(token)
                p.stdin.flush()
            if p.wait(timeout=60):
                raise RuntimeError("probe failed")
        finally:
            if p.poll() is None:
                p.kill()
    result = docker("exec", cid, "psql", "-U", "postgres", "-Atc",
                    "SELECT count(*),sum(value),bool_and(value=id*2) FROM restart_items")
    if result != "1000000|1000001000000|t":
        raise RuntimeError(result)
    print(result)
finally:
    docker("rm", "-fv", cid)
