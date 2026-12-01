# factorio-flow

> **This is a mess-around project, made for fun.** It's an experiment, not a
> product: no tests, no stability promises, Linux-only as far as anyone has
> checked, and it will open a game window on your screen while it renders.
> Poke at it, steal ideas, don't run your infrastructure on it.

Architecture diagrams and animations for distributed systems, rendered by a
real, running Factorio factory. Messages are items on belts, so throughput,
fan-out, saturation and backpressure show up the way Factorio players already
read them.

Watch the autoscaler demo: <https://youtu.be/9BXoWhr654U>
Write-up: [Factorio as a Renderer](https://orndorff.dev/posts/factorio-as-a-renderer/)

## Requirements

- A legit copy of **Factorio 2.x** (tested on 2.1.24, Steam build, Linux). Nothing
  from the game is included in this repo; it drives *your* install.
- [uv](https://docs.astral.sh/uv/) and **ffmpeg** on your `PATH`.
- A desktop session: screenshots need the graphical client.

Tell it where Factorio lives (the directory containing `bin/` and `data/`):

```sh
export FACTORIO_DIR="/path/to/Factorio"
# e.g. Steam on Linux: "$HOME/.local/share/Steam/steamapps/common/Factorio"
```

| variable | required | what |
|---|---|---|
| `FACTORIO_DIR` | yes | Factorio install dir (contains `bin/` and `data/`) |
| `FACTORIO_BIN` | no | override the game binary (default `$FACTORIO_DIR/bin/x64/factorio`) |
| `FACTORIO_DATA` | no | override the data dir used for sound files (default `$FACTORIO_DIR/data`) |

Two modes:

| mode | input | what it's for |
|---|---|---|
| `render` | a YAML system spec | generic: auto-layout + belt routing, simulated message flow, timeline of failures/surges, camera moves |
| `scene` | a hand-built scenario in `scenes/<name>/` | bespoke demos that use real game mechanics (circuits, bots, blueprints) |

```sh
uv run factorio-flow render examples/order_pipeline.yaml -o out/order_pipeline.png   # still
uv run factorio-flow render examples/order_pipeline.yaml -o out/order_pipeline.mp4   # animation
uv run factorio-flow scene autoscale -o out/autoscale.mp4                            # HPA demo
uv run factorio-flow scene autoscale -o out/autoscale_t40.png --at 40                # one frame
uv run factorio-flow scene autoscale --director -o out/autoscale_reel.mp4         # 9:16 reel, camera follows the action
```

## How it runs

The real Factorio client is launched windowed against an isolated write-data
dir in `runtime/` (own config, base-only mod list, scenarios, script-output),
so your own saves, mods and settings are never touched. For the Steam build the
binary is run with `SteamAppId=427520` so it doesn't bounce through the Steam
client.
Screenshots need the graphical client (`take_screenshot` is a no-op headless).
The scenario writes `DONE` to script-output once screenshots flush; the runner
then kills the game and encodes frames with ffmpeg.

```
spec.yaml ─► spec.py ─► layout.py (layering + A* belt routing w/ undergrounds)
          ─► emit.py (flow_data.lua) ─► lua/control.lua (build world, simulate, capture)
          ─► runner.py (launch, wait for DONE, ffmpeg)
```

## Metaphor

| architecture | Factorio | notes |
|---|---|---|
| message / request | item on a belt | each message type gets a distinct item; legend is drawn in-world |
| sync call | yellow belt | |
| async publish | red belt | |
| stream / consumer | blue belt | |
| client / external | radar | source: emits `rate` msgs/s |
| gateway / LB | assembler 3 | LB routes round-robin, others fan out |
| service | assembler 2 | `capacity` msgs/s, small `buffer` |
| worker | electric furnace | |
| queue / topic | storage tank | big buffer, absorbs bursts |
| cache | accumulator | |
| database | oil refinery | sink |
| backpressure | belt backing up | a node stops pulling when its output buffer is full |
| failure | node frame turns red, stops consuming | upstream belts fill visibly |
| VPC / region | outlined group box | |

Kinds, entities and belt tiers are data in `spec.py` (`KINDS`, `EDGE_STYLES`, `ITEM_PALETTE`).

## Spec format

```yaml
title: Order pipeline
groups: {core: {label: "VPC · us-east-1"}}
nodes:
  web:    {kind: client, label: Web app, rate: 4/s}
  orders: {kind: service, capacity: 10/s, group: core}
  bus:    {kind: queue, label: order-events (Kafka)}
edges:
  - web -> orders:  {msg: CreateOrder}            # kind defaults to sync
  - orders -> bus:  {msg: OrderCreated, kind: async}
timeline:
  - {at: 6s, fail: orders}
  - {at: 6s, focus: bus, until: 14s}               # camera
  - {at: 6s, caption: "orders-svc crashes"}
  - {at: 10s, rate: {web: 12/s}, until: 16s}
video: {duration: 22s, fps: 30, resolution: 1920x1080}
```

## Scene: `autoscale` (horizontal pod autoscaling)

| k8s | Factorio |
|---|---|
| request queue | ingress belt, sideloading onto the bus |
| unserved retry | bus tail → loader → steel chest; script requeues its contents at the ingress head |
| response sink | express belt → loader → infinity chest set to delete everything (a void) |
| metric | circuit network reads ingress + bus belts (`entire_belt_hold`): total backlog |
| HPA | two metrics, combined like a real HPA with `max()` of each metric's recommendation (see below) |
| metric 2: missed requests | the retry chest (requests that slipped past every pod this 3s retry window), carried to the HPA on a green wire strung along the power poles |
| pod spec | a blueprint: assembler (pipe recipe) + input and output inserters |
| image registry | storage chest holding pod parts |
| scheduler / kubelet | roboport + construction bots building the blueprint ghosts |
| control plane | `scenes/autoscale/control.lua` reconciler: reads the combinator output, stamps the blueprint into free slots (scale up), and on scale-down cuts a pod's input inserter, waits for it to drain, then orders deconstruction |
| stabilisation window | scale-down only after desired < current for 6s, one pod per 2.5s |

Script does three things: inject load, requeue the retry chest, and run the
reconciler (vanilla circuits can't place blueprints). The metric, the HPA
arithmetic, bot construction, crafting, draining and deconstruction are the
game's own simulation. Items only ever leave belts through loaders: deleting
them by script (`line.clear()`) leaves `entire_belt_hold` readings stale.

### HPA circuit

```
backlog (red):  belts ─► [− 20] ─► [÷ 30] ─► [+ 1] ─────────────► A ┐
missed (green): retry chest ─► [+0 → Y] ─► [Y ≥ 6 ? Q=1] ─► [Q + P] ─► B ├─► deciders: max(A, B) ─► [each → D] ─► display + reconciler
current replicas:  constant combinator P (set by the reconciler)  ┘     │
```

- `A = 1 + (backlog − 20) / 30`: proportional to work in the system.
- `B = current (+1 if ≥ 6 misses in the window)`, live whenever there was at
  least one miss. Any miss holds the current replica count (blocks scale-down);
  a burst adds one pod per window. Two decider combinators output whichever of
  A and B wins (B only when live), an `each` combinator renames it to `D`.

Scale-up cooldown = one retry window (3s); scale-down needs desired < current
for 6s, then one pod per 2.5s, each drained before deconstruction.

### Sound

Live audio capture can't stay in sync (screenshot capture isn't real time and
the video runs at 1.5x game speed), so the scene logs events and samples to
`events.tsv` and `audio.py` mixes Factorio's own sound files onto the exact
video timestamps: blueprint placement, robot builds and flybys, deconstruction,
switch-off on drain, surge alarm, inserter clicks scaled by throughput, an
assembler hum scaled by running pods, the express-belt bed and the in-game
ambient track. Pass `--no-audio` to skip. The sounds are read from your
installed game (`FACTORIO_DIR`, or `FACTORIO_DATA` to override); they're Wube's assets, fine for
personal use, check before publishing videos commercially.

## Known gaps

- Router is left-to-right; back edges route around but can look odd.
- Machines in `render` mode are static props; only belts move.
- No game-free renderer yet (a draftsman/FBSR path could make stills without launching the game).

## License

MIT, see [LICENSE](LICENSE). That covers this code only. Factorio, its
graphics and its sounds belong to [Wube Software](https://factorio.com/); this
project reads them from your own installation and redistributes none of them.
Videos you render contain Wube's assets, so check their terms before using
them commercially.
