#!/usr/bin/env python3
"""Render benchmark JSON artifacts into adaptive light/dark SVGs.

Visual language and perceptual OKLCH spectrum mirror `luau-reactivity-benchmark`:
  - bench/chart.svg       (Track A matched-semantics breakdown + teardown & GC + memory)
  - bench/chart-small.svg (Compact README hero card at full 960px scale)
  - bench/pareto.svg      (Track B 2D Pareto frontier: wire bytes vs encode+decode us + 900 B MTU)
  - bench/upstream.svg    (Track C external competitor benchmark suites)
"""

from __future__ import annotations

from collections.abc import Callable, Sequence
from dataclasses import dataclass, field
import html
import json
import math
from pathlib import Path
import re
from typing import Any

BENCH = Path(__file__).resolve().parent
RESULTS_PATH = BENCH / "results.json"
PARETO_PATH = BENCH / "pareto.json"
UPSTREAM_PATH = BENCH / "upstream.json"
MEMORY_PATH = BENCH / "memory.json"
OUT_CHART = BENCH / "chart.svg"
OUT_SMALL = BENCH / "chart-small.svg"
OUT_PARETO = BENCH / "pareto.svg"
OUT_UPSTREAM = BENCH / "upstream.svg"

# ---- adapter metadata ------------------------------------------------------------

# (scope, name, version) for `scope/name version` hero gutter labels
ADAPTER_META: dict[str, tuple[str, str, str]] = {
    "ion_compiled": ("openluau", "ion", "2.0 aot"),
    "ion": ("openluau", "ion", "2.0"),
    "ion_v1": ("openluau", "ion", "0.1.0"),
    "blink": ("1axen", "blink", "0.18.9"),
    "zap": ("red-blox", "zap", "0.6.29"),
    "bytenet": ("ffrostfall", "bytenet", "0.4.3"),
    "packet": ("suphis", "packet", "1.0.0"),
    "raw_buffer": ("", "raw buffer", "ceiling"),
}

SHORT_NAME: dict[str, str] = {
    "ion_compiled": "ion aot",
    "ion": "ion",
    "ion_v1": "ion 0.1",
    "blink": "blink",
    "zap": "zap",
    "bytenet": "bytenet",
    "packet": "packet",
    "raw_buffer": "raw buf",
}

DISPLAY_NAME: dict[str, str] = {
    "ion": "Ion v0.2",
    "ion_compiled": "Ion v0.2 (AOT)",
    "ion_v1": "Ion v0.1",
    "raw_buffer": "raw buffer",
    "blink": "Blink 0.18.9",
    "zap": "Zap 0.6.29",
    "bytenet": "ByteNet 0.4.3",
    "packet": "Packet 1.0.0",
}

DNF_LABEL: dict[str, str] = {
    "limit-exceeded": ">8 KB limit",
    "unsupported": "unsupported",
    "timeout": "timeout",
    "overflow": "stack overflow",
    "table-overflow": "table overflow",
    "oom": "out of memory",
    "wrong": "wrong value",
    "error": "error",
}

# ---- geometry --------------------------------------------------------------------

W = 960
GUTTER = 200
MAX_REL = 10.0
TICKS = (1, 2, 4, 6, 8, 10)

BAR_H = 14
BAR_GAP = 4
GROUP_PAD = 9
SUITE_HEAD = 30
HERO_BAR_H = 22
HERO_GAP = 7


@dataclass(frozen=True)
class Layout:
    m_t: int = 24
    m_l: int = 24
    m_r: int = 24
    gutter: int = GUTTER
    w: int = W
    max_rel: float = MAX_REL

    @property
    def x0(self) -> int:
        return self.m_l + self.gutter

    @property
    def x1(self) -> int:
        return self.w - self.m_r

    @property
    def plot_w(self) -> int:
        return self.x1 - self.x0

    def xrel(self, v: float) -> float:
        return self.x0 + min(max(v, 0.0), self.max_rel) / self.max_rel * self.plot_w


@dataclass
class Canvas:
    front: list[str] = field(default_factory=list)
    behind: list[str] = field(default_factory=list)
    group_index: int = 0


@dataclass(frozen=True)
class _MemorySpec:
    rowname: str
    field_name: str
    fmt: Callable[[float], str]
    cap_kb: float | None = None


# ---- perceptual OKLCH spectrum ---------------------------------------------------


def _oklch_to_hex(L: float, C: float, H: float) -> str:
    h = math.radians(H)
    a, b = C * math.cos(h), C * math.sin(h)

    l_ = L + 0.3963377774 * a + 0.2158037573 * b
    m_ = L - 0.1055613458 * a - 0.0638541728 * b
    s_ = L - 0.0894841775 * a - 1.2914855480 * b
    l, m, s = l_**3, m_**3, s_**3

    r = +4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s
    g = -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s
    bl = -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s

    def to_srgb(u: float) -> int:
        u = max(0.0, min(1.0, u))
        u = 1.055 * u ** (1 / 2.4) - 0.055 if u > 0.0031308 else 12.92 * u
        return round(max(0.0, min(1.0, u)) * 255)

    return f"#{to_srgb(r):02X}{to_srgb(g):02X}{to_srgb(bl):02X}"


def rainbow(n: int, L: float = 0.52, C: float = 0.17) -> list[str]:
    """Generate `n` perceptual OKLCH bar colors with WCAG AA contrast against white text."""
    if n <= 0:
        return []
    return [_oklch_to_hex(L, C, 360.0 * (i / n)) for i in range(n)]


# Matching-lightness neutral OKLCH slate for the hand-tuned `raw_buffer` ceiling
RAW_COLOR = _oklch_to_hex(0.52, 0.02, 250.0)
FRONTIER_LIGHT = _oklch_to_hex(0.52, 0.17, 0.0)
FRONTIER_DARK = _oklch_to_hex(0.68, 0.17, 0.0)


# Canonical library order for stable cross-chart OKLCH color identity
CANONICAL_ADAPTER_COLORS: dict[str, str] = dict(
    zip(
        ("ion_compiled", "ion", "ion_v1", "blink", "zap", "bytenet", "packet"),
        rainbow(7),
    )
)


def assign_colors(ordered_keys: Sequence[str], *, raw_prefix: str = "raw_buffer") -> dict[str, str]:
    """Assign stable perceptual OKLCH colors by library identity (falling back to evenly spaced rainbow for custom variants)."""
    cols: dict[str, str] = {}
    unknown = [k for k in ordered_keys if not k.startswith(raw_prefix) and k not in CANONICAL_ADAPTER_COLORS]
    if unknown:
        libs = [k for k in ordered_keys if not k.startswith(raw_prefix)]
        cols = dict(zip(libs, rainbow(len(libs))))
        # Keep canonical hues for known base adapters even inside mixed variant lists
        for k in libs:
            if k in CANONICAL_ADAPTER_COLORS:
                cols[k] = CANONICAL_ADAPTER_COLORS[k]
    else:
        for k in ordered_keys:
            if not k.startswith(raw_prefix):
                cols[k] = CANONICAL_ADAPTER_COLORS[k]
    for k in ordered_keys:
        if k not in cols:
            cols[k] = RAW_COLOR
    return cols


# ---- formatting ------------------------------------------------------------------


def esc(val: object) -> str:
    return html.escape(str(val))


def label_for(name: str) -> str:
    return DISPLAY_NAME.get(name, name)


def short_for(name: str) -> str:
    return SHORT_NAME.get(name, name)


def fmt_us(us: float) -> str:
    if us >= 1000:
        return f"{us / 1000:.2f} ms"
    if us >= 100:
        return f"{us:.0f} µs"
    if us >= 10:
        return f"{us:.1f} µs"
    return f"{us:.2f} µs"


def fmt_bytes(b: int | float | None) -> str:
    if b is None:
        return "-"
    if b >= 1024 * 1024:
        return f"{b / (1024 * 1024):.2f} MiB"
    if b >= 1024:
        return f"{b / 1024:.1f} KiB"
    return f"{int(b)} B"


def fmt_kb(kb: float) -> str:
    if kb >= 1024:
        return f"{kb / 1024:.2f} MB"
    if kb < 10:
        return f"{kb:.1f} KB"
    return f"{kb:.0f} KB"


def fmt_mult(v: float) -> str:
    return f"{v:.1f}×" if v < 10 else f"{v:.0f}×"


def fmt_hero_mult(v: float) -> str:
    return f"{v:.2f}×" if v < 10 else f"{v:.1f}×"


def format_cpu(raw: str) -> str:
    """Shorten a raw CPU model string for the chart subtitle."""
    cpu = raw.replace("(R)", "").replace("(TM)", "")
    cpu = re.sub(r"\b\d+-Core Processor\b", "", cpu, flags=re.IGNORECASE)
    cpu = re.sub(r"\bProcessor\b", "", cpu, flags=re.IGNORECASE)
    cpu = re.sub(r"\s*@\s*[\d.]+\s*[GM]Hz\b.*$", "", cpu, flags=re.IGNORECASE)
    cpu = re.sub(r"\bCPU\b", "", cpu, flags=re.IGNORECASE)
    cpu = re.sub(r"\bw/\s+.*$", "", cpu, flags=re.IGNORECASE)
    cpu = re.sub(r"\s+", " ", cpu).strip()
    if len(cpu) > 28:
        head = cpu[:29]
        cpu = head.rsplit(" ", 1)[0].rstrip() if " " in head else cpu[:28].rstrip()
    return cpu


def _format_hero_name(adapter: str) -> str:
    meta = ADAPTER_META.get(adapter)
    if meta is None:
        return esc(label_for(adapter))
    scope, name, ver = meta
    name_svg = f'<tspan class="tm">{esc(scope)}/</tspan>{esc(name)}' if scope else esc(name)
    ver_svg = f'<tspan class="tm s85" font-weight="500" dx="5">{esc(ver)}</tspan>' if ver else ""
    return f"{name_svg}{ver_svg}"


