"""Compare the vendored adapter and Zig's TLS dependencies with reviewed inputs."""
import argparse
import hashlib
import io
import json
import re
import subprocess
import tarfile
from pathlib import Path

BASE = Path(__file__).resolve().parents[1]
LOCK = BASE / "src/vendor/tls-review.json"
FILES = ("tls/Client.zig", "tls.zig", "Certificate.zig", "Certificate/Bundle.zig")
VENDOR = ("src/vendor/tls_client.zig", "src/native_identity.zig", "src/native_rsa.zig", "src/native_transport.zig")


def digest(data):
    return hashlib.sha256(data).hexdigest()


def download(url, limit):
    if not re.fullmatch(r"https://ziglang\.org/(?:builds/zig-[\w.+-]+\.tar\.xz|download/index\.json)", url):
        raise ValueError("unexpected Zig source URL")
    data = subprocess.check_output(["curl", "--fail", "--silent", "--show-error",
                                    "--max-time", "120", "--retry", "3",
                                    "--max-filesize", str(limit), url], timeout=510)
    if len(data) > limit:
        raise ValueError("oversized upstream response")
    return data


def source_files(data, source):
    if len(data) != int(source["size"]) or digest(data) != source["shasum"]:
        raise ValueError("Zig archive does not match the official index")
    files = {}
    with tarfile.open(fileobj=io.BytesIO(data), mode="r|xz") as tar:
        for item in tar:
            _, _, key = item.name.partition("/lib/std/crypto/")
            if key in FILES:
                if key in files or not item.isfile() or not 0 < item.size < 2_000_000:
                    raise ValueError("invalid source entry")
                files[key] = digest(tar.extractfile(item).read())
    if set(files) != set(FILES):
        raise ValueError("upstream TLS layout changed")
    return files


def check(label, actual, expected):
    if actual != expected:
        print(f"::error::{label} changed. Review the upstream diff and run the TLS matrix before updating tls-review.json.")
        print(json.dumps(actual, sort_keys=True))
        return False
    print(f"{label} matches review")
    return True


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--online", action="store_true", help="also check upstream releases and development sources")
    parser.add_argument("--std", type=Path, help="path to the installed Zig lib/std")
    args = parser.parse_args()
    lock = json.loads(LOCK.read_text())
    version = (BASE / ".zigversion").read_text().strip()
    good = check("Zig pin", version, lock["zig"])
    good &= check("Local TLS adapter", {f: digest((BASE / f).read_bytes()) for f in VENDOR}, lock["local"])
    if args.std:
        good &= check("Zig installation", {f: digest((args.std / "crypto" / f).read_bytes())
                                           for f in FILES}, lock["installed"])
    if args.online:
        index = json.loads(download("https://ziglang.org/download/index.json", 2_000_000))
        latest = max((v for v in index if re.fullmatch(r"\d+\.\d+\.\d+", v)),
                     key=lambda v: tuple(map(int, v.split("."))))
        good &= check("Latest stable Zig", latest, version)
        good &= check("Stable source archive", index[version]["src"]["shasum"], lock["stable_sha256"])
        src = index["master"]["src"]
        print("Checking", index["master"]["version"])
        actual = source_files(download(src["tarball"], 64_000_000), src)
        good &= check("Upstream TLS and certificate sources", actual, lock["upstream"])
    if not good:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
