"""Layered left-to-right layout + belt routing on the Factorio tile grid.

Coordinates are integer tiles; tile (x, y) covers [x, x+1) x [y, y+1).
Edges leave from the right side of their source and enter the left side of
their destination. Belts are routed with A*; when a belt has to cross another
it may dive underground (respecting the underground-pairing rule: two spans of
the same belt tier must not overlap on the same axis, or Factorio would pair
the wrong entrance/exit).
"""

from __future__ import annotations

import heapq
import math
from collections import defaultdict
from dataclasses import dataclass, field

from .spec import EDGE_STYLES, Spec

DIRS = {"east": (1, 0), "south": (0, 1), "west": (-1, 0), "north": (0, -1)}
OPP = {"east": "west", "west": "east", "north": "south", "south": "north"}

MARGIN = 1          # free ring around each node footprint
LABEL_ROWS = 2      # rows above a node reserved (softly) for its label
GAP_Y = 6
BASE_GAP_X = 6
TURN_COST = 2
UG_COST = 5
LABEL_COST = 4


@dataclass
class Box:
    x: int
    y: int
    w: int
    h: int
    entity_pos: tuple[float, float] = (0.0, 0.0)
    in_ports: dict[str, tuple[int, int]] = field(default_factory=dict)   # edge id -> tile left of box
    out_ports: dict[str, tuple[int, int]] = field(default_factory=dict)  # edge id -> tile right of box


@dataclass
class Placed:
    x: int
    y: int
    dir: str
    kind: str  # belt | ug_in | ug_out


@dataclass
class Layout:
    boxes: dict[str, Box]
    routes: dict[str, list[Placed]]
    bbox: tuple[int, int, int, int]  # x0, y0, x1, y1 (exclusive)
    layer_of: dict[str, int]


def _layers(spec: Spec) -> dict[str, int]:
    succ = defaultdict(list)
    for e in spec.edges:
        succ[e.src].append(e.dst)
    # drop back edges via DFS so longest-path layering terminates
    state: dict[str, int] = {}
    forward = defaultdict(list)

    def dfs(u):
        state[u] = 1
        for v in succ[u]:
            if state.get(v) == 1:
                continue  # back edge
            forward[u].append(v)
            if v not in state:
                dfs(v)
        state[u] = 2

    roots = [n for n in spec.nodes if not any(e.dst == n for e in spec.edges)] or list(spec.nodes)
    for r in roots + list(spec.nodes):
        if r not in state:
            dfs(r)
    layer = {n: 0 for n in spec.nodes}
    changed = True
    while changed:
        changed = False
        for u, vs in forward.items():
            for v in vs:
                if layer[v] < layer[u] + 1:
                    layer[v] = layer[u] + 1
                    changed = True
    return layer


def _order(spec: Spec, layer: dict[str, int]) -> list[list[str]]:
    n_layers = max(layer.values()) + 1
    cols: list[list[str]] = [[] for _ in range(n_layers)]
    for nid in spec.nodes:  # declaration order is the initial order
        cols[layer[nid]].append(nid)
    nbrs = defaultdict(list)
    for e in spec.edges:
        nbrs[e.src].append(e.dst)
        nbrs[e.dst].append(e.src)
    for sweep in range(8):
        rng = range(1, n_layers) if sweep % 2 == 0 else range(n_layers - 2, -1, -1)
        for li in rng:
            ref = li - 1 if sweep % 2 == 0 else li + 1
            pos = {n: i for i, n in enumerate(cols[ref])}
            own = {n: i for i, n in enumerate(cols[li])}

            def key(n, pos=pos, own=own):
                ps = [pos[m] for m in nbrs[n] if m in pos]
                bary = sum(ps) / len(ps) if ps else own[n]
                return (spec.nodes[n].group or "", bary)

            cols[li].sort(key=key)
    return cols


