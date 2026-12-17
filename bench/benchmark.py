#!/usr/bin/env python3
"""Master orchestrator for the Ion networking benchmark suite.

Runs each `(adapter, row)` in a fresh isolated `luau` process (or Roblox Studio when
`--runtime studio`), enforces a mandatory contract verification gate before publishing,
collects full sample distributions for median/MAD/IQR/p95 statistics, computes offline
Zstd-L1 byte estimates for Track B Pareto workloads, and renders light/dark SVGs via chart.py.
"""

from __future__ import annotations

import argparse
from collections.abc import Sequence
from concurrent.futures import ThreadPoolExecutor
import json
import math
import os
from pathlib import Path
import platform
import shlex
import shutil
import signal
import statistics
import subprocess
import sys
from typing import Any

import assemble

BENCH = assemble.BENCH
ROOT = assemble.ROOT
ADAPTERS_DIR = BENCH / "adapters"
CAP = float(os.environ.get("BENCH_CAP") or 60)
MAX_WORKERS = min(os.cpu_count() or 1, 4)
MAX_REL = 10.0

RESOURCE_DNF = frozenset({"overflow", "table-overflow", "oom", "timeout", "limit-exceeded"})
TRACK_B_BLOCKING_STATUSES = frozenset({"wrong", "error", "crash", "timeout"})
_STDERR_CLASSES: tuple[tuple[str, tuple[str, ...]], ...] = (
    ("oom", ("not enough memory", "block too big", "string length overflow")),
    ("overflow", ("stack overflow", "too many results")),
    ("table-overflow", ("table overflow",)),
)


def _zstd_l1_len(raw: bytes) -> int | None:
    try:
        from compression import zstd as std_zstd  # Python 3.14+
    except ImportError:
        # Python <3.14 falls back to zstandard
        std_zstd = None
    if std_zstd is not None:
        return len(std_zstd.compress(raw, level=1))
    try:
        import zstandard

        return len(zstandard.ZstdCompressor(level=1).compress(raw))
    except Exception:
        return None


def _classify_stderr(stderr: str, returncode: int) -> tuple[str, str]:
    lines = [ln.strip() for ln in stderr.splitlines() if ln.strip()]
    lowered = stderr.lower()
    status = "error"
    needles: tuple[str, ...] = ()
    for kind, keys in _STDERR_CLASSES:
        if any(k in lowered for k in keys):
            status, needles = kind, keys
            break
    detail = next((ln for ln in lines if any(k in ln.lower() for k in needles)), "") if needles else ""
    if not detail:
        detail = lines[0] if lines else ""
    if not detail:
        if returncode < 0:
            try:
                detail = f"terminated by {signal.Signals(-returncode).name}"
            except ValueError:
                detail = f"terminated by SIG{-returncode}"
        else:
            detail = f"exited with code {returncode}"
    return status, detail


def summarize_samples(samples: Sequence[float]) -> dict[str, float]:
    """Compute robust distribution stats (median, MAD%, IQR, p95, min) rejecting non-finite/negative values."""
    clean = []
    for x in samples:
        if isinstance(x, bool) or not isinstance(x, (int, float)) or not math.isfinite(x) or x < 0:
            raise ValueError(f"invalid sample value: {x!r}")
        clean.append(float(x))
    if not clean:
        raise ValueError("empty sample list")
    clean.sort()
    n = len(clean)
    med = statistics.median(clean)
    abs_devs = sorted(abs(v - med) for v in clean)
    mad = statistics.median(abs_devs)
    mad_pct = (mad / med * 100.0) if med > 0 else 0.0
    q1 = clean[int(0.25 * (n - 1))]
    q3 = clean[int(0.75 * (n - 1))]
    p95 = clean[min(n - 1, int(math.ceil(0.95 * n)) - 1)]
    return {
        "medianUs": med,
        "madPct": mad_pct,
        "iqrUs": q3 - q1,
        "p95Us": p95,
        "minUs": clean[0],
        "n": n,
    }


def run_luau(luau_bin: str, flag: str, *args: object) -> tuple[Any, tuple[str, str] | None]:
    cmd = [luau_bin, *shlex.split(flag), "main.luau", "-a", *map(str, args)]
    try:
        proc = subprocess.run(
            cmd,
            timeout=CAP,
            cwd=BENCH,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
        )
    except subprocess.TimeoutExpired:
        return None, ("timeout", f"killed at {CAP:g}s cap")
    lines = proc.stdout.strip().splitlines()
    if proc.returncode == 0 and lines:
        try:
            return json.loads(lines[-1]), None
        except json.JSONDecodeError as exc:
            return None, ("error", f"invalid JSON from main.luau: {exc}")
    return None, _classify_stderr(proc.stderr, proc.returncode)


