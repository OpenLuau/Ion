#!/usr/bin/env python3
"""Fetch, pin, generate, and bundle benchmark competitor libraries for headless Luau and Studio.

Caches all downloaded repositories, generated Blink/Zap/Ion bindings, and headless Luau factory
bundles under `bench/.cache/`. Re-runs automatically whenever pinned commits or definitions change.
"""

from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import stat
import subprocess
import sys
import urllib.request
import zipfile

BENCH = Path(__file__).resolve().parent
ROOT = BENCH.parent
CACHE = BENCH / ".cache"
REPOS = CACHE / "repos"
BIN_DIR = CACHE / "bin"
GEN_DIR = CACHE / "gen"
LIBS_DIR = CACHE / "libs"
STAMP = CACHE / ".stamp"

PINNED_REPOS: dict[str, tuple[str, str]] = {
    "blink": ("https://github.com/1Axen/blink.git", "86b04ef50101fea622f7b701eaf936924040e5cd"),
    "satset": ("https://github.com/bookek/satset.git", "41f6894fa2f0ac2f5c5ff609808736a951179dcb"),
    "bytenet": ("https://github.com/ffrostfall/ByteNet.git", "d8262827b573efad10593c7d1dae451a78fe98b5"),
    "packet": ("https://github.com/KashTheKing/library.git", "32376378c512a26ec0612cacd4d7031dfe33e3d2"),
}

ION_V1_COMMIT = "146d66253ff0696a3ba1048453997684fe7b1006"

UPSTREAM_SUITE_PINS: dict[str, dict[str, str]] = {
    "blink": {
        "name": "Blink (0.18.9) / QuickNet",
        "repo": "1Axen/blink",
        "commit": "86b04ef50101fea622f7b701eaf936924040e5cd",
        "path": "benchmark/src/shared/benches",
    },
    "satset_static": {
        "name": "Satset (v0.6.0) Static",
        "repo": "bookek/satset",
        "commit": "41f6894fa2f0ac2f5c5ff609808736a951179dcb",
        "path": "benchmarks/src/shared/benches",
    },
    "satset_moving": {
        "name": "Satset (v0.6.0) Moving",
        "repo": "bookek/satset",
        "commit": "41f6894fa2f0ac2f5c5ff609808736a951179dcb",
        "path": "benchmarks/src/shared/PayloadVariants.luau",
    },
    "blinkblox": {
        "name": "BlinkBlox Scenarios",
        "repo": "XopoIII/BlinkBlox",
        "commit": "f176395788c053ecab38edc27f33d137938cc8b4",
        "path": "benchmark/Scenarios.luau",
    },
    "relay": {
        "name": "Relay event-v1",
        "repo": "steven-dinh/relay",
        "commit": "31eb41a23a597256faf8c41675701390174a3ce2",
        "path": "benchmarks/contracts/event-v1.luau",
    },
    "virtualnet": {
        "name": "VirtualNet Payloads",
        "repo": "Virtualdesign0/VirtualNet",
        "commit": "4e7d72b01bb9da9e6f410c2d4f8b6ff8ea82a86f",
        "path": "benchmarks/Payloads.luau",
    },
    "netray": {
        "name": "NetRay-Compile",
        "repo": "AstaWasTaken/NetRay-Compile",
        "commit": "bf31a779fe8d24743d611206d092f97a3c0e950d",
        "path": "Benchmark/Benchmark.idl",
    },
    "courier": {
        "name": "Courier RPG Schedule",
        "repo": "XoifaiI/Courier",
        "commit": "16dc42663c1dc1b2460da6110ae29eca3a50b158",
        "path": "bench/schemas/Bench.blink",
    },
    "lync": {
        "name": "Lync Suite",
        "repo": "Axp3cter/Lync",
        "commit": "3dbcbd31fd95cddda6b7f945e23c3ee18de8de80",
        "path": "bench/suite",
    },
}

ZAP_VERSION = "0.6.29"
ZAP_ASSETS: dict[tuple[str, str], tuple[str, str]] = {
    ("Linux", "x86_64"): (
        f"https://github.com/red-blox/zap/releases/download/v{ZAP_VERSION}/zap-{ZAP_VERSION}-linux-x86_64.zip",
        "zap",
    ),
    ("Darwin", "arm64"): (
        f"https://github.com/red-blox/zap/releases/download/v{ZAP_VERSION}/zap-{ZAP_VERSION}-macos-aarch64.zip",
        "zap",
    ),
    ("Darwin", "x86_64"): (
        f"https://github.com/red-blox/zap/releases/download/v{ZAP_VERSION}/zap-{ZAP_VERSION}-macos-x86_64.zip",
        "zap",
    ),
    ("Windows", "AMD64"): (
        f"https://github.com/red-blox/zap/releases/download/v{ZAP_VERSION}/zap-{ZAP_VERSION}-windows-x86_64.zip",
        "zap.exe",
    ),
}

