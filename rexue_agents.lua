-- Rexue Agents block plugin: live view of coding agents across a tab, session, or all Rex sessions.
local steps_mod = dofile(rex.fs.script_dir() .. "/rexue_agents_steps.lua")
local vt_mod = dofile(rex.fs.script_dir() .. "/rexue_agents_vt.lua")
local TERMINAL = "com.superlogical.terminal"
local FLAVOR = "rexue.agents.view"
local MAX_EXITED_ERRORS = 20
local MAX_CLOSED_STATS = 64
local MAX_SHARED_VIEW_CACHE = 64
local MAX_SHARED_PROC_CACHE = 256
local MAX_L3_CACHE = 256
local MAX_LIVE_STEP_PANES = 64
local DEBOUNCE_SEC = 0.1
local FALLBACK_SEC = 2.0
local LIVE_SAMPLE_SEC = 0.5
local VT_TICK_SEC = 0.05
local VT_INTERACT_POLL_SEC = 0.05
local VT_INTERACT_IDLE_SEC = 0.15
local VT_ACTIVE_POLL_SEC = 0.08
local VT_QUIET_POLL_SEC = 0.25
local VT_IDLE_POLL_SEC = 0.5
local VT_FORMAT_MAX_BYTES = 32768
local VT_BLOB_MAX_PAGES = 16
local VT_FOLLOWUP_SEC = 0.025
local L3_COOLDOWN_SEC = 1.5
local PROBE_CACHE_SEC = 0.15
local ANIM_SEC = 0.5
local DOUBLE_CLICK_SEC = 0.45
local FORMAT_MAX_BYTES = 4096
local LIVE_FORMAT_MAX_BYTES = 8192
local LIVE_BLOB_MAX_PAGES = 4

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

local SEL_BG_COLOR = { light = "#e2e8f0", dark = "#1f2937" }
local BAR_BG_COLOR = { light = "#f3f4f6", dark = "#111827" }
local MUTED_COLOR = { light = "#64748b", dark = "#94a3b8" }
local UNREAD_COLOR = { light = "#0284c7", dark = "#38bdf8" }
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
local muted = cached_style(MUTED_COLOR, nil, false, false)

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

-- Keep the same CLI colors in the roster and activity feed.
local AGENT_HUE = {
  agy = 46,
  claude = 28,
  codex = 150,
  pi = 196,
  opencode = 262,
  grok = 350,
}
local FALLBACK_HUES = { 12, 150, 262, 330, 196, 228, 96, 28, 290, 175, 350, 60 }

local function hash_name(s)
  local h = 7
  for i = 1, #s do
    h = (h * 31 + s:byte(i)) % 4294967296
  end
  return h
end

