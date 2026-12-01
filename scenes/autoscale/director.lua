-- Portrait "director" camera for the autoscale scene (vertical reels).
--
-- The scene is a wide horizontal strip, but every column is a full vertical
-- story: HPA combinators on top, the bus, the pods, the response belt and the
-- roboport underneath. A ~26-tile-wide portrait frame therefore only ever has
-- to pan sideways. Shots are requested by the simulation's own events (surge,
-- ghost placed, pod built, retries, drain, deconstruct); each shot has a
-- minimum dwell so the camera never whips around, and an annotation that is
-- pinned to the frame (text objects are re-anchored to the camera each shot).

local M = {}

local VIEW_W = 24            -- tiles across the portrait frame
local CAM_Y = 1.9            -- the camera only pans in x
local SEC = 60
local WRAP = 35              -- characters per annotation line
local ROBOPORT_X = 15

local C = {
  white = {1, 1, 1}, dim = {0.72, 0.72, 0.72}, warn = {1, 0.85, 0.3},
  panel = {0, 0, 0, 0.72}, box = {1, 0.85, 0.3, 1},
  ok = {0.35, 0.85, 0.45}, pending = {0.45, 0.7, 1.0}, term = {1.0, 0.55, 0.2},
  free = {0.3, 0.3, 0.3, 0.9}, missed = {0.8, 0.45, 1.0},
}