# ---- shared SVG primitives -------------------------------------------------------


def make_defs() -> str:
    style = (
        "<style>"
        "text{font-family:'Inter','Segoe UI',system-ui,-apple-system,sans-serif;-webkit-font-smoothing:antialiased}"
        ".mono{font-family:ui-monospace,'SF Mono',Menlo,Consolas,monospace}"
        ".bg{fill:#fff}.plotbg{fill:#f8fafc;stroke:#e6e9ed;stroke-width:1}"
        ".tt{fill:#11181c}.tm{fill:#697177}.tl{fill:#3a4248}.tw{fill:#fff}"
        ".grid{stroke:#e6e9ed;stroke-width:1;stroke-dasharray:2 4}"
        ".gridkey{stroke:#c3cbd2;stroke-width:1}"
        ".zebra{fill:#11181c;opacity:.022}"
        ".b{font-weight:700}.b6{font-weight:600}"
        ".e{text-anchor:end}.m{text-anchor:middle}"
        ".o9{opacity:.96}.o7{opacity:.88}"
        ".s83{font-size:8.3px}.s85{font-size:8.5px}.s9{font-size:9px}.s93{font-size:9.3px}"
        ".s95{font-size:9.5px}.s10{font-size:10px}.s105{font-size:10.5px}.s11{font-size:11px}"
        ".s125{font-size:12.5px}.s13{font-size:13px}"
        ".dnfbg{fill:#f6e4e3}.dnfln{stroke:#d99b98;stroke-width:2}"
        ".dnf{fill:#9b1c1c;font-weight:700;paint-order:stroke;stroke:#f6e4e3;stroke-width:2.6px;stroke-linejoin:round}"
        ".dnfr{fill:url(#dnf);stroke:#d99b98;stroke-width:.8px}"
        f".frontier{{fill:none;stroke:{FRONTIER_LIGHT};stroke-width:1.8;stroke-dasharray:4 3;opacity:.9}}"
        ".halo{paint-order:stroke;stroke:#f8fafc;stroke-width:3.5px;stroke-linejoin:round}"
        ".bghalo{paint-order:stroke;stroke:#fff;stroke-width:2.8px;stroke-linejoin:round}"
        ".zhalo{paint-order:stroke;stroke:#fafafa;stroke-width:2.8px;stroke-linejoin:round}"
        ".dot{stroke:#f8fafc;stroke-width:1.3}"
        ".leader{stroke:#697177;stroke-width:1;stroke-opacity:0.7}"
        "@media (prefers-color-scheme:dark){"
        ".bg{fill:#0d1117}.plotbg{fill:#131920;stroke:#21262d}"
        ".tt{fill:#e6edf3}.tm{fill:#8b949e}.tl{fill:#c3cbd6}"
        ".grid{stroke:#21262d}.gridkey{stroke:#3a434d}"
        ".zebra{fill:#fff;opacity:.025}"
        ".dnfbg{fill:#2b1517}.dnfln{stroke:#6e2c30}.dnfr{stroke:#6e2c30}"
        ".dnf{fill:#ff8e88;stroke:#2b1517}"
        f".frontier{{stroke:{FRONTIER_DARK}}}"
        ".halo{stroke:#131920}.bghalo{stroke:#0d1117}.zhalo{stroke:#13171d}"
        ".dot{stroke:#131920}.leader{stroke:#8b949e;stroke-opacity:0.75}"
        "}"
        "</style>"
    )
    return (
        "<defs>"
        + style
        + '<linearGradient id="capgrad" x1="0" y1="0" x2="1" y2="0">'
        '<stop offset="0" stop-color="#fff"/><stop offset="0.86" stop-color="#fff"/>'
        '<stop offset="1" stop-color="#fff" stop-opacity="0.18"/></linearGradient>'
        '<mask id="capfade" maskContentUnits="objectBoundingBox">'
        '<rect width="1" height="1" fill="url(#capgrad)"/></mask>'
        '<pattern id="dnf" width="6" height="6" patternUnits="userSpaceOnUse" patternTransform="rotate(45)">'
        '<rect width="6" height="6" class="dnfbg"/><line x1="0" y1="0" x2="0" y2="6" class="dnfln"/></pattern>'
        "</defs>"
    )


def _document(body: str, h: int, aria_label: str, w: int = W) -> str:
    return (
        f'<svg xmlns="http://www.w3.org/2000/svg" width="{w}" height="{h}" '
        f'viewBox="0 0 {w} {h}" role="img" aria-label="{esc(aria_label)}">'
        + make_defs()
        + f'<rect x="0" y="0" width="{w}" height="{h}" class="bg"/>'
        + body
        + "</svg>\n"
    )


def _draw_bar(
    canvas: Canvas,
    layout: Layout,
    by: float,
    color: str,
    rel: float,
    h: int = BAR_H,
    rx: int = 3,
) -> float:
    w = max(2.5, layout.xrel(rel) - layout.x0)
    mask = ' mask="url(#capfade)"' if rel > layout.max_rel else ""
    canvas.front.append(
        f'<rect x="{layout.x0}" y="{by}" width="{w:.1f}" height="{h}" rx="{rx}" fill="{color}"{mask}/>'
    )
    return w


def _draw_bar_label(
    canvas: Canvas,
    layout: Layout,
    by: float,
    name: str,
    mult: str,
    amount: str,
    w: float,
    h: int = BAR_H,
    *,
    on_zebra: bool = False,
) -> None:
    cy = by + h / 2 + 3.3
    text = f"{name} {mult} {amount}" if mult else f"{name} {amount}"
    inside = w > 24 + 5.1 * len(text)
    if inside:
        mult_svg = f'<tspan class="b" dx="5">{esc(mult)}</tspan>' if mult else ""
        canvas.front.append(
            f'<text x="{layout.x0 + 9}" y="{cy:.1f}" class="tw s93">'
            f'<tspan class="o9">{esc(name)}</tspan>{mult_svg}'
            f'<tspan class="o7 s83" dx="5">{esc(amount)}</tspan></text>'
        )
    else:
        halo_cls = "zhalo" if on_zebra else "bghalo"
        mult_svg = f'<tspan class="tt b" dx="5">{esc(mult)}</tspan>' if mult else ""
        canvas.front.append(
            f'<text x="{layout.x0 + w + 7:.1f}" y="{cy:.1f}" class="tl s93 {halo_cls}">'
            f"<tspan>{esc(name)}</tspan>{mult_svg}"
            f'<tspan class="tm s83" dx="5">{esc(amount)}</tspan></text>'
        )


def _draw_group_head(
    canvas: Canvas,
    layout: Layout,
    gy: float,
    n: int,
    label: str,
    sublabel: str,
) -> int:
    gh = n * BAR_H + max(0, n - 1) * BAR_GAP
    if canvas.group_index % 2 == 1:
        canvas.behind.append(
            f'<rect x="{layout.m_l}" y="{gy - 4:.1f}" width="{layout.w - layout.m_l - layout.m_r}" '
            f'height="{gh + 8:.1f}" rx="4" class="zebra"/>'
        )
    canvas.group_index += 1
    y_main = gy + gh / 2 + (1.0 if sublabel else 3.5)
    canvas.front.append(
        f'<text x="{layout.x0 - 14}" y="{y_main:.1f}" class="tl mono e b6 s105">{esc(label)}</text>'
    )
    if sublabel:
        canvas.front.append(
            f'<text x="{layout.x0 - 14}" y="{gy + gh / 2 + 13:.1f}" class="tm mono e s85">{esc(sublabel)}</text>'
        )
    return gh


def _draw_section_head(canvas: Canvas, layout: Layout, y: float, title: str, sub: str) -> float:
    canvas.front.append(
        f'<text x="{layout.m_l}" y="{y + 14}" class="tt b s13">{esc(title)}'
        f'<tspan class="tm s11" font-weight="500" dx="8">{esc(sub)}</tspan></text>'
    )
    return y + SUITE_HEAD


def _render_grid(layout: Layout, y_top: float, y_bottom: float, ticks: Sequence[int] = TICKS) -> list[str]:
    return [
        f'<line x1="{layout.xrel(t):.1f}" y1="{y_top}" x2="{layout.xrel(t):.1f}" y2="{y_bottom:.1f}" '
        f'class="{"gridkey" if t == 1 else "grid"}"/>'
        for t in ticks
        if t <= layout.max_rel
    ]


def _render_header(
    canvas: Canvas,
    layout: Layout,
    title: str,
    meta: dict[str, Any],
    desc_tail: str,
    *,
    show_axis: bool = True,
    axis_label: str = "relative time (lower is faster)",
    ticks: Sequence[int] = TICKS,
) -> float:
    canvas.front.append(
        f'<text x="{layout.m_l}" y="{16 + layout.m_t}" font-size="23" font-weight="800" class="tt">'
        f"{esc(title)}</text>"
    )
    lver = str(meta.get("luauVersion") or "").strip()
    flag = str(meta.get("flag") or "-O2").strip()
    cpu = format_cpu(str(meta.get("cpu") or ""))
    luau_label = f"headless luau {esc(lver)} " if lver and lver != "luau" else "headless luau "
    cpu_seg = f" · {esc(cpu)}" if cpu else ""
    canvas.front.append(
        f'<text x="{layout.m_l}" y="{37 + layout.m_t}" class="tm s125">{luau_label}'
        f'<tspan class="mono">{esc(flag)}</tspan>'
        f"{cpu_seg} · {esc(desc_tail)}</text>"
    )
    if not show_axis:
        return 54 + layout.m_t
    y = 60 + layout.m_t
    for t in ticks:
        if t <= layout.max_rel:
            canvas.front.append(f'<text x="{layout.xrel(t):.1f}" y="{y}" class="tm mono m s95">{t}×</text>')
    canvas.front.append(f'<text x="{layout.x0 - 14}" y="{y}" class="tm e s95">{esc(axis_label)}</text>')
    return y + 6