# Exact schema definitions shared across Track A (Matched-Semantics Speed) and Track B (Pareto).
BLINK_COMMON_TYPES = """\
struct Entity {
    id: u8,
    x: u8,
    y: u8,
    z: u8,
    orientation: u8,
    animation: u8,
}

struct Mixed {
    id: u8,
    health: u8,
    position: vector,
    velocity: vector,
    name: string,
    isRunning: boolean,
    animation: u8,
    team: u8,
}

struct SnapshotEntity {
    id: u16,
    px: f32,
    py: f32,
    pz: f32,
    qx: i16,
    qy: i16,
    qz: i16,
    vx: f32,
    vy: f32,
    vz: f32,
    hp: u8,
    grounded: boolean,
    sprinting: boolean,
    blocking: boolean,
    stunned: boolean,
    inCombat: boolean,
    visible: boolean,
    targetId: u16?,
    action: u8,
}

struct MtuEntity {
    id: u16,
    px: i16,
    py: i16,
    pz: i16,
    vx: i8,
    vy: i8,
    vz: i8,
    hp: u8,
    grounded: boolean,
    sprinting: boolean,
    blocking: boolean,
    visible: boolean,
    action: u8,
}

struct BBUnit {
    id: u16,
    x: f32,
    y: f32,
    z: f32,
    health: u8,
    moving: boolean,
    crouched: boolean,
}

struct BBInput {
    move: u8,
    turn: i16,
    jump: boolean,
    sprint: boolean,
}

struct RelayTiny {
    sequence: u32,
    enabled: boolean,
}

struct RelayState {
    sequence: u32,
    entityId: u16,
    position: vector,
    yaw: f32,
    health: u8,
}

struct VNetSmall {
    id: u32,
    flag: boolean,
    code: string,
}

struct VNetStats {
    hp: u16,
    mana: u16,
    speed: u8,
}

struct VNetMedium {
    id: u32,
    position: vector,
    look: vector,
    stats: VNetStats,
    tags: string[],
}

struct VNetInnerC {
    ok: boolean,
    label: string,
}

struct VNetNested {
    a: u32[],
    b: u32[],
    c: VNetInnerC,
}

struct VNetLarge {
    id: u32,
    position: vector,
    look: vector,
    samples: u32[],
    text: string,
    nested: VNetNested,
}

struct VNetFrameEntity {
    active: boolean,
    health: u16,
    id: u32,
    position: vector,
    velocity: vector,
}

struct NetRayCar {
    brand: string,
    carName: string,
    carId: u16,
    available: boolean,
    dealers: u8,
    price: f64,
}

struct NetRayState {
    a: u32,
    b: u32,
    c: u32,
}

struct CourierMove {
    dir: vector,
    sprint: boolean,
    seq: u16,
}

struct CourierVitals {
    health: u16,
    shield: u16,
    stamina: f32,
}

struct CourierUnit {
    id: u16,
    at: vector,
    facing: vector,
    team: u8,
    vitals: CourierVitals,
    stance: u8,
}

struct CourierHit {
    target: u16,
    amount: u16,
    kind: u8,
    critical: boolean,
    at: vector,
}

struct CourierItem {
    id: u16,
    kind: u8,
    rarity: u8,
    count: u16,
    durability: f32?,
}

struct CourierSlot {
    index: u8,
    item: CourierItem?,
}

struct CourierQuest {
    id: u16,
    step: u8,
    progress: u16[],
    done: boolean,
}

map CourierTokens = {[string]: u32}

enum CourierAbility = "Kind" {
    Dash { direction: vector },
    Blink { to: vector },
    Shield { seconds: f32 },
    Heal { target: u16, amount: u16 },
    Summon { creature: u8, at: vector, count: u8 },
}

struct LyncMotion {
    id: u16,
    x: f32,
    y: f32,
    z: f32,
    vx: f32,
    vy: f32,
    vz: f32,
    yaw: f32,
    grounded: boolean,
}
"""

ZAP_COMMON_TYPES = """\
type Entity = struct {
    id: u8,
    x: u8,
    y: u8,
    z: u8,
    orientation: u8,
    animation: u8,
}

type Mixed = struct {
    id: u8,
    health: u8,
    position: vector,
    velocity: vector,
    name: string.utf8(0..65535),
    isRunning: boolean,
    animation: u8,
    team: u8,
}

type SnapshotEntity = struct {
    id: u16,
    px: f32,
    py: f32,
    pz: f32,
    qx: i16,
    qy: i16,
    qz: i16,
    vx: f32,
    vy: f32,
    vz: f32,
    hp: u8,
    grounded: boolean,
    sprinting: boolean,
    blocking: boolean,
    stunned: boolean,
    inCombat: boolean,
    visible: boolean,
    targetId: u16?,
    action: u8,
}

type MtuEntity = struct {
    id: u16,
    px: i16,
    py: i16,
    pz: i16,
    vx: i8,
    vy: i8,
    vz: i8,
    hp: u8,
    grounded: boolean,
    sprinting: boolean,
    blocking: boolean,
    visible: boolean,
    action: u8,
}

type BBUnit = struct {
    id: u16,
    x: f32,
    y: f32,
    z: f32,
    health: u8,
    moving: boolean,
    crouched: boolean,
}

type BBInput = struct {
    move: u8,
    turn: i16,
    jump: boolean,
    sprint: boolean,
}

type RelayTiny = struct {
    sequence: u32,
    enabled: boolean,
}

type RelayState = struct {
    sequence: u32,
    entityId: u16,
    position: vector,
    yaw: f32,
    health: u8,
}

type VNetSmall = struct {
    id: u32,
    flag: boolean,
    code: string.utf8(0..65535),
}

type VNetStats = struct {
    hp: u16,
    mana: u16,
    speed: u8,
}

type VNetMedium = struct {
    id: u32,
    position: vector,
    look: vector,
    stats: VNetStats,
    tags: string.utf8(0..65535)[],
}

type VNetInnerC = struct {
    ok: boolean,
    label: string.utf8(0..65535),
}

type VNetNested = struct {
    a: u32[],
    b: u32[],
    c: VNetInnerC,
}

type VNetLarge = struct {
    id: u32,
    position: vector,
    look: vector,
    samples: u32[],
    text: string.utf8(0..65535),
    nested: VNetNested,
}

type VNetFrameEntity = struct {
    active: boolean,
    health: u16,
    id: u32,
    position: vector,
    velocity: vector,
}

type NetRayCar = struct {
    brand: string.utf8(0..65535),
    carName: string.utf8(0..65535),
    carId: u16,
    available: boolean,
    dealers: u8,
    price: f64,
}

type NetRayState = struct {
    a: u32,
    b: u32,
    c: u32,
}

type CourierMove = struct {
    dir: vector,
    sprint: boolean,
    seq: u16,
}

type CourierVitals = struct {
    health: u16,
    shield: u16,
    stamina: f32,
}

type CourierUnit = struct {
    id: u16,
    at: vector,
    facing: vector,
    team: u8,
    vitals: CourierVitals,
    stance: u8,
}

type CourierHit = struct {
    target: u16,
    amount: u16,
    kind: u8,
    critical: boolean,
    at: vector,
}

type CourierItem = struct {
    id: u16,
    kind: u8,
    rarity: u8,
    count: u16,
    durability: f32?,
}

type CourierSlot = struct {
    index: u8,
    item: CourierItem?,
}

type CourierQuest = struct {
    id: u16,
    step: u8,
    progress: u16[],
    done: boolean,
}

type CourierTokens = map { [string.utf8(0..65535)]: u32 }

type CourierAbility = enum "Kind" {
    Dash { direction: vector },
    Blink { to: vector },
    Shield { seconds: f32 },
    Heal { target: u16, amount: u16 },
    Summon { creature: u8, at: vector, count: u8 },
}

type LyncMotion = struct {
    id: u16,
    x: f32,
    y: f32,
    z: f32,
    vx: f32,
    vy: f32,
    vz: f32,
    yaw: f32,
    grounded: boolean,
}
"""