def discover_adapters(luau_bin: str, flag: str, wanted: list[str] | None) -> tuple[list[str], dict[str, Any]]:
    names = sorted(
        p.stem
        for p in ADAPTERS_DIR.glob("*.luau")
        if p.stem not in ("types", "studio_remote")
    )
    if wanted:
        want_set = {w.lower() for w in wanted}
        missing = want_set - {n.lower() for n in names}
        if missing:
            sys.exit(f"error: unknown adapter(s): {', '.join(sorted(missing))} (available: {', '.join(names)})")
        names = [n for n in names if n.lower() in want_set]

    manifests: dict[str, Any] = {}
    failures: list[str] = []
    with ThreadPoolExecutor(max(1, min(MAX_WORKERS, len(names)))) as pool:
        results = list(pool.map(lambda n: (n, run_luau(luau_bin, flag, "probe", n)), names))
    for name, (res, err) in results:
        if err is not None:
            failures.append(f"  {name}: {err[1]}")
        elif not isinstance(res, dict) or not res.get("ok"):
            failures.append(f"  {name}: {(res or {}).get('detail', 'probe failed')}")
        else:
            manifests[name] = res["manifest"]
    if failures:
        sys.exit("error: adapter probe failed:\n" + "\n".join(failures))
    return names, manifests


def verify_adapters(luau_bin: str, flag: str, names: list[str], checks: list[dict[str, Any]]) -> bool:
    print(f"== verifying {len(names)} adapter(s) x {len(checks)} contract checks ==", file=sys.stderr, flush=True)
    jobs = [(name, idx, chk["key"]) for name in names for idx, chk in enumerate(checks, 1)]
    with ThreadPoolExecutor(max(1, min(MAX_WORKERS, len(jobs)))) as pool:
        raw = list(pool.map(lambda j: (j, run_luau(luau_bin, flag, "check", j[0], j[1])), jobs))

    failures: list[str] = []
    for (name, _, key), (res, err) in raw:
        if err is not None:
            failures.append(f"  FAIL {name:<14} {key:<22} {err[0]}: {err[1]}")
        elif not isinstance(res, dict) or res.get("status") != "ok":
            st = (res or {}).get("status", "error")
            det = (res or {}).get("detail", "unknown error")
            failures.append(f"  FAIL {name:<14} {key:<22} {st}: {det}")

    if failures:
        print("\n".join(failures), file=sys.stderr)
        return False
    print(f"  passed {len(jobs)}/{len(jobs)} contract checks", file=sys.stderr, flush=True)
    return True


def pass_order(names: list[str], pass_num: int) -> list[str]:
    offset = (pass_num - 1) % len(names)
    return names[offset:] + names[:offset]


def merge_sticky_status(prev_status: str | None, new_status: str) -> str:
    """Sticky failure semantics: wrong/error always stick; resource DNFs and unsupported also stick across passes."""
    if prev_status in ("wrong", "error") or new_status in ("wrong", "error"):
        return prev_status if prev_status in ("wrong", "error") else new_status
    if prev_status == "unsupported" or new_status == "unsupported":
        return "unsupported"
    if prev_status in RESOURCE_DNF or new_status in RESOURCE_DNF:
        return prev_status if prev_status in RESOURCE_DNF else new_status
    return new_status


def run_track_a(
    luau_bin: str,
    flag: str,
    names: list[str],
    cases: list[dict[str, Any]],
    passes: int,
) -> list[dict[str, Any]]:
    acc: dict[tuple[str, str], dict[str, Any]] = {}
    total = len(names) * len(cases)
    for p in range(1, passes + 1):
        print(f"\n== Track A pass {p}/{passes} ({flag}) ==", file=sys.stderr, flush=True)
        rotated = pass_order(names, p)
        done = 0
        for idx, case in enumerate(cases, 1):
            for name in rotated:
                done += 1
                sys.stderr.write(f"\r  {done}/{total} {name:<14} {case['key']:<32}")
                sys.stderr.flush()
                res, err = run_luau(luau_bin, flag, "tracka", name, idx)
                if err is not None:
                    res = {"status": err[0], "detail": err[1]}
                elif not isinstance(res, dict) or not isinstance(res.get("status"), str):
                    res = {"status": "error", "detail": f"bad payload: {res!r}"}
                key = (name, case["key"])
                entry = acc.setdefault(
                    key,
                    {
                        "adapter": name,
                        "case": case["key"],
                        "group": case["group"],
                        "status": "ok",
                        "samplesUs": [],
                        "sendUs": [],
                        "recvUs": [],
                        "bytes": None,
                        "packets": None,
                        "detail": None,
                    },
                )
                st = res["status"]
                entry["status"] = merge_sticky_status(entry["status"], st)
                if st == "ok":
                    entry["samplesUs"].extend(res.get("samplesUs") or [])
                    entry["sendUs"].extend(res.get("sendUs") or [])
                    entry["recvUs"].extend(res.get("recvUs") or [])
                    entry["bytes"] = res.get("bytes")
                    entry["packets"] = res.get("packets")
                else:
                    entry["detail"] = res.get("detail") or entry["detail"]
        sys.stderr.write("\n")

    rows: list[dict[str, Any]] = []
    for case in cases:
        for name in names:
            e = acc[(name, case["key"])]
            row: dict[str, Any] = {
                "adapter": name,
                "case": case["key"],
                "group": case["group"],
                "status": e["status"],
                "bytes": e["bytes"],
                "packets": e["packets"],
            }
            if e["status"] == "ok":
                try:
                    stats = summarize_samples(e["samplesUs"])
                    send_stats = summarize_samples(e["sendUs"])
                    recv_stats = summarize_samples(e["recvUs"])
                    row.update(stats)
                    row["sendMedianUs"] = send_stats["medianUs"]
                    row["recvMedianUs"] = recv_stats["medianUs"]
                except ValueError as exc:
                    row["status"] = "error"
                    row["detail"] = str(exc)
            else:
                row["detail"] = e["detail"]
            rows.append(row)
    return rows


