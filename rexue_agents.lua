-- Rexue Agents block plugin: live view of coding agents across one Rex session.
local TERMINAL = "com.superlogical.terminal"
local FLAVOR = "rexue.agents.view"
local MAX_EXITED_ERRORS = 20
local DEBOUNCE_SEC = 0.1
local FALLBACK_SEC = 2.0
local ANIM_SEC = 0.5
local FORMAT_MAX_BYTES = 4096

local RANK = {
  blocked = 1,
  error = 2,
  working = 3,
  done = 4,
  idle = 5,
  unknown = 6,
}

local VALID_STATES = {
  idle = true,
  working = true,
  done = true,
  blocked = true,
  error = true,
}

local VALID_KINDS = {
  permission = true,
  question = true,
  auth = true,
}

local GLYPH = {
  blocked = "!",
  error = "✕",
  working = "●",
  done = "✓",
  idle = "z",
  unknown = "?",
}

local SEL_BG_COLOR = { light = "#e2e8f0", dark = "#1f2937" }
local BAR_BG_COLOR = { light = "#f3f4f6", dark = "#111827" }
local DRAWER_BG_COLOR = { light = "#f8fafc", dark = "#0f172a" }

local MUTED_COLOR = { light = "#64748b", dark = "#94a3b8" }
local UNREAD_COLOR = { light = "#0284c7", dark = "#38bdf8" }
local ERR_NOTICE_COLOR = { light = "#b91c1c", dark = "#f87171" }
local WORKING_FG = { light = "#15803d", dark = "#22c55e" }
local WORKING_SPARK_FG = { light = "#16a34a", dark = "#4ade80" }
local BLOCKED_FG = { light = "#b45309", dark = "#f59e0b" }
local BLOCKED_ALERT_FG = { light = "#dc2626", dark = "#ef4444" }
local ERROR_FG = { light = "#b91c1c", dark = "#ef4444" }
local DONE_FG = { light = "#0369a1", dark = "#38bdf8" }

-- Memoized style cache so redraws and animation frames never allocate new style objects.
local style_cache = {}
local function color_key(c)
  if c == nil then return "_" end
  if type(c) == "table" then return (c.light or "") .. "/" .. (c.dark or "") end
  return tostring(c)
end

local function cached_style(fg, bg, is_bold, is_dim)
  local key = color_key(fg) .. "|" .. color_key(bg) .. "|" .. (is_bold and "b" or "") .. (is_dim and "d" or "")
  local st = style_cache[key]
  if not st then
    local spec = {}
    if fg ~= nil then spec.fg = fg end
    if bg ~= nil then spec.bg = bg end
    if is_bold then spec.bold = true end
    if is_dim then spec.dim = true end
    st = rex.tui.style(spec)
    style_cache[key] = st
  end
  return st
end

local bold = cached_style(nil, nil, true, false)
local dim = cached_style(nil, nil, false, true)
local bar_bg = cached_style(nil, BAR_BG_COLOR, false, false)
local sel_bg = cached_style(nil, SEL_BG_COLOR, false, false)
local drawer_bg = cached_style(nil, DRAWER_BG_COLOR, false, false)
local muted = cached_style(MUTED_COLOR, nil, false, false)
local err_notice_style = cached_style(ERR_NOTICE_COLOR, BAR_BG_COLOR, true, false)
local bar_bold = cached_style(nil, BAR_BG_COLOR, true, false)
local bar_dim = cached_style(nil, BAR_BG_COLOR, false, true)
local bar_muted = cached_style(MUTED_COLOR, BAR_BG_COLOR, false, false)

local pill_style = cached_style(
  { light = "#92400e", dark = "#fde68a" },
  { light = "#fef3c7", dark = "#451a03" },
  true,
  false
)

local STATE_FG = {
  blocked = BLOCKED_FG,
  error = ERROR_FG,
  working = WORKING_FG,
  done = DONE_FG,
  idle = MUTED_COLOR,
  unknown = MUTED_COLOR,
}

-- Truecolor half-block pixel-art bee palettes (adaptive light/dark colors).
local BEE_PALETTES = {
  working = {
    Y = { light = "#eab308", dark = "#facc15" },
    S = { light = "#1e293b", dark = "#1e293b" },
    W = { light = "#0ea5e9", dark = "#38bdf8" },
    E = { light = "#0f172a", dark = "#0f172a" },
    G = { light = "#16a34a", dark = "#22c55e" },
  },
  blocked = {
    Y = { light = "#d97706", dark = "#f59e0b" },
    S = { light = "#451a03", dark = "#451a03" },
    A = { light = "#fde047", dark = "#fef08a" },
    E = { light = "#451a03", dark = "#451a03" },
  },
  error = {
    Y = { light = "#dc2626", dark = "#ef4444" },
    S = { light = "#450a0a", dark = "#450a0a" },
    W = { light = "#9ca3af", dark = "#6b7280" },
    E = { light = "#450a0a", dark = "#450a0a" },
  },
  done = {
    Y = { light = "#ca8a04", dark = "#fde047" },
    S = { light = "#1e293b", dark = "#1e293b" },
    C = { light = "#0284c7", dark = "#38bdf8" },
    E = { light = "#0f172a", dark = "#0f172a" },
  },
  idle = {
    Y = { light = "#78716c", dark = "#a8a29e" },
    S = { light = "#475569", dark = "#475569" },
    E = { light = "#334155", dark = "#334155" },
  },
  unknown = {
    Y = { light = "#94a3b8", dark = "#64748b" },
    S = { light = "#334155", dark = "#334155" },
    E = { light = "#1e293b", dark = "#1e293b" },
  },
}

-- Wide 5x4 pixel bee sprites (paired into 5x2 half-block cells + col 6 state glyph).
local WIDE_SPRITES = {
  working = {
    { ".WW..", "YSYEY", "SYYSY", ".Y.Y." },
    { "W.W.G", "YSYEY", "SYYSY", "..Y.Y" },
  },
  blocked = {
    { ".A.A.", "YSYEY", "SYYSY", ".Y.Y." },
    { "A...A", "YSYEY", "SYYSY", ".Y.Y." },
  },
  error = {
    { ".Y.Y.", "SYYSY", "YSYEY", ".WW.." },
  },
  done = {
    { "C..C.", "YSYEY", "SYYSY", ".Y.Y." },
  },
  idle = {
    { ".....", ".....", "YSYEY", "SYYSY" },
  },
  unknown = {
    { ".....", ".....", "YSYEY", "SYYSY" },
  },
}

