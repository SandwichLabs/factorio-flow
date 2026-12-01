"""Spec loading: YAML system description -> normalized dataclasses.

The metaphor (which Factorio entity/belt/item stands for which architecture
concept) lives in KINDS / EDGE_STYLES / ITEM_PALETTE so it stays data-driven.
"""

from __future__ import annotations

import re
from dataclasses import dataclass, field
from pathlib import Path

import yaml

TICKS = 60  # Factorio ticks per second

# kind -> default entity + simulation behaviour.
#   capacity: messages/sec the node can process (None = unlimited)
#   buffer:   messages it can hold waiting to be emitted before it stops pulling
KINDS: dict[str, dict] = {
    "client":   {"entity": "radar",                "size": (3, 3), "rate": 2.0, "source": True},
    "external": {"entity": "radar",                "size": (3, 3), "rate": 1.0, "source": True},
    "cron":     {"entity": "lab",                  "size": (3, 3), "rate": 0.5, "source": True},
    "gateway":  {"entity": "assembling-machine-3", "size": (3, 3), "capacity": 20, "buffer": 4},
    "lb":       {"entity": "assembling-machine-3", "size": (3, 3), "capacity": 30, "buffer": 4, "route": "round_robin"},
    "service":  {"entity": "assembling-machine-2", "size": (3, 3), "capacity": 6, "buffer": 4},
    "worker":   {"entity": "electric-furnace",     "size": (3, 3), "capacity": 3, "buffer": 2},
    "queue":    {"entity": "storage-tank",         "size": (3, 3), "capacity": 40, "buffer": 400},
    "cache":    {"entity": "accumulator",          "size": (2, 2), "capacity": 40, "buffer": 2},
    "database": {"entity": "oil-refinery",         "size": (5, 5), "capacity": 10, "buffer": 0},
    "storage":  {"entity": "steel-chest",          "size": (1, 1), "capacity": 20, "buffer": 0},
}

# edge kind -> belt tier. Colour carries meaning: yellow=sync, red=async, blue=stream.
EDGE_STYLES: dict[str, dict] = {
    "sync":   {"belt": "transport-belt",         "underground": "underground-belt",         "max_gap": 4},
    "async":  {"belt": "fast-transport-belt",    "underground": "fast-underground-belt",    "max_gap": 4},
    "stream": {"belt": "express-transport-belt", "underground": "express-underground-belt", "max_gap": 4},
}

# message names are mapped onto visually distinct items, first-come first-served.
ITEM_PALETTE = [
    "iron-plate", "copper-plate", "electronic-circuit", "advanced-circuit",
    "processing-unit", "plastic-bar", "battery", "iron-gear-wheel", "sulfur",
    "coal", "stone", "steel-plate", "copper-cable", "engine-unit", "uranium-235",
    "solid-fuel", "explosives", "low-density-structure", "flying-robot-frame", "rocket-fuel",
]

_RATE_RE = re.compile(r"^\s*([0-9.]+)\s*(?:/\s*(s|sec|m|min))?\s*$")


def parse_rate(v) -> float:
    if isinstance(v, (int, float)):
        return float(v)
    m = _RATE_RE.match(str(v))
    if not m:
        raise ValueError(f"bad rate {v!r}; use e.g. 4, '4/s' or '30/min'")
    n = float(m.group(1))
    return n / 60.0 if m.group(2) in ("m", "min") else n


def parse_time(v) -> float:
    if isinstance(v, (int, float)):
        return float(v)
    s = str(v).strip()
    if s.endswith("ms"):
        return float(s[:-2]) / 1000
    if s.endswith("s"):
        return float(s[:-1])
    return float(s)


@dataclass
class Node:
    id: str
    kind: str
    label: str
    entity: str
    size: tuple[int, int]
    source_rate: float | None
    capacity: float | None
    buffer: int
    route: str  # fanout | round_robin
    group: str | None = None


@dataclass
class Edge:
    id: str
    src: str
    dst: str
    kind: str
    msg: str
    item: str
    label: str | None = None


@dataclass
class Event:
    t: float
    op: str
    target: str | None
    value: object = None
    until: float | None = None


@dataclass
class Spec:
    title: str
    nodes: dict[str, Node]
    edges: list[Edge]
    timeline: list[Event] = field(default_factory=list)
    groups: dict[str, str] = field(default_factory=dict)  # group id -> label
    duration: float = 20.0
    fps: int = 30
    resolution: tuple[int, int] = (1920, 1080)
    legend: dict[str, str] = field(default_factory=dict)  # msg -> item