def run_track_c(
    luau_bin: str,
    flag: str,
    names: list[str],
    cases: list[dict[str, Any]],
    passes: int,
) -> list[dict[str, Any]]:
    acc: dict[tuple[str, str], dict[str, Any]] = {}
    total = len(names) * len(cases)
    for p in range(1, passes + 1):
        print(f"\n== Track C Upstream Suites pass {p}/{passes} ({flag}) ==", file=sys.stderr, flush=True)
        rotated = pass_order(names, p)
        done = 0
        for idx, case in enumerate(cases, 1):
            for name in rotated:
                done += 1
                sys.stderr.write(f"\r  {done}/{total} {name:<14} {case['key']:<36}")
                sys.stderr.flush()
                res, err = run_luau(luau_bin, flag, "trackc", name, idx)
                if err is not None:
                    res = {"status": err[0], "detail": err[1]}
                elif not isinstance(res, dict) or not isinstance(res.get("status"), str):
                    res = {"status": "error", "detail": f"bad payload: {res!r}"}
                key = (name, case["key"])
                entry = acc.setdefault(
                    key,
                    {
                        "adapter": name,
                        "case": case["key"],
                        "suite": case["suite"],
                        "suiteLabel": case["suiteLabel"],
                        "status": "ok",
                        "samplesUs": [],
                        "sendUs": [],
                        "recvUs": [],
                        "bytes": None,
                        "zstdL1Est": None,
                        "packets": None,
                        "detail": None,
                    },
                )
                st = res["status"]
                entry["status"] = merge_sticky_status(entry["status"], st)
                if st == "ok":
                    entry["samplesUs"].extend(res.get("samplesUs") or [])
                    entry["sendUs"].extend(res.get("sendUs") or [])
                    entry["recvUs"].extend(res.get("recvUs") or [])
                    entry["bytes"] = res.get("bytes")
                    entry["packets"] = res.get("packets")
                    if entry["zstdL1Est"] is None and isinstance(res.get("sampleHex"), str) and res["sampleHex"]:
                        raw = bytes.fromhex(res["sampleHex"])
                        z = _zstd_l1_len(raw)
                        if z is not None:
                            total_b = res.get("bytes") or len(raw)
                            sample_b = res.get("sampleHexBytes") or len(raw)
                            scale = (total_b / sample_b) if sample_b > 0 and total_b > sample_b else 1.0
                            entry["zstdL1Est"] = int(round(z * scale))
                else:
                    entry["detail"] = res.get("detail") or entry["detail"]
        sys.stderr.write("\n")

    rows: list[dict[str, Any]] = []
    for case in cases:
        for name in names:
            e = acc[(name, case["key"])]
            row: dict[str, Any] = {
                "adapter": name,
                "case": case["key"],
                "suite": case["suite"],
                "suiteLabel": case["suiteLabel"],
                "status": e["status"],
                "bytes": e["bytes"],
                "zstdL1Est": e["zstdL1Est"],
                "packets": e["packets"],
            }
            if e["status"] == "ok":
                try:
                    stats = summarize_samples(e["samplesUs"])
                    send_stats = summarize_samples(e["sendUs"])
                    recv_stats = summarize_samples(e["recvUs"])
                    row.update(stats)
                    row["sendMedianUs"] = send_stats["medianUs"]
                    row["recvMedianUs"] = recv_stats["medianUs"]
                except ValueError as exc:
                    row["status"] = "error"
                    row["detail"] = str(exc)
            else:
                row["detail"] = e["detail"]
            rows.append(row)
    return rows


