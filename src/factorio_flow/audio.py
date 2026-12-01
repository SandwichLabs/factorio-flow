"""Soundtrack from a scene's event log, built from Factorio's own sound files.

Screenshot capture doesn't run in real time and the video can be sped up
(e.g. a frame every 3 ticks at 30fps = 1.5x), so live audio capture would
drift. Instead the scenario logs events and periodic samples with tick
timestamps (events.tsv), and this module lays game sounds onto the exact
video timestamps:

  one-shots  ghost placed, pod built, drain, deconstruct, surge, retries ...
  loops      assembler hum scaled by running pods, belt bed, ambient music
  textures   robot flybys while bots are out, inserter clicks scaled by throughput
"""

from __future__ import annotations

import os
import random
import subprocess
import wave
from pathlib import Path

import numpy as np

SR = 48000


def data_dir() -> Path:
    """Factorio's data/ dir (sound files are read from your own install, never bundled).
    FACTORIO_DATA overrides; otherwise $FACTORIO_DIR/data."""
    if os.environ.get("FACTORIO_DATA"):
        return Path(os.environ["FACTORIO_DATA"]).expanduser()
    if os.environ.get("FACTORIO_DIR"):
        return Path(os.environ["FACTORIO_DIR"]).expanduser() / "data"
    raise SystemExit("FACTORIO_DIR is not set (needed to read the game's sound files). "
                     "Set it, or pass --no-audio.")

# event kind -> (sound file, gain)
ONESHOTS = {
    "ghost":        ("core/sound/build-blueprint-medium.ogg", 0.9),
    "built":        ("core/sound/build-animated-medium.ogg", 0.55),
    "terminate":    ("base/sound/power-switch-deactivate.ogg", 0.6),
    "decon":        ("core/sound/deconstruct-medium.ogg", 0.8),
    "removed":      ("base/sound/roboport-door.ogg", 0.5),
    "surge":        ("base/sound/silo-alarm-short.ogg", 0.28),
    "calm":         ("core/sound/new-objective.ogg", 0.45),
    "desired_up":   ("core/sound/gui-red-button.ogg", 0.5),
    "desired_down": ("core/sound/gui-red-button.ogg", 0.3),
}
MUSIC = ("base/sound/ambient/automation.ogg", 0.16)
BELT = ("base/sound/express-transport-belt.ogg", 0.10)
ASSEMBLER = ("base/sound/assembling-machine-t2-1.ogg", 0.10)
ROBOTS = [f"base/sound/flying-robot-{i}.ogg" for i in range(1, 6)]
INSERTERS = [f"base/sound/inserter-fast-{i}.ogg" for i in range(1, 6)]

_cache: dict[str, np.ndarray] = {}


def load(rel: str) -> np.ndarray:
    if rel not in _cache:
        raw = subprocess.run(["ffmpeg", "-v", "error", "-i", str(data_dir() / rel), "-f", "f32le", "-ac", "2",
                              "-ar", str(SR), "-"], check=True, capture_output=True).stdout
        _cache[rel] = np.frombuffer(raw, dtype=np.float32).reshape(-1, 2).copy()
    return _cache[rel]


def _place(buf: np.ndarray, clip: np.ndarray, t: float, gain: float) -> None:
    i = int(t * SR)
    if i >= len(buf) or i + len(clip) <= 0:
        return
    j = min(len(buf), i + len(clip))
    buf[max(0, i):j] += clip[max(0, -i):j - i] * gain


def _loop(clip: np.ndarray, n: int, xfade: int = 2400) -> np.ndarray:
    """Tile a clip to n samples with short crossfades so seams don't click."""
    if len(clip) <= 2 * xfade:
        return np.resize(clip, (n, 2))
    out = np.zeros((n + len(clip), 2), dtype=np.float32)
    ramp = np.linspace(0, 1, xfade, dtype=np.float32)[:, None]
    c = clip.copy()
    c[:xfade] *= ramp
    c[-xfade:] *= ramp[::-1]
    pos = 0
    while pos < n:
        out[pos:pos + len(c)] += c
        pos += len(c) - xfade
    return out[:n]


