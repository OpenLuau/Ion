"""Compare local Ion traffic costs with a trusted Git revision, using the same harness."""
import argparse
import csv
import io
import os
from pathlib import Path
from statistics import geometric_mean, median
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def bundle(folder, revision, passes):
    def source(path):
        if revision:
            return subprocess.check_output(["git", "show", f"{revision}:{path}"], cwd=ROOT, encoding="utf8")
        return (ROOT / path).read_text(encoding="utf8")

    for name, path in [("Serializer", "src/Serializer.luau"), ("generator", "tools/generator.luau")]:
        (folder / f"{name}.luau").write_text(source(path), encoding="utf8")
    schema = (ROOT / "bench/TrafficSchema.luau").read_text(encoding="utf8")
    (folder / "Schema.luau").write_text(schema, encoding="utf8")
    (folder / "generate.luau").write_text(
        'local generate = require("./generator")\n'
        'require("@lune/fs").writeFile("Compiled.luau", generate(require("./Serializer"), require("./Schema")))\n',
        encoding="utf8")
    subprocess.run(["lune", "run", "generate"], cwd=folder, check=True)
    parts = ["--!native", "--!optimize 2", "local Vector3 = {new = vector.create}",
             "local builtin = typeof", "local function typeof(v) return if type(v) == 'vector' then 'Vector3' else builtin(v) end"]
    for name, body in [
        ("network", source("src/Network.luau")),
        ("serializer", (folder / "Serializer.luau").read_text(encoding="utf8")),
        ("schema", schema),
        ("compiled", (folder / "Compiled.luau").read_text(encoding="utf8")),
        ("run", (ROOT / "bench/Scenarios.luau").read_text(encoding="utf8")),
    ]:
        parts.append(f"local {name} = (function()\n{body}\nend)()")
    parts.append(f"run(network, serializer, schema, compiled, {passes})")
    script = folder / ("baseline.luau" if revision else "current.luau")
    script.write_text("\n".join(parts), encoding="utf8")
    return script


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--against", required=True, help="Trusted local Git revision")
    parser.add_argument("--passes", type=int, default=7, help="Samples per case per round")
    parser.add_argument("--out", type=Path)
    args = parser.parse_args()
    if args.passes < 1:
        parser.error("passes must be positive")
    ref = subprocess.check_output(["git", "rev-parse", "--verify", "--end-of-options", args.against + "^{commit}"],
                                  cwd=ROOT, text=True).strip()
    samples, totals, rows = {}, {}, []
    with tempfile.TemporaryDirectory() as directory:
        scripts = {name: bundle(Path(directory), revision, args.passes) for name, revision in [("base", ref), ("current", None)]}
        for turn, version in enumerate(("base", "current", "current", "base")):
            output = subprocess.check_output([os.getenv("LUAU_BIN", "luau"), "--codegen", "-O2", scripts[version]], text=True)
            seen = set()
            for group, name, trial, elapsed, size, calls in csv.reader(io.StringIO(output)):
                key = group, name
                if (key, trial) in seen or not 1 <= int(trial) <= args.passes:
                    raise ValueError(f"Invalid trial {trial} for {key}")
                seen.add((key, trial))
                samples.setdefault(key, {}).setdefault(version, []).append(float(elapsed))
                previous = totals.setdefault(key, {}).setdefault(version, (size, calls))
                if previous != (size, calls):
                    raise ValueError(f"Inconsistent traffic for {name}")
                rows.append((version, turn // 2 + 1, group, name, trial, elapsed, size, calls))
    if len(samples) != 30:
        raise ValueError("Expected all 30 scenarios")
    groups = {}
    print(f"{'Scenario':<28} {'Base us':>10} {'New us':>10} {'Speedup':>9} {'Bytes':>10} {'Calls old/new':>14}")
    for (group, name), pair in samples.items():
        if any(len(pair[label]) != 2 * args.passes for label in scripts):
            raise ValueError(f"Incomplete results for {name}")
        old, new = median(pair["base"]), median(pair["current"])
        groups.setdefault(group, []).append(old / new)
        counts = totals[group, name]
        size, calls = counts["current"]
        if counts["base"][0] != size:
            print(f"Byte change for {name} from {counts['base'][0]} to {size}")
        print(f"{name:<28} {old:10.3f} {new:10.3f} {old / new:8.3f}x {float(size):10g} {float(counts['base'][1]):7g}/{float(calls):g}")
    means = {group: geometric_mean(values) for group, values in groups.items()}
    for name, value in means.items():
        print(f"{name}: {value:.3f}x")
    print(f"Equal group weight: {geometric_mean(means.values()):.3f}x")
    if args.out:
        with args.out.open("w", newline="", encoding="utf8") as stream:
            writer = csv.writer(stream)
            writer.writerow(["version", "round", "group", "scenario", "pass", "us", "bytes", "calls"])
            writer.writerows(rows)


if __name__ == "__main__":
    main()
