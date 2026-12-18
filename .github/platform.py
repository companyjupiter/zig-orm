"""Run the SQLite suite on a native macOS or Windows GitHub runner."""
import hashlib
import os
from pathlib import Path
import subprocess
import sys
import zipfile

tmp = Path(os.environ["RUNNER_TEMP"])
version = Path(".zigversion").read_text().strip()
windows = sys.platform == "win32"
target = "x86_64-windows" if windows else "aarch64-macos"
digest = ("b03f477a1943673e02aca0f570e8030dffd536ce1f45cbc4d3326ec31159562e" if windows else
          "75f1bc7a1e9852f17ec9a0c1895f767c4ec56d46bc8a834920eece1d0359dd8d")
folder = f"zig-{target}-{version}"
archive = folder + (".zip" if windows else ".tar.xz")


def fetch(name, urls, expected):
    dest = tmp / name
    for url in urls:
        ret = subprocess.run(["curl", "-fsSL", "--max-time", "180", "-o", str(dest), url])
        if ret.returncode == 0 and hashlib.sha256(dest.read_bytes()).hexdigest() == expected:
            return dest
    raise RuntimeError(f"could not verify {name}")


toolchain = fetch(archive, [base + "/" + archive for base in (
    "https://zig.linus.dev/zig", "https://zig.squirl.dev", f"https://ziglang.org/download/{version}")], digest)
subprocess.run(["tar", "-xf", str(toolchain), "-C", str(tmp)], check=True)
zig = tmp / folder / ("zig.exe" if windows else "zig")
flags = []
if windows:
    bundle = fetch("sqlite.zip", ["https://www.sqlite.org/2025/sqlite-amalgamation-3500400.zip"],
                   "1d3049dd0f830a025a53105fc79fd2ab9431aea99e137809d064d8ee8356b032")
    with zipfile.ZipFile(bundle) as z:
        src = z.extract("sqlite-amalgamation-3500400/sqlite3.c", tmp)
    flags.append("-Dsqlite-source=" + src)
subprocess.run([str(zig), "build", "test", "example", "--summary", "all", *flags], check=True)
# Zig 0.17.1's Linux x86_64 runner can produce an empty coverage map.
# Run the full mutation budget on Darwin and keep corpus tests on every host.
if not windows:
    subprocess.run([str(zig), "build", "test", "--fuzz=10000"], check=True)