def _parse_edge(raw, idx: int) -> dict:
    """Accept {from,to,...} or {'a -> b': {...}} or 'a -> b'."""
    if isinstance(raw, str):
        raw = {raw: {}}
    if "from" in raw:
        return dict(raw)
    if len(raw) == 1:
        (key, opts), = raw.items()
        m = re.match(r"^\s*(\S+)\s*->\s*(\S+)\s*$", key)
        if m:
            d = dict(opts or {})
            d["from"], d["to"] = m.group(1), m.group(2)
            return d
    raise ValueError(f"edge #{idx}: expected {{from, to}} or 'a -> b', got {raw!r}")


def load(path: str | Path) -> Spec:
    doc = yaml.safe_load(Path(path).read_text())
    nodes: dict[str, Node] = {}
    groups: dict[str, str] = {}
    for gid, g in (doc.get("groups") or {}).items():
        groups[gid] = (g or {}).get("label", gid) if isinstance(g, dict) else str(g)

    for nid, n in (doc.get("nodes") or {}).items():
        n = n or {}
        kind = n.get("kind", "service")
        if kind not in KINDS:
            raise ValueError(f"node {nid}: unknown kind {kind!r} (known: {', '.join(KINDS)})")
        k = KINDS[kind]
        is_source = k.get("source", False)
        size = tuple(n.get("size", k["size"]))
        nodes[nid] = Node(
            id=nid,
            kind=kind,
            label=n.get("label", nid),
            entity=n.get("entity", k["entity"]),
            size=(int(size[0]), int(size[1])),
            source_rate=parse_rate(n.get("rate", k["rate"])) if is_source else None,
            capacity=None if is_source else parse_rate(n.get("capacity", k.get("capacity", 10))),
            buffer=int(n.get("buffer", k.get("buffer", 4))),
            route=n.get("route", k.get("route", "fanout")),
            group=n.get("group"),
        )
        if nodes[nid].group and nodes[nid].group not in groups:
            groups[nodes[nid].group] = nodes[nid].group

    legend: dict[str, str] = {}
    explicit_items = doc.get("messages") or {}
    palette = [i for i in ITEM_PALETTE if i not in explicit_items.values()]

    def item_for(msg: str) -> str:
        if msg not in legend:
            legend[msg] = explicit_items.get(msg) or palette[len([m for m in legend if m not in explicit_items]) % len(palette)]
        return legend[msg]

    edges: list[Edge] = []
    for i, raw in enumerate(doc.get("edges") or []):
        e = _parse_edge(raw, i)
        for end in ("from", "to"):
            if e[end] not in nodes:
                raise ValueError(f"edge {e['from']} -> {e['to']}: unknown node {e[end]!r}")
        kind = e.get("kind", "sync")
        if kind not in EDGE_STYLES:
            raise ValueError(f"edge {e['from']} -> {e['to']}: kind must be one of {list(EDGE_STYLES)}")
        msg = e.get("msg", "request" if kind == "sync" else "event")
        edges.append(Edge(id=f"e{i}", src=e["from"], dst=e["to"], kind=kind, msg=msg,
                          item=item_for(msg), label=e.get("label")))

    timeline: list[Event] = []
    for ev in doc.get("timeline") or []:
        ev = dict(ev)
        t = parse_time(ev.pop("at"))
        until = parse_time(ev.pop("until")) if "until" in ev else None
        if len(ev) != 1:
            raise ValueError(f"timeline event at {t}s: expected exactly one op, got {list(ev)}")
        (op, arg), = ev.items()
        if op in ("fail", "recover", "focus"):
            timeline.append(Event(t, op, arg if arg != "all" else None, until=until))
        elif op in ("rate", "capacity"):
            for target, val in (arg or {}).items():
                if target not in nodes:
                    raise ValueError(f"timeline {op}: unknown node {target!r}")
                timeline.append(Event(t, op, target, parse_rate(val), until=until))
        elif op == "caption":
            timeline.append(Event(t, op, None, str(arg), until=until))
        else:
            raise ValueError(f"timeline: unknown op {op!r} (fail, recover, rate, capacity, caption, focus)")
        if op in ("fail", "recover", "focus") and arg not in (None, "all") and arg not in nodes:
            raise ValueError(f"timeline {op}: unknown node {arg!r}")

    video = doc.get("video") or {}
    res = video.get("resolution", "1920x1080")
    w, h = (int(x) for x in str(res).lower().split("x"))
    return Spec(
        title=doc.get("title", Path(path).stem),
        nodes=nodes,
        edges=edges,
        timeline=sorted(timeline, key=lambda e: e.t),
        groups=groups,
        duration=parse_time(video.get("duration", 20)),
        fps=int(video.get("fps", 30)),
        resolution=(w, h),
        legend=legend,
    )
