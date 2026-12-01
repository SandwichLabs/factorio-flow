"""factorio-flow: render distributed-system architecture as a running Factorio factory."""

from __future__ import annotations

import argparse
import re
import shutil
import sys
from pathlib import Path

from . import emit, layout, runner, spec

PROJECT_ROOT = Path(__file__).resolve().parents[2]


def _slug(s: str) -> str:
    return re.sub(r"[^a-z0-9]+", "_", s.lower()).strip("_") or "flow"


def cmd_render(a) -> int:
    sp = spec.load(a.spec)
    if a.duration:
        sp.duration = a.duration
    lay = layout.layout(sp)
    out = Path(a.out)
    mode = "still" if out.suffix.lower() == ".png" else "video"
    name = "ff_" + _slug(Path(a.spec).stem)
    rel = f"ff/{name}"
    warmup = a.warmup if a.warmup is not None else 25  # pipelines need time to fill: yellow belts move 1.875 tiles/s
    data = emit.build_data(sp, lay, mode, warmup, rel, still_px_per_tile=a.px_per_tile,
                           entity_info=not a.no_alt)
    rt = runner.runtime_dir(PROJECT_ROOT)
    emit.write_scenario(rt / "scenarios" / name, data)
    n_belts = sum(len(r) for r in lay.routes.values())
    print(f"{len(sp.nodes)} nodes, {len(sp.edges)} edges, {n_belts} belt tiles; "
          f"{mode} -> {out}", file=sys.stderr)
    if a.dry_run:
        print(f"scenario written to {rt / 'scenarios' / name}", file=sys.stderr)
        return 0
    frames = runner.run(rt, name, rel, log=lambda m: print(m, file=sys.stderr))
    if mode == "still":
        out.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy(frames / "still.png", out)
    else:
        runner.encode(frames, out, sp.fps)
    if not a.keep_frames:
        shutil.rmtree(frames, ignore_errors=True)
    print(out)
    return 0


def cmd_scene(a) -> int:
    """Run a hand-built scenario from scenes/<name>/ (control.lua + scene.json)."""
    import json
    src = PROJECT_ROOT / "scenes" / a.name
    meta = json.loads((src / "scene.json").read_text())
    out = Path(a.out)
    mode = "still" if out.suffix.lower() == ".png" else "video"
    res = [int(v) for v in (a.resolution or ("1080x1920" if a.director else "1920x1080")).split("x")]
    w, h = meta["size"]
    zoom = min(res[0] / (32 * w), res[1] / (32 * h))
    every = a.every or meta.get("every", 2)
    fps = meta.get("fps", 30)
    duration = a.duration or meta["duration"]
    rel = f"ff/scene_{a.name}"
    start = max(2, int((a.at if mode == "still" else meta.get("warmup", 0)) * 60))
    cap = {"mode": mode, "dir": rel, "start_tick": start, "every": every,
           "frames": int(duration * 60 / every), "res": res, "zoom": round(zoom, 4),
           "position": meta["center"], "director": bool(a.director)}
    rt = runner.runtime_dir(PROJECT_ROOT)
    dst = rt / "scenarios" / f"ffs_{a.name}"
    if dst.exists():
        shutil.rmtree(dst)
    shutil.copytree(src, dst)
    (dst / "capture.lua").write_text("return " + emit.lua(cap) + "\n")
    (dst / "description.json").write_text('{"order": "z", "multiplayer-compatible": false}')
    print(f"scene {a.name}: {mode}, {cap['frames']} frames every {every} ticks -> {out}", file=sys.stderr)
    frames = runner.run(rt, f"ffs_{a.name}", rel, timeout=1800, log=lambda m: print(m, file=sys.stderr))
    if mode == "still":
        out.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy(frames / "still.png", out)
    else:
        runner.encode(frames, out, fps)
        events = frames / "events.tsv"
        if events.exists() and not a.no_audio and out.suffix.lower() != ".gif":
            from . import audio
            wav = audio.build(events, frames / "soundtrack.wav", start_tick=start, every=every, fps=fps,
                              video_seconds=cap["frames"] / fps)
            audio.mux(out, wav, out)
            print("soundtrack: Factorio game sounds laid onto the scenario event log", file=sys.stderr)
    for extra in frames.glob("*.txt"):
        print(f"{extra.name}: {extra.read_text().strip()}", file=sys.stderr)
    if not a.keep_frames:
        shutil.rmtree(frames, ignore_errors=True)
    print(out)
    return 0


def main() -> int:
    p = argparse.ArgumentParser(prog="factorio-flow", description=__doc__)
    sub = p.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("render", help="render a spec to .png (still) or .mp4/.gif (animation)")
    r.add_argument("spec")
    r.add_argument("-o", "--out", required=True, help="out.png | out.mp4 | out.gif")
    r.add_argument("--duration", type=float, help="seconds of animation (overrides spec)")
    r.add_argument("--warmup", type=float, help="seconds simulated before capture starts")
    r.add_argument("--px-per-tile", type=int, default=32, help="still image density")
    r.add_argument("--no-alt", action="store_true", help="hide alt-mode entity info")
    r.add_argument("--keep-frames", action="store_true")
    r.add_argument("--dry-run", action="store_true", help="write the scenario, don't launch")
    r.set_defaults(fn=cmd_render)
    sc = sub.add_parser("scene", help="run a hand-built scene from scenes/<name>")
    sc.add_argument("name")
    sc.add_argument("-o", "--out", required=True, help="out.png (still at --at) | out.mp4 | out.gif")
    sc.add_argument("--at", type=float, default=30, help="still: game second to capture")
    sc.add_argument("--duration", type=float)
    sc.add_argument("--every", type=int, help="ticks between frames (2 = realtime at 30fps)")
    sc.add_argument("--resolution", help="WxH (default 1920x1080, or 1080x1920 with --director)")
    sc.add_argument("--director", action="store_true",
                    help="portrait reel: event-driven camera that pans to the action, with pinned annotations")
    sc.add_argument("--keep-frames", action="store_true")
    sc.add_argument("--no-audio", action="store_true", help="skip the generated soundtrack")
    sc.set_defaults(fn=cmd_scene)
    a = p.parse_args()
    return a.fn(a)