local function hue_for_agent(agent, state)
  if state == "error" then return 4 end
  if state == "unknown" then return 215 end
  local h = AGENT_HUE[agent]
  if h then return h end
  return FALLBACK_HUES[(hash_name(tostring(agent or "agent")) % #FALLBACK_HUES) + 1]
end

local function shift_hue(h, target, amt)
  local d = ((target - h + 540.0) % 360.0) - 180.0
  return h + d * amt
end

local function hsl_to_rgb(h, s, l)
  h = ((h % 360.0) + 360.0) % 360.0
  s = s / 100.0
  l = l / 100.0
  local a = s * math.min(l, 1.0 - l)
  local function f(n)
    local k = (n + h / 30.0) % 12.0
    return l - a * math.max(-1.0, math.min(k - 3.0, math.min(9.0 - k, 1.0)))
  end
  return {
    math.floor(f(0) * 255 + 0.5),
    math.floor(f(8) * 255 + 0.5),
    math.floor(f(4) * 255 + 0.5),
  }
end

local function rgb_hex(rgb)
  return string.format("#%02x%02x%02x", rgb[1], rgb[2], rgb[3])
end

-- In agy the queen occupies 12×6 terminal cells and each member occupies 6×3.
-- Rex's Lua frame accepts styled text. Draw at that size with single-cell blocks.
local QUEEN_WIDTH, QUEEN_ROWS = 12, 6
local BEE_WIDTH, CARD_ROWS, MIN_CARD_WIDTH = 6, 3, 28
local CARD_TEXT = 2 + BEE_WIDTH + 1
local ACCENT = { light = "#2563a8", dark = "#89baff" }
local RULE_COLOR = { light = "#c3cbd6", dark = "#465367" }
local accent = cached_style(ACCENT, nil, true, false)
local rule = cached_style(RULE_COLOR, nil, false, false)
local live = cached_style(WORKING_FG, nil, false, false)

local function hue_color(h, s, l)
  return rgb_hex(hsl_to_rgb(h, s, l))
end

local function agent_color(h, s, light, dark)
  return { light = hue_color(h, s, light), dark = hue_color(h, s, dark) }
end

-- One character represents one pixel. Two adjacent scanlines share a cell.
local QUEEN = {
  "............",
  ".....g......",
  "...g.g.g....",
  "...ccrcc.ee.",
  "..ohhhkeewe.",
  ".ohHHhkmkmo.",
  ".hhEhhkmkmso",
  ".hbmmmkmkmso",
  "..mmsmkmkso.",
  "...ssskkso..",
  "....oooo....",
  "............",
}
local QUEEN_COLORS = {
  g = "#ffe08a", c = "#e5a429", r = "#ed5875",
  h = "#ffdc67", H = "#fff0b4", m = "#f9bd3c", s = "#cf7730",
  k = "#483238", o = "#723d2a", E = "#191520", b = "#f38b84",
  w = { light = "#d9eeff", dark = "#dceaff" },
  e = { light = "#8ba4bf", dark = "#93accb" },
}

local queen_cells
local function ensure_queen_cells()
  if queen_cells then return queen_cells end
  queen_cells = {}
  for row = 1, QUEEN_ROWS do
    local upper, lower = QUEEN[2 * row - 1], QUEEN[2 * row]
    for col = 1, QUEEN_WIDTH do
      local a = QUEEN_COLORS[upper:sub(col, col)]
      local b = QUEEN_COLORS[lower:sub(col, col)]
      if a or b then
        local ch = a == b and "█" or (a and "▀" or "▄")
        queen_cells[#queen_cells + 1] = { col - 1, row - 1, cached_style(a or b, a and b or nil, false, false)(ch) }
      end
    end
  end
  return queen_cells
end

local function draw_queen(frame, x, y)
  local cells = ensure_queen_cells()
  for i = 1, #cells do
    local c = cells[i]
    frame:print(x + c[1], y + c[2], c[3])
  end
end

-- Quadrants keep the antennae, wing tips, eye and stinger distinct at six columns.
-- Each pose is built once. Only the top row changes between the two flight frames.
local bee_cache = {}
local function member_bee(agent, state, frame, selected)
  local flying = state == "working" or state == "blocked"
  local down = flying and frame == 1
  local key = table.concat({agent, state, down and "1" or "0", selected and "1" or "0"}, "|")
  if bee_cache[key] then return bee_cache[key] end

  local hue = hue_for_agent(agent, state)
  local quiet = state == "idle" or state == "unknown"
  local bg = selected and SEL_BG_COLOR or nil
  local body = agent_color(hue, quiet and 44 or 81, 54, 62)
  local hi = agent_color(shift_hue(hue, 55, 0.16), quiet and 52 or 90, 70, 76)
  local shadow = agent_color(hue, quiet and 36 or 72, 43, 48)
  local ink = agent_color(hue, 22, 17, 15)
  local tip = agent_color(hue, 46, 23, 54)
  local wing = { light = "#add5fa", dark = "#c9e4ff" }
  local edge = { light = "#7399c5", dark = "#879fbd" }
  local function cell(ch, fg, back)
    return cached_style(fg, back or bg, false, false)(ch)
  end
  local blank = cell(" ")
  local top = { blank, cell("▖", tip), cell("▖", tip), cell("▟", wing), cell("▜", edge), blank }
  if down then
    top[4], top[5], top[6] = cell("▄", wing), cell("▄", edge), cell("▖", edge)
  elseif not flying and state ~= "error" then
    top[4], top[5] = cell("▄", edge), cell("▄", wing)
  end
  local face = state == "idle" and "▄" or "▖"
  if state == "idle" then top[1] = cell("z", MUTED_COLOR) end
  local middle = {
    cell("▗", body), cell(face, ink, hi), cell("▘", hi, body),
    cell("█", ink, ink), cell("█", body, body), cell("▖", tip),
  }
  local bottom = { blank, cell("▀", shadow), cell("▀", shadow), cell("▀", ink), cell("▀", shadow), blank }
  if state == "error" then
    top = { blank, cell("▄", shadow), cell("▄", shadow), cell("▄", ink), cell("▄", shadow), blank }
    middle[1], middle[2], middle[3], middle[6] = cell("▝", body), cell("▘", ink, hi), cell("▖", hi, body), cell("▘", tip)
    bottom = { blank, cell("▘", tip), cell("▘", tip), cell("▜", wing), cell("▟", edge), blank }
  end
  local bee = { top, middle, bottom }
  bee_cache[key] = bee
  return bee
end

local function row_bg(is_sel)
  return is_sel and SEL_BG_COLOR or nil
end

local mark_cache = {}
local function state_mark(state, anim_frame, unread, is_sel)
  local key = (state or "unknown") .. (anim_frame == 1 and "1" or "0") .. (unread and "u" or "_") .. (is_sel and "s" or "_")
  local cached = mark_cache[key]
  if cached then return cached end
  local bg = row_bg(is_sel)
  local out
  if state == "working" then
    if anim_frame == 1 then
      out = cached_style(WORKING_SPARK_FG, bg, true, false)("•")
    else
      out = cached_style(WORKING_FG, bg, true, false)("●")
    end
  elseif state == "blocked" then
    local fg = (anim_frame == 1) and BLOCKED_FG or BLOCKED_ALERT_FG
    out = cached_style(fg, bg, true, false)("!")
  elseif state == "error" then
    out = cached_style(ERROR_FG, bg, true, false)("✕")
  elseif state == "done" then
    if unread then
      out = cached_style(UNREAD_COLOR, bg, true, false)("●")
    else
      out = cached_style(DONE_FG, bg, true, false)("✓")
    end
  elseif state == "idle" then
    out = cached_style(MUTED_COLOR, bg, false, false)("○")
  else
    out = cached_style(MUTED_COLOR, bg, false, false)("?")
  end
  mark_cache[key] = out
  return out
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
local cached_tz_diff = nil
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
  if cached_tz_diff == nil then
    local utc_as_local = os.time(os.date("!*t", local_epoch))
    cached_tz_diff = local_epoch - utc_as_local
  end
  local epoch = local_epoch + cached_tz_diff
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

local GENERIC_L1_MSGS = {
  running = true,
  working = true,
  finished = true,
  done = true,
  waiting = true,
  failed = true,
}

local function format_l1_message(title, msg)
  local t = one_line(title)
  local m = one_line(msg)
  if m == "" then return t, t ~= "" end
  local ml = m:lower()
  if t ~= "" and GENERIC_L1_MSGS[ml] and ml ~= t:lower() then
    return t .. ": " .. m, false
  end
  return m, false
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
  local msg, from_title = format_l1_message(best.title, best.msg)
  return {
    state = state,
    kind = kind,
    msg = msg,
    from_title = from_title,
    source = "L1",
    updated_at = best.updated_at,
    updated_at_sec = best_ts > 0 and best_ts or nil,
  }
end

local function strip_leading_utf8_cont(s)
  local i = 1
  local len = #s
  while i <= len do
    local b = s:byte(i)
    if b >= 0x80 and b <= 0xBF then
      i = i + 1
    else
      break
    end
  end
  return (i > 1) and s:sub(i) or s
end

-- Read the live active viewport, paging boundedly via blob_read when truncated so
-- wide/CJK/table screens > 8 KiB still expose their bottom lines with valid UTF-8.
local function read_active_viewport_tail(sid, bid)
  local res = rex.call("block.method", {
    session_id = sid,
    block_id = bid,
    method = "format",
    args = {
      format = "text",
      area = { from = { tag = "active", x = 0, y = 0 } },
      trim = true,
      unwrap = true,
      max_bytes = LIVE_FORMAT_MAX_BYTES,
    },
  })
  if not res or type(res.content) ~= "string" then return nil end
  if res.id == nil then return res.content end

  local tail_cap = LIVE_FORMAT_MAX_BYTES * 2
  local chunks = {}
  local offset = #res.content
  local jumped = false
  if type(res.total) == "number" and res.total > LIVE_FORMAT_MAX_BYTES and (res.total - LIVE_FORMAT_MAX_BYTES) > #res.content then
    offset = res.total - LIVE_FORMAT_MAX_BYTES
    jumped = true
  else
    chunks[1] = res.content
  end

  local first_page = true
  for _ = 1, LIVE_BLOB_MAX_PAGES do
    local chunk
    if first_page and jumped then
      -- Retry +0..+3 bytes in case blob_read rejects starting mid-UTF-8 codepoint.
      for delta = 0, 3 do
        chunk = rex.call("block.method", {
          session_id = sid,
          block_id = bid,
          method = "blob_read",
          args = { id = res.id, offset = offset + delta, max_bytes = tail_cap },
        })
        if chunk and type(chunk.data) == "string" then
          offset = offset + delta
          break
        end
      end
    else
      chunk = rex.call("block.method", {
        session_id = sid,
        block_id = bid,
        method = "blob_read",
        args = { id = res.id, offset = offset, max_bytes = tail_cap },
      })
    end
    first_page = false
    if not chunk or type(chunk.data) ~= "string" or chunk.data == "" then break end
    chunks[#chunks + 1] = chunk.data
    offset = offset + #chunk.data
    if chunk.eof then break end
  end

  if #chunks == 0 then return res.content end
  local out = table.concat(chunks)
  local trimmed = jumped
  if #out > tail_cap then
    out = out:sub(#out - tail_cap + 1)
    trimmed = true
  end
  if trimmed then
    out = strip_leading_utf8_cont(out)
    out = out:match("\n(.*)$") or out
  end
  return out
end

local function l1_signature(state, updated_at, msg, from_title)
  if from_title then
    return tostring(state or "") .. "\31title\31" .. tostring(msg or "")
  end
  return tostring(state or "") .. "\31" .. tostring(updated_at or "") .. "\31" .. tostring(msg or "")
end

-- L3: conservative screen-tail fallback ONLY when L1 records are empty.
local function parse_l3_fallback(sid, bid)
  local content = read_active_viewport_tail(sid, bid)
  if type(content) ~= "string" or content == "" then
    return { state = "unknown", msg = "", source = "L3" }
  end
  local lines = {}
  for line in (content .. "\n"):gmatch("([^\r\n]*)\r?\n") do
    local cleaned = steps_mod.strip_controls(line)
    if cleaned ~= "" then lines[#lines + 1] = cleaned end
  end
  local start_i = math.max(1, #lines - 14)
  for i = #lines, start_i, -1 do
    local line = lines[i]
    if not steps_mod.is_prompt_input_echo(line) then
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
        or steps_mod.has_spinner_prefix(line) then
        return { state = "working", msg = line, source = "L3" }
      end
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

local function normalize_scope(scope)
  if scope == "session" or scope == "all" then return scope end
  return "tab"
end

-- Per-block-instance state (each opened Agents panel tracks its own scope and selection).
local instances = {}
local last_closed_stats = {}
local last_closed_order = {}
-- Short-lived shared probe caches reduce duplicate RPCs when multiple boards are open.
local shared_view_cache = {}
local shared_proc_cache = {}
local l3_cache = {}

local function table_count(tbl)
  local n = 0
  for _ in pairs(tbl) do n = n + 1 end
  return n
end

local function prune_cache_table(tbl, now_m, ttl, max_entries)
  local live = {}
  for k, entry in pairs(tbl) do
    if type(entry) ~= "table" or not entry.t or (now_m - entry.t >= ttl) then
      tbl[k] = nil
    else
      live[#live + 1] = { k = k, t = entry.t }
    end
  end
  if max_entries and #live > max_entries then
    table.sort(live, function(a, b) return a.t < b.t end)
    for i = 1, #live - max_entries do
      tbl[live[i].k] = nil
    end
  end
end

local function prune_shared_caches(now_m)
  prune_cache_table(shared_view_cache, now_m, PROBE_CACHE_SEC, MAX_SHARED_VIEW_CACHE)
  prune_cache_table(shared_proc_cache, now_m, PROBE_CACHE_SEC, MAX_SHARED_PROC_CACHE)
  prune_cache_table(l3_cache, now_m, L3_COOLDOWN_SEC, MAX_L3_CACHE)
end

local function mono_now()
  if rex.time and type(rex.time.monotonic) == "function" then
    return rex.time.monotonic()
  end
  return os.time()
end

local attached_all = false
local function ensure_attached_all()
  if attached_all then return true end
  local res, err = rex.call("session.attach_all", { event_scope = "all" })
  if not res then return false, err end
  attached_all = true
  return true
end

local function session_view(sid, force)
  if not force then
    local c = shared_view_cache[sid]
    if c and mono_now() - c.t < PROBE_CACHE_SEC then return c.v end
  end
  local v = rex.call("session.view", { session_id = sid })
  if v then
    shared_view_cache[sid] = { t = mono_now(), v = v }
  end
  return v
end

local function get_or_init_instance(b)
  local inst = instances[b.id]
  if inst then
    inst.block = b
    return inst
  end
  local opts = (type(b.options) == "table") and b.options or nil
  local sid = (opts and opts.session_id) or nil
  local scope = normalize_scope(opts and opts.scope)
  local wid = (opts and type(opts.window_id) == "string" and opts.window_id ~= "") and opts.window_id or nil
  inst = {
    block = b,
    block_id = b.id,
    session_id = sid,
    controller_session_id = sid,
    scope = scope,
    window_id = wid,
    window_label = "",
    session_label = "",
    image_target = opts and opts.image_target,
    width = 80,
    height = 24,
    mode = "wide",
    detail_open = false,
    help_open = false,
    selected_id = nil,
    notice = nil,
    hit_rows = {},
    last_click_id = nil,
    last_click_t = 0,
    render_seq = 0,
    draw_seq = -1,
    last_fp = nil,
    force_l3 = false,
    items = {},
    counts = count_items({}),
    tracked = {},
    retained_errors = {},
    retained_order = {},
    dismissed_done = {},
    live_steps = {},
    live_order = {},
    last_live_fp = "",
    message_mode = "live",
    interact = false,
    interact_target = nil,
    swallow_mouse_gesture = nil,
    msg_rect = nil,
    vt_pan_x = 0,
    vt_pan_y = 0,
    vt_follow = true,
    vt_cache = {},
    vt_order = {},
    vt_next_poll = 0,
    vt_poll_interval = VT_ACTIVE_POLL_SEC,
    vt_last_change = 0,
    vt_followup_timer = nil,
    last_refresh_ok = false,
    init_scheduled = false,
    dirty = false,
    debounce_armed = false,
    debounce_timer = nil,
    fallback_timer = nil,
    live_timer = nil,
    live_timer_mode = nil,
    anim_timer = nil,
    anim_frame = 0,
    closed = false,
    stats = {
      redraws = 0,
      events = 0,
      ticks = 0,
      closed = 0,
      live_format_selected = 0,
      live_format_other = 0,
      live_format_targets = {},
      l3_format_calls = 0,
      live_samples = 0,
      live_redraws = 0,
      vt_format_calls = 0,
      vt_blob_reads = 0,
      vt_redraws = 0,
    },
  }
  instances[b.id] = inst
  return inst
end

local function cancel_timer(t)
  if t then pcall(function() t:cancel() end) end
end

local function get_live_state(inst, bid, create)
  if not bid or bid == "" then return nil end
  local st = inst.live_steps[bid]
  if st or not create then return st end
  st = steps_mod.new_state()
  inst.live_steps[bid] = st
  inst.live_order[#inst.live_order + 1] = bid
  while #inst.live_order > MAX_LIVE_STEP_PANES do
    local oldest = table.remove(inst.live_order, 1)
    if oldest and oldest ~= inst.selected_id then
      inst.live_steps[oldest] = nil
      inst.stats.live_format_targets[oldest] = nil
    elseif oldest then
      inst.live_order[#inst.live_order + 1] = oldest
      break
    end
  end
  return st
end

local function drop_vt_state(inst, bid)
  if not bid or not inst.vt_cache[bid] then return end
  inst.vt_cache[bid] = nil
  for i = #inst.vt_order, 1, -1 do
    if inst.vt_order[i] == bid then table.remove(inst.vt_order, i) end
  end
end

local function touch_vt_order(inst, bid)
  for i = #inst.vt_order, 1, -1 do
    if inst.vt_order[i] == bid then table.remove(inst.vt_order, i) end
  end
  inst.vt_order[#inst.vt_order + 1] = bid
  while #inst.vt_order > MAX_LIVE_STEP_PANES do
    local oldest = table.remove(inst.vt_order, 1)
    if oldest and oldest ~= inst.selected_id then
      inst.vt_cache[oldest] = nil
    elseif oldest then
      inst.vt_order[#inst.vt_order + 1] = oldest
      break
    end
  end
end

local function drop_live_state(inst, bid)
  if not bid then return end
  inst.stats.live_format_targets[bid] = nil
  drop_vt_state(inst, bid)
  if not inst.live_steps[bid] then return end
  inst.live_steps[bid] = nil
  for i = #inst.live_order, 1, -1 do
    if inst.live_order[i] == bid then table.remove(inst.live_order, i) end
  end
end

local function find_item_by_id(inst, bid)
  if not bid then return nil end
  for _, it in ipairs(inst.items) do
    if it.block_id == bid then return it end
  end
  return nil
end

local function exit_interact(inst, notice)
  local changed = inst.interact == true
  inst.interact = false
  inst.interact_target = nil
  inst.swallow_mouse_gesture = nil
  inst.vt_poll_interval = VT_ACTIVE_POLL_SEC
  if notice then inst.notice = notice; changed = true end
  if changed then
    inst.render_seq = inst.render_seq + 1
  end
  return changed
end

local function estimate_msg_size(inst)
  if inst.msg_rect and inst.msg_rect.w and inst.msg_rect.h and inst.msg_rect.w >= 1 and inst.msg_rect.h >= 1 then
    return inst.msg_rect.w, inst.msg_rect.h
  end
  local mw = math.max(1, inst.width or 80)
  local mh = math.max(4, math.floor(((inst.height or 24) - 4) * 0.45))
  return mw, mh
end

-- Read a cropped active-screen VT rectangle via format(vt) + bounded blob_read pagination.
local function read_vt_rect(inst, sid, bid, sx, sy, ex, ey)
  local res = rex.call("block.method", {
    session_id = sid,
    block_id = bid,
    method = "format",
    args = {
      format = "vt",
      area = {
        from = { tag = "active", x = sx, y = sy },
        to = { tag = "active", x = ex, y = ey },
        rectangle = true,
      },
      extra_cursor = true,
      extra_modes = true,
      max_bytes = VT_FORMAT_MAX_BYTES,
    },
  })
  if bid == inst.selected_id then
    inst.stats.live_format_selected = inst.stats.live_format_selected + 1
  else
    inst.stats.live_format_other = inst.stats.live_format_other + 1
  end
  inst.stats.live_format_targets[bid] = (inst.stats.live_format_targets[bid] or 0) + 1
  inst.stats.live_samples = inst.stats.live_samples + 1
  inst.stats.vt_format_calls = inst.stats.vt_format_calls + 1
  if not res or type(res.content) ~= "string" then return nil end
  local raw = res.content
  if res.id ~= nil then
    local chunks = { raw }
    local off = #raw
    for _ = 1, VT_BLOB_MAX_PAGES do
      inst.stats.vt_blob_reads = inst.stats.vt_blob_reads + 1
      local br = rex.call("block.method", {
        session_id = sid,
        block_id = bid,
        method = "blob_read",
        args = { id = res.id, offset = off, max_bytes = 49152 },
      })
      if not br or type(br.data) ~= "string" or br.data == "" then break end
      chunks[#chunks + 1] = br.data
      off = off + #br.data
      if br.eof then break end
    end
    raw = table.concat(chunks)
  end
  return raw
end

-- O(1) selected-pane active-viewport VT sampling; never resizes target or polls background panes.
local find_block_in_view
local function sample_selected_vt(inst, trigger_redraw)
  if inst.closed then return false end
  local bid = inst.selected_id
  local item = find_item_by_id(inst, bid)
  if not item or item.exited or not item.session_id or item.session_id == "" then
    if exit_interact(inst) and trigger_redraw then inst.block:redraw() end
    return false
  end
  local target_bid = item.block_id
  local v = session_view(item.session_id, true)
  if not v or not find_block_in_view(v, target_bid) then
    if exit_interact(inst, "Pane closed") and trigger_redraw then inst.block:redraw() end
    return false
  end
  local prev = inst.vt_cache[target_bid]
  local now_m = mono_now()
  local tcols = prev and prev.target_cols or nil
  local trows = prev and prev.target_rows or nil
  local sz_t = prev and prev.sz_t or nil
  if not tcols or not trows or not sz_t or (now_m - sz_t) >= 1.0 then
    local sz = rex.call("block.method", {
      session_id = item.session_id,
      block_id = target_bid,
      method = "size",
    })
    if not sz or not sz.columns or not sz.rows then
      if exit_interact(inst, "Pane closed") and trigger_redraw then inst.block:redraw() end
      return false
    end
    tcols, trows = sz.columns, sz.rows
    sz_t = now_m
    v = session_view(item.session_id, true)
    if not v or not find_block_in_view(v, target_bid) then
      if exit_interact(inst, "Pane closed") and trigger_redraw then inst.block:redraw() end
      return false
    end
  end
  local mw, mh = estimate_msg_size(inst)
  local prev_cur_c = prev and prev.frame and prev.frame.cursor_col or nil
  local prev_cur_r = prev and prev.frame and prev.frame.cursor_row or nil
  local sx, sy, ex, ey, max_x, max_y = vt_mod.compute_viewport(
    tcols, trows, mw, mh, prev_cur_c, prev_cur_r, inst.vt_pan_x, inst.vt_pan_y, inst.vt_follow
  )
  -- Fetch from column 0 so wide CJK chars straddling sx are sliced cleanly by exact cell column.
  local raw = read_vt_rect(inst, item.session_id, target_bid, 0, sy, ex, ey)
  if type(raw) ~= "string" then return false end
  local frame = vt_mod.parse(raw)
  -- If follow mode jumped cursor outside the initially guessed window, re-frame once immediately.
  if inst.vt_follow and frame.cursor_row and frame.cursor_col then
    if frame.cursor_row < sy + 1 or frame.cursor_row > ey + 1 or frame.cursor_col < sx + 1 or frame.cursor_col > ex + 1 then
      local sx2, sy2, ex2, ey2 = vt_mod.compute_viewport(
        tcols, trows, mw, mh, frame.cursor_col, frame.cursor_row, inst.vt_pan_x, inst.vt_pan_y, true
      )
      if sx2 ~= sx or sy2 ~= sy or ex2 ~= ex or ey2 ~= ey then
        local raw2 = read_vt_rect(inst, item.session_id, target_bid, 0, sy2, ex2, ey2)
        if type(raw2) == "string" then
          sx, sy, ex, ey = sx2, sy2, ex2, ey2
          raw = raw2
          frame = vt_mod.parse(raw2)
        end
      end
    end
  end
  inst.vt_pan_x, inst.vt_pan_y = sx, sy
  local key = table.concat({ sx, sy, mw, mh, tcols, trows }, ":") .. "\0" .. raw
  local changed = (not prev) or (prev.key ~= key)
  inst.vt_cache[target_bid] = {
    key = key,
    frame = frame,
    sx = sx,
    sy = sy,
    ex = ex,
    ey = ey,
    mw = mw,
    mh = mh,
    target_cols = tcols,
    target_rows = trows,
    sz_t = sz_t,
    max_x = max_x,
    max_y = max_y,
  }
  touch_vt_order(inst, target_bid)
  if changed then
    inst.vt_last_change = now_m
    inst.vt_poll_interval = inst.interact and VT_INTERACT_POLL_SEC or VT_ACTIVE_POLL_SEC
    if trigger_redraw then
      inst.render_seq = inst.render_seq + 1
      inst.stats.live_redraws = inst.stats.live_redraws + 1
      inst.stats.vt_redraws = inst.stats.vt_redraws + 1
      inst.block:redraw()
    end
    return true
  end
  -- Adaptive idle backoff keeps quiet panes near-zero overhead.
  local quiet = now_m - (inst.vt_last_change or 0)
  if inst.interact then
    inst.vt_poll_interval = (quiet > 2.0) and VT_INTERACT_IDLE_SEC or VT_INTERACT_POLL_SEC
  elseif quiet > 1.5 then
    inst.vt_poll_interval = VT_IDLE_POLL_SEC
  elseif quiet > 0.5 then
    inst.vt_poll_interval = VT_QUIET_POLL_SEC
  end
  return false
end

local function sample_selected_live(inst, trigger_redraw)
  if inst.closed then return false end
  local bid = inst.selected_id
  local item = find_item_by_id(inst, bid)
  if not item or item.exited or not item.session_id or item.session_id == "" then
    return false
  end
  local target_bid = item.block_id
  -- Always verify live server view before calling format so closing panes or
  -- cross-session moves never emit 404 WARNs (runs at most once per 0.5s for 1 pane).
  local v = session_view(item.session_id, true)
  if not v or not find_block_in_view(v, target_bid) then
    return false
  end
  local st = get_live_state(inst, target_bid, true)
  local content = read_active_viewport_tail(item.session_id, target_bid)
  if target_bid == inst.selected_id then
    inst.stats.live_format_selected = inst.stats.live_format_selected + 1
  else
    inst.stats.live_format_other = inst.stats.live_format_other + 1
  end
  inst.stats.live_format_targets[target_bid] = (inst.stats.live_format_targets[target_bid] or 0) + 1
  inst.stats.live_samples = inst.stats.live_samples + 1
  if type(content) ~= "string" then return false end
  local changed = steps_mod.ingest_frame(st, item.agent, content, os.time())
  local fp = steps_mod.fingerprint(st)
  if changed or fp ~= inst.last_live_fp then
    inst.last_live_fp = fp
    if changed and trigger_redraw then
      inst.render_seq = inst.render_seq + 1
      inst.stats.live_redraws = inst.stats.live_redraws + 1
      inst.block:redraw()
    end
    return true
  end
  return false
end

local function sample_selected_active(inst, trigger_redraw)
  if inst.message_mode == "live" then
    return sample_selected_vt(inst, trigger_redraw)
  end
  return sample_selected_live(inst, trigger_redraw)
end

local function schedule_vt_followup(inst)
  if inst.closed or inst.message_mode ~= "live" then return end
  inst.vt_next_poll = 0
  if inst.vt_followup_timer then return end
  inst.vt_followup_timer = inst.block:after(VT_FOLLOWUP_SEC, function()
    inst.vt_followup_timer = nil
    if inst.closed or inst.message_mode ~= "live" then return end
    sample_selected_vt(inst, true)
  end)
end

local function sync_live_timer(inst)
  local item = not inst.closed and find_item_by_id(inst, inst.selected_id) or nil
  local active = item ~= nil and not item.exited
  if not active then
    if inst.live_timer then
      cancel_timer(inst.live_timer)
      inst.live_timer = nil
      inst.live_timer_mode = nil
    end
    return
  end
  local want_mode = inst.message_mode == "live" and "live" or "steps"
  if inst.live_timer and inst.live_timer_mode == want_mode then return end
  if inst.live_timer then
    cancel_timer(inst.live_timer)
    inst.live_timer = nil
  end
  inst.live_timer_mode = want_mode
  if want_mode == "live" then
    inst.live_timer = inst.block:every(VT_TICK_SEC, function()
      if inst.closed or inst.message_mode ~= "live" then
        cancel_timer(inst.live_timer)
        inst.live_timer = nil
        inst.live_timer_mode = nil
        return
      end
      local cur = find_item_by_id(inst, inst.selected_id)
      if not cur or cur.exited then
        cancel_timer(inst.live_timer)
        inst.live_timer = nil
        inst.live_timer_mode = nil
        if exit_interact(inst) then inst.block:redraw() end
        return
      end
      local now_m = mono_now()
      if now_m >= (inst.vt_next_poll or 0) then
        sample_selected_vt(inst, true)
        inst.vt_next_poll = now_m + (inst.vt_poll_interval or VT_ACTIVE_POLL_SEC)
      end
    end)
  else
    inst.live_timer = inst.block:every(LIVE_SAMPLE_SEC, function()
      if inst.closed or inst.message_mode ~= "steps" then
        cancel_timer(inst.live_timer)
        inst.live_timer = nil
        inst.live_timer_mode = nil
        return
      end
      local cur = find_item_by_id(inst, inst.selected_id)
      if not cur or cur.exited then
        cancel_timer(inst.live_timer)
        inst.live_timer = nil
        inst.live_timer_mode = nil
        return
      end
      sample_selected_live(inst, true)
    end)
  end
end

local function sync_anim_timer(inst)
  if inst.closed or not has_animating(inst.items) then
    if inst.anim_timer then
      cancel_timer(inst.anim_timer)
      inst.anim_timer = nil
    end
    if inst.anim_frame ~= 0 then
      inst.anim_frame = 0
      inst.render_seq = inst.render_seq + 1
    end
    return
  end
  if inst.anim_timer then return end
  inst.anim_timer = inst.block:every(ANIM_SEC, function()
    if inst.closed or not has_animating(inst.items) then
      if inst.anim_timer then
        cancel_timer(inst.anim_timer)
        inst.anim_timer = nil
      end
      if inst.anim_frame ~= 0 then
        inst.anim_frame = 0
        inst.render_seq = inst.render_seq + 1
      end
      return
    end
    inst.anim_frame = (inst.anim_frame + 1) % 2
    inst.render_seq = inst.render_seq + 1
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

local function resolve_block_session(bid)
  if not bid or bid == "" then return "not_found", nil end
  local res = rex.call("target.resolve", { kinds = { "session" }, queries = { bid } })
  local first = res and res.results and res.results[1]
  if not first then return "error", nil end
  if first.status == "resolved" and first.target and first.target.session_id then
    return "resolved", first.target.session_id
  end
  if first.status == "not_found" then
    return "not_found", nil
  end
  return "error", nil
end

local function resolve_session_id(inst)
  if inst.session_id and inst.session_id ~= "" then return inst.session_id end
  if type(inst.block.options) == "table" and inst.block.options.session_id then
    inst.session_id = inst.block.options.session_id
    return inst.session_id
  end
  local status, sid = resolve_block_session(inst.image_target or inst.block_id)
  if status == "resolved" and sid then
    inst.session_id = sid
    if not inst.image_target then inst.controller_session_id = sid end
    return sid
  end
  return nil
end

local function scan_window(inst, target_sid, session_label, w, now_sec, live_items, seen_agents, seen_blocks, exit_by_block, force_probe)
  local raw_tab = one_line(w.label)
  local window_named = (raw_tab ~= "")
  local tab_label = window_named and raw_tab or w.window_id
  local now_m = mono_now()
  for _, blk in ipairs(list_window_blocks(w)) do
    local bid = blk.block_id
    if bid ~= inst.block_id and bid ~= inst.image_target and blk.creator_name == TERMINAL then
      seen_blocks[bid] = true
      local proc_info
      local pc = shared_proc_cache[bid]
      if not force_probe and pc and now_m - pc.t < PROBE_CACHE_SEC then
        proc_info = pc.v
      else
        proc_info = rex.call("block.method", {
          session_id = target_sid,
          block_id = bid,
          method = "process",
        })
        shared_proc_cache[bid] = { t = now_m, v = proc_info }
      end
      if proc_info and proc_info.last_exit then
        exit_by_block[bid] = proc_info.last_exit
      end
      local agent, matched_proc, tree_pids = identify_agent(proc_info)
      if agent then
        seen_agents[bid] = true
        remove_retained_error(inst, bid)
        local sig = parse_l1_status(target_sid, bid, tree_pids)
        if not sig then
          local cached_l3 = l3_cache[bid]
          if not force_probe and not inst.force_l3 and cached_l3 and now_m - cached_l3.t < L3_COOLDOWN_SEC then
            sig = cached_l3.v
          else
            inst.stats.l3_format_calls = inst.stats.l3_format_calls + 1
            sig = parse_l3_fallback(target_sid, bid)
            l3_cache[bid] = { t = now_m, v = sig }
          end
        else
          l3_cache[bid] = nil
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
          session_id = target_sid,
          session_label = session_label,
          window_id = w.window_id,
          window_label = tab_label,
          window_named = window_named,
          agent = agent,
          state = sig.state,
          kind = sig.kind,
          msg = sig.msg or "",
          msg_from_title = sig.from_title == true,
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
        if sig.source == "L1" and item.msg ~= "" then
          local st = get_live_state(inst, bid, true)
          local sig_key = l1_signature(sig.state, sig.updated_at, item.msg, item.msg_from_title)
          if st.last_l1_sig ~= sig_key then
            local anchor_kind = sig.state == "error" and "error"
              or (sig.state == "blocked" and "prompt"
              or (sig.state == "done" and "result" or "L1"))
            steps_mod.push_anchor(st, item.msg, anchor_kind, "L1", updated_at_sec)
            st.last_l1_sig = sig_key
          end
        end
        inst.tracked[bid] = item
        live_items[#live_items + 1] = item
      end
    end
  end
end

find_block_in_view = function(view, bid)
  if not view or not bid then return nil end
  for _, w in ipairs(view.windows or {}) do
    for _, layer in ipairs(w.layers or {}) do
      for _, blk in ipairs(layer.blocks or {}) do
        if blk.block_id == bid then return w, layer end
      end
    end
  end
  return nil
end

local function locate_host(inst, force)
  local host_bid = inst.image_target or inst.block_id
  if inst.session_id and inst.session_id ~= "" then
    local v = session_view(inst.session_id, force)
    local w = find_block_in_view(v, host_bid)
    if w then return inst.session_id, v, w, "placed" end
  end
  local status, live_sid = resolve_block_session(host_bid)
  if status ~= "resolved" or not live_sid then
    return nil, nil, nil, status
  end
  inst.session_id = live_sid
  if not inst.image_target then inst.controller_session_id = live_sid end
  local v = session_view(live_sid, force)
  if not v and ensure_attached_all() then
    v = session_view(live_sid, force)
  end
  if not v then
    return live_sid, nil, nil, "error"
  end
  local w = find_block_in_view(v, host_bid)
  if w then
    return live_sid, v, w, "placed"
  end
  return live_sid, v, nil, "detached"
end

local function is_controller_detached(inst)
  local ctrl_sid = inst.controller_session_id or inst.session_id
  if not ctrl_sid or ctrl_sid == "" then return false end
  local list = rex.call("session.list_blocks", { session_id = ctrl_sid })
  for _, block in ipairs((list and list.blocks) or {}) do
    if block.block_id == inst.block_id and block.placement == "detached" then return true end
  end
  return false
end

local function block_status(bid, cached_view)
  if not bid or bid == "" then return "not_found" end
  if cached_view and find_block_in_view(cached_view, bid) then return "resolved" end
  return (resolve_block_session(bid))
end

local function clear_scope_state(inst)
  inst.tracked = {}
  inst.retained_errors = {}
  inst.retained_order = {}
  inst.dismissed_done = {}
  inst.live_steps = {}
  inst.live_order = {}
  inst.last_live_fp = ""
  inst.stats.live_format_targets = {}
  inst.selected_id = nil
  inst.notice = nil
end

local function refresh_instance(inst, force_probe)
  if inst.closed then return false end
  local prev_sid, prev_wid = inst.session_id, inst.window_id
  local prev_selected = inst.selected_id
  local host_sid, host_view, host_w, host_status = locate_host(inst, force_probe)

  -- A terminal image view has one detached controller. Only close it when
  -- target.resolve confirms its host block no longer exists in any session
  -- (never on temporary session.detach_block, cross-session move, or error).
  if inst.image_target and host_status == "not_found" then
    if is_controller_detached(inst) then inst.block:close() return false end
  end

  local now_sec = os.time()
  local live_items = {}
  local seen_agents = {}
  local seen_blocks = {}
  local exit_by_block = {}
  local failed_sessions = {}

  if inst.scope == "all" then
    local ok, aerr = ensure_attached_all()
    if not ok then
      inst.items = {}
      inst.counts = count_items(inst.items)
      inst.notice = "Sessions unavailable: " .. tostring(aerr)
      sync_anim_timer(inst)
      return true
    end
    local listed, lerr = rex.call("session.list")
    if not listed then
      inst.items = {}
      inst.counts = count_items(inst.items)
      inst.notice = "Sessions unavailable: " .. tostring(lerr)
      sync_anim_timer(inst)
      return true
    end
    if inst.notice == "Tab unavailable" or inst.notice == "Session unavailable" then
      inst.notice = nil
    end
    for _, s in ipairs(listed.sessions or {}) do
      -- Reuse host_view from locate_host instead of fetching the same session twice.
      local sview = (s.session_id == host_sid and host_view and not force_probe) and host_view or session_view(s.session_id, force_probe)
      if sview then
        local slabel = one_line(sview.label or s.label)
        if slabel == "" then slabel = s.session_id end
        for _, w in ipairs(sview.windows or {}) do
          scan_window(inst, s.session_id, slabel, w, now_sec, live_items, seen_agents, seen_blocks, exit_by_block, force_probe)
        end
      else
        failed_sessions[s.session_id] = true
      end
    end
  elseif inst.scope == "tab" then
    local sid, view, target_w = host_sid, host_view, host_w
    if not target_w and not inst.image_target and prev_sid and prev_sid ~= inst.session_id and inst.window_id then
      local fv = session_view(prev_sid, force_probe)
      for _, w in ipairs((fv and fv.windows) or {}) do
        if w.window_id == inst.window_id then
          sid, view, target_w = prev_sid, fv, w
          break
        end
      end
    end
    if not sid or not view or not target_w then
      inst.items = {}
      inst.counts = count_items(inst.items)
      inst.notice = (not sid or not view) and "Session unavailable" or "Tab unavailable"
      sync_anim_timer(inst)
      return true
    end
    if prev_wid ~= nil and target_w.window_id ~= prev_wid then
      clear_scope_state(inst)
    elseif inst.notice == "Tab unavailable" or inst.notice == "Session unavailable" then
      inst.notice = nil
    end
    local slabel = one_line(view.label)
    inst.session_id = sid
    inst.session_label = slabel
    inst.window_id = target_w.window_id
    inst.window_label = one_line(target_w.label)
    host_view = view
    scan_window(inst, sid, slabel, target_w, now_sec, live_items, seen_agents, seen_blocks, exit_by_block, force_probe)
  else
    local sid, view = host_sid, host_view
    if (not sid or not view) and not inst.image_target and prev_sid and prev_sid ~= inst.session_id then
      local fv = session_view(prev_sid, force_probe)
      if fv then sid, view = prev_sid, fv end
    end
    if not sid or not view then
      inst.items = {}
      inst.counts = count_items(inst.items)
      inst.notice = "Session unavailable"
      sync_anim_timer(inst)
      return true
    end
    if inst.notice == "Tab unavailable" or inst.notice == "Session unavailable" then
      inst.notice = nil
    end
    if prev_sid ~= nil and sid ~= prev_sid then
      local keep_wid = host_w and host_w.window_id or nil
      for bid, prev in pairs(inst.tracked) do
        if not keep_wid or prev.window_id ~= keep_wid then
          inst.tracked[bid] = nil
          inst.dismissed_done[bid] = nil
        end
      end
      for i = #inst.retained_order, 1, -1 do
        local bid = inst.retained_order[i]
        local err_item = inst.retained_errors[bid]
        if err_item and (not keep_wid or err_item.window_id ~= keep_wid) then
          remove_retained_error(inst, bid)
        elseif err_item then
          err_item.session_id = sid
        end
      end
    end
    local slabel = one_line(view.label)
    inst.session_id = sid
    inst.session_label = slabel
    host_view = view
    for _, w in ipairs(view.windows or {}) do
      scan_window(inst, sid, slabel, w, now_sec, live_items, seen_agents, seen_blocks, exit_by_block, force_probe)
    end
  end

  -- Reconcile tracked agents that exited or returned to a shell.
  -- Leaving the current tab/session, being temporarily detached, or query
  -- failures must not fabricate an exited error or wipe dismissed_done.
  for bid, prev in pairs(inst.tracked) do
    if not seen_agents[bid] then
      if failed_sessions[prev.session_id] then
        -- Transient session.view failure: preserve tracked item & dismissed_done state.
        live_items[#live_items + 1] = prev
      else
        local still_open = (not seen_blocks[bid]) and (block_status(bid, host_view) ~= "not_found")
        local last_exit = exit_by_block[bid]
        local exit_code = last_exit and last_exit.exit_code or nil
        local is_error_exit = (prev.state == "error") or (exit_code ~= nil and exit_code ~= 0)
        if not still_open and is_error_exit then
          local err_msg = prev.msg
          if exit_code and exit_code ~= 0 then
            err_msg = (last_exit and last_exit.error and one_line(last_exit.error))
              or ("Exited with code " .. tostring(exit_code))
          elseif err_msg == "" then
            err_msg = "Agent exited in error state"
          end
          add_retained_error(inst, {
            block_id = bid,
            session_id = prev.session_id,
            session_label = prev.session_label,
            window_id = prev.window_id,
            window_label = prev.window_label,
            window_named = prev.window_named,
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
            confirmed_closed = (not seen_blocks[bid]),
          })
        end
        inst.tracked[bid] = nil
        inst.dismissed_done[bid] = nil
      end
    end
  end

  for i = #inst.retained_order, 1, -1 do
    local bid = inst.retained_order[i]
    local err_item = inst.retained_errors[bid]
    if err_item then
      if not seen_blocks[bid] and not err_item.confirmed_closed and inst.scope ~= "all" then
        local st = block_status(bid, host_view)
        if st == "resolved" then
          remove_retained_error(inst, bid)
          err_item = nil
        elseif st == "not_found" then
          -- Stop polling target.resolve forever once confirmed closed.
          err_item.confirmed_closed = true
        end
      end
      if err_item then
        err_item.pane_alive = (seen_blocks[bid] == true)
        live_items[#live_items + 1] = err_item
      end
    end
  end

  sort_items(live_items)
  inst.items = live_items
  inst.counts = count_items(live_items)
  inst.last_refresh_ok = true
  inst.force_l3 = false
  sync_selection(inst)
  -- Prune step/vt histories only for panes no longer tracked or retained (keeps history across switches/done).
  for i = #inst.live_order, 1, -1 do
    local bid = inst.live_order[i]
    if not inst.tracked[bid] and not inst.retained_errors[bid] then
      inst.live_steps[bid] = nil
      inst.stats.live_format_targets[bid] = nil
      table.remove(inst.live_order, i)
    end
  end
  for i = #inst.vt_order, 1, -1 do
    local bid = inst.vt_order[i]
    if not inst.tracked[bid] and not inst.retained_errors[bid] then
      inst.vt_cache[bid] = nil
      table.remove(inst.vt_order, i)
    end
  end
  for bid in pairs(inst.stats.live_format_targets) do
    if not inst.tracked[bid] and not inst.retained_errors[bid] then
      inst.stats.live_format_targets[bid] = nil
    end
  end
  local sel_item = find_item_by_id(inst, inst.selected_id)
  if inst.interact and (not sel_item or sel_item.exited or inst.selected_id ~= prev_selected) then
    exit_interact(inst)
  end
  if sel_item and not sel_item.exited then
    if inst.message_mode == "live" then
      local vt_ent = inst.vt_cache[inst.selected_id]
      if inst.selected_id ~= prev_selected or not vt_ent or force_probe then
        sample_selected_vt(inst, false)
      end
    else
      local sel_st = get_live_state(inst, inst.selected_id, false)
      if inst.selected_id ~= prev_selected or not sel_st or sel_st.last_raw == nil or force_probe then
        sample_selected_live(inst, false)
      end
    end
  end
  sync_live_timer(inst)
  sync_anim_timer(inst)
  prune_shared_caches(mono_now())

  -- Lightweight fingerprint covering all display-affecting fields to skip redundant redraws on idle ticks.
  local sel_live_fp = steps_mod.fingerprint(inst.selected_id and inst.live_steps[inst.selected_id] or nil)
  local sel_vt_key = (inst.message_mode == "live" and inst.selected_id and inst.vt_cache[inst.selected_id])
    and inst.vt_cache[inst.selected_id].key or ""
  inst.last_live_fp = sel_live_fp
  local parts = {
    inst.scope,
    tostring(inst.selected_id or ""),
    tostring(inst.notice or ""),
    tostring(inst.window_label or ""),
    tostring(inst.session_label or ""),
    inst.message_mode,
    inst.interact and "1" or "0",
    sel_live_fp,
    sel_vt_key,
  }
  for _, it in ipairs(live_items) do
    parts[#parts + 1] = table.concat({
      it.block_id or "",
      it.session_id or "",
      it.session_label or "",
      it.window_id or "",
      it.window_label or "",
      it.window_named and "1" or "0",
      it.agent or "",
      it.state or "",
      tostring(it.kind or ""),
      it.msg or "",
      it.source or "",
      it.cwd or "",
      tostring(it.pid or ""),
      it.unread and "1" or "0",
      it.exited and "1" or "0",
      tostring(it.exit_code or ""),
      format_age(now_sec, it.updated_at_sec),
      it.updated_at_sec and os.date("%H:%M", it.updated_at_sec) or "",
    }, "\31")
  end
  local fp = table.concat(parts, "\30")
  local changed = (fp ~= inst.last_fp)
  inst.last_fp = fp
  if changed then inst.render_seq = inst.render_seq + 1 end
  return changed
end

local function make_snapshot(inst)
  local public_items = {}
  local now_sec = os.time()
  for _, it in ipairs(inst.items) do
    local st = inst.live_steps[it.block_id]
    local step_texts = {}
    if st and st.ring then
      for i = 1, #st.ring do
        step_texts[#step_texts + 1] = st.ring[i].text
      end
    end
    public_items[#public_items + 1] = {
      block_id = it.block_id,
      session_id = it.session_id,
      session_label = it.session_label,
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
      steps = rex.json.array(step_texts),
    }
  end
  local live_targets_copy = {}
  for k, v in pairs(inst.stats.live_format_targets) do
    live_targets_copy[k] = v
  end
  return {
    session_id = inst.session_id,
    scope = inst.scope,
    window_id = inst.window_id,
    width = inst.width,
    height = inst.height,
    mode = inst.mode,
    message_mode = inst.message_mode,
    interact = inst.interact == true,
    vt_follow = inst.vt_follow == true,
    vt_pan_x = inst.vt_pan_x,
    vt_pan_y = inst.vt_pan_y,
    detail_open = inst.detail_open,
    help_open = inst.help_open == true,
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
      live_format_selected = inst.stats.live_format_selected,
      live_format_other = inst.stats.live_format_other,
      live_format_targets = live_targets_copy,
      l3_format_calls = inst.stats.l3_format_calls,
      live_samples = inst.stats.live_samples,
      live_redraws = inst.stats.live_redraws,
      vt_format_calls = inst.stats.vt_format_calls,
      vt_blob_reads = inst.stats.vt_blob_reads,
      vt_redraws = inst.stats.vt_redraws,
      cache_sizes = {
        view = table_count(shared_view_cache),
        proc = table_count(shared_proc_cache),
        l3 = table_count(l3_cache),
        live_steps = table_count(inst.live_steps),
        vt_cache = table_count(inst.vt_cache),
      },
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
      if refresh_instance(inst) then
        inst.block:redraw()
      end
    end
  end)
end

local function ensure_timers(inst)
  if inst.fallback_timer or inst.closed then return end
  inst.fallback_timer = inst.block:every(FALLBACK_SEC, function()
    if inst.closed then return end
    inst.stats.ticks = inst.stats.ticks + 1
    if refresh_instance(inst) then
      inst.block:redraw()
    end
  end)
end

local function board_columns(width)
  return math.max(1, math.floor(width / MIN_CARD_WIDTH))
end

local function is_compact_board(inst)
  local h = math.max(0, (inst.height or 24) - 1)
  local y = h >= 5 and 3 or 1
  local available = h - y + 1
  return (inst.width or 80) < MIN_CARD_WIDTH or available < CARD_ROWS
end

local function move_selection(inst, delta, by_row)
  if #inst.items == 0 then return end
  local cur = sync_selection(inst)
  local compact = is_compact_board(inst)
  local columns = (by_row and not compact) and board_columns(inst.width) or 1
  local row = math.floor((cur - 1) / columns) + delta
  if row < 0 or row * columns >= #inst.items then return end
  local next_i = math.min(#inst.items, cur + delta * columns)
  inst.selected_id = inst.items[next_i].block_id
  exit_interact(inst)
  inst.vt_follow, inst.vt_pan_x, inst.vt_pan_y = true, 0, 0
  inst.vt_next_poll = 0
  inst.notice = nil
  sample_selected_active(inst, false)
  sync_live_timer(inst)
  inst.render_seq = inst.render_seq + 1
  inst.block:redraw()
end

local function dismiss_item(inst, bid)
  local target_id = bid or inst.selected_id
  if not target_id then return { ok = false, reason = "no_selection" } end
  if remove_retained_error(inst, target_id) then
    if target_id == inst.selected_id then exit_interact(inst) end
    drop_live_state(inst, target_id)
    refresh_instance(inst)
    inst.notice = nil
    inst.render_seq = inst.render_seq + 1
    inst.block:redraw()
    return { ok = true }
  end
  local item = inst.tracked[target_id]
  if item and item.state == "done" and item.unread then
    item.unread = false
    if item.done_key then inst.dismissed_done[target_id] = item.done_key end
    inst.counts = count_items(inst.items)
    inst.notice = nil
    inst.render_seq = inst.render_seq + 1
    inst.block:redraw()
    return { ok = true }
  end
  return { ok = false, reason = "not_dismissible" }
end

local function resolve_target_session(inst, target_id)
  local entry = inst.tracked[target_id] or inst.retained_errors[target_id]
  if entry and entry.session_id and entry.session_id ~= "" then return entry.session_id end
  for _, it in ipairs(inst.items) do
    if it.block_id == target_id and it.session_id and it.session_id ~= "" then return it.session_id end
  end
  if inst.scope == "all" then
    local status, live_sid = resolve_block_session(target_id)
    if status == "resolved" and live_sid then return live_sid end
  end
  return resolve_session_id(inst)
end

local function select_app_target(inst, target_sid, target_window, host_sid)
  if inst.image_target then return true end
  host_sid = host_sid or resolve_session_id(inst)
  if not host_sid then return true end
  local src_list = rex.call("session.list_blocks", { session_id = host_sid })
  local source
  for _, blk in ipairs((src_list and src_list.blocks) or {}) do
    if blk.block_id == inst.block_id then
      source = blk
      break
    end
  end
  if not source or (target_sid == host_sid and target_window == source.window_id) then
    return true
  end
  local result = rex.call("client.list", { session_id = host_sid, kinds = { "app" } })
  if not result then
    inst.notice = "Cannot locate Rex client"
    inst.block:redraw()
    return false, "client_list_failed"
  end
  local clients = {}
  for _, app in ipairs(result.clients or {}) do
    if app.connection_state ~= "lost" then clients[#clients + 1] = app.client_id end
  end
  -- A headless session only needs the server focus operation below.
  if #clients == 0 then return true end
  local client = #clients == 1 and clients[1] or nil
  for _, id in ipairs(clients) do
    if id == source.owner then client = id break end
  end
  if not client then
    inst.notice = "Cannot identify the Rex client for this pane"
    inst.block:redraw()
    return false, "client_unknown"
  end
  local shown = rex.call("client.perform", {
    client_id = client, action = "session.select", origin = "key", timeout_ms = 2500,
    args = { session_id = target_sid, window_id = target_window },
  })
  if not shown or shown.performed_by ~= client then
    inst.notice = (target_sid ~= host_sid and "Cannot switch session" or "Cannot switch tab") .. " · check Rex Remote Control"
    inst.block:redraw()
    return false, "select_failed"
  end
  return true
end

local function verified_board_layer(inst, host_view, jump)
  if inst.scope ~= "all" then return end
  local board_id = inst.image_target or inst.block_id
  local host, layer = find_block_in_view(host_view, board_id)
  if not layer or layer.kind ~= "floating" or board_id == jump.block_id then return end
  if not layer.layer_id or layer.layer_id == "" then return end

  -- Focus can race with a move. Recheck live target and the board's original float (never cached).
  local view = session_view(jump.session_id, true)
  if not view or view.session_id ~= jump.session_id or view.active_window_id ~= jump.window_id then return end
  local dest = find_block_in_view(view, jump.block_id)
  if not dest or dest.window_id ~= jump.window_id or dest.focused_block_id ~= jump.block_id then return end
  if host_view.session_id ~= jump.session_id then view = session_view(host_view.session_id, true) end
  if not view or view.session_id ~= host_view.session_id then return end
  local source, current = find_block_in_view(view, board_id)
  if source and source.window_id == host.window_id and current.kind == "floating" and current.layer_id == layer.layer_id then
    return layer.layer_id
  end
end

local function jump_to_item(inst, bid)
  local target_id = bid or inst.selected_id
  if not target_id then return { ok = false, reason = "no_selection" } end
  local host_sid, host_view, host_w = locate_host(inst, true)
  local target_sid, target_window

  if inst.scope == "tab" then
    if not host_sid or not host_w then
      inst.notice = "Tab unavailable"
      inst.block:redraw()
      return { ok = false, reason = "session_gone" }
    end
    local in_tab = false
    for _, blk in ipairs(list_window_blocks(host_w)) do
      if blk.block_id == target_id then
        in_tab = true
        break
      end
    end
    if not in_tab then
      local st = block_status(target_id, host_view)
      refresh_instance(inst)
      if st == "resolved" then
        inst.notice = "Pane moved out of tab"
        inst.block:redraw()
        return { ok = false, reason = "out_of_scope" }
      elseif st == "not_found" then
        inst.notice = "Pane closed"
        inst.block:redraw()
        return { ok = false, reason = "pane_closed" }
      end
      inst.notice = "Session unavailable"
      inst.block:redraw()
      return { ok = false, reason = "unavailable" }
    end
    target_sid, target_window = host_sid, host_w.window_id
  elseif inst.scope == "session" then
    if not host_sid or not host_view then
      inst.notice = "Session unavailable"
      inst.block:redraw()
      return { ok = false, reason = "session_gone" }
    end
    local found_w = find_block_in_view(host_view, target_id)
    if not found_w then
      local st = block_status(target_id, nil)
      refresh_instance(inst)
      if st == "resolved" then
        inst.notice = "Pane moved out of session"
        inst.block:redraw()
        return { ok = false, reason = "out_of_scope" }
      elseif st == "not_found" then
        inst.notice = "Pane closed"
        inst.block:redraw()
        return { ok = false, reason = "pane_closed" }
      end
      inst.notice = "Session unavailable"
      inst.block:redraw()
      return { ok = false, reason = "unavailable" }
    end
    target_sid, target_window = host_sid, found_w.window_id
  else
    local cached_sid = resolve_target_session(inst, target_id)
    if cached_sid then
      local view = session_view(cached_sid, true)
      local found_w = find_block_in_view(view, target_id)
      if found_w then
        target_sid, target_window = cached_sid, found_w.window_id
      end
    end
    if not target_window then
      local st, live_sid = resolve_block_session(target_id)
      if st == "resolved" and live_sid then
        ensure_attached_all()
        local found_w = find_block_in_view(session_view(live_sid, true), target_id)
        if found_w then
          target_sid, target_window = live_sid, found_w.window_id
        else
          refresh_instance(inst)
          inst.notice = "Pane detached"
          inst.block:redraw()
          return { ok = false, reason = "out_of_scope" }
        end
      elseif st == "error" then
        inst.notice = "Session unavailable"
        inst.block:redraw()
        return { ok = false, reason = "unavailable" }
      end
    end
    if not target_window then
      refresh_instance(inst)
      inst.notice = "Pane closed"
      inst.block:redraw()
      return { ok = false, reason = "pane_closed" }
    end
  end

  local selected, serr = select_app_target(inst, target_sid, target_window, host_sid)
  if not selected then
    return { ok = false, reason = serr }
  end

  local focused, ferr = rex.call("session.focus_block", { session_id = target_sid, block_id = target_id })
  if not focused then
    inst.notice = "Focus failed"
    inst.block:redraw()
    return { ok = false, reason = "focus_failed: " .. tostring(ferr) }
  end

  -- A failed jump must leave the completion unread.
  local live_item = inst.tracked[target_id]
  if live_item and live_item.state == "done" and live_item.unread then
    live_item.unread = false
    if live_item.done_key then inst.dismissed_done[target_id] = live_item.done_key end
    inst.counts = count_items(inst.items)
  end

  inst.notice = nil
  inst.render_seq = inst.render_seq + 1
  inst.block:redraw()
  local result = { ok = true, session_id = target_sid, window_id = target_window, block_id = target_id }
  result.board_layer_id = verified_board_layer(inst, host_view, result)
  return result
end

local function item_location(inst, it)
  if inst.scope == "tab" then return "" end
  local w = it.window_label or ""
  if inst.scope == "session" then return w end
  local s = it.session_label or ""
  if s ~= "" and it.window_named and w ~= "" and w ~= s then
    return s .. " · " .. w
  end
  return s ~= "" and s or w
end

local function render_compact_row(r, w, it, loc, sprite_state, anim_frame, is_sel, now_sec)
  local bg = row_bg(is_sel)
  local col = r:print(1, 1, state_mark(sprite_state, anim_frame, it.unread, is_sel))
  local age = format_age(now_sec, it.updated_at_sec)
  local age_w = rex.text.width(age)
  -- Always preserve at least 1 column gap before age.
  local right_x = math.max(col + 3, w - age_w + 1)

  local s_plain = cached_style(nil, bg, false, false)
  local s_dim = cached_style(nil, bg, false, true)
  local s_muted = cached_style(MUTED_COLOR, bg, false, false)
  local s_bold = cached_style(nil, bg, true, false)

  local agent_w = (w < 42) and 5 or 7
  local loc_w = (w < 42) and 7 or 9
  col = r:print(col, 1, s_plain(" "))
  local max_text_x = (age ~= "" and right_x <= w) and (right_x - 1) or (w + 1)
  if col < max_text_x then
    col = r:print(col, 1, s_bold(trunc(it.agent, math.min(agent_w, max_text_x - col))))
  end
  if loc and loc ~= "" and col + 2 < max_text_x then
    col = r:print(col, 1, s_plain(" "), s_dim(trunc(loc, math.min(loc_w, max_text_x - col - 1))))
  end
  local avail = max_text_x - col - 1
  if avail > 1 then
    local summary = it.msg ~= "" and it.msg or (it.kind or it.state)
    if it.exited then summary = "exit: " .. summary end
    r:print(col, 1, s_plain(" "), s_dim(trunc(summary, avail)))
  end
  if age ~= "" and right_x <= w then
    r:print(right_x, 1, s_muted(age))
  end
end

-- Labels may include intentional spacing between separately styled runs.
local function fit(text, width)
  if width < 1 then return "" end
  if rex.text.width(text) <= width then return text end
  return rex.text.truncate(text, width, "…")
end

local function divider(ui, y)
  ui:print(1, y, rule(string.rep("─", ui.width)))
end

local function counts_text(c)
  local parts = {}
  if c.needs_action > 0 then
    parts[#parts + 1] = c.needs_action == 1 and "1 needs action" or c.needs_action .. " need action"
  end
  parts[#parts + 1] = c.working .. " working"
  if c.done > 0 then parts[#parts + 1] = c.done .. " done" end
  if c.idle > 0 then parts[#parts + 1] = c.idle .. " idle" end
  if c.unknown > 0 then parts[#parts + 1] = c.unknown .. " unknown" end
  return table.concat(parts, " · ")
end

local function render_header(inst, ui)
  local w, h = ui.width, ui.height
  local empty = #inst.items == 0
  local queen = (w >= 60 and h >= 34) or (empty and w >= 30 and h >= QUEEN_ROWS)
  local x = queen and QUEEN_WIDTH + 3 or 1
  local y = queen and 3 or 1
  if queen then
    if inst.images then
      inst.images[1] = { agent = "queen", pose = 1, x = 1, y = 1, cols = QUEEN_WIDTH, rows = QUEEN_ROWS }
    else
      draw_queen(ui, 1, 1)
    end
  end
  local title
  local empty_msg
  if inst.scope == "tab" then
    title = inst.window_label ~= "" and ("  Tab · " .. inst.window_label) or "  Tab"
    empty_msg = "No running agents in this tab"
  elseif inst.scope == "session" then
    title = inst.session_label ~= "" and ("  Session · " .. inst.session_label) or "  Session"
    empty_msg = "No running agents in this session"
  else
    title = "  All sessions"
    empty_msg = "No running agents across sessions"
  end
  local suffix = (not empty and not inst.notice and w - x >= 24) and "  [live]" or ""
  local room = w - x + 1 - 6 - rex.text.width(suffix)
  ui:print(x, y, accent("Agents"), bold(fit(title, room)), live(suffix))
  local message = inst.notice or (empty and empty_msg or counts_text(inst.counts))
  if not empty and not inst.notice and rex.text.width(message) > w - x + 1 then
    local c = inst.counts
    message = string.format("%d! · %d● · %d✓ · %d○", c.needs_action, c.working, c.done, c.idle)
    if c.unknown and c.unknown > 0 then
      message = message .. " · " .. c.unknown .. "?"
    end
  end
  if y < h then
    local style = inst.notice and cached_style(ERROR_FG, nil, true, false) or muted
    ui:print(x, y + 1, style(trunc(message, w - x + 1)))
  elseif inst.notice then
    ui:print(x, y, cached_style(ERROR_FG, nil, true, false)(trunc(inst.notice, w - x + 1)))
  end
  if empty and queen then
    ui:print(x, y + 2, dim(trunc("pi · agy · codex · claude · opencode · grok", w - x + 1)))
  end
  return queen and QUEEN_ROWS or math.min(h, 2)
end

-- Memoized CLI name styles keep consistent hues across text and Kitty PNG modes.
local name_style_cache = {}
local function name_style(agent, bg)
  local key = tostring(agent or "") .. "|" .. color_key(bg)
  local st = name_style_cache[key]
  if not st then
    local hue = hue_for_agent(agent)
    st = cached_style(agent_color(hue, 69, 35, 70), bg, true, false)
    name_style_cache[key] = st
  end
  return st
end

local function render_card(inst, ui, x, y, width, it, selected, now)
  local bg = row_bg(selected)
  if selected then
    local fill = sel_bg(string.rep(" ", width - 1))
    for row = 0, CARD_ROWS - 1 do ui:print(x, y + row, fill) end
    ui:print(x, y, cached_style(ACCENT, bg, true, false)("›"))
  end
  local state = it.exited and "error" or it.state
  if inst.images then
    local flying = state == "working" or state == "blocked"
    local pose = flying and (1 + inst.anim_frame) or (state == "error" and 5 or state == "done" and 4 or 3)
    inst.images[#inst.images + 1] = {
      agent = it.agent, pose = pose, x = x + 2, y = y, cols = BEE_WIDTH, rows = CARD_ROWS,
    }
  else
    local bee = member_bee(it.agent, state, inst.anim_frame, selected)
    for row = 1, CARD_ROWS do
      ui:print(x + 2, y + row - 1, unpack(bee[row]))
    end
  end

  local text_x, room = x + CARD_TEXT, width - CARD_TEXT - 1
  local name = trunc(it.agent, room)
  local secondary = cached_style(MUTED_COLOR, bg, false, false)
  local tab = item_location(inst, it)
  local rest = room - rex.text.width(name)
  local tail = (tab ~= "" and rest >= 4) and " · " .. trunc(tab, rest - 3) or ""
  ui:print(text_x, y, name_style(it.agent, bg, inst.images)(name), secondary(tail))

  local badge = trunc(it.exited and "exited" or state, room - 2)
  local pos = ui:print(text_x, y + 1, state_mark(state, inst.anim_frame, it.unread, selected),
    cached_style(STATE_FG[state], bg, false, false)(" " .. badge))
  local show_kind = it.kind and pos + rex.text.width(it.kind) + 3 <= text_x + room
  if show_kind then
    ui:print(pos + 1, y + 1, pill_style(" " .. it.kind .. " "))
  end
  local age = format_age(now, it.updated_at_sec)
  local ago = age == "0s" and "just now" or (age ~= "" and age .. " ago" or "")
  local extra = it.unread and "unread" or (not show_kind and it.kind)
  if extra then
    ago = extra .. (ago ~= "" and " · " .. ago or "")
  end
  ui:print(text_x, y + 2, secondary(trunc(ago, room)))
end

local function render_roster(inst, ui, y, height, sel_idx, now)
  local cols = board_columns(ui.width)
  local width = math.floor(ui.width / cols)
  local total = #inst.items
  local nrows = math.ceil(total / cols)
  local titled = height >= CARD_ROWS + 2
  local visible = math.min(nrows, math.floor((height - (titled and 2 or 0)) / CARD_ROWS))
  local selected_row = math.floor((sel_idx - 1) / cols)
  local first = math.max(0, selected_row - visible + 1)
  if titled then
    divider(ui, y)
    local count = total .. (total == 1 and " member" or " members")
    if visible < nrows then count = count .. " · " .. sel_idx .. "/" .. total end
    ui:print(1, y + 1, bold("Roster"), muted(fit(" · " .. count, ui.width - 6)))
    y = y + 2
  end
  -- Use spare rows for separation only when all activity and the message still fit.
  local gap = height >= 2 + nrows * (CARD_ROWS + 1) + total + 2 and 1 or 0
  for row = 0, visible - 1 do
    for column = 0, cols - 1 do
      local i = (first + row) * cols + column + 1
      local it = inst.items[i]
      if not it then break end
      local cx, cy = 1 + column * width, y + row * (CARD_ROWS + gap)
      render_card(inst, ui, cx, cy, width, it, i == sel_idx, now)
      inst.hit_rows[#inst.hit_rows + 1] = { x1 = cx, x2 = cx + width - 1, y1 = cy, y2 = cy + CARD_ROWS - 1, block_id = it.block_id }
    end
  end
  return y + visible * CARD_ROWS + (visible - 1) * gap
end

local function activity_text(inst, it)
  if it.msg ~= "" then return it.msg end
  local loc = item_location(inst, it)
  if loc == "" then loc = it.cwd_base end
  local status = it.exited and "exited" or it.kind or it.state
  return loc and loc ~= "" and (loc .. " · " .. status) or status
end

local function render_activity(inst, ui, y, rows, sel_idx)
  local w, total = ui.width, #inst.items
  divider(ui, y)
  ui:print(1, y + 1, accent("Activity"), muted(fit(" · " .. total .. " total", w - 8)))
  local first = math.max(1, sel_idx - rows + 1)
  local digits = #tostring(total)
  for offset = 0, rows - 1 do
    local i = first + offset
    local it, line = inst.items[i], y + 2 + offset
    local selected = i == sel_idx
    local num = string.format("%s #%" .. digits .. "d  ", selected and "›" or " ", i)
    local x = ui:print(1, line, (selected and accent or muted)(num))
    if w >= 36 then
      local time = it.updated_at_sec and os.date("%H:%M", it.updated_at_sec) or "--:--"
      x = ui:print(x, line, muted(time .. "  "))
    end
    local name = trunc(it.agent, 8)
    x = ui:print(x, line, name_style(it.agent, nil)(name))
    x = x + 10 - rex.text.width(name)
    if x <= w then ui:print(x, line, (selected and bold or muted)(trunc(activity_text(inst, it), w - x + 1))) end
    inst.hit_rows[#inst.hit_rows + 1] = { x1 = 1, x2 = w, y1 = line, y2 = line, block_id = it.block_id }
  end
  return y + rows + 2
end

local HOME = rex.fs.home_dir()
local function display_directory(path)
  if type(path) ~= "string" or path == "" then return "" end
  if type(HOME) ~= "string" or HOME == "" then return path end
  if path == HOME then return "~" end
  if path:sub(1, #HOME + 1) == HOME .. "/" then return "~" .. path:sub(#HOME + 1) end
  return path
end

local function render_message(inst, ui, y, index)
  local it, w = inst.items[index], ui.width
  if inst.interact then
    ui:print(1, y, cached_style(ACCENT, nil, true, false)(string.rep("━", w)))
  else
    divider(ui, y)
  end
  local loc = item_location(inst, it)
  local heading = inst.interact and "Message [INTERACT]" or "Message"
  local heading_style = inst.interact and cached_style(ACCENT, nil, true, false) or bold
  local mode_tag = (inst.message_mode == "live" and not it.exited) and "live" or "steps"
  local vt_entry = (mode_tag == "live") and inst.vt_cache[it.block_id] or nil
  local pan_tag = (vt_entry and not inst.vt_follow) and " · pan" or ""
  local source = " · " .. mode_tag .. pan_tag .. " · " .. (it.source or "?")
  local caption = " · #" .. index .. " " .. it.agent .. (loc ~= "" and " · " .. loc or "")
  local cap_room = math.max(0, w - rex.text.width(heading) - rex.text.width(source))
  ui:print(1, y + 1, heading_style(heading), muted(fit(caption, cap_room) .. source))
  local line = y + 2
  local function write_meta(text, style)
    if line > ui.height then return end
    ui:print(3, line, style(steps_mod.shorten_path_in_text(text, math.max(1, w - 2), HOME)))
    line = line + 1
  end
  if inst.detail_open then
    local status = it.exited and "exit " .. tostring(it.exit_code or "?") or it.state
    write_meta(status .. (it.kind and " · " .. it.kind or "") .. " · pid " .. tostring(it.pid or "-"), muted)
    local id_line = (inst.scope == "all") and (it.block_id .. " · " .. (it.session_id or "-")) or it.block_id
    write_meta(id_line, muted)
    write_meta(it.cwd ~= "" and it.cwd or "-", muted)
  elseif it.cwd ~= "" and line < ui.height then
    local dir_text = "Directory · " .. display_directory(it.cwd)
    ui:print(3, line, muted(trunc(dir_text, math.max(1, w - 2))))
    line = line + 1
  end
  local avail_rows = ui.height - line + 1
  if avail_rows <= 0 then
    inst.msg_rect = nil
    return
  end

  if mode_tag == "live" then
    inst.msg_rect = { x1 = 1, y1 = line, w = w, h = avail_rows }
    if vt_entry and vt_entry.frame and vt_entry.frame.has_visible_text then
      vt_mod.render(ui, vt_entry.frame, inst.msg_rect, vt_entry.sx, vt_entry.sy, { show_cursor = true })
    else
      local clean_msg = steps_mod.strip_controls(it.msg)
      if clean_msg ~= "" then
        write_meta(clean_msg, muted)
      else
        local status = it.kind or it.state
        local time = it.updated_at_sec and os.date("%H:%M:%S", it.updated_at_sec)
        write_meta(status .. (time and " · updated " .. time or ""), dim)
      end
    end
    return
  end
  inst.msg_rect = nil

  local entries = {}
  local st = inst.live_steps[it.block_id]
  if st and st.ring then
    for i = 1, #st.ring do
      entries[#entries + 1] = st.ring[i]
    end
  end
  -- Append L1/L3 status message: urgent states (blocked/error/exited/done) check only
  -- the visible tail so narrow/short panes never hide them behind newer steps, while
  -- non-urgent working/idle messages never re-promote an already-ingested old L1 entry.
  local clean_msg = steps_mod.strip_controls(it.msg)
  if clean_msg ~= "" and not (it.source == "L3" and steps_mod.is_pure_spinner(clean_msg)) then
    local msg_key = steps_mod.step_key(clean_msg)
    local keep_urgent = it.exited or it.state == "blocked" or it.state == "error" or it.state == "done"
    local msg_kind = it.exited and "error"
      or (it.state == "error" and "error"
      or (it.state == "blocked" and "prompt"
      or (it.state == "done" and "result" or "L1")))
    if keep_urgent then
      local visible_start = math.max(1, #entries - avail_rows + 1)
      local in_visible_tail = false
      for i = #entries, visible_start, -1 do
        if steps_mod.step_key(entries[i].text) == msg_key then
          in_visible_tail = true
          break
        end
      end
      if not in_visible_tail then
        for i = #entries, 1, -1 do
          if steps_mod.step_key(entries[i].text) == msg_key then
            table.remove(entries, i)
          end
        end
        entries[#entries + 1] = { text = clean_msg, kind = msg_kind, ts = it.updated_at_sec }
      end
    else
      local already = false
      for i = #entries, 1, -1 do
        if steps_mod.step_key(entries[i].text) == msg_key then
          already = true
          break
        end
      end
      local already_ingested_l1 = (it.source == "L1" and st ~= nil
        and st.last_l1_sig == l1_signature(it.state, it.updated_at, it.msg, it.msg_from_title))
      if not already and (#entries == 0 or not already_ingested_l1) then
        entries[#entries + 1] = { text = clean_msg, kind = msg_kind, ts = it.updated_at_sec }
      end
    end
  end

  if #entries == 0 then
    local status = it.exited and "Exited with error" or it.kind or it.state
    local time = it.updated_at_sec and os.date("%H:%M:%S", it.updated_at_sec)
    write_meta(status .. (time and " · updated " .. time or ""), dim)
    return
  end

  local show_count = math.min(#entries, avail_rows)
  local first_i = #entries - show_count + 1
  local show_ts = (w >= 46)
  for i = first_i, #entries do
    local entry = entries[i]
    local is_latest = (i == #entries)
    local mark, mark_fg
    if entry.kind == "prompt" then
      mark, mark_fg = "!", BLOCKED_FG
    elseif entry.kind == "error" then
      mark, mark_fg = "✕", ERROR_FG
    elseif entry.kind == "result" then
      mark, mark_fg = "✓", DONE_FG
    elseif is_latest then
      mark, mark_fg = "›", ACCENT
    else
      mark, mark_fg = "·", MUTED_COLOR
    end
    local x = ui:print(3, line, cached_style(mark_fg, nil, is_latest, false)(mark .. " "))
    if show_ts and entry.ts then
      x = ui:print(x, line, muted(os.date("%H:%M", entry.ts) .. " "))
    end
    local room = math.max(1, w - x + 1)
    local body_style
    if is_latest then
      if entry.kind == "error" then
        body_style = cached_style(ERROR_FG, nil, true, false)
      elseif entry.kind == "prompt" then
        body_style = cached_style(BLOCKED_FG, nil, true, false)
      else
        body_style = cached_style(nil, nil, true, false)
      end
    else
      body_style = muted
    end
    ui:print(x, line, body_style(steps_mod.shorten_path_in_text(entry.text, room, HOME)))
    line = line + 1
  end
end

local function render_help(ui)
  local items = {
    { "←→ / h l / j k", "Select previous / next agent" },
    { "↑ / ↓", "Move between card rows" },
    { "Enter / Dbl-click", "Jump to target pane" },
    { "i / Click Msg", "Interact with live terminal" },
    { "Ctrl+]", "Exit Interact back to board" },
    { "m", "Toggle Message: live / steps" },
    { "H J K L / 0", "Pan/scroll live view / follow" },
    { "d / x / r", "Details / dismiss / refresh" },
    { "? / Esc / q", "Help / back / close pane" },
  }
  ui:print(1, 1, accent("Agents — Shortcuts"))
  divider(ui, 2)
  local y = 3
  for _, it in ipairs(items) do
    if y > ui.height then break end
    local k_str = rex.text.pad(it[1], 19)
    ui:print(2, y, bold(trunc(k_str, math.max(1, ui.width - 2))))
    if ui.width > 22 then
      ui:print(22, y, muted(trunc(it[2], ui.width - 22)))
    end
    y = y + 1
  end
end

local function render_board(inst, ui, sel_idx)
  local h, w = ui.height, ui.width
  inst.hit_rows = {}
  if h <= 0 or w <= 0 then inst.msg_rect = nil; return end
  if inst.help_open then
    inst.msg_rect = nil
    render_help(ui)
    return
  end
  local total = #inst.items
  if total == 0 then inst.msg_rect = nil; render_header(inst, ui); return end
  local now = os.time()
  local y = h >= 5 and render_header(inst, ui) + 1 or 1
  if h < 5 and inst.notice then
    ui:print(1, 1, cached_style(ERROR_FG, nil, true, false)(trunc(inst.notice, w)))
    y = 2
  end
  local available = h - y + 1
  if w < MIN_CARD_WIDTH or available < CARD_ROWS then
    inst.msg_rect = nil
    local first = math.max(1, sel_idx - available + 1)
    for i = first, math.min(total, first + available - 1) do
      local item = inst.items[i]
      local ry = y + i - first
      local row = ui:row(ry)
      if i == sel_idx then row:fill(sel_bg) end
      render_compact_row(row, w, item, item_location(inst, item), item.exited and "error" or item.state, inst.anim_frame, i == sel_idx, now)
      inst.hit_rows[#inst.hit_rows + 1] = { x1 = 1, x2 = w, y1 = ry, y2 = ry, block_id = item.block_id }
    end
    return
  end

  -- Always fit one complete card row. On compact/narrow panes compress Activity first
  -- so Message retains room for the live terminal stream or step timeline.
  local desired_reserve = inst.detail_open and 9 or 7
  local min_reserve = inst.detail_open and 7 or 4
  local reserve = 0
  if available >= CARD_ROWS + desired_reserve then
    reserve = desired_reserve
  elseif available >= CARD_ROWS + min_reserve then
    reserve = available - CARD_ROWS
  end
  y = render_roster(inst, ui, y, available - reserve, sel_idx, now)
  local remaining = h - y + 1
  local activity_rows = math.min(total, remaining - reserve - 2)
  if activity_rows > 0 and w >= 28 then
    y = render_activity(inst, ui, y, activity_rows, sel_idx)
  end
  if h - y + 1 >= 3 then
    render_message(inst, ui, y, sel_idx)
  else
    inst.msg_rect = nil
  end
end

local function render_footer(inst, ftr, w)
  ftr:fill(bar_bg)
  if inst.interact then
    local sel = find_item_by_id(inst, inst.selected_id)
    local target_name = sel and sel.agent or "agent"
    ftr:hints({
      { key = "Ctrl+]", label = "exit" },
      { key = "Live", label = target_name },
    })
    return
  end
  local hints = {
    { key = w < 56 and "↑↓" or "←→↑↓", label = "move" },
    { key = "Enter", label = "jump" },
    { key = "i", label = "interact" },
  }
  if w >= 48 then hints[#hints + 1] = { key = "m", label = inst.message_mode == "live" and "steps" or "live" } end
  if w >= 58 then hints[#hints + 1] = { key = "d", label = inst.detail_open and "less" or "info" } end
  if w >= 68 then hints[#hints + 1] = { key = "x", label = "clear" } end
  if w >= 80 then hints[#hints + 1] = { key = "r", label = "refresh" } end
  if w >= 74 then hints[#hints + 1] = { key = "?", label = "help" } end
  hints[#hints + 1] = { key = "q", label = "quit" }
  ftr:hints(hints)
end

-- Subscribe once globally to Rex invalidation events.
local STRUCTURAL_EVENTS = {
  block_created = true,
  block_closed = true,
  window_created = true,
  window_closed = true,
  window_label_changed = true,
  session_created = true,
  session_closed = true,
  session_destroyed = true,
  session_label_changed = true,
}
local NOISE_EVENTS = {
  ["terminal.title_changed"] = true,
  ["terminal.pwd_changed"] = true,
  ["terminal.bell"] = true,
  ["terminal.progress_report"] = true,
  ["terminal.desktop_notification"] = true,
  ["terminal.size_changed"] = true,
}
local WATCHED_EVENTS = {
  "terminal.program_status_changed",
  "terminal.program_status_removed",
  "terminal.process_changed",
  "terminal.child_exited",
  "terminal.pwd_changed",
  "terminal.bell",
  "terminal.title_changed",
  "terminal.progress_report",
  "terminal.desktop_notification",
  "terminal.size_changed",
  "block_created",
  "block_closed",
  "window_created",
  "window_closed",
  "window_label_changed",
  "session_created",
  "session_closed",
  "session_destroyed",
  "session_label_changed",
}

local function capture_push_anchor(inst, ev_name, ev_bid, payload)
  if not ev_bid or not inst.tracked[ev_bid] or type(payload) ~= "table" then return end
  local now_sec = os.time()
  if ev_name == "terminal.program_status_changed" then
    local rec = payload.record or payload
    if type(rec) ~= "table" then return end
    local text, from_title = format_l1_message(rec.title, rec.msg)
    if from_title and rec.progress == nil then
      text = ""
    else
      text = steps_mod.strip_controls(text)
    end
    if text ~= "" then
      local st = get_live_state(inst, ev_bid, true)
      local sig_key = l1_signature(rec.state, rec.updated_at, text, from_title)
      if st.last_l1_sig ~= sig_key then
        local kind = rec.state == "error" and "error"
          or (rec.state == "blocked" and "prompt"
          or (rec.state == "done" and "result" or "L1"))
        local pushed = steps_mod.push_anchor(st, text, kind, "L1", now_sec)
        st.last_l1_sig = sig_key
        if pushed and ev_bid == inst.selected_id then
          inst.last_live_fp = steps_mod.fingerprint(st)
          inst.render_seq = inst.render_seq + 1
          inst.block:redraw()
        end
      end
    end
  elseif ev_name == "terminal.progress_report" then
    local pct = tonumber(payload.progress)
    local pstate = payload.state
    if pct and pct >= 0 and pct <= 100 and pstate ~= "remove" then
      local label = (pstate == "error") and ("Progress error " .. tostring(math.floor(pct)) .. "%")
        or ("Progress " .. tostring(math.floor(pct)) .. "%")
      local st = get_live_state(inst, ev_bid, true)
      if steps_mod.push_anchor(st, label, pstate == "error" and "error" or "step", "progress", now_sec)
        and ev_bid == inst.selected_id then
        inst.last_live_fp = steps_mod.fingerprint(st)
        inst.render_seq = inst.render_seq + 1
        inst.block:redraw()
      end
    end
  elseif ev_name == "terminal.desktop_notification" then
    local title = steps_mod.strip_controls(payload.title or "")
    local body = steps_mod.strip_controls(payload.body or "")
    local text = (title ~= "" and body ~= "") and (title .. ": " .. body) or (body ~= "" and body or title)
    if text ~= "" then
      local st = get_live_state(inst, ev_bid, true)
      if steps_mod.push_anchor(st, text, "result", "notify", now_sec) and ev_bid == inst.selected_id then
        inst.last_live_fp = steps_mod.fingerprint(st)
        inst.render_seq = inst.render_seq + 1
        inst.block:redraw()
      end
    end
  end
end

for _, ev_name in ipairs(WATCHED_EVENTS) do
  rex.on(ev_name, function(payload)
    local ev_sid = payload and payload.session_id
    local ev_bid = payload and payload.block_id
    local is_structural = STRUCTURAL_EVENTS[ev_name] == true
    local is_noise = NOISE_EVENTS[ev_name] == true
    local is_proc_or_exit = (ev_name == "terminal.process_changed" or ev_name == "terminal.child_exited")
    if ev_bid and (is_proc_or_exit or ev_name == "block_closed" or ev_name == "terminal.program_status_changed" or ev_name == "terminal.program_status_removed") then
      shared_proc_cache[ev_bid] = nil
      l3_cache[ev_bid] = nil
    end
    if is_structural and ev_sid then
      shared_view_cache[ev_sid] = nil
    end
    if ev_name == "window_closed" or ev_name == "session_closed" or ev_name == "session_destroyed" then
      prune_shared_caches(mono_now())
    end
    for _, inst in pairs(instances) do
      if not inst.closed then
        if ev_name == "terminal.size_changed" and ev_bid and inst.vt_cache[ev_bid] then
          inst.vt_cache[ev_bid].sz_t = 0
          if ev_bid == inst.selected_id then inst.vt_next_poll = 0 end
        elseif ev_name == "block_closed" and ev_bid then
          drop_vt_state(inst, ev_bid)
          if ev_bid == inst.selected_id then
            if inst.live_timer then
              cancel_timer(inst.live_timer)
              inst.live_timer = nil
              inst.live_timer_mode = nil
            end
            if inst.vt_followup_timer then
              cancel_timer(inst.vt_followup_timer)
              inst.vt_followup_timer = nil
            end
            exit_interact(inst)
          end
        elseif (ev_name == "window_closed" or ev_name == "session_closed" or ev_name == "session_destroyed") then
          if inst.live_timer then
            cancel_timer(inst.live_timer)
            inst.live_timer = nil
            inst.live_timer_mode = nil
          end
          if inst.vt_followup_timer then
            cancel_timer(inst.vt_followup_timer)
            inst.vt_followup_timer = nil
          end
        end
        local scope_match = (inst.scope == "all") or not ev_sid or ev_sid == inst.session_id
        if scope_match then
          capture_push_anchor(inst, ev_name, ev_bid, payload)
          -- Skip unrelated shell title/pwd/bell/progress/notify churn unless this pane is a tracked agent.
          local relevant = is_structural or not is_noise or not ev_bid or (inst.tracked[ev_bid] ~= nil) or (inst.retained_errors[ev_bid] ~= nil)
          if relevant then
            if is_proc_or_exit then inst.force_l3 = true end
            inst.stats.events = inst.stats.events + 1
            schedule_refresh(inst)
          end
        end
      end
    end
  end)
end

-- Verify live scope membership and uncached process-tree agent identity before any input forwarding.
local function verify_live_agent_target(inst, expected_bind)
  local bind = expected_bind or inst.interact_target
  if not bind then
    local item = find_item_by_id(inst, inst.selected_id)
    if not item or item.exited or not item.session_id or item.session_id == "" then
      return nil, "no_live_target"
    end
    bind = {
      block_id = item.block_id,
      session_id = item.session_id,
      agent = item.agent,
      pid = item.pid,
    }
  end
  local bid = bind.block_id
  if not bid or bid == "" then return nil, "no_live_target" end

  local live_sid
  if inst.scope == "tab" then
    local host_sid, _, host_w = locate_host(inst, true)
    if not host_sid or not host_w then return nil, "out_of_scope" end
    local in_tab = false
    for _, blk in ipairs(list_window_blocks(host_w)) do
      if blk.block_id == bid then
        in_tab = true
        break
      end
    end
    if not in_tab then return nil, "out_of_scope" end
    live_sid = host_sid
  elseif inst.scope == "session" then
    local host_sid, host_view = locate_host(inst, true)
    if not host_sid or not host_view then return nil, "out_of_scope" end
    if not find_block_in_view(host_view, bid) then return nil, "out_of_scope" end
    live_sid = host_sid
  else
    if bind.session_id and bind.session_id ~= "" then
      local view = session_view(bind.session_id, true)
      if find_block_in_view(view, bid) then
        live_sid = bind.session_id
      end
    end
    if not live_sid then
      local st, resolved_sid = resolve_block_session(bid)
      if st == "resolved" and resolved_sid then
        ensure_attached_all()
        local view = session_view(resolved_sid, true)
        if find_block_in_view(view, bid) then
          live_sid = resolved_sid
        end
      end
    end
    if not live_sid then return nil, "pane_closed" end
  end

  -- Always read live uncached process tree to catch execv() / shell exit / agent swap immediately.
  local proc_info = rex.call("block.method", {
    session_id = live_sid,
    block_id = bid,
    method = "process",
  })
  if not proc_info then
    shared_proc_cache[bid] = nil
    return nil, "pane_closed"
  end
  local live_agent, matched_proc, tree_pids = identify_agent(proc_info)
  if not live_agent then
    shared_proc_cache[bid] = nil
    return nil, "agent_gone"
  end
  if bind.agent and live_agent ~= bind.agent then
    shared_proc_cache[bid] = nil
    return nil, "agent_changed"
  end
  -- Require bound agent PID to remain present in the live process tree (allows normal child subprocesses).
  if bind.pid and not ((matched_proc and matched_proc.pid == bind.pid) or tree_pids[bind.pid] == true) then
    shared_proc_cache[bid] = nil
    return nil, "agent_changed"
  end
  shared_proc_cache[bid] = { t = mono_now(), v = proc_info }
  return {
    block_id = bid,
    session_id = live_sid,
    agent = live_agent,
    pid = (matched_proc and matched_proc.pid) or bind.pid,
  }, nil
end

local function fail_interact(inst, b, reason)
  local notice = "Pane closed"
  if reason == "out_of_scope" then
    notice = "Pane moved out of scope"
  elseif reason == "agent_gone" then
    notice = "Agent exited"
  elseif reason == "agent_changed" then
    notice = "Agent changed"
  elseif reason == "no_live_target" then
    notice = "Select a live agent to interact"
  end
  exit_interact(inst, notice)
  if reason ~= "no_live_target" then
    schedule_refresh(inst)
  end
  if b then b:redraw() end
  return notice
end

local function set_message_mode(inst, mode)
  if mode ~= "live" and mode ~= "steps" then return { ok = false, message_mode = inst.message_mode } end
  if inst.message_mode == mode then return { ok = true, message_mode = inst.message_mode } end
  inst.message_mode = mode
  if mode == "steps" then exit_interact(inst) end
  inst.vt_next_poll = 0
  sample_selected_active(inst, false)
  sync_live_timer(inst)
  inst.render_seq = inst.render_seq + 1
  inst.block:redraw()
  return { ok = true, message_mode = inst.message_mode, interact = inst.interact }
end

local function set_interact(inst, enabled)
  if not enabled then
    if exit_interact(inst) then inst.block:redraw() end
    return { ok = true, interact = false, message_mode = inst.message_mode }
  end
  if inst.help_open then inst.help_open = false end
  local target, reason = verify_live_agent_target(inst, nil)
  if not target then
    fail_interact(inst, inst.block, reason)
    return { ok = false, interact = false, reason = reason }
  end
  if inst.message_mode ~= "live" then
    inst.message_mode = "live"
  end
  inst.interact = true
  inst.interact_target = target
  inst.notice = nil
  inst.vt_poll_interval = VT_INTERACT_POLL_SEC
  inst.vt_next_poll = 0
  sample_selected_vt(inst, false)
  sync_live_timer(inst)
  inst.render_seq = inst.render_seq + 1
  inst.block:redraw()
  return { ok = true, interact = true, message_mode = inst.message_mode }
end

local function pan_vt(inst, dx, dy, follow)
  if inst.message_mode ~= "live" then return false end
  if follow == true then
    inst.vt_follow = true
    inst.vt_pan_x, inst.vt_pan_y = 0, 0
  else
    local ent = inst.selected_id and inst.vt_cache[inst.selected_id]
    local max_x = ent and ent.max_x or 0
    local max_y = ent and ent.max_y or 0
    inst.vt_follow = false
    inst.vt_pan_x = math.max(0, math.min(max_x, (inst.vt_pan_x or 0) + math.floor(dx or 0)))
    inst.vt_pan_y = math.max(0, math.min(max_y, (inst.vt_pan_y or 0) + math.floor(dy or 0)))
  end
  inst.vt_next_poll = 0
  sample_selected_vt(inst, false)
  inst.render_seq = inst.render_seq + 1
  inst.block:redraw()
  return true
end

local function forward_key_to_target(inst, ev)
  local target, reason = verify_live_agent_target(inst, inst.interact_target)
  if not target then
    fail_interact(inst, inst.block, reason)
    return false
  end
  local k = type(ev.key) == "string" and ev.key or ""
  local txt = type(ev.text) == "string" and ev.text or ""
  local has_mod = k:find("ctrl+", 1, true) or k:find("alt+", 1, true)
    or k:find("super+", 1, true) or k:find("cmd+", 1, true)
  local part
  if txt ~= "" and not has_mod then
    part = { text = txt }
  elseif k ~= "" then
    part = { key = (k == "esc" and "escape" or k) }
  else
    return false
  end
  local res = rex.call("block.method", {
    session_id = target.session_id,
    block_id = target.block_id,
    method = "input",
    args = { parts = { part } },
  })
  if not res then
    fail_interact(inst, inst.block, "pane_closed")
    return false
  end
  inst.vt_follow = true
  schedule_vt_followup(inst)
  return true
end

local function handle_key(b, ev)
  if type(ev) ~= "table" then return false end
  local inst = get_or_init_instance(b)
  local k = type(ev.key) == "string" and ev.key or ""
  local ch = type(ev.text) == "string" and ev.text or ""
  local k_low = k:lower()

  if inst.interact then
    if k_low == "ctrl+]" or k_low == "ctrl+bracketright" then
      set_interact(inst, false)
      return true
    end
    forward_key_to_target(inst, ev)
    return true
  end

  if k_low == "j" or k_low == "right" or k_low == "l" then
    if ch == "J" or ch == "L" or k_low == "shift+j" or k_low == "shift+l" then
      if inst.message_mode == "live" then
        pan_vt(inst, (ch == "L" or k_low == "shift+l") and 8 or 0, (ch == "J" or k_low == "shift+j") and 3 or 0, false)
        return true
      end
    end
    move_selection(inst, 1)
    return true
  elseif k_low == "k" or k_low == "left" or k_low == "h" then
    if ch == "K" or ch == "H" or k_low == "shift+k" or k_low == "shift+h" then
      if inst.message_mode == "live" then
        pan_vt(inst, (ch == "H" or k_low == "shift+h") and -8 or 0, (ch == "K" or k_low == "shift+k") and -3 or 0, false)
        return true
      end
    end
    move_selection(inst, -1)
    return true
  elseif k_low == "shift+j" then
    return pan_vt(inst, 0, 3, false)
  elseif k_low == "shift+k" then
    return pan_vt(inst, 0, -3, false)
  elseif k_low == "shift+h" then
    return pan_vt(inst, -8, 0, false)
  elseif k_low == "shift+l" then
    return pan_vt(inst, 8, 0, false)
  elseif k_low == "pagedown" then
    local _, mh = estimate_msg_size(inst)
    return pan_vt(inst, 0, math.max(1, math.floor(mh / 2)), false)
  elseif k_low == "pageup" then
    local _, mh = estimate_msg_size(inst)
    return pan_vt(inst, 0, -math.max(1, math.floor(mh / 2)), false)
  elseif k == "0" or ch == "0" then
    return pan_vt(inst, 0, 0, true)
  elseif k_low == "down" then
    move_selection(inst, 1, true)
    return true
  elseif k_low == "up" then
    move_selection(inst, -1, true)
    return true
  elseif k_low == "enter" then
    local result = jump_to_item(inst)
    if result.ok and result.board_layer_id and not inst.image_target then b:close() end
    return true
  elseif k_low == "i" and ch ~= "I" then
    set_interact(inst, true)
    return true
  elseif k_low == "m" and ch ~= "M" then
    set_message_mode(inst, inst.message_mode == "live" and "steps" or "live")
    return true
  elseif k_low == "d" then
    inst.detail_open = not inst.detail_open
    inst.render_seq = inst.render_seq + 1
    b:redraw()
    return true
  elseif k == "?" or ch == "?" then
    inst.help_open = not inst.help_open
    inst.render_seq = inst.render_seq + 1
    b:redraw()
    return true
  elseif k_low == "esc" or k_low == "escape" then
    if inst.help_open then
      inst.help_open = false
      inst.render_seq = inst.render_seq + 1
      b:redraw()
    elseif inst.detail_open then
      inst.detail_open = false
      inst.render_seq = inst.render_seq + 1
      b:redraw()
    elseif inst.scope == "all" and not inst.image_target then
      b:close()
    end
    return true
  elseif k_low == "x" then
    dismiss_item(inst)
    return true
  elseif k_low == "r" then
    inst.notice = nil
    refresh_instance(inst, true)
    inst.render_seq = inst.render_seq + 1
    b:redraw()
    return true
  elseif k_low == "q" then
    b:close()
    return true
  end
  return false
end

local bt = rex.block_type{
  name = FLAVOR,
  title = "Agents",
  description = "Live status of coding agents across a tab, session, or all Rex sessions",
  key = handle_key,
  draw = function(b, ui)
    local inst = get_or_init_instance(b)
    if inst.width ~= ui.width or inst.height ~= ui.height then
      inst.render_seq = inst.render_seq + 1
    end
    local drawn_seq = inst.render_seq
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

    inst.images = inst.image_target and not b.options.text_only and {} or nil
    local board, ftr = ui:cut_bottom(1)
    local sel_idx = sync_selection(inst)
    render_board(inst, board, sel_idx)
    render_footer(inst, ftr, ui.width)
    inst.draw_seq = drawn_seq
  end,
  close = function(b)
    local inst = instances[b.id]
    if not inst then return end
    inst.closed = true
    inst.interact = false
    inst.interact_target = nil
    inst.swallow_mouse_gesture = nil
    inst.stats.closed = inst.stats.closed + 1
    cancel_timer(inst.debounce_timer)
    cancel_timer(inst.fallback_timer)
    cancel_timer(inst.live_timer)
    cancel_timer(inst.vt_followup_timer)
    cancel_timer(inst.anim_timer)
    inst.debounce_timer = nil
    inst.fallback_timer = nil
    inst.live_timer = nil
    inst.live_timer_mode = nil
    inst.vt_followup_timer = nil
    inst.anim_timer = nil
    inst.debounce_armed = false
    inst.live_steps = {}
    inst.live_order = {}
    inst.vt_cache = {}
    inst.vt_order = {}
    inst.msg_rect = nil
    inst.stats.live_format_targets = {}
    last_closed_stats[b.id] = inst.stats
    last_closed_order[#last_closed_order + 1] = b.id
    if #last_closed_order > MAX_CLOSED_STATS then
      local old_id = table.remove(last_closed_order, 1)
      if old_id then last_closed_stats[old_id] = nil end
    end
    instances[b.id] = nil
    if next(instances) == nil then
      shared_view_cache = {}
      shared_proc_cache = {}
      l3_cache = {}
    end
  end,
}

bt.on.resize = function(b, ev)
  local inst = get_or_init_instance(b)
  if type(ev) == "table" then
    if ev.width then inst.width = ev.width end
    if ev.height then inst.height = ev.height end
    inst.mode = (inst.width < 60) and "narrow" or "wide"
  end
  inst.vt_next_poll = 0
  inst.render_seq = inst.render_seq + 1
  b:redraw()
end

bt.on.paste = function(b, ev)
  local inst = get_or_init_instance(b)
  if not inst.interact or type(ev) ~= "table" or type(ev.text) ~= "string" then
    return false
  end
  local target, reason = verify_live_agent_target(inst, inst.interact_target)
  if not target then
    fail_interact(inst, b, reason)
    return true
  end
  local res = rex.call("block.method", {
    session_id = target.session_id,
    block_id = target.block_id,
    method = "input",
    args = { parts = { { paste = ev.text } } },
  })
  if not res then
    fail_interact(inst, b, "pane_closed")
    return true
  end
  inst.vt_follow = true
  schedule_vt_followup(inst)
  return true
end

local function target_mouse_reporting(sid, bid)
  local res = rex.call("block.method", { session_id = sid, block_id = bid, method = "modes" })
  if not res or type(res.modes) ~= "table" then return false end
  for _, m in ipairs(res.modes) do
    if m.set and (m.number == 1000 or m.number == 1002 or m.number == 1003) then
      return true
    end
  end
  return false
end

local function forward_wheel_event(inst, b, x, y, dx, dy, mods)
  local r = inst.msg_rect
  local in_msg = (inst.message_mode == "live" and r and x and y
    and x >= r.x1 and x <= r.x1 + r.w - 1
    and y >= r.y1 and y <= r.y1 + r.h - 1)
  if not in_msg then return false, "out_of_msg" end
  if not inst.interact then
    pan_vt(inst, dx ~= 0 and (dx > 0 and 4 or -4) or 0, dy ~= 0 and (dy > 0 and 3 or -3) or 0, false)
    return true, nil
  end
  local target, reason = verify_live_agent_target(inst, inst.interact_target)
  if not target then
    fail_interact(inst, b, reason)
    return false, reason
  end
  local ent = inst.vt_cache[target.block_id]
  local tx0 = math.floor(x - r.x1) + (ent and ent.sx or 0)
  local ty0 = math.floor(y - r.y1) + (ent and ent.sy or 0)
  if target_mouse_reporting(target.session_id, target.block_id) then
    local payload = { x = tx0, y = ty0, delta_y = dy, delta_x = dx }
    if type(mods) == "string" and mods ~= "" then payload.mods = mods end
    rex.call("block.event", {
      session_id = target.session_id,
      block_id = target.block_id,
      event = { type = "wheel", payload = payload },
    })
    schedule_vt_followup(inst)
  else
    pan_vt(inst, dx ~= 0 and (dx > 0 and 4 or -4) or 0, dy ~= 0 and (dy > 0 and 3 or -3) or 0, false)
  end
  return true, nil
end

bt.on.mouse = function(b, ev)
  if type(ev) ~= "table" then return false end
  local inst = get_or_init_instance(b)
  local kind, x, y = ev.kind, tonumber(ev.x), tonumber(ev.y)
  if inst.help_open then
    if kind == "press" and ev.button == "left" then
      inst.help_open = false
      inst.render_seq = inst.render_seq + 1
      b:redraw()
      return true
    end
    return false
  end

  -- Swallow the remainder (motion/release) of the click gesture that entered Interact mode.
  if inst.swallow_mouse_gesture then
    if kind == "move" or kind == "motion" or kind == "drag" then
      return true
    elseif kind == "release" then
      inst.swallow_mouse_gesture = nil
      return true
    elseif kind == "press" then
      inst.swallow_mouse_gesture = nil
    end
  end

  local r = inst.msg_rect
  local in_msg = (inst.message_mode == "live" and r and x and y
    and x >= r.x1 and x <= r.x1 + r.w - 1
    and y >= r.y1 and y <= r.y1 + r.h - 1)

  if in_msg then
    if not inst.interact then
      if kind == "press" and ev.button == "left" then
        -- First click focuses into Interact mode without forwarding (swallows full gesture).
        local res = set_interact(inst, true)
        if res and res.interact then
          inst.swallow_mouse_gesture = { button = ev.button or "left" }
        end
        return true
      elseif kind == "wheel" then
        local dy = tonumber(ev.dy) or 0
        local dx = tonumber(ev.dx) or 0
        if dy ~= 0 or dx ~= 0 then
          pan_vt(inst, dx ~= 0 and (dx > 0 and 4 or -4) or 0, dy ~= 0 and (dy > 0 and 3 or -3) or 0, false)
          return true
        end
      end
    else
      local target, reason = verify_live_agent_target(inst, inst.interact_target)
      if not target then
        fail_interact(inst, b, reason)
        return true
      end
      local ent = inst.vt_cache[target.block_id]
      local sx = ent and ent.sx or 0
      local sy = ent and ent.sy or 0
      local tx0 = math.floor(x - r.x1) + sx
      local ty0 = math.floor(y - r.y1) + sy
      if kind == "wheel" then
        local dy = tonumber(ev.dy) or 0
        local dx = tonumber(ev.dx) or 0
        if dy ~= 0 or dx ~= 0 then
          forward_wheel_event(inst, b, x, y, dx, dy, ev.mods)
        end
        return true
      else
        local action
        if kind == "press" then
          action = "press"
        elseif kind == "release" then
          action = "release"
        elseif kind == "move" or kind == "motion" or kind == "drag" then
          action = "motion"
        end
        if action then
          local payload = { action = action, button = ev.button or "left", x = tx0, y = ty0 }
          if type(ev.mods) == "string" and ev.mods ~= "" then payload.mods = ev.mods end
          rex.call("block.event", {
            session_id = target.session_id,
            block_id = target.block_id,
            event = { type = "mouse", payload = payload },
          })
          schedule_vt_followup(inst)
        end
        return true
      end
    end
  end

  if kind == "wheel" then
    local dy = tonumber(ev.dy)
    if dy and dy ~= 0 then
      move_selection(inst, dy > 0 and 1 or -1)
      return true
    end
    return false
  end
  if kind == "release" and inst.interact then
    return true
  end
  if kind == "press" and ev.button == "left" and x and y then
    local exited = false
    if inst.interact then
      exited = exit_interact(inst)
    end
    for _, h in ipairs(inst.hit_rows or {}) do
      if x >= h.x1 and x <= h.x2 and y >= h.y1 and y <= h.y2 then
        local now_m = mono_now()
        local is_double = (inst.last_click_id == h.block_id) and (now_m - inst.last_click_t <= DOUBLE_CLICK_SEC)
        inst.selected_id = h.block_id
        inst.last_click_id = h.block_id
        inst.last_click_t = now_m
        inst.vt_follow, inst.vt_pan_x, inst.vt_pan_y = true, 0, 0
        inst.vt_next_poll = 0
        inst.notice = nil
        sample_selected_active(inst, false)
        sync_live_timer(inst)
        inst.render_seq = inst.render_seq + 1
        if is_double then
          local result = jump_to_item(inst, h.block_id)
          if result.ok and result.board_layer_id and not inst.image_target then b:close() end
        else
          b:redraw()
        end
        return true
      end
    end
    if exited then
      b:redraw()
      return true
    end
  end
  return false
end

-- Report the image slots reserved during the latest draw.
bt.methods["image_frame"] = {
  description = "Return the presentation block ID, interact state, and current PNG placements.",
  run = function(b)
    local inst = get_or_init_instance(b)
    return {
      target = inst.image_target,
      seq = inst.render_seq,
      draw_seq = inst.draw_seq,
      interact = inst.interact == true,
      message_mode = inst.message_mode,
      msg_rect = inst.msg_rect,
      images = rex.json.array(inst.images or {}),
    }
  end,
}

bt.methods["set_message_mode"] = {
  description = "Switch Message panel between live terminal stream and steps summary.",
  args = { mode = "string" },
  run = function(b, args)
    return set_message_mode(get_or_init_instance(b), args.mode)
  end,
}

bt.methods["set_interact"] = {
  description = "Enter or exit Interact mode for the selected live agent.",
  args = { enabled = "boolean" },
  run = function(b, args)
    return set_interact(get_or_init_instance(b), args.enabled == true)
  end,
}

bt.methods["vt_pan"] = {
  description = "Pan or scroll the live terminal Message viewport, or re-enable follow mode.",
  args = { dx = "number?", dy = "number?", follow = "boolean?" },
  run = function(b, args)
    local inst = get_or_init_instance(b)
    local ok = pan_vt(inst, args.dx, args.dy, args.follow)
    return {
      ok = ok,
      vt_follow = inst.vt_follow == true,
      vt_pan_x = inst.vt_pan_x,
      vt_pan_y = inst.vt_pan_y,
    }
  end,
}

bt.methods["interact_write"] = {
  description = "Forward raw terminal bytes to the bound live agent while in Interact mode.",
  args = { data = "string" },
  run = function(b, args)
    local inst = get_or_init_instance(b)
    if not inst.interact then return { ok = false, reason = "not_interacting" } end
    local target, reason = verify_live_agent_target(inst, inst.interact_target)
    if not target then
      fail_interact(inst, b, reason)
      return { ok = false, reason = reason }
    end
    local res = rex.call("block.method", {
      session_id = target.session_id,
      block_id = target.block_id,
      method = "write",
      args = { data = args.data or "" },
    })
    if not res then
      fail_interact(inst, b, "pane_closed")
      return { ok = false, reason = "write_failed" }
    end
    inst.vt_follow = true
    schedule_vt_followup(inst)
    return { ok = true, bytes_written = res.bytes_written }
  end,
}

bt.methods["interact_paste"] = {
  description = "Forward a bracketed-paste-aware paste payload to the bound live agent.",
  args = { text = "string" },
  run = function(b, args)
    local inst = get_or_init_instance(b)
    if not inst.interact then return { ok = false, reason = "not_interacting" } end
    local target, reason = verify_live_agent_target(inst, inst.interact_target)
    if not target then
      fail_interact(inst, b, reason)
      return { ok = false, reason = reason }
    end
    local res = rex.call("block.method", {
      session_id = target.session_id,
      block_id = target.block_id,
      method = "input",
      args = { parts = { { paste = args.text or "" } } },
    })
    if not res then
      fail_interact(inst, b, "pane_closed")
      return { ok = false, reason = "paste_failed" }
    end
    inst.vt_follow = true
    schedule_vt_followup(inst)
    return { ok = true, bytes_written = res.bytes_written }
  end,
}

bt.methods["interact_wheel"] = {
  description = "Forward horizontal or vertical wheel input at 1-based viewport coordinates.",
  args = { x = "number", y = "number", delta_x = "number?", delta_y = "number?", mods = "string?" },
  run = function(b, args)
    local inst = get_or_init_instance(b)
    local ok, reason = forward_wheel_event(
      inst, b, tonumber(args.x), tonumber(args.y),
      tonumber(args.delta_x) or 0, tonumber(args.delta_y) or 0, args.mods
    )
    return { ok = ok, reason = reason }
  end,
}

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
    refresh_instance(inst, true)
    inst.render_seq = inst.render_seq + 1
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
          exit_interact(inst)
          inst.vt_follow, inst.vt_pan_x, inst.vt_pan_y = true, 0, 0
          inst.vt_next_poll = 0
          sample_selected_active(inst, false)
          sync_live_timer(inst)
          inst.render_seq = inst.render_seq + 1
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
        exit_interact(inst)
        inst.vt_follow, inst.vt_pan_x, inst.vt_pan_y = true, 0, 0
        inst.vt_next_poll = 0
        sample_selected_active(inst, false)
        sync_live_timer(inst)
        inst.render_seq = inst.render_seq + 1
        b:redraw()
        return { ok = true, selected_id = inst.selected_id }
      end
      return { ok = false, selected_id = inst.selected_id }
    end
    return { ok = false, selected_id = inst.selected_id }
  end,
}

bt.methods["toggle_detail"] = {
  description = "Toggle extra details about the selected agent.",
  run = function(b)
    local inst = get_or_init_instance(b)
    inst.detail_open = not inst.detail_open
    inst.render_seq = inst.render_seq + 1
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
