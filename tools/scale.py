"""Build generated Zig projection plans and report wall time, peak RSS and bytes."""
import argparse
from pathlib import Path
import subprocess
import sys
import resource
import tempfile
import time


def source(count):
    yield 'const orm = @import("orm");'
    yield 'export fn lookup(i: usize) usize {'
    yield '    return @intFromPtr(plans[i % plans.len].ptr);'
    yield '}'
    yield 'const plans = blk: {'
    yield f'    @setEvalBranchQuota({10000*count});'
    yield '    break :blk [_][]const u8{'
    for i in range(count):
        for field in range(10):
            yield f'    M{i}.select(.sqlite, &.{{.v{field}}}, .id).sql,'
    yield '    };'
    yield '};'
    fields = ', '.join(f'v{i}: i64' for i in range(10))
    for i in range(count):
        yield f'const M{i} = orm.Model("m{i}", struct {{ id: i64, {fields} }});'


def measure(root, count):
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        src = tmp / 'scale.zig'
        out = tmp / 'scale'
        src.write_text('\n'.join(source(count)))
        start = time.monotonic()
        subprocess.run(['zig', 'build-lib', '-OReleaseSafe', '-fstrip',
                                 '--dep', 'orm', f'-Mroot={src}',
                                 f'-Morm={root}/src/root.zig', f'-femit-bin={out}',
                                 '--cache-dir', str(tmp / 'cache')],
                                check=True)
        print(count, count * 10, round(time.monotonic() - start, 3),
              resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss // (1024 if sys.platform == "darwin" else 1), out.stat().st_size, flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('sizes', type=int, nargs='*', default=[10, 50, 100, 500])
    args = parser.parse_args()
    print('models plans seconds cumulative_peak_KiB archive_bytes')
    for size in args.sizes:
        measure(args.root.resolve(), size)
