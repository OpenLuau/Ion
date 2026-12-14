"""Render the pinned comparison from complete frame timings."""
import csv
from collections import defaultdict
from pathlib import Path
from statistics import geometric_mean, median

ROOT = Path(__file__).resolve().parents[1]
COLORS = {"Ion": "#a82b65", "Blink": "#087435", "Zap": "#a45100", "ByteNet": "#00688a", "Packet": "#6846bd"}
DIRECTIONS = {"upload": "Client → server", "download": "Server → one client"}
ROUNDS = 3
PASSES = 10


def read_samples():
    groups = defaultdict(list)
    with (ROOT / "bench/results.csv").open(encoding="utf8") as source:
        for row in csv.DictReader(source):
            key = row["direction"], row["suite"], row["variant"], row["event"], row["library"]
            groups[key].append(row)
    results = {direction: {} for direction in DIRECTIONS}
    for (direction, suite, variant, event, library), samples in groups.items():
        samples.sort(key=lambda row: int(row["pass"]))
        if [int(row["pass"]) for row in samples] != list(range(1, ROUNDS * PASSES + 1)):
            raise ValueError(f"Incomplete samples for {library} {event}")
        complete = all(row["sent"] == row["received"] for row in samples)
        if not complete and not (library == "Packet" and direction == "upload"
                                 and all(int(row["bytes"]) > 8000 and row["received"] == "0" for row in samples)):
            raise ValueError(f"Unexpected delivery failure for {library} {event}")
        elapsed = [float(row["send_us"]) + float(row["receive_us"]) for row in samples]
        case = results[direction].setdefault((suite, variant, event), {})
        case[library] = median(elapsed) / 1000 if complete else None
    for cases in results.values():
        if len(cases) != 14 or any(case.keys() != COLORS.keys() for case in cases.values()):
            raise ValueError("Expected 14 cases with five libraries per direction")
    return results, groups


def noise_table(groups):
    rows = ["| Library | Complete cases | Typical variation | Round 1 | Round 2 | Round 3 |",
            "|---|---:|---:|---:|---:|---:|"]
    for name in COLORS:
        spreads = []
        rounds = [[] for _ in range(ROUNDS)]
        for key, samples in groups.items():
            if key[-1] != name or any(row["sent"] != row["received"] for row in samples):
                continue
            times = [float(row["send_us"]) + float(row["receive_us"]) for row in samples]
            center = median(times)
            spreads.append(median(abs(value - center) for value in times) / center)
            for index, values in enumerate(rounds):
                values.append(median(times[index * PASSES:(index + 1) * PASSES]))
        means = " | ".join(f"{geometric_mean(values):,.1f}" for values in rounds)
        rows.append(f"| {name} | {len(spreads)}/28 | {median(spreads):.1%} | {means} |")
    return "\n".join(rows)


def fastest(times):
    return min(value for value in times.values() if value is not None)


def summary(cases):
    scores, labels = {}, {}
    for library in COLORS:
        ratios = [times[library] / fastest(times) for times in cases.values() if times[library] is not None]
        scores[library] = geometric_mean(ratios) if len(ratios) == len(cases) else None
        labels[library] = f"{ratios.count(1)}/14 fastest" if scores[library] else f"{len(ratios)}/14 completed"
    return scores, labels


def width(ratio):
    return 250 * min(1, ratio) + 140 * min(2, max(0, ratio - 1)) + 30 * min(7, max(0, ratio - 3))