def layout(spec: Spec) -> Layout:
    layer = _layers(spec)
    cols = _order(spec, layer)
    n_in = defaultdict(list)
    n_out = defaultdict(list)
    for e in spec.edges:
        n_out[e.src].append(e)
        n_in[e.dst].append(e)

    # footprint: entity size, stretched vertically to fit one port per edge
    dims = {}
    for nid, n in spec.nodes.items():
        w, h = n.size
        dims[nid] = (w, max(h, len(n_in[nid]), len(n_out[nid])))

    # x per column; gap grows with the number of edges crossing it
    span_count = defaultdict(int)
    for e in spec.edges:
        a, b = sorted((layer[e.src], layer[e.dst]))
        for g in range(a, max(b, a + 1)):
            span_count[g] += 1
    col_w = [max(dims[n][0] for n in col) for col in cols]
    col_x = []
    x = 0
    for li, w in enumerate(col_w):
        col_x.append(x)
        x += w + BASE_GAP_X + 2 * span_count[li]

    col_h = [sum(dims[n][1] + GAP_Y for n in col) - GAP_Y for col in cols]
    tallest = max(col_h)
    boxes: dict[str, Box] = {}
    for li, col in enumerate(cols):
        y = (tallest - col_h[li]) // 2
        for nid in col:
            w, h = dims[nid]
            bx = col_x[li] + (col_w[li] - w) // 2
            ew, eh = spec.nodes[nid].size
            boxes[nid] = Box(bx, y, w, h, entity_pos=(bx + w / 2, y + h / 2))
            y += h + GAP_Y

    # ports: spread over the side, ordered by the far end's y to avoid crossings
    def spread(n: int, h: int) -> list[int]:
        return [min(h - 1, int((i + 0.5) * h / n)) for i in range(n)]

    for nid, b in boxes.items():
        ins = sorted(n_in[nid], key=lambda e: boxes[e.src].y + boxes[e.src].h / 2)
        for e, dy in zip(ins, spread(len(ins), b.h)):
            b.in_ports[e.id] = (b.x - 1, b.y + dy)
        outs = sorted(n_out[nid], key=lambda e: boxes[e.dst].y + boxes[e.dst].h / 2)
        for e, dy in zip(outs, spread(len(outs), b.h)):
            b.out_ports[e.id] = (b.x + b.w, b.y + dy)

    x0 = min(b.x for b in boxes.values()) - 8
    y0 = min(b.y for b in boxes.values()) - 8
    x1 = max(b.x + b.w for b in boxes.values()) + 8
    y1 = max(b.y + b.h for b in boxes.values()) + 8
    routes = _route_all(spec, boxes, (x0, y0, x1, y1))
    for r in routes.values():
        for p in r:
            x0, y0 = min(x0, p.x - 2), min(y0, p.y - 2)
            x1, y1 = max(x1, p.x + 3), max(y1, p.y + 3)
    return Layout(boxes=boxes, routes=routes, bbox=(x0, y0, x1, y1), layer_of=layer)


def _route_all(spec: Spec, boxes: dict[str, Box], bounds) -> dict[str, list[Placed]]:
    blocked: set[tuple[int, int]] = set()
    soft: set[tuple[int, int]] = set()
    port_owner: dict[tuple[int, int], str] = {}
    for b in boxes.values():
        for x in range(b.x - MARGIN, b.x + b.w + MARGIN):
            for y in range(b.y - MARGIN, b.y + b.h + MARGIN):
                blocked.add((x, y))
        for x in range(b.x - MARGIN, b.x + b.w + MARGIN):
            for y in range(b.y - MARGIN - LABEL_ROWS, b.y - MARGIN):
                soft.add((x, y))
        for eid, t in b.in_ports.items():
            port_owner[t] = eid
            blocked.discard(t)
        for eid, t in b.out_ports.items():
            port_owner[t] = eid
            blocked.discard(t)
    # the tile in front of each port must stay reachable
    belts: dict[tuple[int, int], str] = {}
    # underground spans: (tier, axis) -> list of (fixed coord, lo, hi)
    spans: dict[tuple[str, str], list[tuple[int, int, int]]] = defaultdict(list)

    edges = sorted(spec.edges, key=lambda e: (
        abs(boxes[e.src].out_ports[e.id][0] - boxes[e.dst].in_ports[e.id][0])
        + abs(boxes[e.src].out_ports[e.id][1] - boxes[e.dst].in_ports[e.id][1])))
    routes = {}
    for e in edges:
        start = boxes[e.src].out_ports[e.id]
        goal = boxes[e.dst].in_ports[e.id]
        style = EDGE_STYLES[e.kind]
        path = _astar(start, goal, e.id, style, blocked, soft, port_owner, belts, spans, bounds)
        if path is None:
            raise RuntimeError(f"could not route edge {e.src} -> {e.dst}")
        for p in path:
            belts[(p.x, p.y)] = e.id
        # record underground spans
        for a, b in zip(path, path[1:]):
            if a.kind == "ug_in" and b.kind == "ug_out":
                axis = "h" if a.dir in ("east", "west") else "v"
                if axis == "h":
                    spans[(style["underground"], "h")].append((a.y, min(a.x, b.x), max(a.x, b.x)))
                else:
                    spans[(style["underground"], "v")].append((a.x, min(a.y, b.y), max(a.y, b.y)))
        routes[e.id] = path
    return routes