-- Narrow 3x2 pixel mini-bee sprites (rendered in 3x1 half-block cells + col 4 state glyph).
local NARROW_SPRITES = {
  working = {
    { ".W.", "YSY" },
    { "W.W", "YSY" },
  },
  blocked = {
    { ".A.", "YSY" },
    { "A.A", "YSY" },
  },
  error = {
    { "YSY", ".W." },
  },
  done = {
    { "C.C", "YSY" },
  },
  idle = {
    { "...", "YSY" },
  },
  unknown = {
    { "...", "YSY" },
  },
}

local function row_bg(is_sel)
  return is_sel and SEL_BG_COLOR or nil
end

local function draw_half_block_row(frame, x, y, top_px, bot_px, palette, bg_fallback)
  local w = #top_px
  for col = 1, w do
    local tc = palette[top_px:sub(col, col)]
    local bc = palette[bot_px:sub(col, col)]
    if tc == nil and bc == nil then
      if bg_fallback then
        x = frame:print(x, y, cached_style(nil, bg_fallback, false, false)(" "))
      else
        x = frame:print(x, y, " ")
      end
    elseif tc ~= nil and bc == nil then
      x = frame:print(x, y, cached_style(tc, bg_fallback, false, false)("▀"))
    elseif tc == nil and bc ~= nil then
      x = frame:print(x, y, cached_style(bc, bg_fallback, false, false)("▄"))
    elseif tc == bc then
      x = frame:print(x, y, cached_style(tc, bg_fallback, false, false)("█"))
    else
      x = frame:print(x, y, cached_style(tc, bc, false, false)("▀"))
    end
  end
  return x
end

local function state_mark(state, anim_frame, unread, is_sel)
  local bg = row_bg(is_sel)
  if state == "working" then
    if anim_frame == 1 then
      return cached_style(WORKING_SPARK_FG, bg, true, false)("•")
    end
    return cached_style(WORKING_FG, bg, true, false)("●")
  elseif state == "blocked" then
    local fg = (anim_frame == 1) and BLOCKED_FG or BLOCKED_ALERT_FG
    return cached_style(fg, bg, true, false)("!")
  elseif state == "error" then
    return cached_style(ERROR_FG, bg, true, false)("✕")
  elseif state == "done" then
    if unread then
      return cached_style(UNREAD_COLOR, bg, true, false)("●")
    end
    return cached_style(DONE_FG, bg, true, false)("✓")
  elseif state == "idle" then
    return cached_style(MUTED_COLOR, bg, false, false)("z")
  end
  return cached_style(MUTED_COLOR, bg, false, false)("?")
end

