"""Generate isolated library factories, then time them together in native Luau."""
import argparse
import os
import re
import shutil
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
BYTE = "d8262827b573efad10593c7d1dae451a78fe98b5"
PACKET = "32376378c512a26ec0612cacd4d7031dfe33e3d2"


def checkout(path, ref):
    revision = subprocess.check_output(["git", "-C", path, "rev-parse", "HEAD"], text=True).strip()
    if revision != ref:
        raise SystemExit(f"Expected {path} at {ref}, got {revision}")
    subprocess.run(["git", "-C", path, "diff", "--quiet", "HEAD"], check=True)
    return path


BLINK = "86b04ef50101fea622f7b701eaf936924040e5cd"
SATSET = "41f6894fa2f0ac2f5c5ff609808736a951179dcb"


def generate(temp, definitions, upload, zap):
    for kind, source in definitions.items():
        text = source.read_text(encoding="utf-8")
        text = re.sub(r"^(opt|option) .*Output.*$|^opt .*_output.*$", "", text, flags=re.M)
        if not upload:
            text = text.replace("From: Client", "From: Server").replace("from: Client", "from: Server")
        if kind == "blink":
            text = 'option ManualReplication = true\n' + text
        else:
            text = 'opt server_output = "server.luau"\nopt client_output = "client.luau"\nopt manual_event_loop = true\n' + text
        (temp / ("case." + kind)).write_text(text, encoding="utf-8")
    subprocess.run(["lune", "run", "generate"], check=True, cwd=temp)
    subprocess.run([zap, temp / "case.zap"], check=True)
    if "Zap v0.6.29" not in (temp / "server.luau").read_text(encoding="utf-8"):
        raise SystemExit("Use Zap 0.6.29")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bytenet", type=Path, required=True)
    parser.add_argument("--packet", type=Path, required=True)
    parser.add_argument("--blink", type=Path, required=True)
    parser.add_argument("--satset", type=Path, required=True)
    parser.add_argument("--zap", default="zap")
    parser.add_argument("--rounds", default=3, type=int)
    parser.add_argument("--passes", default=10, type=int)
    parser.add_argument("--out", type=Path, default=Path("bench/results.csv"))
    args = parser.parse_args()
    byte = checkout(args.bytenet, BYTE) / "src"
    packet = checkout(args.packet, PACKET) / "packages/src/Packet"
    blink = checkout(args.blink, BLINK)
    satset = checkout(args.satset, SATSET) / "benchmarks/src/shared"
    if min(args.passes, args.rounds) < 1:
        parser.error("passes and rounds must be positive")
    with tempfile.TemporaryDirectory() as folder:
        temp = Path(folder)
        shutil.copytree(blink / "src", temp / "src")
        (temp / "generate.luau").write_text("""
local fs = require("@lune/fs")
local parser = require("./src/Parser")
local generator = require("./src/Generator")
local ast = parser.new("./","case.blink"):Parse(fs.readFile("case.blink"))
for _,side in {"Client","Server"} do
    fs.writeFile("Blink"..side..".luau",generator.Generate(side,ast))
end
""", encoding="utf-8")
        compiled = temp / "Compiled.luau"
        subprocess.run(["lune", "run", "tools/ion", "compile", "bench/Schema.luau", "-o", compiled], cwd=ROOT, check=True)
        parts = ["--!native\n--!optimize 2\nlocal CFrame = {Angles = vector.create}\nlocal builtin = typeof; local function typeof(v) return if type(v)=='vector' then 'Vector3' else builtin(v) end\nlocal factories = {}"]

        def add(key, path):
            body = path.read_text(encoding="utf-8-sig")
            parts.append(f'factories["{key}"] = function(game, Instance, task, script, require, _G, Vector3, Enum, ...)\n{body}\nend')

        for name in ["Network", "Serializer"]:
            add(name, ROOT / f"src/{name}.luau")
        add("schema", ROOT / "bench/Schema.luau")
        add("compiled", compiled)
        modules = ["types", "packets/packet", "namespaces/packetIDs", "namespaces/namespacesDependencies"]
        modules += ["process/" + x for x in ["server", "client", "bufferWriter", "read", "readRefs"]]
        modules += ["dataTypes/" + x for x in ["struct", "array", "string", "bool", "uint8", "vec3"]]
        for name in modules:
            add("ByteNet/" + name, byte / (name + ".luau"))
        for source in sorted(packet.rglob("*.luau")):
            key = source.relative_to(packet).with_suffix("")
            add("Packet/" + (key.parent if key.name == "init" else key).as_posix(), source)

        common = parts.copy()
        bundles = []
        rows = ["suite,direction,event,variant,library,pass,sent,received,bytes,send_us,receive_us"]
        for suite in ("Blink", "Satset"):
            if suite == "Blink":
                shared = blink / "benchmark/src/shared"
                definitions = {ext: blink / f"benchmark/definitions/Definition.{ext}" for ext in ("blink", "zap")}
            else:
                shared = satset
                definitions = {"blink": shared / "modes/blink_gen/definition.blink", "zap": shared / "modes/zap_gen/zap.zap"}
            for upload in (True, False):
                print(suite, "client to server" if upload else "server to client", flush=True)
                generate(temp, definitions, upload, args.zap)
                parts = common.copy()
                for side in ("Server", "Client"):
                    add("Blink" + side, temp / f"Blink{side}.luau")
                    add("Zap" + side, temp / f"{side.lower()}.luau")
                cases = sorted(p for p in (shared / "benches").glob("*.luau") if p.stem != "init")
                for case in cases:
                    add("payload/" + case.stem, case)
                if suite == "Satset":
                    add("variants", shared / "PayloadVariants.luau")
                runner = (ROOT / "bench/Upstream.luau").read_text(encoding="utf-8")
                parts.append(f'local run = (function()\n{runner}\nend)()\nrun(factories,"{suite}",{str(upload).lower()},{args.passes})')
                bundle = temp / f"{suite}-{upload}.luau"
                bundle.write_text("\n".join(parts), encoding="utf-8")
                case_count = len(cases) * (2 if suite == "Satset" else 1)
                bundles.append((bundle, case_count))
        for index in range(args.rounds):
            order = reversed(bundles) if index % 2 else bundles
            for bundle, case_count in order:
                print(f"Round {index + 1}/{args.rounds} {bundle.stem}", flush=True)
                output = subprocess.check_output([os.environ.get("LUAU_BIN", "luau"), "--codegen", "-O2", bundle], text=True)
                samples = output.splitlines()
                if len(samples) != case_count * 5 * args.passes:
                    raise RuntimeError("Incomplete benchmark output")
                for sample in samples:
                    fields = sample.split(",")
                    fields[5] = str(index * args.passes + int(fields[5]))
                    rows.append(",".join(fields))
        args.out.write_text("\n".join(rows) + "\n", encoding="utf-8", newline="\n")


if __name__ == "__main__":
    main()