def _blink_idl(from_side: str) -> str:
    return (
        "option ManualReplication = true\n"
        "option Casing = Pascal\n\n"
        + BLINK_COMMON_TYPES
        + f"""
event SingleU8 {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: u8,
}}

event Mixed {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: Mixed,
}}

event EntitiesFrame {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: Entity[],
}}

event EntitiesBurst {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: Entity[],
}}

event Booleans {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: boolean[],
}}

event Strings {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: string[],
}}

event Vectors {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: vector[],
}}

event Snapshot {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: SnapshotEntity[],
}}

event MtuBatch {{
    from: {from_side},
    type: Unreliable,
    call: SingleSync,
    data: MtuEntity[],
}}

event BBUnit {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: BBUnit,
}}

event BBInput {{
    from: {from_side},
    type: Unreliable,
    call: SingleSync,
    data: BBInput,
}}

event BBWorld {{
    from: {from_side},
    type: Unreliable,
    call: SingleSync,
    data: BBUnit[],
}}

event BBSelf {{
    from: {from_side},
    type: Unreliable,
    call: SingleSync,
    data: BBUnit,
}}

event RelayTiny {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: RelayTiny,
}}

event RelayState {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: RelayState,
}}

event VNetTiny {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: u32,
}}

event VNetSmall {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: VNetSmall,
}}

event VNetMedium {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: VNetMedium,
}}

event VNetLarge {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: VNetLarge,
}}

event VNetFrameEntity {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: VNetFrameEntity,
}}

event NetRayCar {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: NetRayCar,
}}

event NetRayState {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: NetRayState,
}}

event CourierMove {{
    from: {from_side},
    type: Unreliable,
    call: SingleSync,
    data: CourierMove,
}}

event CourierUnit {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: CourierUnit,
}}

event CourierHits {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: CourierHit[],
}}

event CourierSlot {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: CourierSlot,
}}

event CourierQuest {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: CourierQuest,
}}

event CourierTokens {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: CourierTokens,
}}

event CourierAbility {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: CourierAbility,
}}

event LyncEmpty {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
}}

event LyncMotion {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: LyncMotion,
}}

function Lookup {{
    yield: Coroutine,
    data: u16,
    return: boolean,
}}
"""
    )


def _blink_many128_idl(from_side: str) -> str:
    events = "\n".join(
        f"event Many{i:03d} {{ from: {from_side}, type: Reliable, call: SingleSync, data: u8 }}"
        for i in range(1, 129)
    )
    return "option ManualReplication = true\noption Casing = Pascal\n\n" + events + "\n"


def _zap_idl(from_side: str) -> str:
    return (
        'opt server_output = "server.luau"\n'
        'opt client_output = "client.luau"\n'
        "opt manual_event_loop = true\n"
        "opt casing = \"PascalCase\"\n\n"
        + ZAP_COMMON_TYPES
        + f"""
event SingleU8 = {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: u8,
}}

event Mixed = {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: Mixed,
}}

event EntitiesFrame = {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: Entity[],
}}

event EntitiesBurst = {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: Entity[],
}}

event Booleans = {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: boolean[],
}}

event Strings = {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: string.utf8(0..65535)[],
}}

event Vectors = {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: vector[],
}}

event Snapshot = {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: SnapshotEntity[],
}}

event MtuBatch = {{
    from: {from_side},
    type: Unreliable,
    call: SingleSync,
    data: MtuEntity[],
}}

event BBUnit = {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: BBUnit,
}}

event BBInput = {{
    from: {from_side},
    type: Unreliable,
    call: SingleSync,
    data: BBInput,
}}

event BBWorld = {{
    from: {from_side},
    type: Unreliable,
    call: SingleSync,
    data: BBUnit[],
}}

event BBSelf = {{
    from: {from_side},
    type: Unreliable,
    call: SingleSync,
    data: BBUnit,
}}

event RelayTiny = {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: RelayTiny,
}}

event RelayState = {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: RelayState,
}}

event VNetTiny = {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: u32,
}}

event VNetSmall = {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: VNetSmall,
}}

event VNetMedium = {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: VNetMedium,
}}

event VNetLarge = {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: VNetLarge,
}}

event VNetFrameEntity = {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: VNetFrameEntity,
}}

event NetRayCar = {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: NetRayCar,
}}

event NetRayState = {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: NetRayState,
}}

event CourierMove = {{
    from: {from_side},
    type: Unreliable,
    call: SingleSync,
    data: CourierMove,
}}

event CourierUnit = {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: CourierUnit,
}}

event CourierHits = {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: CourierHit[],
}}

event CourierSlot = {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: CourierSlot,
}}

event CourierQuest = {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: CourierQuest,
}}

event CourierTokens = {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: CourierTokens,
}}

event CourierAbility = {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: CourierAbility,
}}

event LyncEmpty = {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
}}

event LyncMotion = {{
    from: {from_side},
    type: Reliable,
    call: SingleSync,
    data: LyncMotion,
}}

funct Lookup = {{
    call: Sync,
    args: u16,
    rets: boolean,
}}
"""
    )


def _zap_many128_idl(from_side: str) -> str:
    events = "\n".join(
        f"event Many{i:03d} = {{ from: {from_side}, type: Reliable, call: SingleSync, data: u8 }}"
        for i in range(1, 129)
    )
    return (
        'opt server_output = "server.luau"\n'
        'opt client_output = "client.luau"\n'
        "opt manual_event_loop = true\n"
        'opt casing = "PascalCase"\n\n'
        + events
        + "\n"
    )


