"""Launch the Factorio client against an isolated write-data dir and collect output."""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
import time
from pathlib import Path

STEAM_APP_ID = "427520"  # only matters for the Steam build


def factorio_dir() -> Path:
    """The Factorio install directory (the one containing bin/ and data/).
    Set FACTORIO_DIR, e.g. a Steam install:
      export FACTORIO_DIR="$HOME/.local/share/Steam/steamapps/common/Factorio"
    """
    d = os.environ.get("FACTORIO_DIR")
    if not d:
        raise SystemExit("FACTORIO_DIR is not set: point it at your Factorio install "
                         "(the directory containing bin/ and data/). See README.")
    return Path(d).expanduser()


def factorio_bin() -> Path:
    """FACTORIO_BIN overrides; otherwise the Linux x64 binary under FACTORIO_DIR."""
    if os.environ.get("FACTORIO_BIN"):
        return Path(os.environ["FACTORIO_BIN"]).expanduser()
    return factorio_dir() / "bin" / "x64" / "factorio"


BASE_ONLY = {"mods": [{"name": "base", "enabled": True}] + [
    {"name": m, "enabled": False} for m in ("space-age", "quality", "elevated-rails")]}


def runtime_dir(root: Path) -> Path:
    """Isolated Factorio write-data dir: own config, mods, scenarios, script-output.
    Keeps the user's ~/.factorio (saves, mod list, settings) untouched."""
    import json
    rt = root / "runtime"
    (rt / "config").mkdir(parents=True, exist_ok=True)
    (rt / "mods").mkdir(exist_ok=True)
    cfg = rt / "config" / "config.ini"
    if not cfg.exists():
        cfg.write_text(f"[path]\nread-data=__PATH__executable__/../../data\nwrite-data={rt}\n\n"
                       "[graphics]\nfull-screen=false\n")
    ml = rt / "mods" / "mod-list.json"
    if not ml.exists():
        ml.write_text(json.dumps(BASE_ONLY))
    return rt


def run(rt: Path, scenario: str, out_rel: str, timeout: float = 600, log=print) -> Path:
    exe = factorio_bin()
    if not exe.exists():
        raise FileNotFoundError(f"Factorio binary not found at {exe}; check FACTORIO_DIR (or set FACTORIO_BIN)")
    out = rt / "script-output" / out_rel
    if out.exists():
        shutil.rmtree(out)
    # The Steam build relaunches itself through the Steam client unless it sees its
    # app id; harmless for standalone builds.
    env = dict(os.environ)
    env.setdefault("SteamAppId", STEAM_APP_ID)
    env.setdefault("SteamGameId", STEAM_APP_ID)
    cmd = [str(exe), "--config", str(rt / "config" / "config.ini"), "--mod-directory", str(rt / "mods"),
           "--load-scenario", scenario, "--window-size", "960x540", "--disable-audio"]
    logf = open(rt / "factorio-run.log", "w")
    proc = subprocess.Popen(cmd, env=env, stdout=logf, stderr=subprocess.STDOUT)
    t0 = time.time()
    try:
        while True:
            if (out / "DONE").exists():
                break
            err = _script_error(rt / "factorio-run.log")
            if err:
                raise RuntimeError("Factorio script error:\n" + err)
            if proc.poll() is not None:
                raise RuntimeError(f"Factorio exited early (code {proc.returncode}); see {rt / 'factorio-run.log'}")
            if time.time() - t0 > timeout:
                raise TimeoutError(f"no DONE marker after {timeout}s; see {rt / 'factorio-run.log'}")
            time.sleep(0.5)
    finally:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(10)
            except subprocess.TimeoutExpired:
                proc.kill()
        logf.close()
    _check_log(rt / "factorio-run.log")
    log(f"factorio finished in {time.time() - t0:.1f}s")
    return out


def _script_error(p: Path) -> str | None:
    txt = p.read_text(errors="replace") if p.exists() else ""
    i = txt.find(" Error ")
    if i >= 0 and ("__level__" in txt[i:] or "control.lua" in txt[i:]):
        return txt[i:i + 1500]
    return None


def _check_log(p: Path) -> None:
    txt = p.read_text(errors="replace")
    for line in txt.splitlines():
        if "Error" in line and "lua" in line.lower():
            print("factorio:", line, file=sys.stderr)


def encode(frames_dir: Path, out: Path, fps: int) -> None:
    out.parent.mkdir(parents=True, exist_ok=True)
    if out.suffix == ".gif":
        vf = f"fps={min(fps, 15)},scale=960:-1:flags=lanczos,split[a][b];[a]palettegen[p];[b][p]paletteuse"
        args = ["-vf", vf]
    else:
        args = ["-c:v", "libx264", "-pix_fmt", "yuv420p", "-crf", "20", "-movflags", "+faststart"]
    subprocess.run(["ffmpeg", "-y", "-loglevel", "error", "-framerate", str(fps),
                    "-i", str(frames_dir / "f_%06d.jpg"), *args, str(out)], check=True)