def render(name, groups, title, subtitle):
    items = []

    def text(x, y, value, size=14, color="#e9eff7", weight=500, anchor="start"):
        items.append(f'<text x="{x}" y="{y}" font-size="{size}" fill="{color}" font-weight="{weight}" text-anchor="{anchor}">{value}</text>')

    text(30, 44, title, 27, weight=750)
    text(30, 74, subtitle, 16, "#afc0d4")
    start = 212
    y = 118
    for tick in (1, 2, 3, 5, 10):
        text(start + width(tick), 108, f"{tick}×" + ("+" if tick == 10 else ""), color="#a3b7cf", anchor="middle")
    for header, times, labels in groups:
        items.append(f'<rect x="20" y="{y}" width="960" height="31" rx="5" fill="#1e2b40"/>')
        text(32, y + 21, header, 16, weight=700)
        y += 37
        for tick in (1, 2, 3, 5, 10):
            x = start + width(tick)
            items.append(f'<path d="M{x} {y}v140" stroke="#40516b" stroke-dasharray="3 4"/>')
        best = fastest(times)
        for library in sorted(times, key=lambda key: times[key] or float("inf")):
            text(start - 16, y + 19, library, 16, weight=700, anchor="end")
            value = times[library]
            if value is None:
                text(start + 10, y + 19, "DNF   ·   " + labels[library], 15, "#ffaab8")
            else:
                ratio = value / best
                items.append(f'<rect x="{start}" y="{y + 2}" width="{width(ratio):.2f}" height="24" rx="4" fill="{COLORS[library]}"/>')
                text(start + 11, y + 19, f"{ratio:.2f}×   ·   {labels[library]}", 15, "#ffffff", 650)
            y += 28
        y += 14
    text(30, y + 15, "Lower is faster. Scale compresses after 3×. Bars stop at 10×. Labels show the full ratio.", 15, "#b4c4d8")
    text(30, y + 39, "DNF = incomplete delivery. Headless Luau   /   native -O2   /   Intel Core Ultra 7 255H", 15, "#b4c4d8")
    svg = f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1000 {y + 64}" font-family="Segoe UI,Arial,sans-serif"><title>{title}</title><rect width="100%" height="100%" fill="#101825"/>\n'
    (ROOT / f"docs/assets/{name}.svg").write_text(svg + "\n".join(items) + "\n</svg>\n", encoding="utf8", newline="\n")


def main():
    report = ROOT / "BENCHMARKS.md"
    markdown = report.read_text(encoding="utf8")
    overview = []
    results, samples = read_samples()
    for direction, cases in results.items():
        title = DIRECTIONS[direction]
        scores, labels = summary(cases)
        overview.append((title + ("   /   original direction" if direction == "upload" else "   /   mirrored"), scores, labels))
        print(direction, {key: round(value / fastest(scores), 3) if value else None for key, value in scores.items()}, labels)
        groups = []
        rows = ["| Source / payload | Variant | Ion | Blink | Zap | ByteNet | Packet |", "|---|---|---:|---:|---:|---:|---:|"]
        for (suite, variant, event), times in cases.items():
            header = f"{suite}   /   {event}   ·   {variant}   ·   {1000 if suite == 'Blink' else 200} sends"
            labels = {key: f"{value:,.3f} ms" if value else "frame dropped" for key, value in times.items()}
            groups.append((header, times, labels))
            cells = []
            for key in COLORS:
                value = times[key]
                cell = f"{value:,.3f}" if value else "DNF"
                cells.append(f"**{cell}**" if value == fastest(times) else cell)
            rows.append(f"| {suite} / {event} | {variant} | " + " | ".join(cells) + " |")
        marker = f"<!-- {direction} -->"
        before, _, after = markdown.split(marker)
        markdown = before + marker + "\n" + "\n".join(rows) + "\n" + marker + after
        render(direction, groups, title, "Median send + receive per burst   /   30 samples   /   1× = fastest in each row")
    marker = "<!-- noise -->"
    before, _, after = markdown.split(marker)
    markdown = before + marker + "\n" + noise_table(samples) + "\n" + marker + after
    report.write_text(markdown, encoding="utf8", newline="\n")
    render("summary", overview, "Ion   /   Blink   /   Zap   /   ByteNet   /   Packet", "Geometric mean across 14 bursts   /   1× = best complete mean in each direction")


if __name__ == "__main__":
    main()