def find_tool(name: str, env_var: str | None = None) -> str:
    """Resolve a tool executable from env override, PATH (avoiding broken rokit shims), or rokit storage."""
    if env_var and os.environ.get(env_var):
        return os.environ[env_var]
    # Prefer direct rokit tool-storage binary matching rokit.toml if available, else PATH.
    rokit_storage = Path.home() / ".rokit" / "tool-storage"
    if rokit_storage.is_dir():
        matches = sorted(rokit_storage.glob(f"*/*/*/{name}"))
        if matches:
            return str(matches[-1])
    found = shutil.which(name)
    if found:
        return found
    sys.exit(f"error: required tool '{name}' not found on PATH or ~/.rokit/tool-storage")


def ensure_repo(name: str, url: str, commit: str) -> Path:
    dest = REPOS / name
    if dest.is_dir():
        rev = subprocess.run(
            ["git", "-C", str(dest), "rev-parse", "HEAD"],
            capture_output=True,
            text=True,
            check=False,
        )
        if rev.returncode == 0 and rev.stdout.strip() == commit:
            return dest
        shutil.rmtree(dest)
    dest.parent.mkdir(parents=True, exist_ok=True)
    print(f"  fetching {name} @ {commit[:7]}...", file=sys.stderr, flush=True)
    subprocess.run(["git", "init", "-q", str(dest)], check=True)
    subprocess.run(["git", "-C", str(dest), "remote", "add", "origin", url], check=True)
    subprocess.run(
        ["git", "-C", str(dest), "fetch", "--depth", "1", "origin", commit],
        check=True,
        stdout=subprocess.DEVNULL,
    )
    subprocess.run(
        ["git", "-C", str(dest), "checkout", "-q", "FETCH_HEAD"],
        check=True,
    )
    return dest


