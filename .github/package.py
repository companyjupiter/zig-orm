"""Build and verify the exact Git revision selected by CI. Never publish here."""
import argparse
import hashlib
from pathlib import Path
import re
import subprocess
import tarfile


def package(output, tag=None):
    manifest = Path("build.zig.zon").read_text()
    match = re.search(r'\.version = "(\d+\.\d+\.\d+)"', manifest)
    if not match:
        raise ValueError("expected a stable package version")
    version = match.group(1)
    if tag is not None and tag != f"v{version}":
        raise ValueError("tag does not match build.zig.zon")
    compiler = Path(".zigversion").read_text().strip()
    root = Path("src/root.zig").read_text()
    if f'pub const version = "{version}";' not in root:
        raise ValueError("orm.version mismatch")
    if f'.minimum_zig_version = "{compiler}"' not in manifest:
        raise ValueError("Zig version mismatch")
    if f"## {version}\n" not in Path("CHANGELOG.md").read_text():
        raise ValueError("missing change notes")
    output.mkdir(parents=True, exist_ok=True)
    prefix = f"zig-orm-{version}"
    bundle = output / f"{prefix}.tar.gz"
    subprocess.run(["git", "archive", "--format=tar.gz", f"--prefix={prefix}/",
                    f"--output={bundle}", "HEAD"], check=True)
    with tarfile.open(bundle) as tar:
        files = set(tar.getnames())
        for name in ["LICENSE", "README.md", "build.zig", "build.zig.zon", "src/root.zig",
                     "examples/quickstart/build.zig", "SECURITY.md", "CHANGELOG.md"]:
            if f"{prefix}/{name}" not in files:
                raise ValueError(f"missing {name}")
        if tar.extractfile(f"{prefix}/build.zig.zon").read() != Path("build.zig.zon").read_bytes():
            raise ValueError("uncommitted version change")
    digest = hashlib.sha256(bundle.read_bytes()).hexdigest()
    (output / "SHA256SUMS").write_text(f"{digest}  {bundle.name}\n")
    print(bundle.resolve())


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("output", type=Path)
    parser.add_argument("--tag")
    args = parser.parse_args()
    package(args.output, args.tag)
