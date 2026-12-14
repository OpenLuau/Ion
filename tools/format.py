"""Apply Ion's table layout, then let StyLua handle indentation and calls."""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess


def nodes(node):
    if isinstance(node, list):
        for child in node:
            yield from nodes(child)
    elif isinstance(node, dict):
        if "location" in node and "type" in node:
            yield node
        for child in node.values():
            yield from nodes(child)


def join_calls(raw, tree, starts, span):
    # StyLua expands even short argument lists when a nested call has a callback.
    # Touch only separators and indentation, leaving comments and strings intact.
    edits = []
    indent = {}
    protected = set()
    for node in nodes(tree):
        first, _, last, _ = map(int, re.findall(r"\d+", node["location"]))
        if first == last:
            continue
        if node["type"] in ("AstExprConstantString", "AstExprInterpString"):
            protected.update(range(first + 1, last + 1))
        if node["type"] != "AstExprCall" or not node["args"]:
            continue
        args = node["args"]
        start, end = span(node["func"])[1], span(node)[1]
        if not raw[start:end].startswith(b"(\n") or any(arg["type"] == "AstExprTable" for arg in args):
            continue
        cursor = start + 1
        gaps = []
        for arg in args:
            left, right = span(arg)
            gaps.append((cursor, left, b"" if cursor == start + 1 else b", "))
            cursor = right
        gaps.append((cursor, end - 1, b""))
        if not all(re.fullmatch(rb"[\s,]*", raw[a:b]) for a, b, _ in gaps):
            continue
        edits.extend(gaps)
        for arg in args:
            line, _, final, _ = map(int, re.findall(r"\d+", arg["location"]))
            for row in range(line + 1, final + 1):
                indent[row] = indent.get(row, 0) + 1

    covered = {pos for a, b, _ in edits for pos in range(a, b)}
    for row, count in indent.items():
        pos = starts[row]
        if row not in protected and pos not in covered and raw[pos:pos + count] == b"\t" * count:
            edits.append((pos, pos + count, b""))
    for a, b, replacement in sorted(set(edits), reverse=True):
        raw = raw[:a] + replacement + raw[b:]
    return raw


def layout(raw, calls=False):
    starts = [0] + [match.end() for match in re.finditer(b"\n", raw)]

    def span(node):
        line, col, last, end = map(int, re.findall(r"\d+", node["location"]))
        return starts[line] + col, starts[last] + end

    output = subprocess.check_output([os.getenv("LUAU_AST", "luau-ast"), "-"], input=raw)
    edits = []
    tree = json.loads(output.decode(errors="replace"))["root"]
    if calls:
        return join_calls(raw, tree, starts, span)
    for table in nodes(tree):
        if table["type"] == "AstTypeTable" and table.get("props"):
            start, end = span(table)
            if raw[start:start + 1] == b"{":
                after = start + 1
                while raw[after:after + 1].isspace():
                    after += 1
                edits.append((start + 1, after, b"\n"))
            continue
        if table["type"] != "AstExprTable" or not table["items"]:
            continue
        start, end = span(table)
        items = table["items"]
        if raw[start:start + 1] != b"{" or raw[end - 1:end] != b"}":
            raise ValueError("Unexpected table offsets")
        if any(item["kind"] != "item" for item in items):
            if b"\n" not in raw[start + 1:span(items[0]["value"])[0]].split(b"=", 1)[0]:
                edits.append((start + 1, start + 1, b"\n"))
            continue

        # Edit only gaps. Never flatten comments, string contents or callback bodies.
        cursor = start + 1
        for item in items:
            left, right = span(item["value"])
            if re.fullmatch(rb"[\s,;]*", raw[cursor:left]):
                edits.append((cursor, left, b" " if cursor == start + 1 else b", "))
            cursor = right
        if re.fullmatch(rb"[\s,;]*", raw[cursor:end - 1]):
            edits.append((cursor, end - 1, b" "))

    for start, end, replacement in sorted(set(edits), reverse=True):
        raw = raw[:start] + replacement + raw[end:]
    return raw


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    changed = []
    for folder in ("src", "plugin", "examples", "tests", "tools", "bench"):
        for path in sorted(Path(folder).rglob("*.luau")):
            if path == Path("tests/fixtures/Compiled.luau"):
                continue
            source = layout(path.read_bytes().replace(b"\r\n", b"\n"))
            result = subprocess.run(
                [os.getenv("STYLUA", "stylua"), "--stdin-filepath", str(path), "-"],
                input=source, stdout=subprocess.PIPE, check=True,
            )
            formatted = layout(result.stdout, calls=True)
            if formatted != path.read_bytes().replace(b"\r\n", b"\n"):
                changed.append(path)
                if not args.check:
                    path.write_bytes(formatted)
    if args.check and changed:
        raise SystemExit("Run python tools/format.py for " + ", ".join(map(str, changed)))


if __name__ == "__main__":
    main()