def compute_upstream_summaries(rows: list[dict[str, Any]]) -> tuple[dict[str, dict[str, Any]], dict[str, dict[str, Any]]]:
    """Compute per-suite geometric means and an equal-suite-weighted cross-library geometric mean."""
    adapters: list[str] = []
    suite_order: list[str] = []
    suite_labels: dict[str, str] = {}
    by_suite_case: dict[str, dict[str, dict[str, dict[str, Any]]]] = {}
    for r in rows:
        a = r["adapter"]
        if a not in adapters:
            adapters.append(a)
        sk = r["suite"]
        if sk not in by_suite_case:
            suite_order.append(sk)
            suite_labels[sk] = r.get("suiteLabel") or sk
            by_suite_case[sk] = {}
        by_suite_case[sk].setdefault(r["case"], {})[a] = r

    suite_summaries: dict[str, dict[str, Any]] = {}
    overall_ratios: dict[str, list[float]] = {a: [] for a in adapters}
    overall_completed: dict[str, int] = {a: 0 for a in adapters}
    overall_total = len(suite_order)

    for sk in suite_order:
        cases_map = by_suite_case[sk]
        total_cases = len(cases_map)
        raw_geos: dict[str, float | None] = {}
        comp_counts: dict[str, int] = {}
        for a in adapters:
            ratios: list[float] = []
            completed = 0
            for cmap in cases_map.values():
                lib_bests = [
                    r["medianUs"]
                    for k, r in cmap.items()
                    if k != "raw_buffer" and r.get("status") == "ok" and (r.get("medianUs") or 0) > 0
                ]
                best = min(lib_bests) if lib_bests else min(
                    (r["medianUs"] for r in cmap.values() if r.get("status") == "ok" and (r.get("medianUs") or 0) > 0),
                    default=None,
                )
                r = cmap.get(a)
                if best and r and r.get("status") == "ok" and (r.get("medianUs") or 0) > 0:
                    ratios.append(r["medianUs"] / best)
                    completed += 1
                elif best and r and r.get("status") in RESOURCE_DNF:
                    # Apply the same 10x DNF penalty as Track A so skipping heavy bursts cannot improve geomean.
                    ratios.append(MAX_REL)
            comp_counts[a] = completed
            raw_geos[a] = math.exp(sum(math.log(x) for x in ratios) / len(ratios)) if ratios else None

        complete_lib_geos = [
            raw_geos[a]
            for a in adapters
            if a != "raw_buffer" and comp_counts[a] == total_cases and raw_geos[a] is not None
        ]
        norm = min(complete_lib_geos) if complete_lib_geos else min(
            (v for v in raw_geos.values() if v is not None), default=1.0
        )
        per_adapter: dict[str, Any] = {}
        for a in adapters:
            g = (raw_geos[a] / norm) if (raw_geos[a] is not None and norm > 0) else None
            per_adapter[a] = {
                "geomean": g,
                "completed": comp_counts[a],
                "total": total_cases,
            }
            if g is not None:
                overall_ratios[a].append(g)
                if comp_counts[a] == total_cases:
                    overall_completed[a] += 1
        suite_summaries[sk] = {
            "label": suite_labels[sk],
            "total": total_cases,
            "adapters": per_adapter,
        }

    overall_raw: dict[str, float | None] = {}
    for a in adapters:
        rs = overall_ratios[a]
        overall_raw[a] = math.exp(sum(math.log(x) for x in rs) / len(rs)) if rs else None
    complete_overall = [
        overall_raw[a]
        for a in adapters
        if a != "raw_buffer" and overall_completed[a] == overall_total and overall_raw[a] is not None
    ]
    overall_norm = min(complete_overall) if complete_overall else min(
        (v for v in overall_raw.values() if v is not None), default=1.0
    )
    overall_summary: dict[str, dict[str, Any]] = {}
    for a in adapters:
        g = (overall_raw[a] / overall_norm) if (overall_raw[a] is not None and overall_norm > 0) else None
        total_ok = sum(suite_summaries[sk]["adapters"][a]["completed"] for sk in suite_order)
        total_all = sum(suite_summaries[sk]["total"] for sk in suite_order)
        overall_summary[a] = {
            "geomean": g,
            "completedSuites": overall_completed[a],
            "totalSuites": overall_total,
            "completedCases": total_ok,
            "totalCases": total_all,
        }
    return suite_summaries, overall_summary