def _envelope(times: list[float], values: list[float], n: int) -> np.ndarray:
    if not times:
        return np.zeros((n, 1), dtype=np.float32)
    x = np.arange(n, dtype=np.float32) / SR
    env = np.interp(x, np.asarray(times, dtype=np.float32), np.asarray(values, dtype=np.float32))
    # smooth 0.25s so gain steps don't zipper
    k = int(0.25 * SR)
    env = np.convolve(env, np.ones(k, dtype=np.float32) / k, mode="same")
    return env[:, None]


def build(events_tsv: Path, out_wav: Path, *, start_tick: int, every: int, fps: int, video_seconds: float,
          seed: int = 7) -> Path:
    rng = random.Random(seed)
    speed = every * fps / 60.0  # game seconds per video second

    def vt(tick: int) -> float:
        return (tick - start_tick) / every / fps

    n = int(video_seconds * SR)
    mix = np.zeros((n, 2), dtype=np.float32)
    samples = []  # (t, running, bots, served)
    for line in events_tsv.read_text().splitlines():
        tick_s, kind, arg = (line.split("\t") + ["", ""])[:3]
        t = vt(int(tick_s))
        if kind == "sample":
            f = arg.split(",")
            samples.append((t, float(f[0]), float(f[1]), float(f[3])))
        elif kind in ONESHOTS:
            rel, g = ONESHOTS[kind]
            _place(mix, load(rel), t, g)
        elif kind == "retry" and int(arg or 0) >= 3:
            # a burst of missed requests coming back round: a soft inserter flurry
            for k in range(min(int(arg), 8)):
                _place(mix, load(rng.choice(INSERTERS)), t + k * 0.05, 0.12)

    ts = [s[0] for s in samples]
    # beds
    music = _loop(load(MUSIC[0]), n) * MUSIC[1]
    fade = int(2 * SR)
    music[:fade] *= np.linspace(0, 1, fade, dtype=np.float32)[:, None]
    music[-fade:] *= np.linspace(1, 0, fade, dtype=np.float32)[:, None]
    mix += music
    mix += _loop(load(BELT[0]), n) * BELT[1]
    hum = _envelope(ts, [np.sqrt(s[1]) for s in samples], n)
    mix += _loop(load(ASSEMBLER[0]), n) * hum * ASSEMBLER[1]

    # robots: overlapping flybys, density follows bots in flight
    for t, _, bots, _ in samples:
        if bots <= 0:
            continue
        for _ in range(min(3, int(np.ceil(bots / 2)))):
            _place(mix, load(rng.choice(ROBOTS)), t + rng.uniform(0, 0.4), 0.22 * min(1.0, bots / 3))
    # inserters: clicks at a rate that follows served responses (video time is sped up)
    for (t0, _, _, served), nxt in zip(samples, samples[1:] + [None]):
        t1 = nxt[0] if nxt else t0 + 0.33
        clicks = served * 2 * (t1 - t0) * speed  # an in and an out swing per response
        for _ in range(int(clicks) + (rng.random() < clicks % 1)):
            _place(mix, load(rng.choice(INSERTERS)), rng.uniform(t0, t1), 0.05)

    peak = float(np.max(np.abs(mix))) or 1.0
    mix *= 0.89 / peak
    pcm = (np.clip(mix, -1, 1) * 32767).astype("<i2")
    with wave.open(str(out_wav), "wb") as w:
        w.setnchannels(2)
        w.setsampwidth(2)
        w.setframerate(SR)
        w.writeframes(pcm.tobytes())
    return out_wav


def mux(video: Path, wav: Path, out: Path) -> None:
    tmp = out.with_suffix(".tmp" + out.suffix)
    subprocess.run(["ffmpeg", "-y", "-loglevel", "error", "-i", str(video), "-i", str(wav), "-map", "0:v", "-map", "1:a",
                    "-c:v", "copy", "-c:a", "aac", "-b:a", "192k", "-shortest", str(tmp)], check=True)
    tmp.replace(out)
