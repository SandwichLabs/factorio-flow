-- factorio-flow runtime. Generic: everything spec-specific is in flow_data.lua.
--
-- Simulation model (one message = one item on a belt):
--   source nodes emit `rate` msgs/s into a pending buffer per outgoing edge
--   other nodes pull from the end of their incoming belts at up to `capacity`
--   msgs/s, and push one message per outgoing edge (fanout) or to the next
--   edge (round_robin). A node stops pulling while any outgoing buffer is full,
--   so a slow or failed node backs its belts up: backpressure you can see.

local D = require("flow_data")

local DIR = {
  north = defines.direction.north, east = defines.direction.east,
  south = defines.direction.south, west = defines.direction.west,
}
local C = {
  ok = {0.35, 0.85, 0.45}, busy = {1.0, 0.75, 0.2}, down = {0.95, 0.25, 0.25},
  label = {1, 1, 1}, dim = {0.75, 0.75, 0.75}, group = {0.45, 0.65, 1.0, 0.6},
}
local TICKS = 60

local function stats_text(n)
  local s = storage.nodes[n.id]
  if n.source_rate then
    return string.format("%.1f/s out", s.rate_out)
  end
  local pend = 0
  for _, v in pairs(s.pending) do pend = pend + v end
  if n.kind == "queue" then
    return string.format("depth %d  ·  %.1f/s", pend, s.rate_in)
  end
  return string.format("%.1f/s  ·  cap %g", s.rate_in, s.capacity)
end