def run_track_b(luau_bin: str, flag: str, names: list[str], passes: int) -> list[dict[str, Any]]:
    acc: dict[tuple[str, str, str], dict[str, Any]] = {}
    order: list[tuple[str, str, str]] = []
    failed_adapters: dict[str, tuple[str, str]] = {}
    for p in range(1, passes + 1):
        print(f"\n== Track B Pareto pass {p}/{passes} ({flag}) ==", file=sys.stderr, flush=True)
        for name in pass_order(names, p):
            sys.stderr.write(f"\r  {name:<16}")
            sys.stderr.flush()
            res, err = run_luau(luau_bin, flag, "trackb", name)
            if err is not None or not isinstance(res, dict) or res.get("status") != "ok":
                status = (
                    err[0]
                    if err
                    else (
                        res.get("status")
                        if isinstance(res, dict) and isinstance(res.get("status"), str)
                        else "error"
                    )
                )
                if status == "ok":
                    status = "error"
                detail = err[1] if err else (res.get("detail") if isinstance(res, dict) else None) or "trackb failed"
                print(f"\n  warning: trackb failed for {name}: {detail}", file=sys.stderr)
                if name in failed_adapters:
                    prev_status, prev_detail = failed_adapters[name]
                    failed_adapters[name] = (merge_sticky_status(prev_status, status), detail or prev_detail)
                else:
                    failed_adapters[name] = (status, detail)
                fail_key = ("_subprocess", name, name)
                if fail_key not in acc:
                    order.append(fail_key)
                    acc[fail_key] = {
                        "workload": "_subprocess",
                        "adapter": name,
                        "variant": name,
                        "label": name,
                        "status": status,
                        "bytes": None,
                        "entitiesIn900B": None,
                        "leakedCallbacks": None,
                        "hostileFrames": None,
                        "zstdL1Est": None,
                        "encSamples": [],
                        "decSamples": [],
                        "seenPasses": set(),
                        "detail": detail,
                    }
                else:
                    fe = acc[fail_key]
                    fe["status"] = merge_sticky_status(fe["status"], status)
                    fe["detail"] = detail or fe["detail"]
                continue
            for r in res.get("rows") or []:
                key = (r["workload"], r["adapter"], r["variant"])
                if key not in acc:
                    order.append(key)
                    acc[key] = {
                        "workload": r["workload"],
                        "adapter": r["adapter"],
                        "variant": r["variant"],
                        "label": r.get("label") or r["variant"],
                        "status": r["status"],
                        "bytes": r.get("bytes"),
                        "entitiesIn900B": r.get("entitiesIn900B"),
                        "leakedCallbacks": None,
                        "hostileFrames": r.get("hostileFrames"),
                        "zstdL1Est": None,
                        "encSamples": [],
                        "decSamples": [],
                        "seenPasses": set(),
                        "detail": r.get("detail"),
                    }
                e = acc[key]
                e["seenPasses"].add(p)
                e["status"] = merge_sticky_status(e["status"], r["status"])
                if r["status"] == "ok":
                    e["encSamples"].extend(r.get("encodeSamplesUs") or [])
                    e["decSamples"].extend(r.get("decodeSamplesUs") or [])
                    e["bytes"] = r.get("bytes")
                    if r.get("leakedCallbacks") is not None:
                        prev_leaks = e["leakedCallbacks"]
                        cur_leaks = r["leakedCallbacks"]
                        e["leakedCallbacks"] = cur_leaks if prev_leaks is None else max(prev_leaks, cur_leaks)
                    if r.get("hostileFrames") is not None:
                        e["hostileFrames"] = r["hostileFrames"]
                    if e["zstdL1Est"] is None and isinstance(r.get("sampleHex"), str) and r["sampleHex"]:
                        raw = bytes.fromhex(r["sampleHex"])
                        e["zstdL1Est"] = _zstd_l1_len(raw)
                else:
                    e["detail"] = r.get("detail") or e["detail"]
        sys.stderr.write("\n")

    rows: list[dict[str, Any]] = []
    for key in order:
        e = acc[key]
        if e["workload"] != "_subprocess":
            if e["adapter"] in failed_adapters:
                fail_status, fail_detail = failed_adapters[e["adapter"]]
                e["status"] = merge_sticky_status(e["status"], fail_status)
                e["detail"] = e["detail"] or fail_detail
            elif e["status"] == "ok" and len(e["seenPasses"]) < passes:
                e["status"] = "error"
                e["detail"] = f"missing Track B pass(es): {len(e['seenPasses'])}/{passes}"
        row: dict[str, Any] = {
            "workload": e["workload"],
            "adapter": e["adapter"],
            "variant": e["variant"],
            "label": e["label"],
            "status": e["status"],
            "bytes": e["bytes"],
            "zstdL1Est": e["zstdL1Est"],
            "entitiesIn900B": e["entitiesIn900B"],
            "leakedCallbacks": e["leakedCallbacks"],
        }
        if e.get("hostileFrames") is not None:
            row["hostileFrames"] = e["hostileFrames"]
        if e["status"] == "ok":
            try:
                enc = summarize_samples(e["encSamples"])
                dec = summarize_samples(e["decSamples"])
                row["encodeMedianUs"] = enc["medianUs"]
                row["decodeMedianUs"] = dec["medianUs"]
                row["totalMedianUs"] = enc["medianUs"] + dec["medianUs"]
                row["madPct"] = max(enc["madPct"], dec["madPct"])
            except ValueError as exc:
                row["status"] = "error"
                row["detail"] = str(exc)
        else:
            row["detail"] = e["detail"]
        rows.append(row)
    return rows


def run_memory(luau_bin: str, flag: str, names: list[str]) -> dict[str, Any]:
    print(f"\n== GC & Memory suite ({len(names)} adapter(s), serial) ==", file=sys.stderr, flush=True)
    out: dict[str, Any] = {}
    for name in names:
        sys.stderr.write(f"\r  {name:<16}")
        sys.stderr.flush()
        res, err = run_luau(luau_bin, flag, "memory", name)
        if err is not None or not isinstance(res, dict) or res.get("status") != "ok":
            detail = err[1] if err else (res or {}).get("detail", "memory failed")
            out[name] = {"status": "error", "detail": detail}
            continue
        rep = res["report"]
        try:
            col = summarize_samples(rep["collectSamplesUs"])
            liv = summarize_samples(rep["liveSamplesUs"])
        except (KeyError, ValueError) as exc:
            out[name] = {"status": "error", "detail": str(exc)}
            continue
        out[name] = {
            "status": "ok",
            "churnKB": rep["churnKB"],
            "liveKB": rep["liveKB"],
            "retainedKB": rep["retainedKB"],
            "steadyKB": rep["steadyKB"],
            "collectMedianUs": col["medianUs"],
            "liveMedianUs": liv["medianUs"],
        }
    sys.stderr.write("\n")
    return out


