"""Compare paired, local, timed trials. No app access, screen data or network calls."""
import argparse
import csv
from collections import defaultdict
from math import ceil, isfinite
from pathlib import Path

FIELDS = ["engine", "objective", "start", "trial", "completed", "elapsed_ms", "first_verified_ms", "wrong_device"]


def measurements(rows):
    pairs = defaultdict(dict)
    for row in rows:
        if list(row) != FIELDS or not all(row.get(k) for k in FIELDS if k != "first_verified_ms"):
            raise ValueError("Missing fields. See the paired trial format in PhoneControl.md.")
        engine = row["engine"]
        key = (row["objective"], row["start"], row["trial"])
        if engine not in ("Skydive", "ShortReel") or engine in pairs[key]:
            raise ValueError("Unknown engine or duplicate trial.")
        if any(row[k] not in ("0", "1") for k in ("completed", "wrong_device")):
            raise ValueError("Use 0 or 1 for completion and wrong-device flags.")
        elapsed = float(row["elapsed_ms"])
        first = float(row["first_verified_ms"]) if row["first_verified_ms"] else None
        if not (isfinite(elapsed) and elapsed > 0) or (first is not None and not 0 <= first <= elapsed):
            raise ValueError("Invalid timing.")
        wrong = int(row["wrong_device"])
        pairs[key][engine] = (row["completed"] == "1" and not wrong, elapsed, first, wrong)
    if not pairs or any(len(pair) != 2 for pair in pairs.values()):
        raise ValueError("Supply both engines for every objective, starting state and trial.")
    groups = defaultdict(list)
    for (goal, start, _), pair in pairs.items():
        groups[(goal, start)].append(pair)
    return groups


def percentile(values, fraction):
    if not values:
        return "n/a"
    return f"{sorted(values)[ceil(len(values) * fraction)-1]:.1f}"


def report(groups):
    lines = []
    for (goal, start), trials in sorted(groups.items()):
        lines.append(f"{goal}  /  {start}")
        matched = [pair for pair in trials if all(item[0] for item in pair.values())]
        for engine in ("Skydive", "ShortReel"):
            results = [pair[engine] for pair in trials]
            latency = [pair[engine][1] for pair in matched]
            first = [pair[engine][2] for pair in matched if all(r[2] is not None for r in pair.values())]
            lines.append(f"  {engine}   completed {sum(r[0] for r in results)}/{len(results)}"
                         f"   wrong device {sum(r[3] for r in results)}"
                         f"   paired successes {len(latency)}"
                         f"   end p50/p95 {percentile(latency,.50)}/{percentile(latency,.95)} ms"
                         f"   first verified p50 {percentile(first,.5)} ms")
    return "\n".join(lines)


def self_test():
    def row(engine, trial, done, elapsed, wrong=0):
        return dict(zip(FIELDS, [engine, "test", "fixture", str(trial), str(done), str(elapsed), "1", str(wrong)]))
    sample = [row("ShortReel", 1, 1, 15), row("Skydive", 1, 1, 18),
              row("ShortReel", 2, 1, 7, 1), row("Skydive", 2, 1, 10)]
    output = report(measurements(sample))
    assert "completed 1/2   wrong device 1" in output and "15.0/15.0" in output and "18.0/18.0" in output
    for invalid in ([], sample[:1], sample + sample, sample + [row("ShortReel", 3, 1, "nan")],
                    [dict(sample[0], start="other"), *sample[1:]]):
        try:
            measurements(invalid)
        except ValueError:
            continue
        raise AssertionError("Invalid pair accepted")
    print("Paired benchmark checks passed. All self-test values are synthetic.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("csv", nargs="?", type=Path)
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    if args.self_test:
        self_test()
    elif args.csv:
        with args.csv.open(newline="", encoding="utf-8") as source:
            try:
                print(report(measurements(csv.DictReader(source))))
            except ValueError as exc:
                parser.error(str(exc))
    else:
        parser.error("Provide the local trials CSV or --self-test.")