def _render_hero(
    canvas: Canvas,
    layout: Layout,
    axis_top: float,
    adapters: Sequence[str],
    colors: dict[str, str],
    geo: dict[str, float | None],
    comp: dict[str, tuple[int, int]],
    right_note: str,
) -> float:
    y = axis_top + 18
    canvas.front.append(
        f'<text x="{layout.m_l}" y="{y}" class="tl b s11" letter-spacing="0.5">OVERALL · GEOMETRIC MEAN</text>'
    )
    canvas.front.append(f'<text x="{layout.x1}" y="{y}" class="tm e s10">{esc(right_note)}</text>')
    y += 12
    for a in adapters:
        g = geo.get(a)
        done, total = comp.get(a, (0, 0))
        cy = y + HERO_BAR_H / 2 + 4.5
        canvas.front.append(
            f'<text x="{layout.x0 - 12}" y="{cy:.1f}" class="tt b e s125">{_format_hero_name(a)}</text>'
        )
        if g is None:
            canvas.front.append(
                f'<rect x="{layout.x0}" y="{y}" width="{layout.plot_w}" height="{HERO_BAR_H}" rx="4" class="dnfr"/>'
                f'<text x="{layout.x0 + 10}" y="{cy:.1f}" class="dnf s125">DNF</text>'
            )
        else:
            w = _draw_bar(canvas, layout, y, colors[a], g, HERO_BAR_H, 4)
            label = fmt_hero_mult(g)
            partial = f"{done}/{total}" if total > 0 and done < total else ""
            full_len = len(label) + (len(partial) + 2 if partial else 0)
            if w > 18 + 7.2 * full_len:
                p_svg = f'<tspan class="o7 s95" font-weight="500" dx="6">{esc(partial)}</tspan>' if partial else ""
                canvas.front.append(
                    f'<text x="{layout.x0 + 10}" y="{cy:.1f}" class="tw b s125">{esc(label)}{p_svg}</text>'
                )
            else:
                p_svg = f'<tspan class="tm s95" font-weight="500" dx="5">{esc(partial)}</tspan>' if partial else ""
                canvas.front.append(
                    f'<text x="{layout.x0 + w + 8:.1f}" y="{cy:.1f}" class="tt b s125">{esc(label)}{p_svg}</text>'
                )
        y += HERO_BAR_H + HERO_GAP
    return y


def _render_footer_lines(layout: Layout, total_h: int, lines: Sequence[str]) -> str:
    n = len(lines)
    out: list[str] = []
    for i, line in enumerate(lines):
        y = total_h - 11 - (n - 1 - i) * 14
        out.append(f'<text x="{layout.m_l}" y="{y}" class="tm s95">{esc(line)}</text>')
    return "".join(out)


# ---- Track A statistics ----------------------------------------------------------


def compute_geomeans(
    rows: Sequence[dict[str, Any]],
    *,
    exclude_baselines: bool = False,
) -> tuple[list[str], dict[str, dict[str, dict[str, Any]]], dict[str, float | None], dict[str, tuple[int, int]]]:
    """Group Track A rows by case and compute equal-weight geometric mean of relative times.

    Adapters that complete all rows receive an exact geomean; adapters with limit/resource DNFs
    receive both a completion counter `(done, total)` and a penalized geomean charging `MAX_REL` (10x) per DNF.
    """
    order: list[str] = []
    grouped: dict[str, dict[str, dict[str, Any]]] = {}
    adapters: list[str] = []
    for r in rows:
        a = r["adapter"]
        if exclude_baselines and a == "raw_buffer":
            continue
        if a not in adapters:
            adapters.append(a)
        c = r["case"]
        if c not in grouped:
            order.append(c)
            grouped[c] = {}
        grouped[c][a] = r

    geo: dict[str, float | None] = {}
    comp: dict[str, tuple[int, int]] = {}
    for a in adapters:
        logs: list[float] = []
        done = 0
        total = 0
        for c in order:
            grp = grouped[c]
            lib_times = [
                r["medianUs"]
                for name, r in grp.items()
                if r["status"] == "ok" and name != "raw_buffer"
            ]
            if not lib_times:
                lib_times = [r["medianUs"] for r in grp.values() if r["status"] == "ok"]
            if not lib_times:
                continue
            ref = max(min(lib_times), 1e-9)
            total += 1
            r = grp.get(a)
            if r and r["status"] == "ok":
                done += 1
                ratio = max(r["medianUs"], 1e-9) / ref
                logs.append(math.log(ratio))
            else:
                logs.append(math.log(MAX_REL))
        comp[a] = (done, total)
        geo[a] = math.exp(sum(logs) / len(logs)) if logs else None
    return order, grouped, geo, comp


def _rank_adapters(adapters: Sequence[str], geo: dict[str, float | None]) -> list[str]:
    return sorted(
        adapters,
        key=lambda a: (
            1 if a == "raw_buffer" else 0,
            geo.get(a) if geo.get(a) is not None else 1e9,
            a,
        ),
    )


# ---- Track A: chart.svg & chart-small.svg ----------------------------------------


def _render_memory_row(
    canvas: Canvas,
    layout: Layout,
    y: float,
    spec: _MemorySpec,
    adapters: Sequence[str],
    colors: dict[str, str],
    entries: dict[str, dict[str, Any]],
) -> float:
    vals = {a: entries[a].get(spec.field_name) for a in adapters if a in entries}
    best: float | None = None
    if spec.cap_kb is None:
        lib_vals = [float(v) for a, v in vals.items() if a != "raw_buffer" and v is not None and float(v) > 0]
        if not lib_vals:
            lib_vals = [float(v) for v in vals.values() if v is not None and float(v) > 0]
        best = min(lib_vals, default=None)

    present = [a for a in adapters if a in entries]
    on_zebra = canvas.group_index % 2 == 1
    gh = _draw_group_head(canvas, layout, y, len(present), spec.rowname, spec.fmt(best) if best is not None else "")
    by = y
    for a in present:
        raw = vals[a]
        v = float(raw) if raw is not None else None
        if spec.cap_kb is None:
            rel = (v / best) if (v is not None and v > 0 and best) else 0.0
        else:
            rel = (v / spec.cap_kb) * layout.max_rel if (v is not None and v > 0 and spec.cap_kb > 0) else 0.0
        w = _draw_bar(canvas, layout, by, colors[a], rel)
        _draw_bar_label(
            canvas,
            layout,
            by,
            short_for(a),
            fmt_mult(rel) if (best is not None and v is not None and v > 0) else "",
            spec.fmt(v) if v is not None else "n/a",
            w,
            on_zebra=on_zebra,
        )
        by += BAR_H + BAR_GAP
    return y + gh + GROUP_PAD


def _render_gc_and_memory(
    canvas: Canvas,
    layout: Layout,
    y: float,
    adapters: Sequence[str],
    colors: dict[str, str],
    memory: dict[str, Any] | None,
) -> tuple[float, list[tuple[float, float]]]:
    mem_adapters = (memory or {}).get("adapters") or {}
    entries = {
        a: mem_adapters[a]
        for a in adapters
        if a in mem_adapters and isinstance(mem_adapters[a], dict) and mem_adapters[a].get("status") == "ok"
    }
    if not entries:
        return y, []

    bands: list[tuple[float, float]] = []

    # Teardown & GC timing rows (relative to fastest library)
    y = _draw_section_head(
        canvas,
        layout,
        y,
        "teardown & GC",
        "reclaim pause and live-graph tracing time · excluded from geomean",
    )
    gc_top = y - 4
    gc_specs = (
        _MemorySpec("collect", "collectMedianUs", fmt_us),
        _MemorySpec("live trace", "liveMedianUs", fmt_us),
    )
    for spec in gc_specs:
        y = _render_memory_row(canvas, layout, y, spec, adapters, colors, entries)
    bands.append((gc_top, y - GROUP_PAD + 4))
    y += 8

    # Memory footprint & leak rows (churn/live relative to leanest library; retention scaled to leanest live heap)
    lib_live = [
        float(entries[a]["liveKB"])
        for a in entries
        if a != "raw_buffer" and entries[a].get("liveKB") is not None and float(entries[a]["liveKB"]) > 0
    ]
    if not lib_live:
        lib_live = [float(v["liveKB"]) for v in entries.values() if v.get("liveKB") is not None and float(v["liveKB"]) > 0]
    cap_kb = min(lib_live, default=1024.0)

    y = _draw_section_head(
        canvas,
        layout,
        y,
        "memory",
        f"200-burst churn · × leanest library, retention scaled to {fmt_kb(cap_kb)} · excluded from geomean",
    )
    mem_top = y - 4
    mem_grid_bottom = mem_top
    mem_specs = (
        _MemorySpec("churn", "churnKB", fmt_kb),
        _MemorySpec("live heap", "liveKB", fmt_kb),
        _MemorySpec("retained", "retainedKB", fmt_kb, cap_kb),
        _MemorySpec("steady leak", "steadyKB", fmt_kb, cap_kb),
    )
    for spec in mem_specs:
        y = _render_memory_row(canvas, layout, y, spec, adapters, colors, entries)
        if spec.cap_kb is None:
            mem_grid_bottom = y - GROUP_PAD + 4
    if mem_grid_bottom > mem_top:
        bands.append((mem_top, mem_grid_bottom))
    return y + 8, bands