def run_aa_check(luau_bin: str, flag: str, adapter: str, cases: list[dict[str, Any]]) -> dict[str, Any]:
    """Run an identical-adapter A/A control to measure empirical noise floor."""
    print(f"\n== A/A noise calibration ({adapter} vs {adapter}) ==", file=sys.stderr, flush=True)
    subset = cases[:4]
    a_rows = run_track_a(luau_bin, flag, [adapter], subset, passes=2)
    b_rows = run_track_a(luau_bin, flag, [adapter], subset, passes=2)
    gaps = []
    for ra, rb in zip(a_rows, b_rows):
        if ra["status"] == "ok" and rb["status"] == "ok" and ra["medianUs"] > 0:
            gaps.append(abs(rb["medianUs"] - ra["medianUs"]) / ra["medianUs"] * 100.0)
    noise_pct = statistics.median(gaps) if gaps else 0.0
    print(f"  A/A median gap: {noise_pct:.2f}% (max {max(gaps, default=0.0):.2f}%)", file=sys.stderr)
    return {"adapter": adapter, "medianGapPct": noise_pct, "maxGapPct": max(gaps, default=0.0)}


def _detect_cpu() -> str:
    if os.environ.get("BENCH_CPU"):
        return os.environ["BENCH_CPU"]
    cpuinfo = Path("/proc/cpuinfo")
    if cpuinfo.is_file():
        for ln in cpuinfo.read_text(encoding="utf-8", errors="ignore").splitlines():
            if ln.lower().startswith("model name"):
                return ln.split(":", 1)[1].strip()
    return platform.processor() or platform.machine()


def _detect_luau_version(luau_bin: str) -> str:
    for part in Path(luau_bin).parts:
        if part and part[0].isdigit() and "." in part:
            return part
    return "luau"


def print_summary(
    track_a: list[dict[str, Any]],
    track_b: list[dict[str, Any]],
    track_c: list[dict[str, Any]],
    memory: dict[str, Any],
) -> None:
    if track_a:
        by_case: dict[str, dict[str, dict[str, Any]]] = {}
        adapters: list[str] = []
        for r in track_a:
            by_case.setdefault(r["case"], {})[r["adapter"]] = r
            if r["adapter"] not in adapters:
                adapters.append(r["adapter"])
        print("\n=== Track A: Matched-Semantics Speed (median us, lower is better) ===")
        print("case".ljust(28) + "".join(a.rjust(16) for a in adapters))
        print("-" * (28 + 16 * len(adapters)))
        for case, grp in by_case.items():
            best = min((r["medianUs"] for r in grp.values() if r["status"] == "ok"), default=None)
            cells = []
            for a in adapters:
                r = grp.get(a)
                if not r or r["status"] != "ok" or best is None:
                    cells.append((r["status"] if r else "-").rjust(16))
                else:
                    ratio = r["medianUs"] / max(best, 1e-9)
                    cells.append(f"{ratio:.2f}x ({r['medianUs']:.0f})".rjust(16))
            print(case.ljust(28) + "".join(cells))

    if track_b:
        print("\n=== Track B: Compressed Networking Pareto ===")
        by_w: dict[str, list[dict[str, Any]]] = {}
        for r in track_b:
            by_w.setdefault(r["workload"], []).append(r)
        for wid, rows in by_w.items():
            print(f"\n-- {wid} --")
            print(f"{'variant':<28}{'bytes':>8}{'zstdL1':>8}{'enc us':>10}{'dec us':>10}{'extra':>16}")
            for r in rows:
                if r["status"] != "ok":
                    print(f"{r['label']:<28}  {r['status']} ({r.get('detail', '')})")
                    continue
                z = str(r["zstdL1Est"]) if r.get("zstdL1Est") is not None else "-"
                extra = f"{r['entitiesIn900B']} ents" if r.get("entitiesIn900B") else ""
                if r.get("leakedCallbacks") is not None:
                    if r.get("hostileFrames"):
                        extra = f"leaked={r['leakedCallbacks']}/{r['hostileFrames']}"
                    else:
                        extra = f"leaked={r['leakedCallbacks']}"
                print(
                    f"{r['label']:<28}{str(r.get('bytes', '-')):>8}{z:>8}"
                    f"{r['encodeMedianUs']:>10.1f}{r['decodeMedianUs']:>10.1f}{extra:>16}"
                )

    if track_c:
        suite_sums, overall_sum = compute_upstream_summaries(track_c)
        adapters = list(overall_sum.keys())
        print("\n=== Track C: External Competitor Benchmark Suites (per-suite geomean, lower is better) ===")
        print("suite".ljust(24) + "".join(a.rjust(15) for a in adapters))
        print("-" * (24 + 15 * len(adapters)))
        for sk, info in suite_sums.items():
            cells = []
            for a in adapters:
                st = info["adapters"][a]
                if st["geomean"] is None:
                    cells.append("DNF".rjust(15))
                elif st["completed"] < st["total"]:
                    cells.append(f"{st['geomean']:.2f}x({st['completed']}/{st['total']})".rjust(15))
                else:
                    cells.append(f"{st['geomean']:.2f}x".rjust(15))
            print(info["label"][:23].ljust(24) + "".join(cells))
        print("-" * (24 + 15 * len(adapters)))
        cells = []
        for a in adapters:
            st = overall_sum[a]
            if st["geomean"] is None:
                cells.append("DNF".rjust(15))
            elif st["completedCases"] < st["totalCases"]:
                cells.append(f"{st['geomean']:.2f}x({st['completedCases']}/{st['totalCases']})".rjust(15))
            else:
                cells.append(f"{st['geomean']:.2f}x".rjust(15))
        print("ALL 8 SUITES GEOMEAN".ljust(24) + "".join(cells))

    if memory:
        print("\n=== GC & Memory ===")
        print(f"{'adapter':<16}{'churnKB':>10}{'liveKB':>10}{'retKB':>10}{'steadyKB':>10}{'gcCol us':>11}{'gcLiv us':>11}")
        for name, m in memory.items():
            if m.get("status") != "ok":
                print(f"{name:<16}  error: {m.get('detail')}")
                continue
            print(
                f"{name:<16}{m['churnKB']:>10.1f}{m['liveKB']:>10.1f}{m['retainedKB']:>10.1f}"
                f"{m['steadyKB']:>10.2f}{m['collectMedianUs']:>11.1f}{m['liveMedianUs']:>11.1f}"
            )


