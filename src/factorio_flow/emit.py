"""Turn Spec + Layout into a Factorio scenario directory (control.lua + flow_data.lua)."""

from __future__ import annotations

import json
import shutil
from importlib import resources
from pathlib import Path

from .layout import Layout
from .spec import EDGE_STYLES, TICKS, Spec

TILE_PX = 32


def lua(v, indent=0) -> str:
    pad = "  " * indent
    if v is None:
        return "nil"
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, (int, float)):
        return repr(v) if isinstance(v, int) else f"{v:.6g}"
    if isinstance(v, str):
        return json.dumps(v, ensure_ascii=False)  # raw UTF-8; Lua 5.2 has no \u escapes
    if isinstance(v, (list, tuple)):
        if not v:
            return "{}"
        inner = ", ".join(lua(x, indent + 1) for x in v)
        if len(inner) < 100:
            return "{" + inner + "}"
        return "{\n" + ",\n".join(pad + "  " + lua(x, indent + 1) for x in v) + "\n" + pad + "}"
    if isinstance(v, dict):
        if not v:
            return "{}"
        items = []
        for k, x in v.items():
            key = k if k.isidentifier() else f"[{json.dumps(k, ensure_ascii=False)}]"
            items.append(f"{pad}  {key} = {lua(x, indent + 1)}")
        return "{\n" + ",\n".join(items) + "\n" + pad + "}"
    raise TypeError(type(v))


def _fit_zoom(w_tiles, h_tiles, res) -> float:
    return min(res[0] / (TILE_PX * w_tiles), res[1] / (TILE_PX * h_tiles))


def build_data(spec: Spec, lay: Layout, mode: str, warmup: float, out_dir: str,
               still_px_per_tile: int = 32, entity_info: bool = True) -> dict:
    x0, y0, x1, y1 = lay.bbox
    # chrome: title + caption strip above, legend below
    title_pos = (x0 + 1, y0 - 6)
    caption_pos = (x0 + 1, y0 - 3)
    legend_items = [{"msg": m, "item": i} for m, i in spec.legend.items()]
    kinds_used = sorted({e.kind for e in spec.edges}, key=list(EDGE_STYLES).index)
    belt_legend = [{"kind": k, "belt": EDGE_STYLES[k]["belt"]} for k in kinds_used]
    legend_pos = (x0 + 1, y1 + 1.5)
    legend_rows = len(legend_items) + len(belt_legend)
    legend_rows = legend_rows * 1.6 / 1.3
    fy0, fy1 = y0 - 7, y1 + 3 + legend_rows * 1.3
    fx0, fx1 = x0, x1
    W, H = fx1 - fx0, fy1 - fy0
    cx, cy = (fx0 + fx1) / 2, (fy0 + fy1) / 2

    res = spec.resolution
    overview = {"x": cx, "y": cy, "zoom": round(_fit_zoom(W, H, res), 4)}

    # still: render the whole frame at a fixed pixel density, capped by texture limits
    zoom_still = still_px_per_tile / TILE_PX
    sw, sh = W * TILE_PX * zoom_still, H * TILE_PX * zoom_still
    scale = min(1.0, 8192 / max(sw, sh))
    still_res = (int(sw * scale) // 2 * 2, int(sh * scale) // 2 * 2)

    every = max(1, round(TICKS / spec.fps))
    frames = int(spec.duration * TICKS / every)
    start_tick = max(2, int(warmup * TICKS))

    cam_keys = [{"tick": 0, "ease": 1, **overview}]
    timeline = []
    for ev in spec.timeline:
        tick = int(ev.t * TICKS)
        if ev.op == "focus":
            if ev.target is None:
                key = dict(overview)
            else:
                b = lay.boxes[ev.target]
                key = {"x": b.x + b.w / 2, "y": b.y + b.h / 2,
                       "zoom": round(_fit_zoom(b.w + 34, b.h + 20, res), 4)}
            cam_keys.append({"tick": tick, "ease": 50, **key})
            if ev.until is not None:
                cam_keys.append({"tick": int(ev.until * TICKS), "ease": 50, **overview})
            continue
        timeline.append({"tick": tick, "op": ev.op, "target": ev.target, "value": ev.value,
                         "until_tick": int(ev.until * TICKS) if ev.until is not None else None})
    cam_keys.sort(key=lambda k: k["tick"])

    nodes = []
    for nid, n in spec.nodes.items():
        b = lay.boxes[nid]
        outs = sorted(b.out_ports, key=lambda eid: b.out_ports[eid][1])
        ins = sorted(b.in_ports, key=lambda eid: b.in_ports[eid][1])
        first_out_item = next((e.item for e in spec.edges if e.src == nid), None)
        nodes.append({
            "id": nid, "kind": n.kind, "label": n.label, "entity": n.entity,
            "x": b.x, "y": b.y, "w": b.w, "h": b.h, "entity_pos": list(b.entity_pos),
            "source_rate": n.source_rate, "capacity": n.capacity, "buffer": n.buffer,
            "route": n.route, "ins": ins, "outs": outs, "recipe": first_out_item,
        })

    groups = []
    for gid, label in spec.groups.items():
        members = [lay.boxes[n] for n, nd in spec.nodes.items() if nd.group == gid]
        if not members:
            continue
        groups.append({
            "label": label,
            "x0": min(b.x for b in members) - 3, "y0": min(b.y for b in members) - 5,
            "x1": max(b.x + b.w for b in members) + 3, "y1": max(b.y + b.h for b in members) + 3,
        })

    edges = []
    for e in spec.edges:
        st = EDGE_STYLES[e.kind]
        edges.append({"id": e.id, "belt": st["belt"], "underground": st["underground"],
                      "tiles": [[p.x, p.y, p.dir, p.kind] for p in lay.routes[e.id]]})

    return {
        "title": spec.title,
        "bbox": [fx0, fy0, fx1, fy1],
        "title_pos": list(title_pos), "caption_pos": list(caption_pos),
        "legend_pos": list(legend_pos), "legend": legend_items, "belt_legend": belt_legend,
        "camera": overview, "camera_keys": cam_keys,
        "nodes": nodes, "edges": edges, "groups": groups,
        "edge_item": {e.id: e.item for e in spec.edges},
        "timeline": timeline,
        "capture": {
            "mode": mode, "dir": out_dir, "start_tick": start_tick, "every": every,
            "frames": frames, "res": list(res), "still_res": list(still_res),
            "entity_info": entity_info, "debug": False,
        },
    }


def write_scenario(scenario_dir: Path, data: dict) -> None:
    if scenario_dir.exists():
        shutil.rmtree(scenario_dir)
    scenario_dir.mkdir(parents=True)
    src = resources.files("factorio_flow") / "lua" / "control.lua"
    (scenario_dir / "control.lua").write_text(src.read_text())
    (scenario_dir / "flow_data.lua").write_text("return " + lua(data) + "\n")
    (scenario_dir / "description.json").write_text(json.dumps({"order": "z", "multiplayer-compatible": False}))