def render_track_a_svg(
    results: dict[str, Any],
    memory: dict[str, Any] | None,
    out_path: Path = OUT_CHART,
) -> str:
    rows = results.get("rows") or []
    meta = results.get("meta") or {}
    order, grouped, geo, comp = compute_geomeans(rows)
    all_adapters = _rank_adapters(list(geo.keys()), geo)
    colors = assign_colors(all_adapters)
    layout = Layout()

    canvas = Canvas()
    passes = int(meta.get("passes") or 3)
    axis_top = _render_header(
        canvas,
        layout,
        "Ion networking benchmark",
        meta,
        f"process-isolated · {passes} passes · normalized per row to fastest library (shorter = faster)",
    )
    n_rows = len(order)
    hero_bottom = _render_hero(
        canvas,
        layout,
        axis_top,
        all_adapters,
        colors,
        geo,
        comp,
        f"over {n_rows} of {n_rows} workloads · DNF charged {int(MAX_REL)}× cap · raw buffer = ceiling",
    )

    grid_bands: list[tuple[float, float]] = [(axis_top + 2, hero_bottom - 4)]

    y = hero_bottom + 12
    canvas.front.append(
        f'<text x="{layout.m_l}" y="{y}" class="tl b s11" letter-spacing="0.5">PER-BENCHMARK</text>'
    )
    y += 12

    groups = (
        ("frame", "frame budget", "≤ 8 KB payloads · all libraries compete"),
        ("burst", "burst throughput", "high-volume moving payloads · capacity & throughput"),
    )
    for grp_id, grp_title, grp_sub in groups:
        grp_cases = [c for c in order if next(iter(grouped[c].values())).get("group") == grp_id]
        if not grp_cases:
            continue
        y = _draw_section_head(canvas, layout, y, grp_title, grp_sub)
        sec_top = y - 4
        for c in grp_cases:
            grp = grouped[c]
            lib_times = [r["medianUs"] for name, r in grp.items() if r["status"] == "ok" and name != "raw_buffer"]
            if not lib_times:
                lib_times = [r["medianUs"] for r in grp.values() if r["status"] == "ok"]
            ref = max(min(lib_times), 1e-9) if lib_times else None
            sample_bytes = next((r.get("bytes") for name, r in grp.items() if r.get("bytes") and name != "raw_buffer"), None)
            sub_parts: list[str] = []
            if ref is not None:
                sub_parts.append(fmt_us(ref))
            if sample_bytes:
                sub_parts.append(fmt_bytes(sample_bytes))
            on_zebra = canvas.group_index % 2 == 1
            gh = _draw_group_head(canvas, layout, y, len(all_adapters), c, " · ".join(sub_parts))
            by = y
            for a in all_adapters:
                r = grp.get(a)
                if r and r["status"] == "ok" and ref is not None:
                    ratio = max(float(r["medianUs"]), 1e-9) / ref
                    w = _draw_bar(canvas, layout, by, colors[a], ratio)
                    _draw_bar_label(
                        canvas,
                        layout,
                        by,
                        short_for(a),
                        fmt_mult(ratio),
                        fmt_us(float(r["medianUs"])),
                        w,
                        on_zebra=on_zebra,
                    )
                else:
                    st = (r or {}).get("status", "error")
                    reason = DNF_LABEL.get(st, str(st))
                    canvas.front.append(
                        f'<rect x="{layout.x0}" y="{by}" width="{layout.plot_w}" height="{BAR_H}" rx="3" class="dnfr"/>'
                        f'<text x="{layout.x0 + 9}" y="{by + BAR_H - 3.8:.1f}" '
                        f'class="dnf s93">{esc(short_for(a))} · DNF ({esc(reason)})</text>'
                    )
                by += BAR_H + BAR_GAP
            y += gh + GROUP_PAD
        grid_bands.append((sec_top, y - GROUP_PAD + 4))
        y += 8

    final_y, mem_bands = _render_gc_and_memory(canvas, layout, y, all_adapters, colors, memory)
    grid_bands.extend(mem_bands)

    grid: list[str] = []
    for g_top, g_bot in grid_bands:
        grid.extend(_render_grid(layout, g_top, g_bot))
    footer_lines = (
        "Track A matched-semantics moving payloads · normalized per row to fastest library (1.0×, shorter = faster) · raw buffer is a hand-tuned Luau ceiling.",
        f"Faded bars exceed {int(MAX_REL)}× (true multiple labeled) · limit/resource DNFs are charged {int(MAX_REL)}× in geomean alongside completion counts.",
        f"Median across {passes} isolated processes (fresh buffers & moving values per iteration) · GC & memory excluded from Track A geomean.",
    )
    total_h = int(final_y + 56)
    svg = _document(
        "".join(canvas.behind)
        + "".join(grid)
        + "".join(canvas.front)
        + _render_footer_lines(layout, total_h, footer_lines),
        total_h,
        "Ion networking benchmark results, lower is faster",
    )
    out_path.write_text(svg, encoding="utf-8")
    return svg


def render_small_svg(results: dict[str, Any], out_path: Path = OUT_SMALL) -> str:
    rows = results.get("rows") or []
    meta = results.get("meta") or {}
    order, _, geo, comp = compute_geomeans(rows)
    all_adapters = _rank_adapters(list(geo.keys()), geo)
    colors = assign_colors(all_adapters)
    layout = Layout()

    canvas = Canvas()
    passes = int(meta.get("passes") or 3)
    axis_top = _render_header(
        canvas,
        layout,
        "Ion networking benchmark",
        meta,
        f"process-isolated · {passes} passes · normalized per row to fastest library (shorter = faster)",
    )
    n_rows = len(order)
    hero_bottom = _render_hero(
        canvas,
        layout,
        axis_top,
        all_adapters,
        colors,
        geo,
        comp,
        f"over {n_rows} of {n_rows} workloads · DNF charged {int(MAX_REL)}× cap · raw buffer = ceiling",
    )

    grid = _render_grid(layout, axis_top + 2, hero_bottom - 4)
    footer_lines = (
        "Track A matched-semantics moving payloads · normalized per row to fastest library (1.0×, shorter = faster) · raw buffer is a hand-tuned Luau ceiling.",
        f"Faded bars exceed {int(MAX_REL)}× (true multiple labeled) · limit/resource DNFs are charged {int(MAX_REL)}× in geomean alongside completion counts.",
        f"Median across {passes} isolated processes (fresh buffers & moving values per iteration) · see BENCHMARKS.md for full breakdown.",
    )
    total_h = int(hero_bottom + 56)
    svg = _document(
        "".join(grid) + "".join(canvas.front) + _render_footer_lines(layout, total_h, footer_lines),
        total_h,
        "Ion networking benchmark summary, lower is faster",
    )
    out_path.write_text(svg, encoding="utf-8")
    return svg


# ---- Track B: pareto.svg ---------------------------------------------------------


def _pareto_frontier(points: Sequence[tuple[float, float]]) -> list[tuple[float, float]]:
    """Return lower-left Pareto frontier (minimize both bytes and time)."""
    pts = sorted(points, key=lambda p: (p[0], p[1]))
    frontier: list[tuple[float, float]] = []
    best_y = math.inf
    for x, y in pts:
        if y < best_y:
            frontier.append((x, y))
            best_y = y
    return frontier


def _short_pareto_label(label: str, is_delta_panel: bool) -> str:
    if is_delta_panel:
        label = label.replace(" (full resend)", "")
    return label.replace(" (bitflags+f16)", "")


def _seg_intersects_box(
    x1: float, y1: float, x2: float, y2: float, box: tuple[float, float, float, float]
) -> bool:
    bx0, by0, bx1, by1 = box
    for k in range(13):
        t = k / 12.0
        px = x1 + (x2 - x1) * t
        py = y1 + (y2 - y1) * t
        if bx0 <= px <= bx1 and by0 <= py <= by1:
            return True
    return False


def _segs_intersect(
    ax1: float,
    ay1: float,
    ax2: float,
    ay2: float,
    bx1: float,
    by1: float,
    bx2: float,
    by2: float,
) -> bool:
    def ccw(px: float, py: float, qx: float, qy: float, rx: float, ry: float) -> float:
        return (qy - py) * (rx - qx) - (qx - px) * (ry - qy)

    if max(ax1, ax2) < min(bx1, bx2) or max(bx1, bx2) < min(ax1, ax2):
        return False
    if max(ay1, ay2) < min(by1, by2) or max(by1, by2) < min(ay1, ay2):
        return False
    o1 = ccw(ax1, ay1, ax2, ay2, bx1, by1)
    o2 = ccw(ax1, ay1, ax2, ay2, bx2, by2)
    o3 = ccw(bx1, by1, bx2, by2, ax1, ay1)
    o4 = ccw(bx1, by1, bx2, by2, ax2, ay2)
    return (o1 * o2 <= 0.0) and (o3 * o4 <= 0.0)


