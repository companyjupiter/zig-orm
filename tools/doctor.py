"""Offline setup check. No network access, credentials or database files needed."""
from pathlib import Path
import json
import platform
import re
import shutil
import subprocess
import sys
import tempfile


def inspect(root):
    expected = (root / ".zigversion").read_text().strip()
    release = re.search(r'\.version = "([\d.]+)"', (root / "build.zig.zon").read_text())[1]
    result = dict(orm=release, os=platform.system(), arch=platform.machine(),
                  expected_zig=expected, zig=None, sqlite="not tested")
    zig = shutil.which("zig")
    if not zig:
        return result, "Install Zig " + expected + " and add it to PATH."
    actual = subprocess.check_output([zig, "version"], text=True, timeout=20).strip()
    result["zig"] = actual
    if actual != expected:
        return result, "Select Zig " + expected + " before running the quickstart."
    with tempfile.TemporaryDirectory() as temp:
        # Build from this checkout in an isolated project without logging user paths.
        probe = Path(temp) / "probe.zig"
        probe.write_text('''const orm = @import("orm");
const std = @import("std");
extern fn sqlite3_libversion() [*:0]const u8;
pub fn main() !void {
    const db = try orm.Db.open(":memory:");
    defer db.close();
    try db.exec("CREATE TABLE probe(id INTEGER PRIMARY KEY)");
    const Item = orm.Model("probe", struct { id: i64 });
    _ = try db.run(Item.insert(.sqlite), .{42});
    var rows = try db.query(Item.select(.sqlite, &.{.id}, .id), .{42});
    defer rows.close();
    if ((try rows.next() orelse return error.Empty).id != 42) return error.BadValue;
    std.debug.print("sqlite={s}", .{sqlite3_libversion()});
}
''')
        test = subprocess.run([zig, "run", "--dep", "orm", "-Mroot=" + str(probe),
                               "-Morm=" + str(root / "src/root.zig"), "-lc", "-lsqlite3"],
                              cwd=temp, capture_output=True, timeout=180)
        version = re.search(rb'sqlite=(\d+\.\d+\.\d+)', test.stderr)
        if test.returncode or not version:
            return result, "Check SQLite headers, library and DQS support. Run zig build test for details."
        result["sqlite"] = version[1].decode()
        if tuple(map(int, result["sqlite"].split("."))) < (3, 35, 0):
            return result, "Use SQLite 3.35.0 or newer."
    return result, None


if __name__ == "__main__":
    try:
        report, error = inspect(Path(__file__).resolve().parents[1])
    except (OSError, subprocess.SubprocessError):
        sys.exit("Could not run the compiler probe. Check zig version and temporary directory access.")
    print(json.dumps(report, sort_keys=True))
    if error:
        sys.exit(error)