def ensure_zap() -> Path:
    system = platform.system()
    machine = platform.machine()
    key = (system, machine)
    if key not in ZAP_ASSETS:
        found = shutil.which("zap")
        if found:
            return Path(found)
        sys.exit(f"error: unsupported platform for auto-fetching Zap: {key}")
    url, bin_name = ZAP_ASSETS[key]
    dest = BIN_DIR / bin_name
    if dest.is_file():
        out = subprocess.run([str(dest), "--version"], capture_output=True, text=True, check=False)
        if out.returncode == 0 and ZAP_VERSION in (out.stdout + out.stderr):
            return dest
    BIN_DIR.mkdir(parents=True, exist_ok=True)
    zip_path = BIN_DIR / f"zap-{ZAP_VERSION}.zip"
    print(f"  fetching zap {ZAP_VERSION} from {url}...", file=sys.stderr, flush=True)
    urllib.request.urlretrieve(url, zip_path)
    with zipfile.ZipFile(zip_path, "r") as zf:
        member = next((m for m in zf.namelist() if Path(m).name == bin_name), None)
        if not member:
            sys.exit(f"error: '{bin_name}' not found in {zip_path}")
        dest.write_bytes(zf.read(member))
    zip_path.unlink(missing_ok=True)
    dest.chmod(dest.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
    return dest


def _wrap_factories(entries: list[tuple[str, str]], header_extra: str = "") -> str:
    """Wrap Luau module sources into an isolated factory bundle table."""
    parts = [
        "--!optimize 2",
        "--!native",
        "-- Auto-generated by bench/assemble.py. Do not edit.",
        header_extra,
        "local factories = {}",
    ]
    for key, body in entries:
        # Strip BOM and leading --!strict/--!native/--!optimize directives inside wrapped body
        cleaned = body.lstrip("\ufeff")
        out_lines = []
        for ln in cleaned.splitlines():
            ls = ln.lstrip()
            if ls.startswith(("--!strict", "--!nonstrict", "--!nocheck", "--!native", "--!optimize")):
                continue
            if ls.startswith("export type "):
                ln = ln.replace("export type ", "type ", 1)
            out_lines.append(ln)
        cleaned = "\n".join(out_lines)
        parts.append(
            f'factories[{json.dumps(key)}] = function(game, Instance, task, script, require, _G, Vector3, CFrame, Color3, Enum, typeof, ...)\n'
            f"{cleaned}\n"
            "end"
        )
    parts.append("return factories")
    return "\n".join(parts) + "\n"


def _build_blink(blink_repo: Path, lune_bin: str) -> None:
    work = GEN_DIR / "blink_work"
    if work.exists():
        shutil.rmtree(work)
    shutil.copytree(blink_repo / "src", work / "src")
    (work / "generate.luau").write_text(
        'local fs = require("@lune/fs")\n'
        'local parser = require("./src/Parser")\n'
        'local generator = require("./src/Generator")\n'
        'local process = require("@lune/process")\n'
        'local file = process.args[1]\n'
        'local prefix = process.args[2]\n'
        'local ast = parser.new("./", file):Parse(fs.readFile(file))\n'
        'for _, side in {"Client", "Server"} do\n'
        '    fs.writeFile(prefix .. side .. ".luau", generator.Generate(side, ast))\n'
        "end\n",
        encoding="utf-8",
    )
    entries: list[tuple[str, str]] = []
    for direction, side in (("upload", "Client"), ("download", "Server")):
        idl_name = f"{direction}.blink"
        (work / idl_name).write_text(_blink_idl(side), encoding="utf-8")
        subprocess.run([lune_bin, "run", "generate", idl_name, direction + "_"], cwd=work, check=True)
        for s in ("Server", "Client"):
            gen_path = work / f"{direction}_{s}.luau"
            entries.append((f"{direction}_{s}", gen_path.read_text(encoding="utf-8")))
        many_name = f"many_{direction}.blink"
        (work / many_name).write_text(_blink_many128_idl(side), encoding="utf-8")
        subprocess.run([lune_bin, "run", "generate", many_name, f"many_{direction}_"], cwd=work, check=True)
        for s in ("Server", "Client"):
            gen_path = work / f"many_{direction}_{s}.luau"
            entries.append((f"many_{direction}_{s}", gen_path.read_text(encoding="utf-8")))
    (LIBS_DIR / "blink.luau").write_text(_wrap_factories(entries), encoding="utf-8")


def _build_zap(zap_bin: Path) -> None:
    work = GEN_DIR / "zap_work"
    if work.exists():
        shutil.rmtree(work)
    work.mkdir(parents=True, exist_ok=True)
    entries: list[tuple[str, str]] = []
    for direction, side in (("upload", "Client"), ("download", "Server")):
        sub = work / direction
        sub.mkdir(parents=True, exist_ok=True)
        idl_path = sub / "case.zap"
        idl_path.write_text(_zap_idl(side), encoding="utf-8")
        subprocess.run([str(zap_bin), str(idl_path)], cwd=sub, check=True)
        for s in ("Server", "Client"):
            gen_path = sub / f"{s.lower()}.luau"
            entries.append((f"{direction}_{s}", gen_path.read_text(encoding="utf-8")))
        many_sub = work / f"many_{direction}"
        many_sub.mkdir(parents=True, exist_ok=True)
        many_idl = many_sub / "case.zap"
        many_idl.write_text(_zap_many128_idl(side), encoding="utf-8")
        subprocess.run([str(zap_bin), str(many_idl)], cwd=many_sub, check=True)
        for s in ("Server", "Client"):
            gen_path = many_sub / f"{s.lower()}.luau"
            entries.append((f"many_{direction}_{s}", gen_path.read_text(encoding="utf-8")))
    (LIBS_DIR / "zap.luau").write_text(_wrap_factories(entries), encoding="utf-8")


def _build_upstream_fixtures(blink_repo: Path, satset_repo: Path) -> None:
    """Bundle verbatim upstream Blink and Satset payload factories & PayloadVariants.luau."""
    entries: list[tuple[str, str]] = []
    blink_benches = blink_repo / "benchmark" / "src" / "shared" / "benches"
    for name in ("Entities", "Booleans"):
        entries.append((f"blink/{name}", (blink_benches / f"{name}.luau").read_text(encoding="utf-8")))
    satset_shared = satset_repo / "benchmarks" / "src" / "shared"
    for name in ("SingleValue", "Mixed", "Entities", "Booleans", "Strings", "Vectors"):
        entries.append((f"satset/{name}", (satset_shared / "benches" / f"{name}.luau").read_text(encoding="utf-8")))
    entries.append(("satset/PayloadVariants", (satset_shared / "PayloadVariants.luau").read_text(encoding="utf-8")))
    (LIBS_DIR / "upstream_fixtures.luau").write_text(_wrap_factories(entries), encoding="utf-8")


def _build_bytenet(bytenet_repo: Path) -> None:
    src = bytenet_repo / "src"
    entries: list[tuple[str, str]] = []
    for path in sorted(src.rglob("*.luau")):
        rel = path.relative_to(src).with_suffix("")
        key = (rel.parent if rel.name == "init" else rel).as_posix()
        entries.append((key, path.read_text(encoding="utf-8")))
    (LIBS_DIR / "bytenet.luau").write_text(_wrap_factories(entries), encoding="utf-8")


def _build_packet(packet_repo: Path) -> None:
    src = packet_repo / "packages" / "src" / "Packet"
    entries: list[tuple[str, str]] = []
    for path in sorted(src.rglob("*.luau")):
        rel = path.relative_to(src).with_suffix("")
        key = (rel.parent if rel.name == "init" else rel).as_posix()
        entries.append((key, path.read_text(encoding="utf-8")))
    (LIBS_DIR / "packet.luau").write_text(_wrap_factories(entries), encoding="utf-8")


def _git_show_v1(rel_path: str) -> str | None:
    res = subprocess.run(
        ["git", "-C", str(ROOT), "show", f"{ION_V1_COMMIT}:{rel_path}"],
        capture_output=True,
        text=True,
        check=False,
    )
    return res.stdout if res.returncode == 0 else None


def _build_ion_v1(lune_bin: str) -> None:
    """Compile and bundle Ion v0.1 baseline runtime + bindings from git commit ION_V1_COMMIT."""
    ser_src = _git_show_v1("src/Serializer.luau")
    net_src = _git_show_v1("src/Network.luau")
    disp_src = _git_show_v1("src/Dispatch.luau")
    gen_src = _git_show_v1("tools/generator.luau")
    cli_src = _git_show_v1("tools/ion.luau")
    prof_src = _git_show_v1("plugin/Profile.luau")
    ana_src = _git_show_v1("plugin/Analyze.luau")
    if not (ser_src and net_src and disp_src and gen_src and cli_src and prof_src and ana_src):
        if (LIBS_DIR / "ion_v1.luau").is_file():
            return
        sys.exit(f"error: unable to extract Ion v0.1 sources from git commit {ION_V1_COMMIT}")

    work = GEN_DIR / "ion_v1_work"
    if work.exists():
        shutil.rmtree(work)
    (work / "src").mkdir(parents=True, exist_ok=True)
    (work / "tools").mkdir(parents=True, exist_ok=True)
    (work / "plugin").mkdir(parents=True, exist_ok=True)
    (work / "src" / "Serializer.luau").write_text(ser_src, encoding="utf-8")
    (work / "src" / "Network.luau").write_text(net_src, encoding="utf-8")
    (work / "src" / "Dispatch.luau").write_text(disp_src, encoding="utf-8")
    (work / "tools" / "generator.luau").write_text(gen_src, encoding="utf-8")
    (work / "tools" / "ion.luau").write_text(cli_src, encoding="utf-8")
    (work / "plugin" / "Profile.luau").write_text(prof_src, encoding="utf-8")
    (work / "plugin" / "Analyze.luau").write_text(ana_src, encoding="utf-8")

    schema_path = GEN_DIR / "ion_v1_schema.luau"
    schema_path.parent.mkdir(parents=True, exist_ok=True)
    schema_path.write_text(
        """--!strict
return function(S: any)
	local entity = S.struct({
		id = S.u8,
		x = S.u8,
		y = S.u8,
		z = S.u8,
		orientation = S.u8,
		animation = S.u8,
	})
	local snapshotEntity = S.struct({
		id = S.u16,
		px = S.f32,
		py = S.f32,
		pz = S.f32,
		qx = S.i16,
		qy = S.i16,
		qz = S.i16,
		vx = S.f16,
		vy = S.f16,
		vz = S.f16,
		hp = S.u8,
		flags = S.bitflags({ "grounded", "sprinting", "blocking", "stunned", "inCombat", "visible" }),
		targetId = S.optional(S.u16),
		action = S.enum({ "Idle", "Move", "Attack", "Cast" }),
	})
	local mtuEntity = S.struct({
		id = S.u16,
		px = S.i16,
		py = S.i16,
		pz = S.i16,
		vx = S.i8,
		vy = S.i8,
		vz = S.i8,
		hp = S.u8,
		flags = S.bitflags({ "grounded", "sprinting", "blocking", "visible" }),
		action = S.enum({ "Idle", "Move", "Attack", "Cast" }),
	})
	local bbUnit = S.struct({
		id = S.u16,
		x = S.f32,
		y = S.f32,
		z = S.f32,
		health = S.u8,
		moving = S.bool,
		crouched = S.bool,
	})
	local vnetMedium = S.struct({
		id = S.u32,
		position = S.vector3,
		look = S.vector3,
		stats = S.struct({ hp = S.u16, mana = S.u16, speed = S.u8 }),
		tags = S.array(S.string(65535), 255),
	})
	local vnetLarge = S.struct({
		id = S.u32,
		position = S.vector3,
		look = S.vector3,
		samples = S.array(S.u32, 255),
		text = S.string(65535),
		nested = S.struct({
			a = S.array(S.u32, 255),
			b = S.array(S.u32, 255),
			c = S.struct({ ok = S.bool, label = S.string(65535) }),
		}),
	})
	local courierItem = S.struct({
		id = S.u16,
		kind = S.u8,
		rarity = S.u8,
		count = S.u16,
		durability = S.optional(S.f32),
	})
	return {
		SingleU8 = S.u8,
		Mixed = S.struct({
			id = S.u8,
			health = S.u8,
			position = S.vector3,
			velocity = S.vector3,
			name = S.string(65535),
			isRunning = S.bool,
			animation = S.u8,
			team = S.u8,
		}),
		EntitiesFrame = S.array(entity, 1000),
		EntitiesBurst = S.array(entity, 65535),
		Booleans = S.array(S.bool, 65535),
		Strings = S.array(S.string(65535), 65535),
		Vectors = S.array(S.vector3, 65535),
		Snapshot = S.array(snapshotEntity, 1000),
		MtuBatch = S.shortArray(mtuEntity, 255),
		LookupReq = S.u16,
		LookupRes = S.bool,
		BBUnit = bbUnit,
		BBInput = S.struct({ move = S.u8, turn = S.i16, jump = S.bool, sprint = S.bool }),
		BBWorld = S.array(bbUnit, 255),
		BBSelf = bbUnit,
		RelayTiny = S.struct({ sequence = S.u32, enabled = S.bool }),
		RelayState = S.struct({ sequence = S.u32, entityId = S.u16, position = S.vector3, yaw = S.f32, health = S.u8 }),
		VNetTiny = S.u32,
		VNetSmall = S.struct({ id = S.u32, flag = S.bool, code = S.string(65535) }),
		VNetMedium = vnetMedium,
		VNetLarge = vnetLarge,
		VNetFrameEntity = S.struct({ active = S.bool, health = S.u16, id = S.u32, position = S.vector3, velocity = S.vector3 }),
		NetRayCar = S.struct({ brand = S.string(65535), carName = S.string(65535), carId = S.u16, available = S.bool, dealers = S.u8, price = S.f64 }),
		NetRayState = S.struct({ a = S.u32, b = S.u32, c = S.u32 }),
		CourierMove = S.struct({ dir = S.vector3, sprint = S.bool, seq = S.u16 }),
		CourierUnit = S.struct({
			id = S.u16,
			at = S.vector3,
			facing = S.vector3,
			team = S.u8,
			vitals = S.struct({ health = S.u16, shield = S.u16, stamina = S.f32 }),
			stance = S.u8,
		}),
		CourierHits = S.array(S.struct({ target = S.u16, amount = S.u16, kind = S.u8, critical = S.bool, at = S.vector3 }), 255),
		CourierSlot = S.struct({ index = S.u8, item = S.optional(courierItem) }),
		CourierQuest = S.struct({ id = S.u16, step = S.u8, progress = S.array(S.u16, 255), done = S.bool }),
		CourierTokens = S.map(S.string(65535), S.u32, 255),
		CourierAbility = S.union("Kind", {
			Dash = S.struct({ Kind = S.enum({ "Dash" }), direction = S.vector3 }),
			Blink = S.struct({ Kind = S.enum({ "Blink" }), to = S.vector3 }),
			Shield = S.struct({ Kind = S.enum({ "Shield" }), seconds = S.f32 }),
			Heal = S.struct({ Kind = S.enum({ "Heal" }), target = S.u16, amount = S.u16 }),
			Summon = S.struct({ Kind = S.enum({ "Summon" }), creature = S.u8, at = S.vector3, count = S.u8 }),
		}),
		LyncEmpty = S.struct({}),
		LyncMotion = S.struct({ id = S.u16, x = S.f32, y = S.f32, z = S.f32, vx = S.f32, vy = S.f32, vz = S.f32, yaw = S.f32, grounded = S.bool }),
	}
end
""",
        encoding="utf-8",
    )
    compiled_path = GEN_DIR / "ion_v1_compiled.luau"
    subprocess.run(
        [lune_bin, "run", "tools/ion", "compile", str(schema_path), "-o", str(compiled_path)],
        cwd=work,
        check=True,
    )
    entries = [
        ("Serializer", ser_src),
        ("Network", net_src),
        ("Dispatch", disp_src),
        ("Schema", schema_path.read_text(encoding="utf-8")),
        ("Compiled", compiled_path.read_text(encoding="utf-8")),
    ]
    (LIBS_DIR / "ion_v1.luau").write_text(_wrap_factories(entries), encoding="utf-8")


def _build_ion_v02(luau_bin: str) -> None:
    """Compile Ion v0.2 benchmark schemas (standalone Track B codecs + full-network AOT modules)."""
    if not (ROOT / "src" / "init.luau").is_file():
        return
    driver = GEN_DIR / "_gen_ion_v02.luau"
    driver.write_text(
        """--!strict
local Ion = require("../../../src")
local generate = require("../../../tools/generator")

local Entity = Ion.struct({
	id = Ion.u8,
	x = Ion.u8,
	y = Ion.u8,
	z = Ion.u8,
	orientation = Ion.u8,
	animation = Ion.u8,
})

local SnapshotEntity = Ion.struct({
	id = Ion.u16,
	px = Ion.f32,
	py = Ion.f32,
	pz = Ion.f32,
	qx = Ion.i16,
	qy = Ion.i16,
	qz = Ion.i16,
	vx = Ion.f16,
	vy = Ion.f16,
	vz = Ion.f16,
	hp = Ion.u8,
	grounded = Ion.bool,
	sprinting = Ion.bool,
	blocking = Ion.bool,
	stunned = Ion.bool,
	inCombat = Ion.bool,
	visible = Ion.bool,
	targetId = Ion.opt(Ion.u16),
	action = Ion.enum({ Idle = true, Move = true, Attack = true, Cast = true }),
})

local MtuEntity = Ion.struct({
	id = Ion.u16,
	px = Ion.i16,
	py = Ion.i16,
	pz = Ion.i16,
	vx = Ion.i8,
	vy = Ion.i8,
	vz = Ion.i8,
	hp = Ion.u8,
	grounded = Ion.bool,
	sprinting = Ion.bool,
	blocking = Ion.bool,
	visible = Ion.bool,
	action = Ion.enum({ Idle = true, Move = true, Attack = true, Cast = true }),
})

local Mixed = Ion.struct({
	id = Ion.u8,
	health = Ion.u8,
	position = Ion.vec3,
	velocity = Ion.vec3,
	name = Ion.str(65535),
	isRunning = Ion.bool,
	animation = Ion.u8,
	team = Ion.u8,
})

local BBUnit = Ion.struct({
	id = Ion.u16,
	x = Ion.f32,
	y = Ion.f32,
	z = Ion.f32,
	health = Ion.u8,
	moving = Ion.bool,
	crouched = Ion.bool,
})

local VNetMedium = Ion.struct({
	id = Ion.u32,
	position = Ion.vec3,
	look = Ion.vec3,
	stats = Ion.struct({ hp = Ion.u16, mana = Ion.u16, speed = Ion.u8 }),
	tags = Ion.array(Ion.str(65535), 255),
})

local VNetLarge = Ion.struct({
	id = Ion.u32,
	position = Ion.vec3,
	look = Ion.vec3,
	samples = Ion.array(Ion.u32, 255),
	text = Ion.str(65535),
	nested = Ion.struct({
		a = Ion.array(Ion.u32, 255),
		b = Ion.array(Ion.u32, 255),
		c = Ion.struct({ ok = Ion.bool, label = Ion.str(65535) }),
	}),
})

local CourierItem = Ion.struct({
	id = Ion.u16,
	kind = Ion.u8,
	rarity = Ion.u8,
	count = Ion.u16,
	durability = Ion.opt(Ion.f32),
})

local function buildNetSchema(upload: boolean, suite: string?)
	local decl: any = if upload then Ion.toServer else Ion.toClient
	if suite == "many128" then
		local s: { [string]: any } = {}
		for i = 1, 128 do
			s[string.format("Many%03d", i)] = decl(Ion.u8)
		end
		return s
	end
	return {
		SingleU8 = decl(Ion.u8),
		Mixed = decl(Mixed),
		EntitiesFrame = decl(Ion.array(Entity, 1000)),
		EntitiesBurst = decl(Ion.array(Entity, 65535)),
		Booleans = decl(Ion.array(Ion.bool, 65535)),
		Strings = decl(Ion.array(Ion.str(65535), 65535)),
		Vectors = decl(Ion.array(Ion.vec3, 65535)),
		Lookup = Ion.rpc(Ion.u16, Ion.bool),
		BBUnit = decl(BBUnit),
		BBInput = decl(Ion.struct({ move = Ion.u8, turn = Ion.i16, jump = Ion.bool, sprint = Ion.bool }), { unreliable = true }),
		BBWorld = decl(Ion.array(BBUnit, 255), { unreliable = true }),
		BBSelf = decl(BBUnit, { unreliable = true }),
		RelayTiny = decl(Ion.struct({ sequence = Ion.u32, enabled = Ion.bool })),
		RelayState = decl(Ion.struct({ sequence = Ion.u32, entityId = Ion.u16, position = Ion.vec3, yaw = Ion.f32, health = Ion.u8 })),
		VNetTiny = decl(Ion.u32),
		VNetSmall = decl(Ion.struct({ id = Ion.u32, flag = Ion.bool, code = Ion.str(65535) })),
		VNetMedium = decl(VNetMedium),
		VNetLarge = decl(VNetLarge),
		VNetFrameEntity = decl(Ion.struct({ active = Ion.bool, health = Ion.u16, id = Ion.u32, position = Ion.vec3, velocity = Ion.vec3 })),
		NetRayCar = decl(Ion.struct({ brand = Ion.str(65535), carName = Ion.str(65535), carId = Ion.u16, available = Ion.bool, dealers = Ion.u8, price = Ion.f64 })),
		NetRayState = decl(Ion.struct({ a = Ion.u32, b = Ion.u32, c = Ion.u32 })),
		CourierMove = decl(Ion.struct({ dir = Ion.vec3, sprint = Ion.bool, seq = Ion.u16 }), { unreliable = true }),
		CourierUnit = decl(Ion.struct({
			id = Ion.u16,
			at = Ion.vec3,
			facing = Ion.vec3,
			team = Ion.u8,
			vitals = Ion.struct({ health = Ion.u16, shield = Ion.u16, stamina = Ion.f32 }),
			stance = Ion.u8,
		})),
		CourierHits = decl(Ion.array(Ion.struct({ target = Ion.u16, amount = Ion.u16, kind = Ion.u8, critical = Ion.bool, at = Ion.vec3 }), 255)),
		CourierSlot = decl(Ion.struct({ index = Ion.u8, item = Ion.opt(CourierItem) })),
		CourierQuest = decl(Ion.struct({ id = Ion.u16, step = Ion.u8, progress = Ion.array(Ion.u16, 255), done = Ion.bool })),
		CourierTokens = decl(Ion.map(Ion.str(65535), Ion.u32, 255)),
		CourierAbility = decl(Ion.tagged({
			Dash = Ion.struct({ direction = Ion.vec3 }),
			Blink = Ion.struct({ to = Ion.vec3 }),
			Shield = Ion.struct({ seconds = Ion.f32 }),
			Heal = Ion.struct({ target = Ion.u16, amount = Ion.u16 }),
			Summon = Ion.struct({ creature = Ion.u8, at = Ion.vec3, count = Ion.u8 }),
		}, "Kind")),
		LyncEmpty = decl(),
		LyncMotion = decl(Ion.struct({ id = Ion.u16, x = Ion.f32, y = Ion.f32, z = Ion.f32, vx = Ion.f32, vy = Ion.f32, vz = Ion.f32, yaw = Ion.f32, grounded = Ion.bool })),
	}
end

local mode = ...
local targetSchema: { [string]: any }
if mode == "upload" then
	targetSchema = buildNetSchema(true, nil)
elseif mode == "download" then
	targetSchema = buildNetSchema(false, nil)
elseif mode == "many128_upload" then
	targetSchema = buildNetSchema(true, "many128")
elseif mode == "many128_download" then
	targetSchema = buildNetSchema(false, "many128")
else
	targetSchema = {
		Snapshot = Ion.array(SnapshotEntity, 1000),
		SnapshotSoA = Ion.soa(SnapshotEntity, { max = 1000, delta = { "id" } }),
		SnapshotSoACols = Ion.soaColumns(SnapshotEntity, { max = 1000, delta = { "id" } }),
		SnapshotDelta = Ion.delta(Ion.keyedArray("id", SnapshotEntity, 1000)),
		MtuBatch = Ion.array(MtuEntity, 255),
		MtuSoA = Ion.soa(MtuEntity, { max = 255, delta = { "id" } }),
	}
end

local source, compN, totalN = generate(targetSchema)
assert(compN == totalN, string.format("Ion v0.2 AOT (%s) compiled %d/%d codecs", tostring(mode), compN, totalN))
print(source)
""",
        encoding="utf-8",
    )
    for mode, fname in (
        ("codecs", "ion_v02_compiled.luau"),
        ("upload", "ion_v02_compiled_upload.luau"),
        ("download", "ion_v02_compiled_download.luau"),
        ("many128_upload", "ion_v02_compiled_many128_upload.luau"),
        ("many128_download", "ion_v02_compiled_many128_download.luau"),
    ):
        out = subprocess.check_output([luau_bin, "-O2", str(driver), "-a", mode], cwd=ROOT, text=True)
        (GEN_DIR / fname).write_text(out, encoding="utf-8")


def _compute_stamp() -> str:
    h = hashlib.sha256()
    for p in (
        Path(__file__).resolve(),
        ROOT / "src" / "init.luau",
        ROOT / "src" / "Cursor.luau",
        ROOT / "src" / "Safety.luau",
        ROOT / "src" / "Plan.luau",
        ROOT / "src" / "Codecs.luau",
        ROOT / "src" / "SoA.luau",
        ROOT / "src" / "Delta.luau",
        ROOT / "src" / "Network.luau",
        ROOT / "src" / "Transport.luau",
        ROOT / "src" / "Parallel.luau",
        ROOT / "tools" / "generator.luau",
        ROOT / "tools" / "soaDeltaGen.luau",
        ROOT / "tools" / "netGenerator.luau",
    ):
        if p.is_file():
            data = p.read_bytes()
            h.update(f"{p.name}:{len(data)}\n".encode("utf-8"))
            h.update(data)
    return h.hexdigest()


def assemble(force: bool = False) -> None:
    CACHE.mkdir(parents=True, exist_ok=True)
    GEN_DIR.mkdir(parents=True, exist_ok=True)
    LIBS_DIR.mkdir(parents=True, exist_ok=True)
    want = _compute_stamp()
    if not force and STAMP.is_file() and STAMP.read_text(encoding="utf-8").strip() == want:
        expected = ("blink.luau", "zap.luau", "bytenet.luau", "packet.luau", "ion_v1.luau", "upstream_fixtures.luau")
        expected_gen = (
            "ion_v02_compiled.luau",
            "ion_v02_compiled_upload.luau",
            "ion_v02_compiled_download.luau",
            "ion_v02_compiled_many128_upload.luau",
            "ion_v02_compiled_many128_download.luau",
        )
        if all((LIBS_DIR / f).is_file() for f in expected) and all((GEN_DIR / f).is_file() for f in expected_gen):
            return

    print("== assembling benchmark dependencies ==", file=sys.stderr, flush=True)
    lune_bin = find_tool("lune", "LUNE_BIN")
    luau_bin = find_tool("luau", "LUAU_BIN")
    repos = {name: ensure_repo(name, url, commit) for name, (url, commit) in PINNED_REPOS.items()}
    zap_bin = ensure_zap()

    print("  generating Blink bindings...", file=sys.stderr, flush=True)
    _build_blink(repos["blink"], lune_bin)
    print("  generating Zap bindings...", file=sys.stderr, flush=True)
    _build_zap(zap_bin)
    print("  bundling ByteNet, Packet & upstream fixtures...", file=sys.stderr, flush=True)
    _build_bytenet(repos["bytenet"])
    _build_packet(repos["packet"])
    _build_upstream_fixtures(repos["blink"], repos["satset"])
    print("  compiling Ion v0.1 baseline bindings...", file=sys.stderr, flush=True)
    _build_ion_v1(lune_bin)
    if (ROOT / "src" / "init.luau").is_file():
        print("  compiling Ion v0.2 AOT bindings...", file=sys.stderr, flush=True)
        _build_ion_v02(luau_bin)

    STAMP.write_text(want + "\n", encoding="utf-8")
    print("== assembly complete ==", file=sys.stderr, flush=True)


def ensure() -> None:
    assemble(force=False)


if __name__ == "__main__":
    assemble(force="--force" in sys.argv)