def _place_scatter_labels(
    items: list[tuple[float, float, str, str]],
    xmin: float,
    xmax: float,
    ymin: float,
    ymax: float,
    frontier_segs: list[tuple[float, float, float, float]] | None = None,
    frontier_pts: list[tuple[float, float]] | None = None,
) -> list[tuple[float, float, float, float, str, str, str, bool]]:
    """Collision-avoiding 2D label placement with dot-clearance, monotonicity, and 2-item joint optimization."""
    fpts = frontier_pts or []

    def _is_frontier(cx: float, cy: float) -> bool:
        return any(math.hypot(cx - fx, cy - fy) < 1.5 for fx, fy in fpts)

    other_dot_boxes = [
        (cx - (10.5 if _is_frontier(cx, cy) else 9.0), cy - (10.5 if _is_frontier(cx, cy) else 9.0),
         cx + (10.5 if _is_frontier(cx, cy) else 9.0), cy + (10.5 if _is_frontier(cx, cy) else 9.0))
        for cx, cy, _, _ in items
    ]
    own_dot_boxes = [
        (cx - (9.5 if _is_frontier(cx, cy) else 8.5), cy - (9.5 if _is_frontier(cx, cy) else 8.5),
         cx + (9.5 if _is_frontier(cx, cy) else 8.5), cy + (9.5 if _is_frontier(cx, cy) else 8.5))
        for cx, cy, _, _ in items
    ]
    segs = frontier_segs or []
    out: list[tuple[float, float, float, float, str, str, str, bool]] = []

    def overlap_area(a: tuple[float, float, float, float], b: tuple[float, float, float, float]) -> float:
        ox = max(0.0, min(a[2], b[2]) - max(a[0], b[0]))
        oy = max(0.0, min(a[3], b[3]) - max(a[1], b[1]))
        return ox * oy

    indexed = sorted(enumerate(items), key=lambda kv: (kv[1][1], kv[1][0]))
    n_items = len(indexed)
    candidates = [
        (11, 3, ""),
        (-11, 3, "e"),
        (11, -10, ""),
        (-11, -10, "e"),
        (0, -12, "m"),
        (11, 15, ""),
        (-11, 15, "e"),
        (0, 18, "m"),
        (14, -20, ""),
        (-14, -20, "e"),
        (14, 24, ""),
        (-14, 24, "e"),
        (0, -25, "m"),
        (0, 29, "m"),
        (-18, -32, "e"),
        (18, -32, ""),
    ]

    def _pt_seg_dist(px: float, py: float, x1: float, y1: float, x2: float, y2: float) -> float:
        vx, vy = x2 - x1, y2 - y1
        l2 = vx * vx + vy * vy
        if l2 <= 1e-9:
            return math.hypot(px - x1, py - y1)
        t = max(0.0, min(1.0, ((px - x1) * vx + (py - y1) * vy) / l2))
        return math.hypot(px - (x1 + t * vx), py - (y1 + t * vy))

    def eval_candidate(
        pos_i: int,
        own_idx: int,
        cx: float,
        cy: float,
        lw: float,
        lh: float,
        idx_c: int,
        dx: float,
        dy: float,
        anc: str,
        boxes_cur: list[tuple[float, float, float, float] | None],
        leaders_cur: list[tuple[float, float, float, float] | None],
        choices_cur: list[tuple[float, float, str, bool] | None],
    ) -> tuple[float, float, float, str, tuple[float, float, float, float], bool]:
        lx = cx + dx
        ly = cy + dy
        if anc == "e":
            bx0, bx1 = lx - lw, lx
        elif anc == "m":
            bx0, bx1 = lx - lw / 2, lx + lw / 2
        else:
            bx0, bx1 = lx, lx + lw
        by0, by1 = ly - lh + 2.0, ly + 2.0
        if bx1 > xmax:
            shift = bx1 - xmax
            lx -= shift
            bx0 -= shift
            bx1 -= shift
        if bx0 < xmin:
            shift = xmin - bx0
            lx += shift
            bx0 += shift
            bx1 += shift
        if by0 < ymin:
            shift = ymin - by0
            ly += shift
            by0 += shift
            by1 += shift
        if by1 > ymax:
            shift = by1 - ymax
            ly -= shift
            by0 -= shift
            by1 -= shift

        box = (bx0 - 2.0, by0 - 1.5, bx1 + 2.0, by1 + 1.5)
        pen = idx_c * 1.5
        for k, pb in enumerate(boxes_cur):
            if k != pos_i and pb is not None:
                pen += overlap_area(box, pb) * 200.0
        for j, db in enumerate(other_dot_boxes):
            dot_box = own_dot_boxes[j] if j == own_idx else db
            pen += overlap_area(box, dot_box) * 80.0
        for sx1, sy1, sx2, sy2 in segs:
            if _seg_intersects_box(sx1, sy1, sx2, sy2, box):
                pen += 500.0
        for k, lseg in enumerate(leaders_cur):
            if k != pos_i and lseg is not None:
                if _seg_intersects_box(lseg[0], lseg[1], lseg[2], lseg[3], box):
                    pen += 8000.0
        my_mid_x = 0.5 * (bx0 + bx1)
        my_side = 1 if my_mid_x >= cx else -1
        for j, (ox, oy, _ol, _oc) in enumerate(items):
            if j != own_idx:
                # Avoid placing a label horizontally level and right beside a different dot
                hgap = max(0.0, max(bx0 - ox, ox - bx1))
                if abs((ly - 3.0) - oy) < 9.5 and hgap <= 22.0:
                    pen += 6000.0
        for k, ch_other in enumerate(choices_cur):
            if k == pos_i or ch_other is None:
                continue
            _o_idx, (ocx, ocy, _olbl, _ocol) = indexed[k]
            if abs(cx - ocx) < 64.0 and abs(cy - ocy) < 52.0 and abs(cy - ocy) > 0.5:
                ob = boxes_cur[k]
                if ob is not None:
                    o_mid_x = 0.5 * (ob[0] + ob[2])
                    o_side = 1 if o_mid_x >= ocx else -1
                    x_close = min(bx1, ob[2]) - max(bx0, ob[0]) > -24.0
                    if o_side == my_side or x_close:
                        oly = ch_other[1]
                        if (cy < ocy and ly > oly) or (cy > ocy and ly < oly):
                            pen += 15000.0
        dist = math.hypot(lx - cx, ly - cy)
        has_near_peer = any(
            j != own_idx and math.hypot(ox - cx, oy - cy) < 12.0 for j, (ox, oy, _ol, _oc) in enumerate(items)
        )
        cand_leader = has_near_peer or abs((ly - cy) - 3.0) > 7.5 or dist > 15.0
        if cand_leader:
            for k, pb in enumerate(boxes_cur):
                if k != pos_i and pb is not None and _seg_intersects_box(cx, cy, lx, ly - 3.0, pb):
                    pen += 8000.0
            for j, (ox, oy, _ol, _oc) in enumerate(items):
                if j != own_idx:
                    d_dot = _pt_seg_dist(ox, oy, cx, cy, lx, ly - 3.0)
                    if d_dot < 7.5:
                        pen += 25000.0 + (7.5 - d_dot) * 1000.0
            for k, lseg in enumerate(leaders_cur):
                if k != pos_i and lseg is not None:
                    if _segs_intersect(cx, cy, lx, ly - 3.0, lseg[0], lseg[1], lseg[2], lseg[3]):
                        pen += 12000.0
        pen += dist * 0.15
        return (pen, lx, ly, anc, box, cand_leader)

    def pick_best(
        pos_i: int,
        own_idx: int,
        cx: float,
        cy: float,
        lbl: str,
        boxes_cur: list[tuple[float, float, float, float] | None],
        leaders_cur: list[tuple[float, float, float, float] | None],
        choices_cur: list[tuple[float, float, str, bool] | None],
    ) -> tuple[float, float, str, tuple[float, float, float, float], bool]:
        lw = len(lbl) * 5.3 + 4.0
        lh = 11.5
        best_score = math.inf
        best_choice: tuple[float, float, str, tuple[float, float, float, float], bool] | None = None
        for idx_c, (dx, dy, anc) in enumerate(candidates):
            pen, lx, ly, anc_out, box, cand_leader = eval_candidate(
                pos_i, own_idx, cx, cy, lw, lh, idx_c, dx, dy, anc, boxes_cur, leaders_cur, choices_cur
            )
            if pen < best_score:
                best_score = pen
                best_choice = (lx, ly, anc_out, box, cand_leader)
        assert best_choice is not None
        return best_choice

    boxes_cur: list[tuple[float, float, float, float] | None] = [None] * n_items
    leaders_cur: list[tuple[float, float, float, float] | None] = [None] * n_items
    choices: list[tuple[float, float, str, bool] | None] = [None] * n_items

    for _pass in range(4):
        changed = False
        for pos_i, (own_idx, (cx, cy, lbl, _col)) in enumerate(indexed):
            lx, ly, anc, box, need_leader = pick_best(pos_i, own_idx, cx, cy, lbl, boxes_cur, leaders_cur, choices)
            prev = choices[pos_i]
            nxt = (lx, ly, anc, need_leader)
            if prev != nxt:
                changed = True
                choices[pos_i] = nxt
                boxes_cur[pos_i] = box
                leaders_cur[pos_i] = (cx, cy, lx, ly - 3.0) if need_leader else None
        if not changed:
            break

    for pos_a in range(n_items):
        own_a, (cxa, cya, lbl_a, _ca) = indexed[pos_a]
        lwa = len(lbl_a) * 5.3 + 4.0
        for pos_b in range(pos_a + 1, n_items):
            own_b, (cxb, cyb, lbl_b, _cb) = indexed[pos_b]
            if abs(cxa - cxb) >= 64.0 or abs(cya - cyb) >= 34.0:
                continue
            lwb = len(lbl_b) * 5.3 + 4.0
            saved_ba, saved_la, saved_ca = boxes_cur[pos_a], leaders_cur[pos_a], choices[pos_a]
            saved_bb, saved_lb, saved_cb = boxes_cur[pos_b], leaders_cur[pos_b], choices[pos_b]
            boxes_cur[pos_a] = None
            leaders_cur[pos_a] = None
            choices[pos_a] = None
            boxes_cur[pos_b] = None
            leaders_cur[pos_b] = None
            choices[pos_b] = None
            best_pair_score = math.inf
            best_pair_res: Any = None
            for idx_ca, (dxa, dya, anca) in enumerate(candidates):
                pa, lxa, lya, anca_o, boxa, ldra = eval_candidate(
                    pos_a, own_a, cxa, cya, lwa, 11.5, idx_ca, dxa, dya, anca, boxes_cur, leaders_cur, choices
                )
                if pa >= best_pair_score:
                    continue
                boxes_cur[pos_a] = boxa
                leaders_cur[pos_a] = (cxa, cya, lxa, lya - 3.0) if ldra else None
                choices[pos_a] = (lxa, lya, anca_o, ldra)
                for idx_cb, (dxb, dyb, ancb) in enumerate(candidates):
                    pb, lxb, lyb, ancb_o, boxb, ldrb = eval_candidate(
                        pos_b, own_b, cxb, cyb, lwb, 11.5, idx_cb, dxb, dyb, ancb, boxes_cur, leaders_cur, choices
                    )
                    extra = 0.0
                    if ldra and _seg_intersects_box(cxa, cya, lxa, lya - 3.0, boxb):
                        extra += 8000.0
                    tot = pa + pb + extra
                    if tot < best_pair_score:
                        best_pair_score = tot
                        best_pair_res = ((lxa, lya, anca_o, boxa, ldra), (lxb, lyb, ancb_o, boxb, ldrb))
                boxes_cur[pos_a] = None
                leaders_cur[pos_a] = None
                choices[pos_a] = None
            if best_pair_res is not None:
                (lxa, lya, anca_o, boxa, ldra), (lxb, lyb, ancb_o, boxb, ldrb) = best_pair_res
                boxes_cur[pos_a] = boxa
                leaders_cur[pos_a] = (cxa, cya, lxa, lya - 3.0) if ldra else None
                choices[pos_a] = (lxa, lya, anca_o, ldra)
                boxes_cur[pos_b] = boxb
                leaders_cur[pos_b] = (cxb, cyb, lxb, lyb - 3.0) if ldrb else None
                choices[pos_b] = (lxb, lyb, ancb_o, ldrb)
            else:
                boxes_cur[pos_a], leaders_cur[pos_a], choices[pos_a] = saved_ba, saved_la, saved_ca
                boxes_cur[pos_b], leaders_cur[pos_b], choices[pos_b] = saved_bb, saved_lb, saved_cb

    for pos_i, (_own_idx, (cx, cy, lbl, col)) in enumerate(indexed):
        ch = choices[pos_i]
        assert ch is not None
        lx, ly, anc, need_leader = ch
        out.append((cx, cy, lx, ly, anc, lbl, col, need_leader))
    return out


