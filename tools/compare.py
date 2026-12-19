"""Compare unedited, single-condition ORM load logs in matched run order."""
import argparse
import re
from pathlib import Path
from statistics import median


def sample(path):
    text = path.read_text()
    results = re.findall(
        r"^workers=(\d+) ops=(\d+) ops/s=(\d+) errors=(\d+) p50/p95/p99 ns=\d+/\d+/(\d+)\n"
        r"max_ns=\d+ rejected=(\d+) failures=(\d+) reconnects=(\d+)$", text, re.M)
    if len(results) != 1 or text.count("workers=") != 1:
        raise ValueError(f"{path.name} must contain exactly one complete measurement")
    workers, ops, rate, errors, tail, rejected, failures, reconnects = map(int, results[0])
    if errors or rejected or failures or reconnects or min(workers, ops, tail, rate) <= 0:
        raise ValueError(f"{path.name} is not a successful, uninterrupted run")
    return (workers, ops, "PostgreSQL primary key lookup" in text), tail, rate


def compare(pairs):
    if len(pairs) < 2:
        raise ValueError("Supply at least two pairs")
    seen = set()
    baseline, candidate, gains = [], [], []
    workload = None
    for a, b in pairs:
        for path in (a, b):
            key = path.resolve()
            if key in seen:
                raise ValueError("Each file may appear only once")
            seen.add(key)
        old, new = sample(a), sample(b)
        workload = workload or old[0]
        if old[0] != workload or new[0] != workload:
            raise ValueError("Worker count, operations and workload must match")
        baseline.append(old[1])
        candidate.append(new[1])
        gains.append(old[1] - new[1])
    wins = sum(x > 0 for x in gains)
    return (f"workers={workload[0]} ops/run={workload[1]} faster={wins}/{len(gains)} "
            f"ties={gains.count(0)} p99_ms={median(baseline)/1e6:.4f} -> "
            f"{median(candidate)/1e6:.4f} median_paired_saving_ms={median(gains)/1e6:.4f}")


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--pair", nargs=2, action="append", type=Path, required=True,
                     metavar=("BASELINE", "CANDIDATE"))
    try:
        print(compare(cli.parse_args().pair))
    except (OSError, ValueError) as error:
        cli.error(str(error))