local function build()
  local surface = game.create_surface("flow")
  surface.generate_with_lab_tiles = true
  surface.always_day = true
  surface.show_clouds = false
  local b = D.bbox
  surface.request_to_generate_chunks({(b[1] + b[3]) / 2, (b[2] + b[4]) / 2},
    math.ceil(math.max(b[3] - b[1], b[4] - b[2]) / 64) + 2)
  surface.force_generate_chunk_requests()
  local tiles = {}
  for x = math.floor(b[1]) - 40, math.ceil(b[3]) + 40 do
    for y = math.floor(b[2]) - 30, math.ceil(b[4]) + 30 do tiles[#tiles + 1] = {name = "lab-dark-1", position = {x, y}} end
  end
  surface.set_tiles(tiles)
  game.forces.player.enable_all_recipes()
  storage.surface = surface
  storage.nodes = {}
  storage.edges = {}
  storage.cam = {x = D.camera.x, y = D.camera.y, zoom = D.camera.zoom}

  for _, g in ipairs(D.groups) do
    rendering.draw_rectangle{surface = surface, color = C.group, width = 3, filled = false,
      left_top = {g.x0, g.y0}, right_bottom = {g.x1, g.y1}, draw_on_ground = true}
    rendering.draw_text{surface = surface, text = g.label, target = {g.x0 + 0.3, g.y0 + 0.1},
      color = C.group, scale = 1.6, alignment = "left"}
  end

  for _, n in ipairs(D.nodes) do
    local ent = surface.create_entity{name = n.entity, position = n.entity_pos, force = "player",
      direction = defines.direction.north, create_build_effect_smoke = false}
    if ent and ent.type == "assembling-machine" and n.recipe then
      pcall(function() ent.set_recipe(n.recipe) end)
    end
    if ent then ent.destructible = false; ent.minable_flag = false end
    local frame = rendering.draw_rectangle{surface = surface, color = C.ok, width = 4, filled = false,
      left_top = {n.x - 0.3, n.y - 0.3}, right_bottom = {n.x + n.w + 0.3, n.y + n.h + 0.3}}
    rendering.draw_text{surface = surface, text = n.label, target = {n.x + n.w / 2, n.y - 2.6},
      color = C.label, scale = 1.8, alignment = "center"}
    local st = rendering.draw_text{surface = surface, text = "", target = {n.x + n.w / 2, n.y + n.h + 0.4},
      color = C.dim, scale = 1.1, alignment = "center"}
    local pending = {}
    for _, eid in ipairs(n.outs) do pending[eid] = 0 end
    storage.nodes[n.id] = {
      entity = ent, frame = frame, stats = st, pending = pending, tokens = 0, rr = 1,
      capacity = n.capacity or 0, rate = n.source_rate or 0, down = false,
      count_in = 0, count_out = 0, rate_in = 0, rate_out = 0,
    }
  end

  for _, e in ipairs(D.edges) do
    local ents = {}
    for i, t in ipairs(e.tiles) do
      local name, typ = e.belt, nil
      if t[4] == "ug_in" then name, typ = e.underground, "input"
      elseif t[4] == "ug_out" then name, typ = e.underground, "output" end
      local ent = surface.create_entity{name = name, position = {t[1] + 0.5, t[2] + 0.5},
        direction = DIR[t[3]], type = typ, force = "player", create_build_effect_smoke = false}
      if not ent then error("could not place " .. name .. " for edge " .. e.id .. " at " .. t[1] .. "," .. t[2]) end
      ent.destructible = false
      ents[i] = ent
    end
    storage.edges[e.id] = {first = ents[1], last = ents[#ents], lane = 1}
  end

  -- legend: message type -> item icon
  local lx, ly = D.legend_pos[1], D.legend_pos[2]
  rendering.draw_text{surface = surface, text = "messages", target = {lx, ly - 1.4}, color = C.dim, scale = 1.2}
  for i, m in ipairs(D.legend) do
    rendering.draw_sprite{surface = surface, sprite = "item/" .. m.item, target = {lx + 0.5, ly + (i - 1) * 1.6 + 0.5}}
    rendering.draw_text{surface = surface, text = m.msg, target = {lx + 1.3, ly + (i - 1) * 1.6 - 0.1},
      color = C.label, scale = 1.2}
  end
  for i, b2 in ipairs(D.belt_legend) do
    local y = ly + (#D.legend + i) * 1.6
    surface.create_entity{name = b2.belt, position = {lx + 0.5, y + 0.5}, direction = defines.direction.east, force = "player"}
    rendering.draw_text{surface = surface, text = b2.kind, target = {lx + 1.3, y - 0.1}, color = C.label, scale = 1.2}
  end

  rendering.draw_text{surface = surface, text = D.title, target = {D.title_pos[1], D.title_pos[2]},
    color = C.label, scale = 3, alignment = "left"}
  storage.caption = rendering.draw_text{surface = surface, text = "", target = {D.caption_pos[1], D.caption_pos[2]},
    color = {1, 0.9, 0.5}, scale = 2.2, alignment = "left"}
  storage.timeline_i = 1
  storage.reverts = {}
end

-- ---------------------------------------------------------------- simulation

local function pull_one(edge)
  -- consume the frontmost message waiting at the end of this edge's belt
  local last = edge.last
  for _ = 1, 2 do
    local line = last.get_transport_line(edge.lane_out or 1)
    edge.lane_out = 3 - (edge.lane_out or 1)
    local contents = line.get_contents()
    if contents[1] then
      if line.remove_item{name = contents[1].name, count = 1} > 0 then edge.pulled = (edge.pulled or 0) + 1; return true end
    end
  end
  return false
end

local function push(node_def, ns, msg_count)
  local outs = node_def.outs
  if #outs == 0 then return end
  if node_def.route == "round_robin" then
    for _ = 1, msg_count do
      local eid = outs[ns.rr]
      ns.pending[eid] = ns.pending[eid] + 1
      ns.rr = ns.rr % #outs + 1
    end
  else
    for _, eid in ipairs(outs) do ns.pending[eid] = ns.pending[eid] + msg_count end
  end
end

local function full(node_def, ns)
  if #node_def.outs == 0 then return false end
  for _, eid in ipairs(node_def.outs) do
    if ns.pending[eid] >= math.max(1, node_def.buffer) then return true end
  end
  return false
end

local function emit(node_def, ns)
  for _, eid in ipairs(node_def.outs) do
    if ns.pending[eid] > 0 then
      local edge = storage.edges[eid]
      local line = edge.first.get_transport_line(edge.lane)
      if line.can_insert_at_back() and line.insert_at_back{name = D.edge_item[eid], count = 1} then
        ns.pending[eid] = ns.pending[eid] - 1
        ns.count_out = ns.count_out + 1
        edge.lane = 3 - edge.lane
      end
    end
  end
end

local function step_node(n, ns)
  if ns.down then return end
  if n.source_rate then
    ns.tokens = math.min(ns.tokens + ns.rate / TICKS, 3)
    while ns.tokens >= 1 and not full(n, ns) do
      ns.tokens = ns.tokens - 1
      push(n, ns, 1)
    end
  else
    ns.tokens = math.min(ns.tokens + ns.capacity / TICKS, math.max(1, ns.capacity / 10))
    local progressed = true
    while ns.tokens >= 1 and progressed and not full(n, ns) do
      progressed = false
      for k = 1, #n.ins do
        local idx = (ns.rr_in or 0) % #n.ins + 1
        ns.rr_in = idx
        if pull_one(storage.edges[n.ins[idx]]) then
          ns.tokens = ns.tokens - 1
          ns.count_in = ns.count_in + 1
          push(n, ns, 1)
          progressed = true
          break
        end
      end
    end
  end
  emit(n, ns)
end

local function update_visuals()
  for _, n in ipairs(D.nodes) do
    local ns = storage.nodes[n.id]
    ns.rate_in = ns.rate_in * 0.5 + ns.count_in * 0.5 * 2   -- per 30 ticks -> per s, smoothed
    ns.rate_out = ns.rate_out * 0.5 + ns.count_out * 0.5 * 2
    ns.count_in, ns.count_out = 0, 0
    local color = C.ok
    if ns.down then color = C.down
    elseif not n.source_rate and (full(n, ns) or (ns.capacity > 0 and ns.rate_in >= ns.capacity * 0.9)) then
      color = C.busy
    end
    ns.frame.color = color
    ns.stats.text = ns.down and "DOWN" or stats_text(n)
    ns.stats.color = ns.down and C.down or C.dim
  end
end

-- ------------------------------------------------------------ timeline/camera

local function apply(ev, reverting)
  local ns = ev.target and storage.nodes[ev.target]
  if ev.op == "fail" then ns.down = not reverting
  elseif ev.op == "recover" then ns.down = reverting
  elseif ev.op == "rate" then
    if not reverting then ev.prev = ns.rate end
    ns.rate = reverting and ev.prev or ev.value
  elseif ev.op == "capacity" then
    if not reverting then ev.prev = ns.capacity end
    ns.capacity = reverting and ev.prev or ev.value
  elseif ev.op == "caption" then
    storage.caption.text = reverting and "" or ev.value
  end
end

local function run_timeline(tick)
  while D.timeline[storage.timeline_i] and D.timeline[storage.timeline_i].tick <= tick do
    local ev = D.timeline[storage.timeline_i]
    apply(ev, false)
    if ev.until_tick then table.insert(storage.reverts, ev) end
    storage.timeline_i = storage.timeline_i + 1
  end
  for i = #storage.reverts, 1, -1 do
    local ev = storage.reverts[i]
    if ev.until_tick <= tick then apply(ev, true); table.remove(storage.reverts, i) end
  end
end

local function camera_at(tick)
  -- piecewise: hold each keyframe, ease over `ease` ticks into the next one
  local keys = D.camera_keys
  local cur = keys[1]
  for i = 2, #keys do
    local k = keys[i]
    if tick < k.tick then break end
    local t = math.min(1, (tick - k.tick) / k.ease)
    t = t * t * (3 - 2 * t)
    local prev = cur
    cur = {x = prev.x + (k.x - prev.x) * t, y = prev.y + (k.y - prev.y) * t,
           zoom = prev.zoom * (k.zoom / prev.zoom) ^ t}
  end
  return cur
end

-- ------------------------------------------------------------------- capture

local function shot(tick, cam, res, path)
  game.take_screenshot{surface = storage.surface, position = {cam.x, cam.y}, resolution = res,
    zoom = cam.zoom, path = path, show_gui = false, show_entity_info = D.capture.entity_info,
    hide_clouds = true, hide_fog = true, daytime = 0, force_render = true, quality = 92,
    anti_alias = true}
end

script.on_init(function()
  build()
  game.speed = D.capture.start_tick > 120 and 8 or 1  -- fast-forward warmup
end)

script.on_event(defines.events.on_player_created, function(e)
  local p = game.get_player(e.player_index)
  if p.character then p.character.destroy() end
  p.set_controller{type = defines.controllers.spectator}
  p.teleport({D.camera.x, D.camera.y}, "flow")
end)

script.on_event(defines.events.on_tick, function(e)
  if not storage.surface then return end
  local tick = e.tick
  local t = tick - D.capture.start_tick  -- timeline time 0 = capture start
  if t == -30 then game.speed = 1 end
  if t >= 0 then run_timeline(t) end
  for _, n in ipairs(D.nodes) do step_node(n, storage.nodes[n.id]) end
  if tick % 30 == 0 then update_visuals() end
  if D.capture.debug and tick % 300 == 0 then
    local out = {}
    for _, e in ipairs(D.edges) do
      local ed = storage.edges[e.id]
      local l = ed.last
      out[#out + 1] = string.format("t%d %s last=%s@%.1f,%.1f lines=%d/%d total_in=%s", tick, e.id, l.name, l.position.x, l.position.y,
        l.get_transport_line(1).get_item_count(), l.get_transport_line(2).get_item_count(), tostring(ed.pulled or 0))
    end
    helpers.write_file(D.capture.dir .. "/debug.txt", table.concat(out, "\n") .. "\n", true)
  end

  local cap = D.capture
  if cap.mode == "still" then
    if tick == cap.start_tick then
      shot(tick, D.camera, cap.still_res, cap.dir .. "/still.png")
    elseif tick == cap.start_tick + 2 then
      game.set_wait_for_screenshots_to_finish()
      helpers.write_file(cap.dir .. "/DONE", "ok")
    end
  else
    if t >= 0 and t < cap.frames * cap.every and t % cap.every == 0 then
      shot(tick, camera_at(t), cap.res, string.format("%s/f_%06d.jpg", cap.dir, math.floor(t / cap.every)))
    elseif t == cap.frames * cap.every then
      game.set_wait_for_screenshots_to_finish()
      helpers.write_file(cap.dir .. "/DONE", "ok")
    end
  end
end)