def run_studio(args: argparse.Namespace) -> None:
    """Build a Studio place and execute bench/studio_runner.luau via roblox-dev studio run."""
    runner_cmd = shlex.split(args.studio_runner) if args.studio_runner else (
        shlex.split(os.environ["STUDIO_RUNNER"]) if os.environ.get("STUDIO_RUNNER") else (
            ["roblox-dev", "studio", "run"] if shutil.which("roblox-dev") else None
        )
    )
    if not runner_cmd:
        sys.exit("error: no Studio runner found (pass --studio-runner or set STUDIO_RUNNER)")
    rojo = assemble.find_tool("rojo", "ROJO_BIN")
    proj = {
        "name": "IonBenchStudio",
        "emitLegacyScripts": False,
        "globIgnorePaths": ["**/.cache", "**/.cache/**", "**/__pycache__", "**/__pycache__/**"],
        "tree": {
            "$className": "DataModel",
            "ReplicatedStorage": {
                "Bench": {
                    "$className": "Folder",
                    "studio_runner": {"$path": "../studio_runner.luau"},
                    "harness": {"$path": "../harness.luau"},
                    "suites": {"$path": "../suites"},
                    "adapters": {"$path": "../adapters"},
                },
                "Src": {"$path": "../../src"},
            },
        },
    }
    proj_path = assemble.CACHE / "studio.project.json"
    proj_path.write_text(json.dumps(proj, indent=2) + "\n", encoding="utf-8")
    place_path = assemble.CACHE / "ion-bench-studio.rbxl"
    subprocess.run([rojo, "build", str(proj_path), "-o", str(place_path)], cwd=ROOT, check=True)
    driver = assemble.CACHE / "run_studio.luau"
    driver.write_text(
        'local RS = game:GetService("ReplicatedStorage")\n'
        'return require(RS.Bench.studio_runner).run()\n',
        encoding="utf-8",
    )
    proc = subprocess.run([*runner_cmd, "--place", str(place_path), "--script", str(driver)], capture_output=True, text=True)
    if proc.returncode != 0:
        sys.exit(f"Studio benchmark failed:\n{proc.stdout}\n{proc.stderr}")
    prefix = "[ion-studio-json] "
    for line in reversed(proc.stdout.splitlines()):
        if line.startswith(prefix):
            data = json.loads(line[len(prefix) :])
            out_path = BENCH / "studio_results.json"
            if not args.no_write:
                out_path.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
                print(f"wrote {out_path}")
            return
    sys.exit("error: missing [ion-studio-json] line from Studio runner")


def parse_args(argv: Sequence[str] | None = None) -> argparse.Namespace:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--runtime", choices=("luau", "studio"), default="luau")
    ap.add_argument("--flag", default="--codegen -O2", help="luau flags (e.g. '-O2' or '--codegen -O2')")
    ap.add_argument("--studio-runner", default=None)
    ap.add_argument("--track", choices=("a", "b", "c", "upstream", "gc", "all"), default="all")
    ap.add_argument("--passes", type=int, default=3)
    ap.add_argument("--filter", nargs="+", default=None, help="subset of adapters to run")
    ap.add_argument("--verify", action="store_true", help="run mandatory contract verification only")
    ap.add_argument("--aa-check", action="store_true", help="run identical-adapter A/A noise check")
    ap.add_argument("--out-prefix", default="", help="optional prefix for JSON output files (e.g. baseline_v01_)")
    ap.add_argument("--no-write", action="store_true", help="do not write JSON/SVG outputs")
    ap.add_argument("--no-chart", action="store_true", help="skip SVG rendering")
    return ap.parse_args(argv)