def render_pareto_svg(pareto: dict[str, Any], out_path: Path = OUT_PARETO) -> str:
    rows = pareto.get("rows") or []
    meta = pareto.get("meta") or {}
    by_w: dict[str, list[dict[str, Any]]] = {}
    for r in rows:
        if r.get("status") == "ok":
            by_w.setdefault(r["workload"], []).append(r)

    snap_by_v = {r["variant"]: r for r in by_w.get("entity_snapshot_100", [])}
    delta_by_v = {r["variant"]: r for r in by_w.get("entity_delta_10pct", [])}
    mtu_by_v = {r["variant"]: r for r in by_w.get("mtu_900_unreliable", [])}
    variants = list(dict.fromkeys([*snap_by_v.keys(), *mtu_by_v.keys()]))
    variants.sort(
        key=lambda v: (
            1 if (snap_by_v.get(v) or mtu_by_v.get(v) or {}).get("adapter") == "raw_buffer" else 0,
            (snap_by_v.get(v) or {}).get("totalMedianUs", 1e9),
        )
    )
    # Preserve exact 4-chart canonical OKLCH color identity across all libraries and distinct Track B Ion v0.2 variants
    v_colors = assign_colors(variants)
    variant_overrides: dict[str, str] = {
        "ion_v02_aot": CANONICAL_ADAPTER_COLORS["ion_compiled"],
        "ion_compiled": CANONICAL_ADAPTER_COLORS["ion_compiled"],
        "ion_v02_aot_soa_cols": _oklch_to_hex(0.54, 0.17, 22.0),
        "ion_v02_aot_soa": _oklch_to_hex(0.55, 0.16, 48.0),
        "ion_v02_soa": CANONICAL_ADAPTER_COLORS["ion"],
        "ion_v02_compact": _oklch_to_hex(0.50, 0.16, 282.0),
        "ion_v1_baseline": CANONICAL_ADAPTER_COLORS["ion_v1"],
        "ion_v1": CANONICAL_ADAPTER_COLORS["ion_v1"],
    }

    def _variant_color(vid: str, adapter: str) -> str:
        if adapter == "raw_buffer" or vid.startswith("raw_buffer"):
            return RAW_COLOR
        if vid in variant_overrides:
            return variant_overrides[vid]
        if adapter in CANONICAL_ADAPTER_COLORS:
            return CANONICAL_ADAPTER_COLORS[adapter]
        if vid in v_colors:
            return v_colors[vid]
        if adapter in v_colors:
            return v_colors[adapter]
        return FRONTIER_LIGHT

    layout = Layout()
    canvas = Canvas()
    header_bottom = _render_header(
        canvas,
        layout,
        "Ion compressed networking Pareto frontier",
        meta,
        "wire bytes vs encode + decode median µs · lower-left is better",
        show_axis=False,
    )

    panels = (
        ("entity_snapshot_100", "100-entity snapshot", "full frame · wire bytes vs CPU"),
        ("entity_delta_10pct", "100-entity update", "10% dirty · Ion native delta vs full resend"),
    )
    pad = layout.m_l
    panel_gap = 20
    panel_w = (W - pad * 2 - panel_gap) // 2
    plot_h = 248
    title_y = header_bottom + 14
    plot_y0 = title_y + 14

    for idx, (wid, title, sub) in enumerate(panels):
        is_delta = wid == "entity_delta_10pct"
        px = pad + idx * (panel_w + panel_gap)
        canvas.front.append(
            f'<text x="{px}" y="{title_y}" class="tt b s13">{esc(title)}'
            f'<tspan class="tm s105" font-weight="500" dx="8">{esc(sub)}</tspan></text>'
        )

        gx0, gy0 = px + 54, plot_y0
        gx1, gy1 = px + panel_w - 18, plot_y0 + plot_h
        gw, gh = gx1 - gx0, gy1 - gy0

        canvas.behind.append(
            f'<rect x="{gx0}" y="{gy0}" width="{gw}" height="{gh}" rx="4" class="plotbg"/>'
        )

        raw_wrows = [r for r in by_w.get(wid, []) if (r.get("bytes") or 0) > 0]
        if not raw_wrows:
            continue

        wrows: list[dict[str, Any]] = []
        ion_deltas: list[dict[str, Any]] = []
        for r in raw_wrows:
            if is_delta and "(delta)" in r.get("label", "") and r.get("adapter") in ("ion", "ion_compiled"):
                ion_deltas.append(r)
            else:
                wrows.append(r)
        if ion_deltas:
            best = min(ion_deltas, key=lambda x: x.get("totalMedianUs", 1e9))
            merged = dict(best)
            merged["label"] = "Ion v0.2 (AOT delta)" if best.get("adapter") == "ion_compiled" else "Ion v0.2 (delta)"
            merged["adapter"] = "ion_compiled"
            merged["variant"] = "ion_compiled"
            wrows.append(merged)

        max_b = max(r["bytes"] for r in wrows) * 1.12
        max_t = max(r["totalMedianUs"] for r in wrows) * 1.18

        pad_in = 12.0
        dx0, dy0 = gx0 + pad_in, gy0 + pad_in
        dx1, dy1 = gx1 - pad_in, gy1 - pad_in
        dw, dh = dx1 - dx0, dy1 - dy0

        for i in range(5):
            fx = dx0 + dw * i / 4
            fy = dy1 - dh * i / 4
            if i > 0:
                canvas.behind.append(f'<line x1="{fx:.1f}" y1="{gy0 + 1}" x2="{fx:.1f}" y2="{gy1 - 1}" class="grid"/>')
                canvas.behind.append(f'<line x1="{gx0 + 1}" y1="{fy:.1f}" x2="{gx1 - 1}" y2="{fy:.1f}" class="grid"/>')
            canvas.front.append(f'<line x1="{fx:.1f}" y1="{gy1}" x2="{fx:.1f}" y2="{gy1 + 4}" class="gridkey"/>')
            canvas.front.append(f'<line x1="{gx0 - 4}" y1="{fy:.1f}" x2="{gx0}" y2="{fy:.1f}" class="gridkey"/>')
            canvas.front.append(f'<text x="{fx:.1f}" y="{gy1 + 15}" class="tm s9 m mono">{int(max_b * i / 4)} B</text>')
            canvas.front.append(f'<text x="{gx0 - 7}" y="{fy + 3:.1f}" class="tm s9 e mono">{fmt_us(max_t * i / 4)}</text>')

        lib_pts = [(r["bytes"], r["totalMedianUs"]) for r in wrows if r.get("adapter") != "raw_buffer"]
        front_pts = _pareto_frontier(lib_pts)
        frontier_segs: list[tuple[float, float, float, float]] = []
        screen_front = [(dx0 + bx / max_b * dw, dy1 - bt / max_t * dh) for bx, bt in front_pts]
        if len(screen_front) >= 2:
            for i_s in range(len(screen_front) - 1):
                frontier_segs.append((*screen_front[i_s], *screen_front[i_s + 1]))
            poly = " ".join(f"{sx:.1f},{sy:.1f}" for sx, sy in screen_front)
            canvas.front.append(f'<polyline points="{poly}" class="frontier"/>')
        for sx, sy in screen_front:
            canvas.front.append(f'<circle cx="{sx:.1f}" cy="{sy:.1f}" r="4.8" class="frontier"/>')

        scatter_items: list[tuple[float, float, str, str]] = []
        scatter_is_raw: list[bool] = []
        for r in wrows:
            cx = dx0 + r["bytes"] / max_b * dw
            cy = dy1 - r["totalMedianUs"] / max_t * dh
            col = _variant_color(str(r.get("variant", "")), str(r.get("adapter", "")))
            scatter_items.append((cx, cy, _short_pareto_label(r["label"], is_delta), col))
            scatter_is_raw.append(str(r.get("adapter", "")) == "raw_buffer")

        placed = _place_scatter_labels(scatter_items, dx0 + 3, gx1 - 4, gy0 + 4, gy1 - 3, frontier_segs, screen_front)
        for cx, cy, lx, ly, anc, lbl, col, need_leader in placed:
            if need_leader:
                canvas.front.append(f'<line x1="{cx:.1f}" y1="{cy:.1f}" x2="{lx:.1f}" y2="{ly - 3:.1f}" class="leader"/>')
        # Draw library circles first, then raw_buffer open diamonds on top so coincident ceiling markers stay visible
        for idx_s, (cx, cy, _, col) in enumerate(scatter_items):
            if not scatter_is_raw[idx_s]:
                canvas.front.append(f'<circle cx="{cx:.1f}" cy="{cy:.1f}" r="3.2" fill="{col}" class="dot"/>')
        for idx_s, (cx, cy, _, col) in enumerate(scatter_items):
            if scatter_is_raw[idx_s]:
                d = 3.0
                pts_d = f"{cx:.1f},{cy - d:.1f} {cx + d:.1f},{cy:.1f} {cx:.1f},{cy + d:.1f} {cx - d:.1f},{cy:.1f}"
                canvas.front.append(f'<polygon points="{pts_d}" fill="none" stroke="{col}" stroke-width="1.6"/>')
        for cx, cy, lx, ly, anc, lbl, _, _ in placed:
            canvas.front.append(f'<text x="{lx:.1f}" y="{ly:.1f}" class="tt s9 b6 halo {anc}">{esc(lbl)}</text>')

    # Frameless bottom summary table: 900 B MTU + Zstd-L1
    ty = plot_y0 + plot_h + 44
    canvas.front.append(
        f'<text x="{pad}" y="{ty}" class="tl b s11" letter-spacing="0.5">UNRELIABLE 900 B MTU &amp; ZSTD-L1</text>'
    )
    canvas.front.append(
        f'<text x="{W - pad}" y="{ty}" class="tm e s10">'
        "offline Zstd-L1 approximates RakNet/Zstd transport · sorted by snapshot CPU</text>"
    )
    ty += 22
    headers = (
        ("Variant", pad + 6, ""),
        ("Snap Raw", 330, "e"),
        ("Snap Zstd-L1", 445, "e"),
        ("Snap Enc+Dec", 570, "e"),
        ("Delta Raw", 695, "e"),
        ("900 B MTU", 815, "e"),
        ("MTU Enc+Dec", W - pad - 6, "e"),
    )
    for title, hx, anc in headers:
        cls = f"tm s95 b6 {anc}".strip()
        canvas.front.append(f'<text x="{hx}" y="{ty}" class="{cls}">{esc(title)}</text>')
    ty += 8
    canvas.front.append(f'<line x1="{pad}" y1="{ty}" x2="{W - pad}" y2="{ty}" class="gridkey"/>')
    ty += 17

    for idx_v, vid in enumerate(variants):
        sr = snap_by_v.get(vid)
        dr = delta_by_v.get(vid)
        mr = mtu_by_v.get(vid)
        adapter_name = (sr or mr or {}).get("adapter", vid)
        lbl = (sr or mr or {}).get("label", vid)
        col = _variant_color(vid, adapter_name)
        if idx_v % 2 == 1:
            canvas.behind.append(f'<rect x="{pad}" y="{ty - 13}" width="{W - pad * 2}" height="21" rx="4" class="zebra"/>')
        canvas.front.append(f'<rect x="{pad + 6}" y="{ty - 8}" width="8" height="8" rx="2" fill="{col}"/>')
        canvas.front.append(f'<text x="{pad + 20}" y="{ty}" class="tt s10 b6">{esc(lbl)}</text>')
        canvas.front.append(f'<text x="330" y="{ty}" class="tl s10 e mono">{esc(fmt_bytes(sr["bytes"]) if sr else "-")}</text>')
        canvas.front.append(f'<text x="445" y="{ty}" class="tl s10 e mono">{esc(fmt_bytes(sr.get("zstdL1Est")) if sr else "-")}</text>')
        canvas.front.append(f'<text x="570" y="{ty}" class="tl s10 e mono">{esc(fmt_us(sr["totalMedianUs"]) if sr else "-")}</text>')
        canvas.front.append(f'<text x="695" y="{ty}" class="tl s10 e mono">{esc(fmt_bytes(dr["bytes"]) if dr else "-")}</text>')
        canvas.front.append(
            f'<text x="815" y="{ty}" class="tl s10 e mono">'
            f'{esc(str(mr["entitiesIn900B"]) + " ents" if mr and mr.get("entitiesIn900B") else "-")}</text>'
        )
        canvas.front.append(
            f'<text x="{W - pad - 6}" y="{ty}" class="tl s10 e mono">{esc(fmt_us(mr["totalMedianUs"]) if mr else "-")}</text>'
        )
        ty += 22

    footer_lines = (
        "Dashed frontier ring/curve marks Pareto-optimal library variants (lowest wire bytes & encode+decode CPU; open diamond = raw buffer ceiling).",
        "Raw buffer variants (neutral slate) are hand-tuned theoretical ceilings · Zstd-L1 sizes computed offline on real emitted wire packets.",
    )
    total_h = int(ty + 42)
    svg = _document(
        "".join(canvas.behind) + "".join(canvas.front) + _render_footer_lines(layout, total_h, footer_lines),
        total_h,
        "Ion compressed networking 2D Pareto frontier, lower-left is better",
    )
    out_path.write_text(svg, encoding="utf-8")
    return svg