local function wrap(s, n)
  local lines, cur = {}, ""
  for word in s:gmatch("%S+") do
    if #cur == 0 then cur = word
    elseif #cur + 1 + #word <= n then cur = cur .. " " .. word
    else lines[#lines + 1] = cur; cur = word end
  end
  if #cur > 0 then lines[#lines + 1] = cur end
  return lines
end

local function slot_index(x)
  for i, sl in ipairs(storage.slots) do if math.abs(sl.x - x) < 0.1 then return i end end
  return 0
end

-- ------------------------------------------------------------------ shots
local function pod_shot(x, text, prio)
  return {x = (x + ROBOPORT_X) / 2, box = {x - 1.9, 0.6, x + 1.9, 6.4}, text = text, prio = prio or 3,
    min = 3 * SEC, dwell = 5 * SEC, slot_x = x}
end

local SHOTS = {
  ingress = function(text) return {x = -18, box = {-30.5, -3.6, -4.6, -1.4}, text = text, prio = 2,
    min = 3.5 * SEC, dwell = 4.5 * SEC} end,
  hpa = function(text) return {x = -16, box = {-26.6, -11.0, -10.4, -4.6}, text = text, prio = 2,
    min = 3 * SEC, dwell = 4 * SEC} end,
  retry = function(text) return {x = 27, box = {33.4, -0.7, 36.6, 1.7}, text = text, prio = 2,
    min = 3 * SEC, dwell = 4 * SEC} end,
}

local function request(tick, shot, front)
  local d = storage.dir
  if front then table.insert(d.queue, 1, shot) else d.queue[#d.queue + 1] = shot end
  -- keep the backlog of shots short: drop the oldest low-priority one
  while #d.queue > 3 do
    local drop = 1
    for i, s in ipairs(d.queue) do if s.prio < d.queue[drop].prio then drop = i end end
    table.remove(d.queue, drop)
  end
end

function M.on_event(tick, kind, arg)
  local d = storage.dir
  if not d then return end
  if kind == "surge" then
    request(tick, SHOTS.ingress("Traffic surge: load jumps from 1.2 to " .. arg ..
      " req/s and the ingress queue starts filling"))
    request(tick, SHOTS.hpa("The HPA is circuit logic: combinators read the belts. desired = 1 + (backlog − 20) / 30"))
  elseif kind == "ghost" then
    -- several ghosts in one tick (a big scale-up) become one shot
    local cur = d.cur
    if cur and cur.ghost_tick == tick then
      cur.ghosts = cur.ghosts + 1
      cur.x = math.min(cur.x, (arg + ROBOPORT_X) / 2)
      cur.box[1] = math.min(cur.box[1], arg - 1.9); cur.box[3] = math.max(cur.box[3], arg + 1.9)
      cur.text = string.format("HPA wants %d pods: %d pod blueprints stamped as ghosts. Bots fly the parts out of the registry",
        storage.desired, cur.ghosts)
      return
    end
    local s = pod_shot(arg, string.format("HPA wants %d pods: the pod blueprint is stamped as a ghost, " ..
      "bots fly the parts out of the registry chest", storage.desired))
    s.ghost_tick, s.ghosts = tick, 1
    -- scale-ups are the point of the video: jump the queue
    request(tick, s, true)
    d.preempt = true
  elseif kind == "built" then
    local cur = d.cur
    if cur and cur.slot_x and math.abs(cur.slot_x - arg) < 0.1 then
      cur.text = string.format("pod-%d is Running: assembler + inserters, built by bots from a blueprint",
        slot_index(arg))
    end
  elseif kind == "retry" and (tonumber(arg) or 0) >= 6 and not d.seen_retry then
    d.seen_retry = true
    request(tick, SHOTS.retry("Requests that slip past every pod fall into the retry chest. " ..
      "That count is metric #2: missed requests"))
    request(tick, SHOTS.hpa("Missed requests reach the HPA on a green wire: any miss blocks scale-down, 6+ adds a pod. max() of both metrics wins"))
  elseif kind == "calm" then
    request(tick, {x = 8, text = "Surge over: load drops back to 1.2 req/s, " ..
      "but the queued backlog still has to drain", prio = 2, min = 3 * SEC, dwell = 4 * SEC})
  elseif kind == "terminate" then
    request(tick, pod_shot(arg, string.format("Scale in: pod-%d drains first. Its input inserter is cut " ..
      "until it's empty", slot_index(arg)), 3))
  elseif kind == "decon" then
    local cur = d.cur
    if cur and cur.slot_x and math.abs(cur.slot_x - arg) < 0.1 then
      cur.text = string.format("pod-%d is drained: bots deconstruct it and carry the parts back to the registry",
        slot_index(arg))
    end
  end
end

local function idle_shot()
  local text = storage.caption and storage.caption.text or ""
  if text == "" then text = "Baseline: about 1 req/s, and one pod keeps up" end
  return {x = 9, text = text, prio = 0, min = 2 * SEC, dwell = 999 * SEC, idle = true}
end

-- --------------------------------------------------------------- overlay
local function obj_text(s, scale, color, align)
  return rendering.draw_text{surface = s, text = "", target = {0, 0}, color = color, scale = scale,
    alignment = align or "left", font = "default-bold"}
end

function M.init(CAP, s)
  local zoom = CAP.res[1] / (32 * VIEW_W)
  local d = {zoom = zoom, w = VIEW_W, h = CAP.res[2] / (32 * zoom), x = 9, queue = {}, last_tick = 0}
  storage.dir = d
  d.top = rendering.draw_rectangle{surface = s, color = C.panel, filled = true, left_top = {0, 0}, right_bottom = {0, 0}}
  d.bottom = rendering.draw_rectangle{surface = s, color = C.panel, filled = true, left_top = {0, 0}, right_bottom = {0, 0}}
  d.title = obj_text(s, 1.5, C.dim)
  d.clock = obj_text(s, 1.5, C.dim, "right")
  d.lines = {}
  for i = 1, 4 do d.lines[i] = obj_text(s, 2.05, C.warn) end
  d.hud1 = obj_text(s, 1.75, C.white)
  d.hud2 = obj_text(s, 1.75, C.white)
  d.podlabel = obj_text(s, 1.4, C.dim)
  d.bars = {}
  for i = 1, #storage.slots do
    d.bars[i] = rendering.draw_rectangle{surface = s, color = C.free, filled = true, left_top = {0, 0}, right_bottom = {0, 0}}
  end
  d.hl = rendering.draw_rectangle{surface = s, color = C.box, width = 4, filled = false,
    left_top = {0, 0}, right_bottom = {0, 0}, visible = false}
  return d
end

local STATE_COLOR = {free = C.free, pending = C.pending, running = C.ok, terminating = C.term}

function M.update(tick)
  local d = storage.dir
  local elapsed = d.cur and (tick - d.cur.start) or math.huge
  -- choose the shot
  local next_shot
  if not d.cur then next_shot = table.remove(d.queue, 1) or idle_shot()
  elseif #d.queue > 0 and (elapsed >= d.cur.min or (d.preempt and d.cur.prio < 3 and elapsed >= SEC)) then
    next_shot = table.remove(d.queue, 1)
  elseif elapsed >= d.cur.dwell then
    next_shot = idle_shot()
  elseif d.cur.idle then
    d.cur.text = idle_shot().text  -- follow the story caption while idling
  end
  if next_shot then
    next_shot.start = tick
    d.cur = next_shot
    d.preempt = false
  end
  -- ease toward the target (time-based, so independent of capture rate)
  local dt = tick - d.last_tick
  d.last_tick = tick
  local a = 1 - math.exp(-dt / (0.55 * SEC))
  d.x = d.x + (d.cur.x - d.x) * a

  -- re-anchor the overlay to the frame
  local x0, y0 = d.x - d.w / 2, CAM_Y - d.h / 2
  local x1, y1 = x0 + d.w, y0 + d.h
  local pad = 0.9
  local lines = wrap(d.cur.text or "", WRAP)
  if #lines > #d.lines then  -- never cut a sentence off silently
    lines[#d.lines] = lines[#d.lines] .. " …"
  end
  local top_h = 3.2 + 1.25 * math.max(2, #lines)
  d.top.left_top, d.top.right_bottom = {x0, y0}, {x1, y0 + top_h}
  d.title.target = {x0 + pad, y0 + 0.7}
  d.title.text = "Kubernetes HPA, built in Factorio"
  d.clock.target = {x1 - pad, y0 + 0.7}
  d.clock.text = string.format("t = %ds", math.floor(tick / SEC))
  for i, o in ipairs(d.lines) do
    o.target = {x0 + pad, y0 + 2.3 + (i - 1) * 1.25}
    o.text = lines[i] or ""
  end
  local v = storage.vis or {}
  local bh = 6.2
  d.bottom.left_top, d.bottom.right_bottom = {x0, y1 - bh}, {x1, y1}
  d.hud1.target = {x0 + pad, y1 - bh + 0.6}
  d.hud1.text = string.format("load %.1f req/s  ·  backlog %d  ·  missed %d", storage.rate or 0, v.depth or 0, v.missed or 0)
  d.hud2.target = {x0 + pad, y1 - bh + 2.0}
  d.hud2.text = string.format("desired %d  ·  running %d  ·  %s", storage.desired or 0, v.running or 0, v.winner or "")
  d.podlabel.target = {x0 + pad, y1 - bh + 3.85}
  d.podlabel.text = "pods"
  local bx = x0 + pad + 3.2
  local bw = (d.w - 2 * pad - 3.2) / #storage.slots
  for i, sl in ipairs(storage.slots) do
    local r = d.bars[i]
    r.left_top = {bx + (i - 1) * bw + 0.12, y1 - bh + 3.85}
    r.right_bottom = {bx + i * bw - 0.12, y1 - bh + 5.25}
    r.color = STATE_COLOR[sl.state] or C.free
  end
  -- highlight the subject, pulsing gently
  if d.cur.box then
    local b = d.cur.box
    local pulse = 0.3 * (1 + math.sin(tick / 9))
    d.hl.left_top = {b[1] - pulse, b[2] - pulse}
    d.hl.right_bottom = {b[3] + pulse, b[4] + pulse}
    d.hl.visible = true
  else
    d.hl.visible = false
  end
  return {x = d.x, y = CAM_Y}, d.zoom
end

return M