def collect_broken_rows(
    track_a: Sequence[dict[str, Any]],
    track_b: Sequence[dict[str, Any]],
    track_c: Sequence[dict[str, Any]],
    memory: dict[str, Any],
) -> list[dict[str, Any]]:
    """Return all timed rows or memory adapter reports that must block publication."""
    return (
        [r for r in track_a if r.get("status") in ("wrong", "error", "crash")]
        + [
            r
            for r in track_b
            if r.get("status") in TRACK_B_BLOCKING_STATUSES or r.get("workload") == "_subprocess"
        ]
        + [r for r in track_c if r.get("status") in ("wrong", "error", "crash")]
        + [
            {"suite": "memory", "adapter": name, **m}
            for name, m in memory.items()
            if m.get("status") != "ok"
        ]
    )


def main(argv: Sequence[str] | None = None) -> None:
    args = parse_args(argv)
    assemble.ensure()
    if args.runtime == "studio":
        run_studio(args)
        return

    luau_bin = assemble.find_tool("luau", "LUAU_BIN")
    meta, err = run_luau(luau_bin, args.flag, "meta")
    if err is not None or not isinstance(meta, dict):
        sys.exit(f"error: failed to read benchmark metadata: {err or meta}")

    names, manifests = discover_adapters(luau_bin, args.flag, args.filter)
    ok = verify_adapters(luau_bin, args.flag, names, meta["checks"])
    if not ok:
        sys.exit("error: contract verification failed; aborting without publishing results")
    if args.verify:
        return

    aa_info = None
    if args.aa_check and names:
        aa_info = run_aa_check(luau_bin, args.flag, names[0], meta["trackA"])

    track_a = run_track_a(luau_bin, args.flag, names, meta["trackA"], args.passes) if args.track in ("a", "all") else []
    track_b = run_track_b(luau_bin, args.flag, names, args.passes) if args.track in ("b", "all") else []
    track_c = (
        run_track_c(luau_bin, args.flag, names, meta["trackC"], args.passes)
        if args.track in ("c", "upstream", "all")
        else []
    )
    memory = run_memory(luau_bin, args.flag, names) if args.track in ("gc", "all") else {}

    # Block publishing if any timed row failed with a blocking failure or any memory report failed.
    broken = collect_broken_rows(track_a, track_b, track_c, memory)
    print_summary(track_a, track_b, track_c, memory)
    if broken:
        print(f"\nerror: {len(broken)} timed row(s) returned blocking failure(s) (wrong/error/timeout); refusing to overwrite published artifacts", file=sys.stderr)
        for b in broken[:10]:
            print(f"  {b}", file=sys.stderr)
        sys.exit(1)

    if args.no_write or (args.filter and not args.out_prefix):
        if args.filter and not args.no_write and not args.out_prefix:
            print("\n(filtered run: skipped overwriting published JSON/SVGs; pass --out-prefix to save)", file=sys.stderr)
        return

    meta_block = {
        "runtime": "luau",
        "flag": args.flag,
        "luauVersion": _detect_luau_version(luau_bin),
        "cpu": _detect_cpu(),
        "passes": args.passes,
        "aaNoise": aa_info,
        "manifests": manifests,
    }
    pref = args.out_prefix
    if track_a:
        (BENCH / f"{pref}results.json").write_text(
            json.dumps({"meta": meta_block, "rows": track_a}, indent=2) + "\n", encoding="utf-8"
        )
    if track_b:
        (BENCH / f"{pref}pareto.json").write_text(
            json.dumps({"meta": meta_block, "rows": track_b}, indent=2) + "\n", encoding="utf-8"
        )
    if track_c:
        suite_sums, overall_sum = compute_upstream_summaries(track_c)
        (BENCH / f"{pref}upstream.json").write_text(
            json.dumps(
                {
                    "meta": meta_block,
                    "suites": assemble.UPSTREAM_SUITE_PINS,
                    "suiteSummaries": suite_sums,
                    "overallGeomean": overall_sum,
                    "rows": track_c,
                },
                indent=2,
            )
            + "\n",
            encoding="utf-8",
        )
    if memory:
        (BENCH / f"{pref}memory.json").write_text(
            json.dumps({"meta": meta_block, "adapters": memory}, indent=2) + "\n", encoding="utf-8"
        )
    print(f"\nwrote JSON artifacts to {BENCH}", file=sys.stderr)

    if not args.no_chart and not pref:
        try:
            import chart

            chart.render_all()
        except ImportError as exc:
            print(f"warning: skipping chart rendering ({exc})", file=sys.stderr)


if __name__ == "__main__":
    main()