def _span_ok(spans, tier, axis, fixed, lo, hi) -> bool:
    for f, a, b in spans[(tier, axis)]:
        if f == fixed and not (hi < a or lo > b):
            return False
    return True


def _astar(start, goal, eid, style, blocked, soft, port_owner, belts, spans, bounds):
    x0, y0, x1, y1 = bounds
    x0, y0, x1, y1 = x0 - 20, y0 - 20, x1 + 20, y1 + 20
    max_gap = style["max_gap"]
    tier = style["underground"]

    def free(t):
        if not (x0 <= t[0] < x1 and y0 <= t[1] < y1):
            return False
        if t in belts or t in blocked:
            return False
        owner = port_owner.get(t)
        return owner is None or owner == eid

    def h(t):
        return abs(t[0] - goal[0]) + abs(t[1] - goal[1])

    if not free(start) or not free(goal):
        return None
    # state: (tile, heading we arrived with, locked). The belt at a tile points
    # to the next move. locked=True right after surfacing from an underground:
    # the exit tile only outputs straight ahead, so the next move must be hd.
    s0 = (start, "east", False)
    g = {s0: 0}
    prev: dict = {s0: None}
    pq = [(h(start), 0, s0)]
    counter = 0
    while pq:
        _, _, cur = heapq.heappop(pq)
        (cx, cy), hd, locked = cur
        cost = g[cur]
        if (cx, cy) == goal and (not locked or hd == "east"):
            return _rebuild(prev, cur)
        # plain belt step
        for nd, (dx, dy) in DIRS.items():
            if nd == OPP[hd] or (locked and nd != hd):
                continue
            nt = (cx + dx, cy + dy)
            if not free(nt):
                continue
            c = cost + 1 + (TURN_COST if nd != hd else 0) + (LABEL_COST if nt in soft else 0)
            st = (nt, nd, False)
            if c < g.get(st, math.inf):
                g[st] = c
                prev[st] = (cur, nd, "belt")
                counter += 1
                heapq.heappush(pq, (c + h(nt), counter, st))
        if locked:
            continue
        # underground: entrance here (straight on), exit k tiles ahead
        dx, dy = DIRS[hd]
        axis = "h" if hd in ("east", "west") else "v"
        for k in range(2, max_gap + 2):
            q = (cx + dx * k, cy + dy * k)
            if not free(q):
                continue
            if axis == "h":
                ok = _span_ok(spans, tier, "h", cy, min(cx, q[0]), max(cx, q[0]))
            else:
                ok = _span_ok(spans, tier, "v", cx, min(cy, q[1]), max(cy, q[1]))
            if not ok:
                continue
            # don't dive if nothing is in the way: undergrounds are for crossings
            if all(free((cx + dx * j, cy + dy * j)) for j in range(1, k)):
                continue
            c = cost + k + UG_COST
            st = (q, hd, True)
            if c < g.get(st, math.inf):
                g[st] = c
                prev[st] = (cur, hd, "ug")
                counter += 1
                heapq.heappush(pq, (c + h(q), counter, st))
    return None


def _rebuild(prev, end) -> list[Placed]:
    # each step = (from tile, direction, move kind); a "ug" step puts the
    # entrance on the from-tile and the exit on the next step's from-tile.
    steps = []
    cur = end
    while prev[cur] is not None:
        p, d, mk = prev[cur]
        steps.append((p[0], d, mk))
        cur = p
    steps.reverse()
    out: list[Placed] = []
    after_ug = False
    for (tx, ty), d, mk in steps:
        if after_ug:
            out.append(Placed(tx, ty, d, "ug_out"))  # locked: d == heading
        elif mk == "belt":
            out.append(Placed(tx, ty, d, "belt"))
        else:
            out.append(Placed(tx, ty, d, "ug_in"))
        after_ug = mk == "ug"
    (gx, gy), hd, _ = end
    out.append(Placed(gx, gy, hd if after_ug else "east", "ug_out" if after_ug else "belt"))
    return out
