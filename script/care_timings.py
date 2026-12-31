"""Compare complete --full --large --compare logs, retaining all trials."""
from pathlib import Path
import re
from statistics import median
import sys


def measurements(path):
    rows = {}
    for block in Path(path).read_text().split("build=build")[1:]:
        build = block.split(" ")[0] or "64"
        loaded = "worker=True" in block.splitlines()[0]
        sample = int(re.search(r"sample=(\d+)", block)[1])
        key = build, loaded, sample
        pages = re.findall(r"Page action=([0-9.e+-]+) seconds renderAfterAction=([0-9.e+-]+) seconds", block)
        if (key in rows or build not in ("62", "63", "64") or len(pages) != 4 or
                re.findall(r"Full page=(\d+)", block) != ["1", "2", "3", "4"] or
                "matches=1111" not in block or "Full stopping=" not in block or
                "Live worker reads=" not in block):
            raise ValueError(f"Incomplete or unexpected comparison in {path} at {key}")
        rows[key] = [(float(a)*1000, float(b)*1000) for a,b in pages]
    samples = sorted({n for _,_,n in rows})
    if len(samples) < 3 or samples != list(range(1, len(samples)+1)) or len(rows) != 6*len(samples):
        raise ValueError(f"Need at least three paired trials with and without load in {path}")
    return rows


if __name__ == "__main__":
    if len(sys.argv) < 2:
        raise SystemExit("Pass at least one full comparison log")
    for log in sys.argv[1:]:
        rows = measurements(log)
        print(Path(log).name, "milliseconds per page, median / maximum")
        for load in (False, True):
            for build in ("62", "63", "64"):
                times = [pair for (b,w,_), group in rows.items() if b == build and w == load for pair in group]
                action, render = zip(*times)
                print(f"worker={load} v0.{build} n={len(times)} action={median(action):.2f}/{max(action):.2f} "
                      f"render={median(render):.2f}/{max(render):.2f}")
                if build == "64" and (max(action) > 250 or max(render) > 500):
                    raise ValueError(f"Slow page in {log} with worker={load}: inspect action and redraw timings")
