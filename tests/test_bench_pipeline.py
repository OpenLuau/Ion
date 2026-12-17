#!/usr/bin/env python3
"""Unit tests for the Ion benchmark pipeline, statistical invariants, and SVG rendering."""

from __future__ import annotations

import math
from pathlib import Path
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET

BENCH_DIR = Path(__file__).resolve().parents[1] / "bench"
sys.path.insert(0, str(BENCH_DIR))

import benchmark  # noqa: E402
import chart  # noqa: E402


class TestBenchPipeline(unittest.TestCase):
    def test_summarize_samples_valid(self) -> None:
        stats = benchmark.summarize_samples([10.0, 20.0, 30.0, 40.0, 100.0])
        self.assertAlmostEqual(stats["medianUs"], 30.0)
        self.assertAlmostEqual(stats["minUs"], 10.0)
        self.assertGreaterEqual(stats["p95Us"], 40.0)
        self.assertEqual(stats["n"], 5)

    def test_summarize_samples_rejects_invalid(self) -> None:
        for bad in ([], [-1.0], [math.nan], [math.inf], [True]):
            with self.assertRaises(ValueError):
                benchmark.summarize_samples(bad)  # type: ignore[arg-type]

    def test_sticky_failure_and_dnf(self) -> None:
        self.assertEqual(benchmark.merge_sticky_status("ok", "wrong"), "wrong")
        self.assertEqual(benchmark.merge_sticky_status("wrong", "ok"), "wrong")
        self.assertEqual(benchmark.merge_sticky_status("error", "ok"), "error")
        # Intermittent resource DNF stays sticky too
        self.assertEqual(benchmark.merge_sticky_status("timeout", "ok"), "timeout")
        self.assertEqual(benchmark.merge_sticky_status("ok", "limit-exceeded"), "limit-exceeded")
        self.assertEqual(benchmark.merge_sticky_status("limit-exceeded", "wrong"), "wrong")

    def test_chart_renders_valid_svg_with_dark_mode(self) -> None:
        sample_results = {
            "meta": {"flag": "--codegen -O2", "luauVersion": "0.750.0", "cpu": "TestCPU", "passes": 2},
            "rows": [
                {"adapter": "ion", "case": "single_u8/upload", "group": "frame", "status": "ok", "medianUs": 15.0, "madPct": 4.0, "bytes": 400},
                {"adapter": "blink", "case": "single_u8/upload", "group": "frame", "status": "ok", "medianUs": 25.0, "madPct": 5.0, "bytes": 400},
                {"adapter": "packet", "case": "entities_burst/upload", "group": "burst", "status": "limit-exceeded", "bytes": None},
                {"adapter": "ion", "case": "entities_burst/upload", "group": "burst", "status": "ok", "medianUs": 1500.0, "madPct": 3.0, "bytes": 120000},
            ],
        }
        sample_memory = {
            "adapters": {
                "ion": {"status": "ok", "churnKB": 120.0, "liveKB": 32.0, "retainedKB": 16.0, "steadyKB": 0.0, "collectMedianUs": 400.0, "liveMedianUs": 300.0},
            }
        }
        sample_pareto = {
            "meta": {"flag": "--codegen -O2"},
            "rows": [
                {"workload": "entity_snapshot_100", "adapter": "ion", "variant": "ion_soa", "label": "Ion SoA", "status": "ok", "bytes": 2200, "zstdL1Est": 1300, "encodeMedianUs": 45.0, "decodeMedianUs": 50.0, "totalMedianUs": 95.0},
                {"workload": "entity_snapshot_100", "adapter": "blink", "variant": "blink", "label": "Blink", "status": "ok", "bytes": 4100, "zstdL1Est": 2100, "encodeMedianUs": 80.0, "decodeMedianUs": 90.0, "totalMedianUs": 170.0},
                {"workload": "entity_delta_10pct", "adapter": "ion", "variant": "ion_soa", "label": "Ion delta", "status": "ok", "bytes": 180, "zstdL1Est": 150, "encodeMedianUs": 20.0, "decodeMedianUs": 10.0, "totalMedianUs": 30.0},
                {"workload": "mtu_900_unreliable", "adapter": "ion", "variant": "ion_soa", "label": "Ion SoA", "status": "ok", "bytes": 890, "zstdL1Est": 700, "entitiesIn900B": 72, "encodeMedianUs": 30.0, "decodeMedianUs": 32.0, "totalMedianUs": 62.0},
            ],
        }
        with tempfile.TemporaryDirectory() as td:
            d = Path(td)
            s1 = chart.render_track_a_svg(sample_results, sample_memory, d / "chart.svg")
            s2 = chart.render_small_svg(sample_results, d / "small.svg")
            s3 = chart.render_pareto_svg(sample_pareto, d / "pareto.svg")
            for svg in (s1, s2, s3):
                ET.fromstring(svg)  # valid XML
                self.assertIn("prefers-color-scheme:dark", svg)
            self.assertIn(">0 B<", s3)
            self.assertNotIn(">0B<", s3)

    def test_upstream_svg_and_suite_geomeans(self) -> None:
        rows = [
            {"adapter": "ion_compiled", "case": "blink/entities_1000/upload", "suite": "blink", "suiteLabel": "Blink / QuickNet", "status": "ok", "medianUs": 1000.0, "bytes": 600000},
            {"adapter": "blink", "case": "blink/entities_1000/upload", "suite": "blink", "suiteLabel": "Blink / QuickNet", "status": "ok", "medianUs": 2000.0, "bytes": 603000},
            {"adapter": "packet", "case": "blink/entities_1000/upload", "suite": "blink", "suiteLabel": "Blink / QuickNet", "status": "limit-exceeded", "bytes": None},
            {"adapter": "ion_compiled", "case": "courier/tagged_unions", "suite": "courier", "suiteLabel": "Courier Schedule", "status": "ok", "medianUs": 50.0, "bytes": 3000},
            {"adapter": "blink", "case": "courier/tagged_unions", "suite": "courier", "suiteLabel": "Courier Schedule", "status": "ok", "medianUs": 75.0, "bytes": 3200},
            {"adapter": "packet", "case": "courier/tagged_unions", "suite": "courier", "suiteLabel": "Courier Schedule", "status": "unsupported", "bytes": None},
        ]
        suite_sums, overall_sum = benchmark.compute_upstream_summaries(rows)
        self.assertAlmostEqual(suite_sums["blink"]["adapters"]["ion_compiled"]["geomean"], 1.0)
        self.assertAlmostEqual(suite_sums["blink"]["adapters"]["blink"]["geomean"], 2.0)
        self.assertAlmostEqual(suite_sums["blink"]["adapters"]["packet"]["geomean"], benchmark.MAX_REL)
        self.assertEqual(suite_sums["blink"]["adapters"]["packet"]["completed"], 0)
        self.assertIsNone(suite_sums["courier"]["adapters"]["packet"]["geomean"])
        self.assertEqual(overall_sum["ion_compiled"]["completedCases"], 2)
        self.assertEqual(overall_sum["packet"]["completedCases"], 0)
        upstream = {
            "meta": {"flag": "--codegen -O2", "luauVersion": "0.750.0", "cpu": "TestCPU", "passes": 3},
            "suiteSummaries": suite_sums,
            "overallGeomean": overall_sum,
            "rows": rows,
        }
        with tempfile.TemporaryDirectory() as td:
            svg = chart.render_upstream_svg(upstream, Path(td) / "upstream.svg")
            ET.fromstring(svg)
            self.assertIn("prefers-color-scheme:dark", svg)
            self.assertIn("Blink / QuickNet", svg)

    def test_track_c_dnf_applies_10x_penalty(self) -> None:
        # An adapter that completes 1 fast case and hits limit-exceeded on the heavy case must receive
        # the 10x DNF penalty (sqrt(1.0 * 10.0) ~= 3.162x), never an unpenalized 1.0x!
        rows = [
            {"adapter": "ion", "case": "s/light", "suite": "s", "suiteLabel": "Suite S", "status": "ok", "medianUs": 100.0},
            {"adapter": "ion", "case": "s/heavy", "suite": "s", "suiteLabel": "Suite S", "status": "ok", "medianUs": 1000.0},
            {"adapter": "blink", "case": "s/light", "suite": "s", "suiteLabel": "Suite S", "status": "ok", "medianUs": 200.0},
            {"adapter": "blink", "case": "s/heavy", "suite": "s", "suiteLabel": "Suite S", "status": "ok", "medianUs": 2000.0},
            {"adapter": "packet", "case": "s/light", "suite": "s", "suiteLabel": "Suite S", "status": "ok", "medianUs": 100.0},
            {"adapter": "packet", "case": "s/heavy", "suite": "s", "suiteLabel": "Suite S", "status": "limit-exceeded"},
        ]
        suite_sums, overall_sum = benchmark.compute_upstream_summaries(rows)
        packet_geo = suite_sums["s"]["adapters"]["packet"]["geomean"]
        blink_geo = suite_sums["s"]["adapters"]["blink"]["geomean"]
        self.assertAlmostEqual(packet_geo, math.sqrt(1.0 * benchmark.MAX_REL))
        self.assertGreater(packet_geo, blink_geo)
        self.assertEqual(suite_sums["s"]["adapters"]["packet"]["completed"], 1)
        self.assertEqual(overall_sum["packet"]["completedCases"], 1)

    def test_track_b_failed_subprocess_records_sticky_error_and_blocks_publish(self) -> None:
        from unittest import mock

        def fake_run_luau(_bin: str, _flag: str, cmd: str, adapter: str):
            self.assertEqual(cmd, "trackb")
            if adapter == "bad_adapter":
                return None, ("error", "simulated trackb crash")
            return {
                "status": "ok",
                "rows": [
                    {
                        "workload": "hostile_decode",
                        "adapter": adapter,
                        "variant": adapter,
                        "label": adapter,
                        "status": "ok",
                        "bytes": 0,
                        "leakedCallbacks": 2 if calls[adapter] == 2 else 0,
                        "hostileFrames": 600,
                        "encodeSamplesUs": [0.0],
                        "decodeSamplesUs": [10.0, 12.0],
                    }
                ],
            }, None

        calls = {"good_adapter": 0, "bad_adapter": 0}

        def counting_run_luau(luau_bin: str, flag: str, cmd: str, adapter: str):
            calls[adapter] += 1
            return fake_run_luau(luau_bin, flag, cmd, adapter)

        with mock.patch.object(benchmark, "run_luau", side_effect=counting_run_luau):
            rows = benchmark.run_track_b("luau", "-O2", ["good_adapter", "bad_adapter"], passes=2)

        bad_rows = [r for r in rows if r["adapter"] == "bad_adapter"]
        self.assertEqual(len(bad_rows), 1)
        self.assertEqual(bad_rows[0]["status"], "error")
        self.assertIn("simulated trackb crash", bad_rows[0]["detail"])

        good_rows = [r for r in rows if r["adapter"] == "good_adapter"]
        self.assertEqual(len(good_rows), 1)
        # Aggregating leakedCallbacks across passes takes max instead of freezing pass 1 (0 vs 2 -> 2)
        self.assertEqual(good_rows[0]["leakedCallbacks"], 2)
        self.assertEqual(good_rows[0]["hostileFrames"], 600)

        broken = benchmark.collect_broken_rows([], rows, [], {})
        self.assertEqual(len(broken), 1)
        self.assertEqual(broken[0]["adapter"], "bad_adapter")

    def test_track_b_pass2_timeout_marks_rows_non_publishable_and_blocks_publish(self) -> None:
        from unittest import mock

        calls = {"good_adapter": 0, "flaky_adapter": 0}

        def fake_run_luau(_bin: str, _flag: str, cmd: str, adapter: str):
            self.assertEqual(cmd, "trackb")
            calls[adapter] += 1
            if adapter == "flaky_adapter" and calls[adapter] == 2:
                return None, ("timeout", "killed at 60s cap")
            return {
                "status": "ok",
                "rows": [
                    {
                        "workload": "entity_snapshot_100",
                        "adapter": adapter,
                        "variant": adapter,
                        "label": adapter,
                        "status": "ok",
                        "bytes": 2953,
                        "encodeSamplesUs": [20.0, 22.0],
                        "decodeSamplesUs": [24.0, 26.0],
                    }
                ],
            }, None

        with mock.patch.object(benchmark, "run_luau", side_effect=fake_run_luau):
            rows = benchmark.run_track_b("luau", "-O2", ["good_adapter", "flaky_adapter"], passes=2)

        good_rows = [r for r in rows if r["adapter"] == "good_adapter"]
        self.assertEqual(len(good_rows), 1)
        self.assertEqual(good_rows[0]["status"], "ok")
        self.assertAlmostEqual(good_rows[0]["encodeMedianUs"], 21.0)
        self.assertAlmostEqual(good_rows[0]["decodeMedianUs"], 25.0)

        flaky_rows = [r for r in rows if r["adapter"] == "flaky_adapter"]
        self.assertEqual(len(flaky_rows), 2)
        for r in flaky_rows:
            self.assertEqual(r["status"], "timeout")
            self.assertIn("killed at 60s cap", r["detail"])
            self.assertNotIn("encodeMedianUs", r)
            self.assertNotIn("decodeMedianUs", r)
            self.assertNotIn("totalMedianUs", r)
            self.assertNotIn("madPct", r)

        broken = benchmark.collect_broken_rows([], rows, [], {})
        self.assertEqual(len(broken), 2)
        self.assertTrue(all(b["adapter"] == "flaky_adapter" for b in broken))
        self.assertTrue(all(b["status"] == "timeout" for b in broken))

    def test_memory_error_blocks_publication(self) -> None:
        memory = {
            "ion": {"status": "ok", "churnKB": 50.0, "liveKB": 20.0, "retainedKB": 10.0, "steadyKB": 0.0, "collectMedianUs": 100.0, "liveMedianUs": 80.0},
            "broken_adapter": {"status": "error", "detail": "memory subprocess crashed"},
        }
        broken = benchmark.collect_broken_rows([], [], [], memory)
        self.assertEqual(len(broken), 1)
        self.assertEqual(broken[0]["suite"], "memory")
        self.assertEqual(broken[0]["adapter"], "broken_adapter")
        self.assertEqual(broken[0]["status"], "error")


if __name__ == "__main__":
    unittest.main()