# ---- Track C: upstream.svg -------------------------------------------------------


def render_upstream_svg(upstream: dict[str, Any], out_path: Path = OUT_UPSTREAM) -> str:
    """Render Track C external competitor benchmark suites (all 8 published Luau suites)."""
    meta = upstream.get("meta") or {}
    rows = upstream.get("rows") or []
    suite_sums = upstream.get("suiteSummaries") or {}
    overall_sum = upstream.get("overallGeomean") or {}
    if not suite_sums or not overall_sum:
        import benchmark as _bm

        suite_sums, overall_sum = _bm.compute_upstream_summaries(rows)

    def _adapter_sort_key(a: str) -> tuple[int, int, float]:
        st = overall_sum.get(a) or {}
        g = st.get("geomean")
        is_raw = 1 if a == "raw_buffer" else 0
        partial = 1 if st.get("completedCases", 0) < st.get("totalCases", 1) else 0
        return (is_raw, partial, g if g is not None else 1e9)

    adapters = sorted(overall_sum.keys(), key=_adapter_sort_key)
    colors = assign_colors(adapters)

    n_cases = len({r["case"] for r in rows})
    passes = int(meta.get("passes") or 3)
    layout = Layout()
    canvas = Canvas()

    axis_top = _render_header(
        canvas,
        layout,
        "Ion external benchmark suites",
        meta,
        f"{n_cases} workloads across 8 published suites · {passes} passes · normalized per row to fastest library",
    )

    geo_map: dict[str, float | None] = {a: (overall_sum.get(a) or {}).get("geomean") for a in adapters}
    comp_map: dict[str, tuple[int, int]] = {
        a: (int((overall_sum.get(a) or {}).get("completedCases", 0)), int((overall_sum.get(a) or {}).get("totalCases", n_cases)))
        for a in adapters
    }
    hero_bottom = _render_hero(
        canvas,
        layout,
        axis_top,
        adapters,
        colors,
        geo_map,
        comp_map,
        f"equal weight across {len(suite_sums)} suite groups · DNF charged {int(MAX_REL)}× cap · raw buffer = ceiling",
    )
    hero_grid = _render_grid(layout, axis_top + 2, hero_bottom - 4)

    # Section 2: Frameless Per-Suite Geomean Matrix
    pad = layout.m_l
    y = hero_bottom + 24
    canvas.front.append(
        f'<text x="{pad}" y="{y}" class="tl b s11" letter-spacing="0.5">PER-SUITE GEOMETRIC MEAN</text>'
    )
    canvas.front.append(
        f'<text x="{W - pad}" y="{y}" class="tm e s10">'
        "1.00× = fastest complete library per suite · bold = winner</text>"
    )
    y += 22

    name_col_w = 184
    col_start = pad + name_col_w
    col_w = (W - pad - col_start) / max(len(adapters), 1)
    canvas.front.append(f'<text x="{pad + 6}" y="{y}" class="tm s95 b6">Upstream Suite</text>')

    def _est_hdr_w(text: str) -> float:
        total = 0.0
        for ch in text:
            if ch in "il.1":
                total += 2.7
            elif ch == " ":
                total += 2.5
            elif ch in "fjt r":
                total += 3.6
            elif ch in "mw":
                total += 6.6
            else:
                total += 5.1
        return total

    for i_a, a in enumerate(adapters):
        cx = col_start + (i_a + 1) * col_w - 4
        lbl = short_for(a)
        swatch_w = min(col_w - 12, max(12.0, _est_hdr_w(lbl)))
        canvas.front.append(
            f'<rect x="{cx - swatch_w:.1f}" y="{y - 13}" width="{swatch_w:.1f}" height="2.5" rx="1.2" fill="{colors[a]}"/>'
        )
        canvas.front.append(f'<text x="{cx:.1f}" y="{y}" class="tt s95 b6 e">{esc(lbl)}</text>')
    y += 8
    canvas.front.append(f'<line x1="{pad}" y1="{y}" x2="{W - pad}" y2="{y}" class="gridkey"/>')
    y += 17

    suite_order = list(suite_sums.keys())
    for i_s, sid in enumerate(suite_order):
        info = suite_sums[sid]
        if i_s % 2 == 1:
            canvas.behind.append(f'<rect x="{pad}" y="{y - 13}" width="{W - pad * 2}" height="22" rx="4" class="zebra"/>')
        suite_cases = info.get("total", info.get("cases", 0))
        canvas.front.append(
            f'<text x="{pad + 6}" y="{y}" class="tt s10 b6">{esc(info["label"])}'
            f'<tspan class="tm s85" font-weight="500" dx="5">({suite_cases})</tspan></text>'
        )
        best_lib = None
        best_val = math.inf
        for a in adapters:
            if a == "raw_buffer":
                continue
            st = info["adapters"].get(a) or {}
            g = st.get("geomean")
            if g is not None and st.get("completed", 0) == st.get("total", 0) and g < best_val:
                best_val = g
                best_lib = a
        for i_a, a in enumerate(adapters):
            cx = col_start + (i_a + 1) * col_w - 4
            st = info["adapters"].get(a) or {}
            g = st.get("geomean")
            if g is None:
                canvas.front.append(f'<text x="{cx:.1f}" y="{y}" class="dnf s95 e mono">DNF</text>')
            else:
                txt = fmt_hero_mult(g)
                if st.get("completed", 0) < st.get("total", 0):
                    txt += f" ({st['completed']}/{st['total']})"
                cls = "tt b" if a == best_lib else ("tm" if a == "raw_buffer" else "tl")
                canvas.front.append(f'<text x="{cx:.1f}" y="{y}" class="{cls} s95 e mono">{esc(txt)}</text>')
        y += 23

    # Section 3: Flagship Workload Breakdown (frameless 2-column grid matching luau-reactivity-benchmark)
    flagship_cases = (
        ("blink/entities_1000/upload", "Blink / QuickNet", "1,000 × 100 entities (upload)"),
        ("satset/entities_moving/upload", "Satset Moving", "200 × 100 entities (upload)"),
        ("blinkblox/many_events_128", "BlinkBlox", "128-channel dispatch (download)"),
        ("relay/state_broadcast_8p", "Relay event-v1", "8-player broadcast (120 frames)"),
        ("virtualnet/large_32", "VirtualNet", "3-level nested structs (32 sends)"),
        ("netray/car_4800_batched40", "NetRay-Compile", "4,800 f64 cars (120 × 40)"),
        ("courier/schedule_64msg", "Courier", "64-msg RPG/shooter frame (upload)"),
        ("lync/empty_event_200", "Lync", "200 zero-payload events (upload)"),
    )
    by_case: dict[str, dict[str, dict[str, Any]]] = {}
    for r in rows:
        by_case.setdefault(r["case"], {})[r["adapter"]] = r

    active_cards = [(ck, t, s) for ck, t, s in flagship_cases if ck in by_case]
    if active_cards:
        y += 18
        canvas.front.append(
            f'<text x="{pad}" y="{y}" class="tl b s11" letter-spacing="0.5">FLAGSHIP WORKLOADS</text>'
        )
        canvas.front.append(
            f'<text x="{W - pad}" y="{y}" class="tm e s10">'
            "1 representative case per suite · 1× = fastest library</text>"
        )
        y += 16

        col_gap = 28
        col_w_card = (W - pad * 2 - col_gap) / 2
        mini_bar_h = 13
        mini_gap = 3.5
        cap_rel = 8.0
        block_h = 26 + len(adapters) * (mini_bar_h + mini_gap) + 12

        for c_idx, (ck, title, sub) in enumerate(active_cards):
            col_i = c_idx % 2
            row_i = c_idx // 2
            cx0 = pad + col_i * (col_w_card + col_gap)
            cy0 = y + row_i * (block_h + 10)

            cmap = by_case[ck]
            lib_bests = [
                r["medianUs"]
                for k, r in cmap.items()
                if k != "raw_buffer" and r.get("status") == "ok" and (r.get("medianUs") or 0) > 0
            ]
            best = (
                min(lib_bests)
                if lib_bests
                else min((r["medianUs"] for r in cmap.values() if r.get("status") == "ok" and (r.get("medianUs") or 0) > 0), default=1.0)
            )

            # Subtle top rule + crisp title/baseline header
            canvas.front.append(f'<line x1="{cx0:.1f}" y1="{cy0:.1f}" x2="{cx0 + col_w_card:.1f}" y2="{cy0:.1f}" class="gridkey"/>')
            canvas.front.append(
                f'<text x="{cx0:.1f}" y="{cy0 + 16:.1f}" class="tt b s11">{esc(title)}'
                f'<tspan class="tm s9" font-weight="500" dx="6">{esc(sub)}</tspan></text>'
            )
            canvas.front.append(
                f'<text x="{cx0 + col_w_card:.1f}" y="{cy0 + 16:.1f}" class="tm mono e s9">{esc(fmt_us(best))}</text>'
            )

            bx0 = cx0 + 54
            bx1 = cx0 + col_w_card
            bw_max = bx1 - bx0
            bars_top = cy0 + 24
            bars_bot = bars_top + len(adapters) * (mini_bar_h + mini_gap) - mini_gap

            for tk in (1, 2, 4, 6, 8):
                tx = bx0 + (tk / cap_rel) * bw_max
                cls = "gridkey" if tk == 1 else "grid"
                canvas.behind.append(f'<line x1="{tx:.1f}" y1="{bars_top - 2:.1f}" x2="{tx:.1f}" y2="{bars_bot + 2:.1f}" class="{cls}"/>')

            by = bars_top
            for a in adapters:
                r = cmap.get(a)
                lbl_cls = "tt b" if a in ("ion_compiled", "ion") else "tl"
                canvas.front.append(
                    f'<text x="{bx0 - 6:.1f}" y="{by + mini_bar_h / 2 + 3.1:.1f}" class="{lbl_cls} s9 e">{esc(short_for(a))}</text>'
                )
                if not r or r.get("status") != "ok":
                    st_lbl = DNF_LABEL.get((r or {}).get("status", "error"), (r or {}).get("status", "DNF"))
                    canvas.front.append(
                        f'<rect x="{bx0:.1f}" y="{by:.1f}" width="{bw_max:.1f}" height="{mini_bar_h}" rx="3" class="dnfr"/>'
                        f'<text x="{bx0 + 7:.1f}" y="{by + mini_bar_h / 2 + 3.1:.1f}" class="dnf s85">DNF ({esc(st_lbl)})</text>'
                    )
                else:
                    ratio = float(r["medianUs"]) / max(best, 1e-9)
                    capped = ratio > cap_rel
                    bw = max(2.5, (min(ratio, cap_rel) / cap_rel) * bw_max)
                    mask = ' mask="url(#capfade)"' if capped else ""
                    canvas.front.append(
                        f'<rect x="{bx0:.1f}" y="{by:.1f}" width="{bw:.1f}" height="{mini_bar_h}" rx="3" fill="{colors[a]}"{mask}/>'
                    )
                    m_txt = fmt_mult(ratio)
                    t_txt = fmt_us(float(r["medianUs"]))
                    val_len = len(m_txt) + len(t_txt) + 2
                    cy_txt = by + mini_bar_h / 2 + 3.1
                    if bw > 18 + 5.6 * val_len:
                        canvas.front.append(
                            f'<text x="{bx0 + 7:.1f}" y="{cy_txt:.1f}" class="tw s85">'
                            f'<tspan class="b">{esc(m_txt)}</tspan>'
                            f'<tspan class="o7 s83" dx="4">{esc(t_txt)}</tspan></text>'
                        )
                    else:
                        canvas.front.append(
                            f'<text x="{bx0 + bw + 5:.1f}" y="{cy_txt:.1f}" class="tt s85">'
                            f'<tspan class="b">{esc(m_txt)}</tspan>'
                            f'<tspan class="tm s83" dx="4">{esc(t_txt)}</tspan></text>'
                        )
                by += mini_bar_h + mini_gap

        n_rows_grid = (len(active_cards) + 1) // 2
        y = y + n_rows_grid * (block_h + 10)

    footer_lines = (
        "External competitor suites ported verbatim with matched semantics · normalized per row to fastest library (1.0×, shorter = faster).",
        f"Faded bars exceed axis cap (true multiple labeled) · limit/unsupported DNFs charged {int(MAX_REL)}× in geomean alongside completion counts.",
        f"Median across {passes} isolated processes · raw buffer (neutral slate) is a hand-tuned theoretical Luau ceiling.",
    )
    total_h = int(y + 54)
    svg = _document(
        "".join(canvas.behind)
        + "".join(hero_grid)
        + "".join(canvas.front)
        + _render_footer_lines(layout, total_h, footer_lines),
        total_h,
        "Ion external competitor benchmark suites, lower is faster",
    )
    out_path.write_text(svg, encoding="utf-8")
    return svg


# ---- CLI -------------------------------------------------------------------------


def render_all() -> None:
    if RESULTS_PATH.exists():
        results = json.loads(RESULTS_PATH.read_text(encoding="utf-8"))
        memory = json.loads(MEMORY_PATH.read_text(encoding="utf-8")) if MEMORY_PATH.exists() else None
        render_track_a_svg(results, memory, OUT_CHART)
        render_small_svg(results, OUT_SMALL)
        print(f"Rendered {OUT_CHART.name} and {OUT_SMALL.name}")
    if PARETO_PATH.exists():
        pareto = json.loads(PARETO_PATH.read_text(encoding="utf-8"))
        render_pareto_svg(pareto, OUT_PARETO)
        print(f"Rendered {OUT_PARETO.name}")
    if UPSTREAM_PATH.exists():
        upstream = json.loads(UPSTREAM_PATH.read_text(encoding="utf-8"))
        render_upstream_svg(upstream, OUT_UPSTREAM)
        print(f"Rendered {OUT_UPSTREAM.name}")


if __name__ == "__main__":
    render_all()
