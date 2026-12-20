"""Pair two revisions on the same SQLite load fixture and runner."""
import argparse
import os
from pathlib import Path
from statistics import median
import subprocess
from tempfile import TemporaryDirectory

from compare import compare, sample


def regression(pairs):
    # Require both a large median shift and agreement across repeated runs.
    print(compare(pairs))
    old, new = zip(*[(sample(a), sample(b)) for a, b in pairs])
    latency = [b[1] / a[1] for a, b in zip(old, new)]
    rate = [b[2] / a[2] for a, b in zip(old, new)]
    print(f"median paired P99 ratio {median(latency):.3f}, rate ratio {median(rate):.3f}")
    return ((median(latency) > 1.25 and sum(x > 1 for x in latency) >= len(pairs) * .8)
            or (median(rate) < .85 and sum(x < 1 for x in rate) >= len(pairs) * .8))


def run(baseline, tmp):
    for side, root in [('old', baseline), ('new', Path.cwd())]:
        subprocess.run(['zig', 'build-exe', '-OReleaseSafe', '--dep', 'orm',
                        '-Mroot=examples/integration/load.zig', '-lc', '-lsqlite3',
                        '-OReleaseSafe', f'-Morm={root}/src/root.zig',
                        f'-femit-bin={tmp / side}'], check=True)
    failed = []
    for workers in (4, 16, 64):
        env = {k: v for k, v in os.environ.items() if not k.startswith('ORM_')}
        env.update(ORM_LOAD_WORKERS=str(workers), ORM_ITERATIONS=str(64000 // workers))
        pairs = []
        for i in range(6):
            paths = [tmp / f'{workers}-{i}-{name}' for name in ('old', 'new')]
            for path in paths[::(-1)**i]:
                binary = tmp / path.name.split('-')[-1]
                with path.open('w') as log:
                    subprocess.run([binary], env=env, check=True, timeout=90,
                                   stdout=log, stderr=subprocess.STDOUT)
            pairs.append(paths)
        if regression(pairs):
            failed.append(workers)
    if failed:
        raise SystemExit(f"SQLite load regression at {failed} workers")


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('baseline', type=Path)
    args = parser.parse_args()
    with TemporaryDirectory() as tmp:
        run(args.baseline.resolve(), Path(tmp))