local function draw_wide_bee(r1, r2, state, anim_frame, is_sel)
  local sprite_key = BEE_PALETTES[state] and state or "unknown"
  local frames = WIDE_SPRITES[sprite_key]
  local px = frames[(anim_frame % #frames) + 1]
  local palette = BEE_PALETTES[sprite_key]
  local bg = row_bg(is_sel)
  local x1 = draw_half_block_row(r1, 1, 1, px[1], px[2], palette, bg)
  local x2 = draw_half_block_row(r2, 1, 1, px[3], px[4], palette, bg)
  -- Col 6 holds the per-state glyph (aligned with body top for active, lower for idle/unknown).
  if sprite_key == "idle" or sprite_key == "unknown" then
    r1:print(x1, 1, bg and cached_style(nil, bg, false, false)(" ") or " ")
    r2:print(x2, 1, state_mark(sprite_key, anim_frame, false, is_sel))
  else
    r1:print(x1, 1, state_mark(sprite_key, anim_frame, false, is_sel))
    r2:print(x2, 1, bg and cached_style(nil, bg, false, false)(" ") or " ")
  end
end

local function draw_narrow_bee(r, state, anim_frame, unread, is_sel)
  local sprite_key = BEE_PALETTES[state] and state or "unknown"
  local frames = NARROW_SPRITES[sprite_key]
  local px = frames[(anim_frame % #frames) + 1]
  local palette = BEE_PALETTES[sprite_key]
  local bg = row_bg(is_sel)
  local x = draw_half_block_row(r, 1, 1, px[1], px[2], palette, bg)
  x = r:print(x, 1, state_mark(sprite_key, anim_frame, unread, is_sel))
  return x
end

local function one_line(s)
  if type(s) ~= "string" then return "" end
  local cleaned = s:gsub("[\r\n\t]+", " "):gsub("%s+", " ")
  cleaned = cleaned:gsub("^%s+", ""):gsub("%s+$", "")
  return cleaned
end

local function basename(path)
  if type(path) ~= "string" or path == "" then return "" end
  local stripped = path:gsub("/+$", "")
  if stripped == "" then return "/" end
  return stripped:match("([^/]+)$") or stripped
end

local function trunc(s, maxw)
  s = one_line(s)
  if not maxw or maxw <= 0 then return "" end
  if rex.text.width(s) <= maxw then return s end
  if maxw == 1 then return "…" end
  return rex.text.truncate(s, maxw, "…")
end

-- Parse RFC 3339 timestamps (UTC or numeric offset) to Unix epoch seconds.
local function parse_rfc3339(ts)
  if type(ts) ~= "string" then return nil end
  local y, mo, d, h, mi, sec, rest = ts:match("^(%d%d%d%d)-(%d%d)-(%d%d)[Tt](%d%d):(%d%d):(%d%d)(.*)$")
  if not y then return nil end
  local t = {
    year = tonumber(y), month = tonumber(mo), day = tonumber(d),
    hour = tonumber(h), min = tonumber(mi), sec = tonumber(sec),
    isdst = false,
  }
  local local_epoch = os.time(t)
  local utc_as_local = os.time(os.date("!*t", local_epoch))
  local tz_diff = local_epoch - utc_as_local
  local epoch = local_epoch + tz_diff
  local off_sign, off_h, off_m = (rest or ""):match("([+-])(%d%d):(%d%d)$")
  if off_sign then
    local offset = (tonumber(off_h) * 3600) + (tonumber(off_m) * 60)
    if off_sign == "+" then epoch = epoch - offset else epoch = epoch + offset end
  end
  return epoch
end

local function format_age(now_sec, ts_sec)
  if not ts_sec then return "" end
  local diff = math.max(0, math.floor(now_sec - ts_sec))
  if diff < 60 then return tostring(diff) .. "s" end
  if diff < 3600 then return tostring(math.floor(diff / 60)) .. "m" end
  if diff < 86400 then return tostring(math.floor(diff / 3600)) .. "h" end
  return tostring(math.floor(diff / 86400)) .. "d"
end

-- Match a single process record against the 6 supported CLIs.
local function match_proc(proc)
  if type(proc) ~= "table" then return nil end
  local name = (proc.name or ""):lower()
  local argv0 = (proc.argv0 or ""):gsub("^%-", "")
  local argv0_token = (argv0:match("^(%S+)") or ""):lower()
  local argv0_base = basename(argv0_token)
  local invoked = (proc.invoked_path or ""):lower()
  local invoked_base = basename(invoked)
  local path = (proc.path or ""):lower()
  local path_base = basename(path)
  local script = (proc.script or ""):lower()
  local script_base = basename(script)

  local function any_eq(target)
    return name == target or argv0_base == target or invoked_base == target
      or path_base == target or script_base == target
  end

  local function any_grok_ver(s)
    return s:match("^grok%-%d+%.%d+%.%d+") ~= nil
  end

  -- pi: standalone wrapper or node executing pi / pi-coding-agent bundle
  if any_eq("pi") then return "pi" end
  if name == "node" or name == "nodejs" or path_base == "node" then
    if script:find("pi%-coding%-agent") or script_base == "pi.js" then
      return "pi"
    end
  end

  -- agy / antigravity / antigravity-cli
  if any_eq("agy") or any_eq("antigravity") or any_eq("antigravity-cli") then return "agy" end
  if path:find("/antigravity%-cli/", 1, false) or invoked:find("/antigravity%-cli/", 1, false) then
    return "agy"
  end

  -- codex
  if any_eq("codex") then return "codex" end
  if (name == "node" or name == "nodejs" or path_base == "node")
    and script:find("@openai/codex", 1, true) then
    return "codex"
  end

  -- claude / claude-code
  if any_eq("claude") or any_eq("claude-code") then return "claude" end
  if (name == "node" or name == "nodejs" or path_base == "node")
    and script:find("claude%-code") then
    return "claude"
  end

  -- opencode
  if any_eq("opencode") then return "opencode" end
  if (name == "node" or name == "nodejs" or name == "bun" or path_base == "node" or path_base == "bun")
    and script:find("/opencode", 1, true) then
    return "opencode"
  end

  -- grok / grok-<ver>-* / grok-build-cli (and ~/.grok/bin/agent alias)
  if any_eq("grok") or any_eq("grok-build-cli")
    or any_grok_ver(name) or any_grok_ver(argv0_base)
    or any_grok_ver(invoked_base) or any_grok_ver(path_base)
    or any_grok_ver(script_base) then
    return "grok"
  end
  if invoked:find("/%.grok/") or path:find("/%.grok/") or script:find("/%.grok/") then
    return "grok"
  end

  return nil
end

-- Walk foreground -> ancestors -> child so child subprocesses never cause dropouts.
local function identify_agent(proc_info)
  if type(proc_info) ~= "table" then return nil, nil, {} end
  local pids = {}
  local candidates = {}
  local function add(p)
    if type(p) == "table" then
      candidates[#candidates + 1] = p
      if p.pid then pids[p.pid] = true end
    end
  end
  add(proc_info.foreground)
  for _, anc in ipairs(proc_info.ancestors or {}) do add(anc) end
  add(proc_info.child)

  for _, proc in ipairs(candidates) do
    local agent = match_proc(proc)
    if agent then return agent, proc, pids end
  end
  return nil, nil, pids
end

-- L1: OSC 7501 program_status records (only called after process-tree match).
local function parse_l1_status(sid, bid, tree_pids)
  local res = rex.call("block.method", {
    session_id = sid,
    block_id = bid,
    method = "program_status",
  })
  local records = res and res.records
  if type(records) ~= "table" or #records == 0 then return nil end

  local best, best_rank, best_ts = nil, 99, -1
  for _, rec in ipairs(records) do
    if type(rec) == "table" then
      local owner_ok = true
      if rec.owner and rec.owner.pid and next(tree_pids) ~= nil then
        owner_ok = (tree_pids[rec.owner.pid] == true)
      end
      if owner_ok then
        local st = VALID_STATES[rec.state] and rec.state or "idle"
        local r = RANK[st] or 6
        local ts = parse_rfc3339(rec.updated_at) or 0
        if r < best_rank or (r == best_rank and ts > best_ts) then
          best, best_rank, best_ts = rec, r, ts
        end
      end
    end
  end
  if not best then return nil end
  local state = VALID_STATES[best.state] and best.state or "idle"
  local kind = (state == "blocked" and VALID_KINDS[best.kind]) and best.kind or nil
  local msg = one_line(best.msg)
  if msg == "" then msg = one_line(best.title) end
  return {
    state = state,
    kind = kind,
    msg = msg,
    source = "L1",
    updated_at = best.updated_at,
    updated_at_sec = parse_rfc3339(best.updated_at),
  }
end

-- L3: conservative screen-tail fallback ONLY when L1 records are empty.
local function parse_l3_fallback(sid, bid)
  local res = rex.call("block.method", {
    session_id = sid,
    block_id = bid,
    method = "format",
    args = { format = "text", trim = true, max_bytes = FORMAT_MAX_BYTES },
  })
  local content = res and res.content
  if type(content) ~= "string" or content == "" then
    return { state = "unknown", msg = "", source = "L3" }
  end
  local lines = {}
  for line in (content .. "\n"):gmatch("([^\r\n]*)\r?\n") do
    local cleaned = one_line(line)
    if cleaned ~= "" then lines[#lines + 1] = cleaned end
  end
  local start_i = math.max(1, #lines - 14)
  for i = #lines, start_i, -1 do
    local line = lines[i]
    local low = line:lower()
    if low:find("trust this folder", 1, true)
      or low:find("permission required", 1, true)
      or low:find("allow this", 1, true)
      or low:find("allow once", 1, true)
      or low:find("allow always", 1, true)
      or low:find("do you want to allow", 1, true)
      or low:find("do you want to proceed", 1, true)
      or low:find("do you want to run", 1, true)
      or low:find("do you want to continue", 1, true)
      or low:find("approve?", 1, true) then
      return { state = "blocked", kind = "permission", msg = line, source = "L3" }
    end
    if low:find("[y/n]", 1, true) or low:find("(y/n)", 1, true) then
      return { state = "blocked", kind = "question", msg = line, source = "L3" }
    end
    if low:find("rate limit", 1, true)
      or low:find("authentication failed", 1, true)
      or low:find("unauthorized", 1, true)
      or low:match("^error:")
      or low:match("^fatal:")
      or low:match("^panic:") then
      return { state = "error", msg = line, source = "L3" }
    end
    if low:find("thinking...", 1, true)
      or low:find("working...", 1, true)
      or low:find("running...", 1, true)
      or low:find("generating...", 1, true)
      or low:find("streaming...", 1, true)
      or line:match("^[⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏⣾⣽⣻⢿⡿⣟⣯⣷]") then
      return { state = "working", msg = line, source = "L3" }
    end
  end
  return { state = "unknown", msg = "", source = "L3" }
end

local function list_window_blocks(window)
  local out = {}
  for _, layer in ipairs(window.layers or {}) do
    for _, blk in ipairs(layer.blocks or {}) do
      out[#out + 1] = blk
    end
  end
  return out
end

local function sort_items(items)
  table.sort(items, function(a, b)
    local ra, rb = RANK[a.state] or 6, RANK[b.state] or 6
    if ra ~= rb then return ra < rb end
    local ta, tb = a.updated_at_sec or 0, b.updated_at_sec or 0
    if ta ~= tb then return ta > tb end
    return a.block_id < b.block_id
  end)
end

local function count_items(items)
  local counts = { total = #items, needs_action = 0, blocked = 0, error = 0, working = 0, done = 0, idle = 0, unknown = 0, unread = 0 }
  for _, it in ipairs(items) do
    counts[it.state] = (counts[it.state] or 0) + 1
    if it.state == "blocked" or it.state == "error" then counts.needs_action = counts.needs_action + 1 end
    if it.unread then counts.unread = counts.unread + 1 end
  end
  return counts
end

local function has_animating(items)
  for _, it in ipairs(items) do
    if it.state == "working" or it.state == "blocked" then return true end
  end
  return false
end

-- Per-block-instance state (one singleton Agents panel per session).
local instances = {}
local last_closed_stats = {}

local function get_or_init_instance(b)
  local inst = instances[b.id]
  if inst then
    inst.block = b
    return inst
  end
  local sid = (type(b.options) == "table" and b.options.session_id) or nil
  inst = {
    block = b,
    block_id = b.id,
    session_id = sid,
    width = 80,
    height = 24,
    mode = "wide",
    detail_open = false,
    selected_id = nil,
    notice = nil,
    items = {},
    counts = count_items({}),
    tracked = {},
    retained_errors = {},
    retained_order = {},
    dismissed_done = {},
    last_refresh_ok = false,
    init_scheduled = false,
    dirty = false,
    debounce_armed = false,
    debounce_timer = nil,
    fallback_timer = nil,
    anim_timer = nil,
    anim_frame = 0,
    closed = false,
    stats = { redraws = 0, events = 0, ticks = 0, closed = 0 },
  }
  instances[b.id] = inst
  return inst
end

local function cancel_timer(t)
  if t then pcall(function() t:cancel() end) end
end

local function sync_anim_timer(inst)
  if inst.closed or not has_animating(inst.items) then
    if inst.anim_timer then
      cancel_timer(inst.anim_timer)
      inst.anim_timer = nil
    end
    inst.anim_frame = 0
    return
  end
  if inst.anim_timer then return end
  inst.anim_timer = inst.block:every(ANIM_SEC, function()
    if inst.closed or not has_animating(inst.items) then
      if inst.anim_timer then
        cancel_timer(inst.anim_timer)
        inst.anim_timer = nil
      end
      inst.anim_frame = 0
      return
    end
    inst.anim_frame = (inst.anim_frame + 1) % 2
    inst.block:redraw()
  end)
end

local function add_retained_error(inst, entry)
  local bid = entry.block_id
  -- Replace existing entry for same block_id, then push to end for LRU ordering.
  if inst.retained_errors[bid] then
    for i = #inst.retained_order, 1, -1 do
      if inst.retained_order[i] == bid then table.remove(inst.retained_order, i) end
    end
  end
  inst.retained_errors[bid] = entry
  inst.retained_order[#inst.retained_order + 1] = bid
  while #inst.retained_order > MAX_EXITED_ERRORS do
    local oldest = table.remove(inst.retained_order, 1)
    inst.retained_errors[oldest] = nil
  end
end

local function remove_retained_error(inst, bid)
  if not inst.retained_errors[bid] then return false end
  inst.retained_errors[bid] = nil
  for i = #inst.retained_order, 1, -1 do
    if inst.retained_order[i] == bid then table.remove(inst.retained_order, i) end
  end
  return true
end

local function sync_selection(inst)
  if #inst.items == 0 then
    inst.selected_id = nil
    return 0
  end
  if inst.selected_id then
    for i, it in ipairs(inst.items) do
      if it.block_id == inst.selected_id then return i end
    end
  end
  inst.selected_id = inst.items[1].block_id
  return 1
end

local function resolve_session_id(inst)
  if inst.session_id and inst.session_id ~= "" then return inst.session_id end
  if type(inst.block.options) == "table" and inst.block.options.session_id then
    inst.session_id = inst.block.options.session_id
    return inst.session_id
  end
  local listed = rex.call("session.list")
  for _, s in ipairs((listed and listed.sessions) or {}) do
    local view = rex.session.view{ session_id = s.session_id }
    for _, w in ipairs((view and view.windows) or {}) do
      for _, blk in ipairs(list_window_blocks(w)) do
        if blk.block_id == inst.block_id then
          inst.session_id = s.session_id
          return inst.session_id
        end
      end
    end
  end
  return nil
end

local function refresh_instance(inst)
  if inst.closed then return end
  local sid = resolve_session_id(inst)
  if not sid then
    inst.items = {}
    inst.counts = count_items(inst.items)
    inst.notice = "Session unavailable"
    sync_anim_timer(inst)
    return
  end

  local view, verr = rex.session.view{ session_id = sid }
  if not view then
    inst.items = {}
    inst.counts = count_items(inst.items)
    inst.notice = "Session gone: " .. tostring(verr)
    sync_anim_timer(inst)
    return
  end

  local now_sec = os.time()
  local live_items = {}
  local seen_agents = {}
  local seen_blocks = {}
  local exit_by_block = {}

  for _, w in ipairs(view.windows or {}) do
    local tab_label = w.label or w.window_id
    for _, blk in ipairs(list_window_blocks(w)) do
      local bid = blk.block_id
      if bid ~= inst.block_id and blk.creator_name == TERMINAL then
        seen_blocks[bid] = true
        local proc_info = rex.call("block.method", {
          session_id = sid,
          block_id = bid,
          method = "process",
        })
        if proc_info and proc_info.last_exit then
          exit_by_block[bid] = proc_info.last_exit
        end
        local agent, matched_proc, tree_pids = identify_agent(proc_info)
        if agent then
          seen_agents[bid] = true
          remove_retained_error(inst, bid)
          local sig = parse_l1_status(sid, bid, tree_pids)
          if not sig then
            sig = parse_l3_fallback(sid, bid)
          end
          local prev = inst.tracked[bid]
          local fg = proc_info and proc_info.foreground
          local cwd = (fg and fg.cwd) or (matched_proc and matched_proc.cwd) or ""
          local pid = (matched_proc and matched_proc.pid) or (fg and fg.pid)
          local updated_at_sec = sig.updated_at_sec
          if not updated_at_sec then
            if prev and prev.state == sig.state and prev.msg == sig.msg and prev.updated_at_sec then
              updated_at_sec = prev.updated_at_sec
            else
              updated_at_sec = now_sec
            end
          end

          -- 3A: done stays visible with unread badge until jumped to or dismissed.
          local unread = false
          local done_key = nil
          if sig.state == "done" then
            done_key = (sig.updated_at or tostring(updated_at_sec)) .. ":" .. (sig.msg or "")
            if inst.dismissed_done[bid] == done_key then
              unread = false
            elseif prev and prev.state == "done" and prev.done_key == done_key then
              unread = prev.unread == true
            else
              unread = true
            end
          else
            inst.dismissed_done[bid] = nil
          end

          local item = {
            block_id = bid,
            session_id = sid,
            window_id = w.window_id,
            window_label = tab_label,
            agent = agent,
            state = sig.state,
            kind = sig.kind,
            msg = sig.msg or "",
            source = sig.source,
            cwd = cwd,
            cwd_base = basename(cwd),
            pid = pid,
            updated_at = sig.updated_at,
            updated_at_sec = updated_at_sec,
            unread = unread,
            done_key = done_key,
            exited = false,
          }
          inst.tracked[bid] = item
          live_items[#live_items + 1] = item
        end
      end
    end
  end

  -- Reconcile tracked agents that exited or returned to a shell.
  for bid, prev in pairs(inst.tracked) do
    if not seen_agents[bid] then
      local last_exit = exit_by_block[bid]
      local exit_code = last_exit and last_exit.exit_code or nil
      local is_error_exit = (prev.state == "error") or (exit_code ~= nil and exit_code ~= 0)
      if is_error_exit then
        local err_msg = prev.msg
        if exit_code and exit_code ~= 0 then
          err_msg = (last_exit and last_exit.error and one_line(last_exit.error))
            or ("Exited with code " .. tostring(exit_code))
        elseif err_msg == "" then
          err_msg = "Agent exited in error state"
        end
        add_retained_error(inst, {
          block_id = bid,
          session_id = sid,
          window_id = prev.window_id,
          window_label = prev.window_label,
          agent = prev.agent,
          state = "error",
          kind = nil,
          msg = err_msg,
          source = prev.source or "L1",
          cwd = prev.cwd or "",
          cwd_base = prev.cwd_base or "",
          pid = prev.pid,
          updated_at = prev.updated_at,
          updated_at_sec = now_sec,
          unread = false,
          exited = true,
          exit_code = exit_code,
          pane_alive = (seen_blocks[bid] == true),
        })
      end
      inst.tracked[bid] = nil
      inst.dismissed_done[bid] = nil
    end
  end

  for _, err_item in pairs(inst.retained_errors) do
    err_item.pane_alive = (seen_blocks[err_item.block_id] == true)
    live_items[#live_items + 1] = err_item
  end

  sort_items(live_items)
  inst.items = live_items
  inst.counts = count_items(live_items)
  inst.last_refresh_ok = true
  sync_selection(inst)
  sync_anim_timer(inst)
end

local function make_snapshot(inst)
  local public_items = {}
  local now_sec = os.time()
  for _, it in ipairs(inst.items) do
    public_items[#public_items + 1] = {
      block_id = it.block_id,
      session_id = it.session_id,
      window_id = it.window_id,
      window_label = it.window_label,
      agent = it.agent,
      state = it.state,
      kind = it.kind,
      msg = it.msg,
      source = it.source,
      cwd = it.cwd,
      cwd_base = it.cwd_base,
      pid = it.pid,
      updated_at = it.updated_at,
      age = format_age(now_sec, it.updated_at_sec),
      unread = it.unread == true,
      exited = it.exited == true,
      exit_code = it.exit_code,
    }
  end
  return {
    session_id = inst.session_id,
    width = inst.width,
    height = inst.height,
    mode = inst.mode,
    detail_open = inst.detail_open,
    selected_id = inst.selected_id,
    anim_frame = inst.anim_frame,
    animating = (inst.anim_timer ~= nil),
    counts = inst.counts,
    items = rex.json.array(public_items),
    stats = {
      redraws = inst.stats.redraws,
      events = inst.stats.events,
      ticks = inst.stats.ticks,
      closed = inst.stats.closed,
    },
  }
end

local function schedule_refresh(inst)
  if inst.closed then return end
  inst.dirty = true
  if inst.debounce_armed then return end
  inst.debounce_armed = true
  inst.debounce_timer = inst.block:after(DEBOUNCE_SEC, function()
    inst.debounce_armed = false
    inst.debounce_timer = nil
    if inst.closed then return end
    if inst.dirty then
      inst.dirty = false
      refresh_instance(inst)
      inst.block:redraw()
    end
  end)
end

local function ensure_timers(inst)
  if inst.fallback_timer or inst.closed then return end
  inst.fallback_timer = inst.block:every(FALLBACK_SEC, function()
    if inst.closed then return end
    inst.stats.ticks = inst.stats.ticks + 1
    refresh_instance(inst)
    inst.block:redraw()
  end)
end

local function move_selection(inst, delta)
  if #inst.items == 0 then return end
  local cur = sync_selection(inst)
  local next_i = math.max(1, math.min(#inst.items, cur + delta))
  inst.selected_id = inst.items[next_i].block_id
  inst.notice = nil
  inst.block:redraw()
end

local function dismiss_item(inst, bid)
  local target_id = bid or inst.selected_id
  if not target_id then return { ok = false, reason = "no_selection" } end
  if remove_retained_error(inst, target_id) then
    refresh_instance(inst)
    inst.notice = nil
    inst.block:redraw()
    return { ok = true }
  end
  local item = inst.tracked[target_id]
  if item and item.state == "done" and item.unread then
    item.unread = false
    if item.done_key then inst.dismissed_done[target_id] = item.done_key end
    inst.counts = count_items(inst.items)
    inst.notice = nil
    inst.block:redraw()
    return { ok = true }
  end
  return { ok = false, reason = "not_dismissible" }
end

local function jump_to_item(inst, bid)
  local target_id = bid or inst.selected_id
  if not target_id then return { ok = false, reason = "no_selection" } end
  local sid = resolve_session_id(inst)
  if not sid then return { ok = false, reason = "session_gone" } end

  local view, verr = rex.session.view{ session_id = sid }
  if not view then
    inst.notice = "Session unavailable"
    inst.block:redraw()
    return { ok = false, reason = "session_gone: " .. tostring(verr) }
  end

  local target_window = nil
  for _, w in ipairs(view.windows or {}) do
    for _, blk in ipairs(list_window_blocks(w)) do
      if blk.block_id == target_id then
        target_window = w.window_id
        break
      end
    end
    if target_window then break end
  end

  if not target_window then
    inst.notice = "Pane closed"
    refresh_instance(inst)
    inst.block:redraw()
    return { ok = false, reason = "pane_closed" }
  end

  -- Clear unread mark for completed agent before focusing target.
  local live_item = inst.tracked[target_id]
  if live_item and live_item.state == "done" and live_item.unread then
    live_item.unread = false
    if live_item.done_key then inst.dismissed_done[target_id] = live_item.done_key end
    inst.counts = count_items(inst.items)
  end

  -- Rex block plugins cannot call rex.client.perform directly; focus_block activates both window and pane on the server.
  local focused, ferr = rex.session.focus_block{ session_id = sid, block_id = target_id }
  if not focused then
    inst.notice = "Focus failed"
    inst.block:redraw()
    return { ok = false, reason = "focus_failed: " .. tostring(ferr) }
  end

  inst.notice = nil
  inst.block:redraw()
  return { ok = true, window_id = target_window, block_id = target_id }
end

local function render_header(inst, hdr, w)
  hdr:fill(bar_bg)
  local c = inst.counts
  local left
  if w < 60 then
    left = string.format("Agents · %d! %d● %d○", c.needs_action, c.working, c.idle)
    hdr:print(1, 1, bar_bold(trunc(left, w)))
    return
  end
  local parts = {
    string.format("%d needs action", c.needs_action),
    string.format("%d working", c.working),
  }
  if c.done > 0 then parts[#parts + 1] = string.format("%d done", c.done) end
  parts[#parts + 1] = string.format("%d idle", c.idle)
  local summary = table.concat(parts, " · ")
  local right = inst.notice and trunc(inst.notice, math.floor(w / 3)) or ""
  local max_left = w - (right ~= "" and (rex.text.width(right) + 2) or 0)
  local full = "Agents  ·  " .. summary
  if rex.text.width(full) > max_left then
    hdr:print(1, 1, bar_bold(trunc(full, max_left)))
  else
    hdr:print(1, 1, bar_bold("Agents"), bar_dim("  ·  "), bar_muted(summary))
  end
  if right ~= "" then
    hdr:print(math.max(1, w - rex.text.width(right) + 1), 1, err_notice_style(right))
  end
end

local function render_detail_drawer(inst, drawer, item)
  local w, h = drawer.width, drawer.height
  if h <= 0 or w <= 0 then return end
  drawer:fill(drawer_bg)
  local sep = string.rep("─", w)
  drawer:print(1, 1, cached_style(MUTED_COLOR, DRAWER_BG_COLOR, false, false)(sep))
  if h == 1 then return end
  if not item then
    drawer:print(2, 2, cached_style(MUTED_COLOR, DRAWER_BG_COLOR, false, false)("No agent selected"))
    return
  end
  local line = 2
  local state_lbl = item.state .. (item.exited and (" (exit " .. tostring(item.exit_code or "?") .. ")") or "")
  if item.kind then state_lbl = state_lbl .. " · " .. item.kind end
  local meta1 = string.format("%s  [%s]  %s  pid:%s  %s",
    item.agent, state_lbl, item.window_label or "", tostring(item.pid or "-"), item.source or "?")
  drawer:print(2, line, cached_style(nil, DRAWER_BG_COLOR, true, false)(trunc(meta1, math.max(1, w - 2))))
  line = line + 1
  if line <= h then
    local meta2 = string.format("cwd: %s  ·  %s", item.cwd ~= "" and item.cwd or "-", item.block_id)
    drawer:print(2, line, cached_style(MUTED_COLOR, DRAWER_BG_COLOR, false, false)(trunc(meta2, math.max(1, w - 2))))
    line = line + 1
  end
  if line <= h then
    local body_msg = item.msg ~= "" and item.msg or "(no status message)"
    local wrapped = rex.text.wrap(body_msg, math.max(1, w - 3))
    local d_txt = cached_style(nil, DRAWER_BG_COLOR, false, false)
    if type(wrapped) == "table" then
      for _, wl in ipairs(wrapped) do
        if line > h then break end
        drawer:print(2, line, d_txt(wl))
        line = line + 1
      end
    elseif type(wrapped) == "string" then
      for wl in (wrapped .. "\n"):gmatch("([^\r\n]*)\r?\n") do
        if line > h then break end
        drawer:print(2, line, d_txt(wl))
        line = line + 1
      end
    end
  end
end

local function compute_top_idx(sel_idx, visible, total)
  if total <= visible then return 1 end
  local top_idx = 1
  if sel_idx > visible then
    top_idx = sel_idx - visible + 1
  end
  return math.max(1, math.min(top_idx, total - visible + 1))
end

local function render_narrow_rows(inst, body, sel_idx, now_sec)
  local w, h = body.width, body.height
  if h <= 0 or w <= 0 then return end
  local visible = math.max(1, h)
  local top_idx = compute_top_idx(sel_idx, visible, #inst.items)
  local y = 1
  for i = top_idx, #inst.items do
    if y > h then break end
    local it = inst.items[i]
    local is_sel = (i == sel_idx)
    local bg = row_bg(is_sel)
    local r = body:row(y)
    if is_sel then r:fill(sel_bg) end
    local sprite_state = it.exited and "error" or it.state
    local col = draw_narrow_bee(r, sprite_state, inst.anim_frame, it.unread, is_sel)
    local age = format_age(now_sec, it.updated_at_sec)
    local age_w = rex.text.width(age)
    local right_x = math.max(col + 2, w - age_w + 1)

    local s_plain = cached_style(nil, bg, false, false)
    local s_dim = cached_style(nil, bg, false, true)
    local s_muted = cached_style(MUTED_COLOR, bg, false, false)
    local s_bold = cached_style(nil, bg, true, false)

    local agent_w = (w < 42) and 5 or 7
    local tab_w = (w < 42) and 7 or 9
    col = r:print(col, 1, s_plain(" "))
    if col < right_x then
      col = r:print(col, 1, s_bold(trunc(it.agent, math.min(agent_w, right_x - col))))
    end
    if it.window_label and it.window_label ~= "" and col + 2 < right_x then
      col = r:print(col, 1, s_plain(" "), s_dim(trunc(it.window_label, math.min(tab_w, right_x - col - 1))))
    end
    local avail = right_x - col - 2
    if avail > 1 then
      local summary = it.msg ~= "" and it.msg or (it.kind or it.state)
      if it.exited then summary = "exit: " .. summary end
      r:print(col, 1, s_plain(" "), s_dim(trunc(summary, avail)))
    end
    if age ~= "" and right_x <= w then
      r:print(right_x, 1, s_muted(age))
    end
    y = y + 1
  end
end

local function render_wide_rows(inst, body, sel_idx, now_sec)
  local w, h = body.width, body.height
  if h < 2 or w <= 0 then return end
  local rows_per = 2
  local visible = math.max(1, math.floor(h / rows_per))
  local top_idx = compute_top_idx(sel_idx, visible, #inst.items)
  local y = 1
  for i = top_idx, #inst.items do
    if y + 1 > h then break end
    local it = inst.items[i]
    local is_sel = (i == sel_idx)
    local bg = row_bg(is_sel)
    local r1 = body:row(y)
    local r2 = body:row(y + 1)
    if is_sel then
      r1:fill(sel_bg)
      r2:fill(sel_bg)
    end

    local sprite_state = it.exited and "error" or it.state
    draw_wide_bee(r1, r2, sprite_state, inst.anim_frame, is_sel)

    local s_state = cached_style(STATE_FG[sprite_state] or MUTED_COLOR, bg, true, false)
    local s_bold = cached_style(nil, bg, true, false)
    local s_plain = cached_style(nil, bg, false, false)
    local s_dim = cached_style(nil, bg, false, true)
    local s_muted = cached_style(MUTED_COLOR, bg, false, false)
    local s_unread = cached_style(UNREAD_COLOR, bg, true, false)

    local age = format_age(now_sec, it.updated_at_sec)
    local badge = it.exited and "exited" or it.state
    local right_x = math.max(8, w - rex.text.width(age) + 1)
    local col = 8
    col = r1:print(col, 1, s_state(badge), s_plain("  "), s_bold(it.agent))
    if it.window_label and it.window_label ~= "" and col + 3 < right_x then
      col = r1:print(col, 1, s_dim("  "), s_plain(trunc(it.window_label, math.max(1, right_x - col - 4))))
    end
    if it.kind and col + rex.text.width(it.kind) + 4 < right_x then
      col = r1:print(col, 1, s_plain("  "), pill_style(" " .. it.kind .. " "))
    end
    if it.unread and col + 3 < right_x then
      r1:print(col, 1, s_plain(" "), s_unread("●"))
    end
    r1:print(right_x, 1, s_muted(age))

    local tag_cwd = it.cwd_base ~= "" and it.cwd_base or "-"
    local tag_tab = it.window_label or ""
    local tag = tag_cwd .. (tag_tab ~= "" and (" · " .. tag_tab) or "") .. " · " .. (it.source or "?")
    local max_tag = math.min(rex.text.width(tag), math.max(10, math.floor(w * 0.42)))
    local tag_s = trunc(tag, max_tag)
    local tag_x = math.max(9, w - rex.text.width(tag_s) + 1)
    local sum_max = math.max(1, tag_x - 9)
    local summary = it.msg ~= "" and it.msg or (it.exited and "Exited with error" or it.state)
    r2:print(8, 1, s_dim(trunc(summary, sum_max)))
    r2:print(tag_x, 1, s_muted(tag_s))

    y = y + rows_per
  end
end

local function render_footer(inst, ftr, w)
  ftr:fill(bar_bg)
  if w < 60 then
    ftr:hints{
      { key = "j/k", label = "nav" },
      { key = "↵", label = "go" },
      { key = "d", label = "info" },
      { key = "x", label = "clr" },
      { key = "q", label = "quit" },
    }
  else
    ftr:hints{
      { key = "j/k", label = "move" },
      { key = "↵", label = "jump" },
      { key = "d", label = inst.detail_open and "hide detail" or "detail" },
      { key = "x", label = "dismiss" },
      { key = "r", label = "refresh" },
      { key = "q", label = "close" },
    }
  end
end

-- Subscribe once globally to Rex invalidation events.
local WATCHED_EVENTS = {
  "terminal.program_status_changed",
  "terminal.program_status_removed",
  "terminal.process_changed",
  "terminal.child_exited",
  "terminal.pwd_changed",
  "terminal.bell",
  "terminal.title_changed",
  "block_created",
  "block_closed",
  "window_created",
  "window_closed",
}

for _, ev_name in ipairs(WATCHED_EVENTS) do
  rex.on(ev_name, function(payload)
    for _, inst in pairs(instances) do
      if not inst.closed then
        if not payload or not payload.session_id or payload.session_id == inst.session_id then
          inst.stats.events = inst.stats.events + 1
          schedule_refresh(inst)
        end
      end
    end
  end)
end

local bt = rex.block_type{
  name = FLAVOR,
  title = "Agents",
  description = "Live status of coding agents across the current Rex session",
  draw = function(b, ui)
    local inst = get_or_init_instance(b)
    inst.width = ui.width
    inst.height = ui.height
    inst.mode = (ui.width < 60) and "narrow" or "wide"
    inst.stats.redraws = inst.stats.redraws + 1
    ensure_timers(inst)
    if not inst.last_refresh_ok and not inst.init_scheduled then
      inst.init_scheduled = true
      b:after(0, function()
        if inst.closed then return end
        refresh_instance(inst)
        inst.block:redraw()
      end)
    end

    local hdr, rest = ui:cut_top(1)
    local body, ftr = rest:cut_bottom(1)
    local sel_idx = sync_selection(inst)
    local sel_item = (sel_idx > 0) and inst.items[sel_idx] or nil

    local drawer = nil
    if inst.detail_open and body.height >= 5 then
      body, drawer = body:cut_bottom(math.min(6, math.floor(body.height / 2)))
    end

    render_header(inst, hdr, ui.width)

    if #inst.items == 0 then
      local msg_y = math.max(1, math.min(body.height, 2))
      if body.height >= 2 and body.width >= 16 then
        local r1 = body:row(msg_y)
        local r2 = body:row(math.min(body.height, msg_y + 1))
        draw_wide_bee(r1, r2, "idle", 0, false)
        r1:print(8, 1, muted(trunc("No running agents in this session", math.max(1, body.width - 8))))
        if msg_y + 1 <= body.height then
          r2:print(8, 1, dim(trunc("Supported: pi, agy, codex, claude, opencode, grok", math.max(1, body.width - 8))))
        end
      else
        body:print(2, msg_y, muted(trunc("No running agents in this session", math.max(1, body.width - 2))))
      end
    elseif inst.mode == "narrow" then
      render_narrow_rows(inst, body, sel_idx, os.time())
    else
      render_wide_rows(inst, body, sel_idx, os.time())
    end

    if drawer then
      render_detail_drawer(inst, drawer, sel_item)
    end
    render_footer(inst, ftr, ui.width)
  end,
  close = function(b)
    local inst = instances[b.id]
    if not inst then return end
    inst.closed = true
    inst.stats.closed = inst.stats.closed + 1
    cancel_timer(inst.debounce_timer)
    cancel_timer(inst.fallback_timer)
    cancel_timer(inst.anim_timer)
    inst.debounce_timer = nil
    inst.fallback_timer = nil
    inst.anim_timer = nil
    inst.debounce_armed = false
    last_closed_stats[b.id] = inst.stats
    instances[b.id] = nil
  end,
}

bt.on.resize = function(b, ev)
  local inst = get_or_init_instance(b)
  if type(ev) == "table" then
    if ev.width then inst.width = ev.width end
    if ev.height then inst.height = ev.height end
    inst.mode = (inst.width < 60) and "narrow" or "wide"
  end
  b:redraw()
end

bt.keys["j"] = function(b) move_selection(get_or_init_instance(b), 1) end
bt.keys["down"] = function(b) move_selection(get_or_init_instance(b), 1) end
bt.keys["k"] = function(b) move_selection(get_or_init_instance(b), -1) end
bt.keys["up"] = function(b) move_selection(get_or_init_instance(b), -1) end
bt.keys["enter"] = function(b) jump_to_item(get_or_init_instance(b)) end
bt.keys["d"] = function(b)
  local inst = get_or_init_instance(b)
  inst.detail_open = not inst.detail_open
  b:redraw()
end
bt.keys["x"] = function(b) dismiss_item(get_or_init_instance(b)) end
bt.keys["r"] = function(b)
  local inst = get_or_init_instance(b)
  inst.notice = nil
  refresh_instance(inst)
  b:redraw()
end
bt.keys["q"] = function(b) b:close() end

bt.methods["snapshot"] = {
  description = "Return the current Agents view snapshot and counters.",
  run = function(b)
    return make_snapshot(get_or_init_instance(b))
  end,
}

bt.methods["refresh"] = {
  description = "Refresh agent status synchronously, redraw, and return the snapshot.",
  run = function(b)
    local inst = get_or_init_instance(b)
    inst.notice = nil
    refresh_instance(inst)
    b:redraw()
    return make_snapshot(inst)
  end,
}

bt.methods["select"] = {
  description = "Select an agent row by block_id or 1-based index.",
  args = { block_id = "string?", index = "number?" },
  run = function(b, args)
    local inst = get_or_init_instance(b)
    if args.block_id and args.block_id ~= "" then
      for _, it in ipairs(inst.items) do
        if it.block_id == args.block_id then
          inst.selected_id = it.block_id
          b:redraw()
          return { ok = true, selected_id = inst.selected_id }
        end
      end
      return { ok = false, selected_id = inst.selected_id }
    end
    if args.index then
      local idx = math.floor(args.index)
      if idx >= 1 and idx <= #inst.items then
        inst.selected_id = inst.items[idx].block_id
        b:redraw()
        return { ok = true, selected_id = inst.selected_id }
      end
      return { ok = false, selected_id = inst.selected_id }
    end
    return { ok = false, selected_id = inst.selected_id }
  end,
}

bt.methods["toggle_detail"] = {
  description = "Toggle the bottom detail drawer.",
  run = function(b)
    local inst = get_or_init_instance(b)
    inst.detail_open = not inst.detail_open
    b:redraw()
    return { detail_open = inst.detail_open }
  end,
}

bt.methods["dismiss"] = {
  description = "Dismiss a completed unread row or exited error row.",
  args = { block_id = "string?" },
  run = function(b, args)
    return dismiss_item(get_or_init_instance(b), (args.block_id and args.block_id ~= "") and args.block_id or nil)
  end,
}

bt.methods["jump"] = {
  description = "Recheck live state, clear unread if done, and focus the target pane.",
  args = { block_id = "string?" },
  run = function(b, args)
    return jump_to_item(get_or_init_instance(b), (args.block_id and args.block_id ~= "") and args.block_id or nil)
  end,
}
