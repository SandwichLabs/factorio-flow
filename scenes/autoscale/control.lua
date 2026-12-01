-- Horizontal pod autoscaling, built from real Factorio mechanics.
--
--   load        iron plates injected onto the ingress belt (= the request queue)
--   metric      circuit network reads ingress + bus belts (entire_belt_hold)
--   HPA         two metrics, combined like a real HPA (max of each metric's desire):
--                 backlog:  desired_a = 1 + (backlog - DEADBAND) / TARGET
--                 missed:   desired_b = current (+1 if missed >= MISS_STEP)
--               "missed" = requests that passed every pod and fell into the retry
--               chest in the current retry window; "current" comes from a constant
--               combinator the reconciler keeps up to date (kube-state-metrics).
--               Two deciders pick max(a, b). b is live whenever anything was
--               missed this window: small misses hold replicas (block scale-down),
--               bigger ones add pods.
--   pod spec    a blueprint: assembler (gears) + input & output inserters
--   scheduler   roboport + construction bots build ghosts from the registry chest
--   reconciler  this script = the control plane: reads the combinator output,
--               stamps the pod blueprint into free slots, and on scale-down
--               drains a pod (cuts its input inserter) before ordering bots to
--               deconstruct it.
--   sinks       responses -> loader -> void chest; unserved requests at the bus
--               tail -> loader -> retry chest, requeued at the ingress head
-- Script does three things: inject load, requeue the retry chest, and run the
-- reconciler (vanilla circuits can't place blueprints). The metric, the HPA
-- maths, building, crafting, draining and deconstruction are all the game.

local CAP = require("capture")
local DIR = CAP.director and require("director") or nil  -- portrait reel camera

local CFG = {
  target = 30,
  deadband = 20,         -- backlog that is just in-flight work, ignored
  miss_hold = 1,         -- this many misses in a window: hold current replicas
  miss_step = 6,         -- this many: current + 1 (at most one step per window)
  retry_window = 180,    -- ticks between retry batches (requeue with backoff)
  min = 1, max = 8,
  slots = 8,
  up_cooldown = 180,     -- ticks between scale-up decisions (= retry window)
  down_window = 360,     -- desired must stay below current this long (stabilization)
  down_step = 150,       -- at most one pod terminated per this many ticks
  drain_timeout = 300,
  -- traffic profile: {start_second, plates_per_second}
  traffic = {{0, 1.2}, {10, 7.5}, {58, 1.2}},
  captions = {
    {1, "Baseline: ~1 req/s, one pod keeps up"},
    {10, "Traffic surge to 7.5 req/s: backlog grows, the circuit network raises desired replicas"},
    {20, "Each pod is a blueprint: construction bots stamp it out from the registry chest"},
    {28, "Requests that slip past every pod are 'missed': any miss blocks scale-down, a burst adds a pod"},
    {40, "Enough pods to match the load: the backlog levels off"},
    {58, "Surge ends: the queued backlog flushes onto the bus all at once"},
    {60, "...a burst of misses, so the HPA adds one more pod before scaling in"},
    {67, "Load is low again: after a stabilisation window, pods drain, then get deconstructed"},
    {104, "Back to minimum replicas; pod parts return to the registry"},
  },
}

local BUS_Y, ASM_Y, OUT_Y = 0.5, 3.5, 6.5
local function slot_x(i) return -1.5 + 4 * i end  -- i = 1..slots -> assembler centre x

local C = {
  white = {1, 1, 1}, dim = {0.7, 0.7, 0.7}, ok = {0.35, 0.85, 0.45},
  pending = {0.45, 0.7, 1.0}, term = {1.0, 0.55, 0.2}, warn = {1, 0.85, 0.3},
  depth = {1, 0.8, 0.25}, missed = {0.8, 0.45, 1.0}, desired = {0.95, 0.35, 0.35}, running = {0.35, 0.85, 0.45},
}

local function belt(s, name, x, y, dir)
  local e = s.create_entity{name = name, position = {x, y}, direction = dir, force = "player"}
  e.destructible = false
  return e
end

local function text(s, str, x, y, color, scale, align)
  return rendering.draw_text{surface = s, text = str, target = {x, y}, color = color or C.white,
    scale = scale or 1.4, alignment = align or "left"}
end

-- ------------------------------------------------------------------ build
local function build()
  local s = game.create_surface("flow")
  s.generate_with_lab_tiles = true
  s.always_day = true
  s.show_clouds = false
  s.request_to_generate_chunks({0, 4}, 3)
  s.force_generate_chunk_requests()
  -- uniform dark floor instead of the lab checkerboard
  local tiles = {}
  for x = -64, 63 do for y = -40, 47 do tiles[#tiles + 1] = {name = "lab-dark-1", position = {x, y}} end end
  s.set_tiles(tiles)
  storage.s = s
  local force = game.forces.player
  force.enable_all_recipes()
  force.worker_robots_speed_modifier = 2
  force.inserter_stack_size_bonus = 2
  local E, S, N = defines.direction.east, defines.direction.south, defines.direction.north

  -- ingress queue: y=-3 heading east, turns south at x=-6 and SIDELOADS onto the
  -- bus, so it stays a separate belt the circuit network can measure on its own.
  storage.ingress = {}
  for x = -40, -7 do table.insert(storage.ingress, belt(s, "fast-transport-belt", x + 0.5, -2.5, E)) end
  for y = -3, -1 do table.insert(storage.ingress, belt(s, "fast-transport-belt", -5.5, y + 0.5, S)) end
  -- bus (a dummy tile behind its start makes the ingress a sideload, not a curve)
  storage.bus = {}
  for x = -7, 33 do
    storage.bus_tail = belt(s, "fast-transport-belt", x + 0.5, BUS_Y, E)
    table.insert(storage.bus, storage.bus_tail)
  end
  -- responses belt
  storage.out = {}
  for x = -4, 36 do table.insert(storage.out, belt(s, "express-transport-belt", x + 0.5, OUT_Y, E)) end

  -- sinks use real loaders, never script deletion: entire_belt_hold readings
  -- don't drop when a script clears items off a belt.
  -- responses -> loader -> void (infinity chest that deletes whatever it gets)
  local function loader_into(x, y)
    local l = s.create_entity{name = "loader-1x1", position = {x, y}, direction = E, type = "input", force = "player"}
    l.destructible = false
    return l
  end
  loader_into(37.5, OUT_Y)
  local void = s.create_entity{name = "infinity-chest", position = {38.5, OUT_Y}, force = "player"}
  void.remove_unfiltered_items = true
  storage.void = void
  -- unserved requests at the bus tail -> loader -> steel chest (the retry queue)
  loader_into(34.5, BUS_Y)
  storage.retry = s.create_entity{name = "steel-chest", position = {35.5, BUS_Y}, force = "player"}

  -- power: one infinite source + a pole line through the slot gaps
  local eei = s.create_entity{name = "electric-energy-interface", position = {-6, 4}, force = "player"}
  eei.power_production = 1e8
  eei.electric_buffer_size = 1e9
  for i = 0, CFG.slots do
    s.create_entity{name = "medium-electric-pole", position = {4 * i - 3.5, ASM_Y}, force = "player"}
  end
  s.create_entity{name = "medium-electric-pole", position = {12.5, 9.5}, force = "player"}
  s.create_entity{name = "medium-electric-pole", position = {12.5, 16.5}, force = "player"}

  -- scheduler: roboport + bots; registry: storage chest holding pod parts
  local rp = s.create_entity{name = "roboport", position = {15, 13}, force = "player"}
  storage.roboport = rp
  rp.get_inventory(defines.inventory.roboport_robot).insert{name = "construction-robot", count = 20}
  local reg = s.create_entity{name = "storage-chest", position = {9.5, 13.5}, force = "player"}
  reg.insert{name = "assembling-machine-2", count = CFG.slots}
  reg.insert{name = "fast-inserter", count = CFG.slots * 2}
  storage.registry = reg

  -- HPA on the circuit network
  local probe = storage.ingress[20]
  local bcb = probe.get_or_create_control_behavior()
  bcb.read_contents = true
  bcb.read_contents_mode = defines.control_behavior.transport_belt.content_read_mode.entire_belt_hold
  local z = s.create_entity{name = "arithmetic-combinator", position = {-25.5, -6}, direction = N, force = "player"}
  z.get_control_behavior().parameters = {first_signal = {type = "item", name = "iron-plate"},
    second_constant = CFG.deadband, operation = "-", output_signal = {type = "virtual", name = "signal-X"}}
  local a = s.create_entity{name = "arithmetic-combinator", position = {-21.5, -6}, direction = N, force = "player"}
  a.get_control_behavior().parameters = {first_signal = {type = "virtual", name = "signal-X"},
    second_constant = CFG.target, operation = "/", output_signal = {type = "virtual", name = "signal-R"}}
  local b = s.create_entity{name = "arithmetic-combinator", position = {-19.5, -6}, direction = N, force = "player"}
  b.get_control_behavior().parameters = {first_signal = {type = "virtual", name = "signal-R"},
    second_constant = CFG.min, operation = "+", output_signal = {type = "virtual", name = "signal-A"}}
  s.create_entity{name = "medium-electric-pole", position = {-17.5, -6.5}, force = "player"}
  s.create_entity{name = "medium-electric-pole", position = {-23.5, -6.5}, force = "player"}
  s.create_entity{name = "medium-electric-pole", position = {-10.5, -6.5}, force = "player"}
  s.create_entity{name = "medium-electric-pole", position = {-6.5, -0.5}, force = "player"}
  local R = defines.wire_connector_id
  probe.get_wire_connector(R.circuit_red, true).connect_to(z.get_wire_connector(R.combinator_input_red, true), false)
  z.get_wire_connector(R.combinator_output_red, true).connect_to(a.get_wire_connector(R.combinator_input_red, true), false)
  storage.hpa_z = z
  -- the bus is a second belt; wiring it into the same network sums both, so the
  -- metric is total backlog in the system, not just the part still on ingress
  local bus_probe = storage.bus[2]
  local bus_cb = bus_probe.get_or_create_control_behavior()
  bus_cb.read_contents = true
  bus_cb.read_contents_mode = defines.control_behavior.transport_belt.content_read_mode.entire_belt_hold
  bus_probe.get_wire_connector(R.circuit_red, true).connect_to(storage.ingress[#storage.ingress].get_wire_connector(R.circuit_red, true), false)
  storage.ingress[#storage.ingress].get_wire_connector(R.circuit_red, true).connect_to(probe.get_wire_connector(R.circuit_red, true), false)
  a.get_wire_connector(R.combinator_output_red, true).connect_to(b.get_wire_connector(R.combinator_input_red, true), false)
  storage.hpa_a = a
  storage.probe = probe

  -- metric 2: missed requests. The retry chest's contents travel on a GREEN wire
  -- along the pole line (poles carry circuit wires as well as power).
  local function sig(n) return {type = "virtual", name = n} end
  local function arith(x, y, p)
    local c = s.create_entity{name = "arithmetic-combinator", position = {x, y}, direction = N, force = "player"}
    c.get_control_behavior().parameters = p
    return c
  end
  local chain = {storage.retry}
  for i = CFG.slots, 0, -1 do chain[#chain + 1] = s.find_entity("medium-electric-pole", {4 * i - 3.5, ASM_Y}) end
  for _, pt in ipairs({{-6.5, -0.5}, {-10.5, -6.5}, {-17.5, -6.5}, {-23.5, -6.5}}) do
    chain[#chain + 1] = s.find_entity("medium-electric-pole", pt)
  end
  local m1 = arith(-25.5, -9.5, {first_signal = {type = "item", name = "iron-plate"}, second_constant = 0,
    operation = "+", output_signal = sig("signal-Y")})
  chain[#chain + 1] = m1
  for i = 1, #chain - 1 do
    if not chain[i] or not chain[i + 1] then error("green chain: missing link at " .. i) end
    local to_id = (chain[i + 1] == m1) and R.combinator_input_green or R.circuit_green
    if not chain[i].get_wire_connector(R.circuit_green, true).connect_to(chain[i + 1].get_wire_connector(to_id, true), false) then
      error("green wire failed between chain links " .. i .. " and " .. (i + 1))
    end
  end
  local m2 = s.create_entity{name = "decider-combinator", position = {-23.5, -9.5}, direction = N, force = "player"}
  m2.get_control_behavior().parameters = {
    conditions = {{first_signal = sig("signal-Y"), comparator = "≥", constant = CFG.miss_step}},
    outputs = {{signal = sig("signal-Q"), copy_count_from_input = false, constant = 1}}}
  m1.get_wire_connector(R.combinator_output_green, true).connect_to(m2.get_wire_connector(R.combinator_input_green, true), false)
  local pc = s.create_entity{name = "constant-combinator", position = {-21.5, -9.5}, force = "player"}
  local pcb = pc.get_or_create_control_behavior()
  storage.replica_section = pcb.sections_count > 0 and pcb.get_section(1) or pcb.add_section()
  local m3 = arith(-19.5, -9.5, {first_signal = sig("signal-Q"), second_signal = sig("signal-P"),
    operation = "+", output_signal = sig("signal-B")})
  m2.get_wire_connector(R.combinator_output_red, true).connect_to(m3.get_wire_connector(R.combinator_input_red, true), false)
  pc.get_wire_connector(R.circuit_red, true).connect_to(m3.get_wire_connector(R.combinator_input_red, true), false)
  storage.hpa_m1 = m1

  -- max(a, b): deciders see A on red, B and Y on green; exactly one fires
  local function decider(x, y, conds, out)
    local c = s.create_entity{name = "decider-combinator", position = {x, y}, direction = N, force = "player"}
    c.get_control_behavior().parameters = {conditions = conds, outputs = {{signal = sig(out), copy_count_from_input = true}}}
    return c
  end
  local d1 = decider(-15.5, -9.5, {
    {first_signal = sig("signal-A"), comparator = ">", second_signal = sig("signal-B")},
    {compare_type = "or", first_signal = sig("signal-Y"), comparator = "<", constant = CFG.miss_hold},
  }, "signal-A")
  local d2 = decider(-13.5, -9.5, {
    {first_signal = sig("signal-B"), comparator = "≥", second_signal = sig("signal-A")},
    {compare_type = "and", first_signal = sig("signal-Y"), comparator = "≥", constant = CFG.miss_hold},
  }, "signal-B")
  local f = arith(-11.5, -9.5, {first_signal = {type = "virtual", name = "signal-each"}, second_constant = 0,
    operation = "+", output_signal = sig("signal-D")})
  b.get_wire_connector(R.combinator_output_red, true).connect_to(d1.get_wire_connector(R.combinator_input_red, true), false)
  d1.get_wire_connector(R.combinator_input_red, true).connect_to(d2.get_wire_connector(R.combinator_input_red, true), false)
  m3.get_wire_connector(R.combinator_output_green, true).connect_to(d1.get_wire_connector(R.combinator_input_green, true), false)
  m1.get_wire_connector(R.combinator_output_green, true).connect_to(d1.get_wire_connector(R.combinator_input_green, true), false)
  d1.get_wire_connector(R.combinator_input_green, true).connect_to(d2.get_wire_connector(R.combinator_input_green, true), false)
  d1.get_wire_connector(R.combinator_output_red, true).connect_to(f.get_wire_connector(R.combinator_input_red, true), false)
  d2.get_wire_connector(R.combinator_output_red, true).connect_to(f.get_wire_connector(R.combinator_input_red, true), false)
  storage.hpa = f
  storage.hpa_b = b
  storage.hpa_m3 = m3
  -- desired-replicas display (also gives the output connector a network to read)
  local panel = s.create_entity{name = "display-panel", position = {-15.5, -6.5}, force = "player"}
  f.get_wire_connector(R.combinator_output_red, true).connect_to(panel.get_wire_connector(R.circuit_red, true), false)
  pcall(function()
    panel.get_or_create_control_behavior().messages = {{
      icon = {type = "virtual", name = "signal-D"}, text = "desired replicas",
      condition = {first_signal = {type = "virtual", name = "signal-D"}, comparator = ">", constant = 0},
    }}
  end)

  -- pod blueprint. Inserter direction convention is checked, not assumed.
  local probe_ins = s.create_entity{name = "fast-inserter", position = {60.5, 60.5}, direction = N, force = "player"}
  local north_picks_north = probe_ins.pickup_position.y < 60.5
  probe_ins.destroy()
  local in_dir = north_picks_north and N or S      -- pick from bus (north), drop into assembler
  local out_dir = north_picks_north and N or S     -- pick from assembler (north), drop on belt
  storage.pod_template = {
    {entity_number = 1, name = "assembling-machine-2", position = {0, 0}, recipe = "pipe"},
    {entity_number = 2, name = "fast-inserter", position = {0, -2}, direction = in_dir},
    {entity_number = 3, name = "fast-inserter", position = {0, 2}, direction = out_dir},
  }
  local inv = game.create_inventory(1)
  inv[1].set_stack{name = "blueprint"}
  inv[1].set_blueprint_entities(storage.pod_template)
  inv[1].label = "pod-template"
  storage.bp_inv = inv
  -- calibrate where build_blueprint puts things relative to the given position
  local ghosts = inv[1].build_blueprint{surface = s, force = "player", position = {60.5, 60.5}, build_mode = defines.build_mode.forced}
  storage.bp_off = {0, 0}
  local cal = {}
  for _, g in pairs(ghosts) do
    if g.ghost_name == "assembling-machine-2" then storage.bp_off = {60.5 - g.position.x, 60.5 - g.position.y} end
    cal[#cal + 1] = string.format("%s@%.1f,%.1f", g.ghost_name, g.position.x - 60.5, g.position.y - 60.5)
    g.destroy()
  end
  helpers.write_file(CAP.dir .. "/calibration.txt", table.concat(cal, " ") .. "\n", true)
  helpers.write_file(CAP.dir .. "/calibration.txt",
    string.format("north_picks_north=%s bp_off=%s,%s\n", tostring(north_picks_north), storage.bp_off[1], storage.bp_off[2]))

  -- slots
  storage.slots = {}
  for i = 1, CFG.slots do
    local x = slot_x(i)
    storage.slots[i] = {
      state = "free", x = x,
      frame = rendering.draw_rectangle{surface = s, color = {0.3, 0.3, 0.3, 0.5}, width = 2, filled = false,
        left_top = {x - 1.7, 0.8}, right_bottom = {x + 1.7, 6.2}, draw_on_ground = true},
      label = text(s, "", x, 7.3, C.dim, 1.15, "center"),
    }
  end

  -- annotations
  storage.title = text(s, "Horizontal pod autoscaling, built in Factorio", -40, -15, C.white, 3)
  storage.caption = text(s, "", -40, -13.0, C.warn, 1.8)
  text(s, "ingress queue (requests)", -40, -4.7, C.dim, 1.3)
  text(s, "service bus", -4, -1.6, C.dim, 1.3)
  text(s, "responses", 31, 7.3, C.dim, 1.3)
  text(s, "HPA · circuit network", -27, -11.4, C.white, 1.4, "right")
  text(s, string.format("missed ≥ %d: hold current  ·  ≥ %d: current + 1", CFG.miss_hold, CFG.miss_step), -27, -10.0, C.missed, 1.1, "right")
  text(s, string.format("backlog:  1 + (backlog − %d) / %d", CFG.deadband, CFG.target), -27, -6.6, C.depth, 1.1, "right")
  text(s, "max(backlog, missed) → desired", -13.5, -11.6, C.white, 1.0, "center")
  text(s, "registry (pod parts)", 9.5, 15, C.dim, 1.3, "center")
  text(s, "scheduler (roboport + bots)", 17, 15.6, C.dim, 1.3, "center")
  storage.hud = text(s, "", -4, -9.8, C.white, 1.5)
  storage.hud2 = text(s, "", -4, -8.1, C.dim, 1.15)
  storage.clock = text(s, "", 30, -15, C.dim, 1.6)

  -- chart frame
  storage.chart = {x0 = -40, y0 = 11, w = 40, h = 10, last = nil}
  local ch = storage.chart
  ch.hidden = CAP.director  -- the reel has its own pinned HUD instead
  if not ch.hidden then
  rendering.draw_rectangle{surface = s, color = {0.25, 0.25, 0.25}, width = 2, filled = false,
    left_top = {ch.x0, ch.y0}, right_bottom = {ch.x0 + ch.w, ch.y0 + ch.h}}
  text(s, "backlog (ingress + bus)", ch.x0 + 0.3, ch.y0 - 1.6, C.depth, 1.3)
  text(s, "desired replicas", ch.x0 + 15, ch.y0 - 1.6, C.desired, 1.3)
  text(s, "running pods", ch.x0 + 25, ch.y0 - 1.6, C.running, 1.3)
  text(s, "missed / window", ch.x0 + 33, ch.y0 - 1.6, C.missed, 1.3)
  end

  storage.rate, storage.tokens, storage.lane, storage.requeue, storage.requeued = 0, 0, 1, 0, 0
  text(s, "unserved → retry chest (missed)", 31.6, -1.6, C.missed, 1.1)
  text(s, "void", 38.5, 7.3, C.dim, 1.1, "center")
  storage.desired, storage.below_since, storage.last_up, storage.last_down = CFG.min, nil, -9999, -9999
  storage.served, storage.served_rate = 0, 0
  -- start with min replicas already running (built directly, no bots)
  for i = 1, CFG.min do
    local sl = storage.slots[i]
    for _, spec in ipairs(storage.pod_template) do
      local ent = s.create_entity{name = spec.name, position = {sl.x + spec.position[1], ASM_Y + spec.position[2]},
        direction = spec.direction, recipe = spec.recipe, force = "player"}
      if not ent then error("starter pod: could not place " .. spec.name) end
    end
    sl.state = "running"
    storage.registry.remove_item{name = "assembling-machine-2", count = 1}
    storage.registry.remove_item{name = "fast-inserter", count = 2}
  end
end

-- -------------------------------------------------------------- audio log
-- events + periodic samples, mixed into a soundtrack afterwards (game sounds
-- laid onto exact video timestamps; live audio capture wouldn't stay in sync)
local function event(tick, kind, arg)
  helpers.write_file(CAP.dir .. "/events.tsv", string.format("%d\t%s\t%s\n", tick, kind, tostring(arg or "")), true)
  if DIR then DIR.on_event(tick, kind, arg) end
end

-- ------------------------------------------------------------ pod lifecycle
local function pod_entities(sl)
  local s = storage.s
  local out = {}
  for _, p in ipairs({{"assembling-machine-2", sl.x, ASM_Y}, {"fast-inserter", sl.x, ASM_Y - 2}, {"fast-inserter", sl.x, ASM_Y + 2}}) do
    local e = s.find_entity(p[1], {p[2], p[3]})
    if e then out[#out + 1] = e end
  end
  return out
end

local function ghosts_left(sl)
  return storage.s.count_entities_filtered{name = "entity-ghost", area = {{sl.x - 1.6, 0.9}, {sl.x + 1.6, 6.1}}}
end

local function start_pod(sl)
  storage.bp_inv[1].build_blueprint{surface = storage.s, force = "player",
    position = {sl.x + storage.bp_off[1], ASM_Y + storage.bp_off[2]}, build_mode = defines.build_mode.forced}
  sl.state = "pending"
end

local function terminate_pod(sl, tick)
  local ents = pod_entities(sl)
  for _, e in ipairs(ents) do
    if e.name == "fast-inserter" and e.position.y < ASM_Y then e.disabled_by_script = true end
  end
  sl.state = "terminating"
  sl.since = tick
end

local function step_slot(sl, tick)
  if sl.state == "pending" then
    if ghosts_left(sl) == 0 and #pod_entities(sl) == 3 then sl.state = "running"; event(tick, "built", sl.x) end
  elseif sl.state == "terminating" then
    local ents = pod_entities(sl)
    if #ents == 0 then sl.state = "free"; sl.decon = nil; event(tick, "removed", sl.x); return end
    if not sl.decon then
      local asm
      for _, e in ipairs(ents) do if e.type == "assembling-machine" then asm = e end end
      local drained = asm == nil or (not asm.is_crafting() and asm.get_inventory(defines.inventory.crafter_input).is_empty()
        and asm.get_inventory(defines.inventory.crafter_output).is_empty())
      if drained or tick - sl.since > CFG.drain_timeout then
        for _, e in ipairs(ents) do e.order_deconstruction("player") end
        event(tick, "decon", sl.x)
        sl.decon = true
      end
    end
  end
  if sl.state == "free" then sl.decon = nil end
end

local function count(state)
  local n = 0
  for _, sl in ipairs(storage.slots) do if sl.state == state then n = n + 1 end end
  return n
end

local function reconcile(tick)
  local current = count("running") + count("pending")
  storage.replica_section.set_slot(1, {value = {type = "virtual", name = "signal-P", quality = "normal"}, min = current})
  local raw = storage.hpa.get_signal({type = "virtual", name = "signal-D"}, defines.wire_connector_id.combinator_output_red)
  local desired = math.max(CFG.min, math.min(CFG.max, raw))
  if desired ~= storage.desired then event(tick, desired > storage.desired and "desired_up" or "desired_down", desired) end
  storage.desired = desired
  if desired > current then
    storage.below_since = nil
    if tick - storage.last_up >= CFG.up_cooldown then
      for _, sl in ipairs(storage.slots) do
        if current >= desired then break end
        if sl.state == "free" then start_pod(sl); event(tick, "ghost", sl.x); current = current + 1 end
      end
      storage.last_up = tick
    end
  elseif desired < current then
    storage.below_since = storage.below_since or tick
    if tick - storage.below_since >= CFG.down_window and tick - storage.last_down >= CFG.down_step then
      for i = #storage.slots, 1, -1 do
        local sl = storage.slots[i]
        if sl.state == "running" then terminate_pod(sl, tick); event(tick, "terminate", sl.x); break end
      end
      storage.last_down = tick
    end
  else
    storage.below_since = nil
  end
end

-- --------------------------------------------------------------- visuals
local STATE_STYLE = {
  free = {{0.3, 0.3, 0.3, 0.5}, "", C.dim},
  pending = {C.pending, "Pending", C.pending},
  running = {C.ok, "Running", C.ok},
  terminating = {C.term, "Terminating", C.term},
}

local function queue_depth()
  local n = 0
  for _, list in ipairs({storage.ingress, storage.bus}) do
    for _, b in ipairs(list) do
      n = n + b.get_transport_line(1).get_item_count() + b.get_transport_line(2).get_item_count()
    end
  end
  return n
end

local function visuals(tick)
  for i, sl in ipairs(storage.slots) do
    local st = STATE_STYLE[sl.state]
    sl.frame.color = st[1]
    sl.label.text = sl.state == "free" and "" or ("pod-" .. i .. "  " .. st[2])
    sl.label.color = st[3]
  end
  -- show what the circuit network sees (that's what the HPA acts on)
  local W = defines.wire_connector_id
  local depth = storage.hpa_z.get_signal({type = "item", name = "iron-plate"}, W.combinator_input_red)
  local missed = storage.hpa_m1.get_signal({type = "item", name = "iron-plate"}, W.combinator_input_green)
  local da = storage.hpa_b.get_signal({type = "virtual", name = "signal-A"}, W.combinator_output_red)
  local db = storage.hpa_m3.get_signal({type = "virtual", name = "signal-B"}, W.combinator_output_green)
  local b_live = missed >= 1
  storage.script_depth = queue_depth()
  local running = count("running")
  storage.vis = {depth = depth, missed = missed, running = running,
    winner = (b_live and db >= da) and "missed wins" or "backlog wins"}
  storage.hud.text = string.format("load %.1f req/s  ·  backlog %d  ·  missed %d  ·  desired %d  ·  running %d",
    storage.rate, depth, missed, storage.desired, running)
  storage.hud2.text = string.format("served %.1f resp/s  ·  by backlog %d  ·  by missed %s  →  %s",
    storage.served_rate, da, b_live and tostring(db) or "–", (b_live and db >= da) and "missed wins" or "backlog wins")
  storage.clock.text = string.format("t = %ds", math.floor(tick / 60))

  -- chart: one point every 30 ticks over the capture window
  local ch = storage.chart
  local span = CAP.frames * CAP.every + CAP.start_tick
  local px = ch.x0 + ch.w * math.min(1, tick / span)
  local pt = {
    depth = ch.y0 + ch.h - ch.h * math.min(1, depth / (CFG.deadband + CFG.target * (CFG.max - 1))),
    desired = ch.y0 + ch.h - ch.h * storage.desired / CFG.max,
    running = ch.y0 + ch.h - ch.h * running / CFG.max,
    missed = ch.y0 + ch.h - ch.h * math.min(1, missed / 40),
  }
  if ch.last and not ch.hidden then
    for k, col in pairs({depth = C.depth, desired = C.desired, running = C.running, missed = C.missed}) do
      rendering.draw_line{surface = storage.s, color = col, width = 3,
        from = {ch.last.x, ch.last[k]}, to = {px, pt[k]}}
    end
  end
  pt.x = px
  ch.last = pt
  local net = storage.roboport.logistic_network
  local bots = net and (net.all_construction_robots - net.available_construction_robots) or 0
  helpers.write_file(CAP.dir .. "/events.tsv", string.format("%d\tsample\t%d,%d,%.2f,%.2f,%d,%d\n",
    tick, running, bots, storage.rate, storage.served_rate, missed, storage.retry.get_item_count()), true)
end

-- ------------------------------------------------------------------ tick
local function shot(tick)
  local pos, zoom = CAP.position, CAP.zoom
  if DIR then pos, zoom = DIR.update(tick) end
  game.take_screenshot{surface = storage.s, position = pos, resolution = CAP.res, zoom = zoom,
    path = string.format("%s/f_%06d.jpg", CAP.dir, math.floor((tick - CAP.start_tick) / CAP.every)),
    show_gui = false, show_entity_info = true, hide_clouds = true, hide_fog = true, daytime = 0,
    force_render = true, quality = 92, anti_alias = true}
end

script.on_init(function()
  build()
  if DIR then
    DIR.init(CAP, storage.s)
    -- the landscape chrome lives at fixed world positions; the director pins
    -- its own title/annotation/HUD to the frame instead
    for _, o in ipairs({storage.title, storage.caption, storage.hud, storage.hud2, storage.clock}) do o.visible = false end
  end
end)

script.on_event(defines.events.on_player_created, function(e)
  local p = game.get_player(e.player_index)
  if p.character then p.character.destroy() end
  p.set_controller{type = defines.controllers.spectator}
  p.teleport(CAP.position, "flow")
end)

script.on_event(defines.events.on_tick, function(e)
  if not storage.s then return end
  local tick = e.tick
  local sec = tick / 60
  for _, t in ipairs(CFG.traffic) do
    if math.abs(sec - t[1]) < 1e-9 and t[1] > 0 then event(tick, t[2] > storage.rate and "surge" or "calm", t[2]) end
    if sec >= t[1] then storage.rate = t[2] end
  end
  for _, c in ipairs(CFG.captions) do
    if math.abs(sec - c[1]) < 1e-9 then storage.caption.text = c[2]; event(tick, "caption", c[1]) end
  end

  -- requests that pass every pod land in the retry chest: requeue them at the
  -- head of the ingress queue (an LB retry), so backlog stays measurable
  local n = (tick % CFG.retry_window == 0) and storage.retry.get_item_count("iron-plate") or 0
  if n > 0 then
    event(tick, "retry", n)
    storage.retry.remove_item{name = "iron-plate", count = n}
    storage.requeue = storage.requeue + n
    storage.requeued = storage.requeued + n
  end
  -- load: new requests + requeued ones enter at the head of the ingress queue
  storage.tokens = math.min(storage.tokens + storage.rate / 60, 4)
  local head = storage.ingress[1]
  while storage.tokens >= 1 or storage.requeue > 0 do
    local line = head.get_transport_line(storage.lane)
    if not (line.can_insert_at_back() and line.insert_at_back{name = "iron-plate", count = 1}) then break end
    if storage.requeue > 0 then storage.requeue = storage.requeue - 1 else storage.tokens = storage.tokens - 1 end
    storage.lane = 3 - storage.lane
  end

  if tick % 30 == 0 then
    reconcile(tick)
    for _, sl in ipairs(storage.slots) do step_slot(sl, tick) end
    local made = game.forces.player.get_item_production_statistics(storage.s).get_input_count("pipe")
    storage.served_rate = storage.served_rate * 0.6 + (made - (storage.made_prev or 0)) * 2 * 0.4
    storage.made_prev = made
    visuals(tick)
  end

  if CAP.mode == "still" then
    if tick == CAP.start_tick then
      game.take_screenshot{surface = storage.s, position = CAP.position, resolution = CAP.res, zoom = CAP.zoom,
        path = CAP.dir .. "/still.png", show_gui = false, show_entity_info = true, hide_clouds = true,
        daytime = 0, force_render = true, anti_alias = true}
    elseif tick == CAP.start_tick + 2 then
      game.set_wait_for_screenshots_to_finish()
      helpers.write_file(CAP.dir .. "/DONE", "ok")
    end
    return
  end
  local t = tick - CAP.start_tick
  if t >= 0 and t < CAP.frames * CAP.every and t % CAP.every == 0 then
    shot(tick)
  elseif t == CAP.frames * CAP.every then
    game.set_wait_for_screenshots_to_finish()
    helpers.write_file(CAP.dir .. "/DONE", "ok")
  end
end)
