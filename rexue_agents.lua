-- Rexue Agents block plugin: live view of coding agents across a tab, session, or all Rex sessions.
local steps_mod = dofile(rex.fs.script_dir() .. "/rexue_agents_steps.lua")
local theme = dofile(rex.fs.script_dir() .. "/rexue_theme.lua")
local HOME = rex.fs.home_dir()
local vt_mod = dofile(rex.fs.script_dir() .. "/rexue_agents_vt.lua")
local dev = dofile(rex.fs.script_dir() .. "/rexue_agents_dev.lua")
local TERMINAL = "com.superlogical.terminal"
local FLAVOR = "rexue.agents.view"
local MAX = {
  EXITED_ERRORS = 20,
  CLOSED_STATS = 64,
  SHARED_VIEW_CACHE = 64,
  SHARED_PROC_CACHE = 256,
  L3_CACHE = 256,
  LIVE_STEP_PANES = 64,
}
local DEBOUNCE_SEC = 0.1
local FALLBACK_SEC = 2.0
local LIVE_SAMPLE_SEC = 0.5
local VT = {
  TICK_SEC = 0.05,
  INTERACT_POLL_SEC = 0.05,
  INTERACT_IDLE_SEC = 0.15,
  ACTIVE_POLL_SEC = 0.08,
  QUIET_POLL_SEC = 0.25,
  IDLE_POLL_SEC = 0.5,
  FORMAT_MAX_BYTES = 32768,
  BLOB_MAX_PAGES = 16,
  FOLLOWUP_SEC = 0.025,
}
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

-- Memoized style cache so redraws and animation frames never allocate new style objects.
local style_cache = {}
local color_key = theme.color_key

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

-- Zero-RGB symbolic terminal-theme palette for "ansi" mode.
-- Rex resolves "default" and { light = i, dark = i + 8 } dynamically on OSC 997 / set_theme switches.
local function build_ansi_palette()
  local S = theme.safe_style
  local ansi = theme.ansi
  local red, green, yellow = ansi(1), ansi(2), ansi(3)
  local blue, magenta, cyan = ansi(4), ansi(5), ansi(6)
  local p = {
    is_cyber     = false,
    canvas       = S{},
    surface      = S{},
    chrome       = S{},
    elevated     = S{},
    plain        = S{},
    strong       = S{ bold = true },
    dim          = S{ dim = true },
    rule         = S{ dim = true },
    wire_glow    = S{ fg = blue },
    accent       = S{ fg = blue, bold = true },
    accent_plain = S{ fg = blue },
    working      = S{ fg = green, bold = true },
    working_dim  = S{ fg = green },
    done         = S{ fg = cyan, bold = true },
    done_dim     = S{ fg = cyan },
    warn         = S{ fg = yellow, bold = true },
    warn_plain   = S{ fg = yellow },
    err          = S{ fg = red, bold = true },
    err_plain    = S{ fg = red },
    tool_verb    = S{ fg = magenta, bold = true },
    tool_verb_d  = S{ fg = magenta },

    tag_edge     = S{ fg = blue, bold = true },
    tag_body     = S{ fg = blue, reverse = true, bold = true },
    dock_bg      = S{},
    dock_err_bg  = S{},
    dock_key_edge = S{ fg = magenta, bold = true },
    dock_key_body = S{ fg = magenta, reverse = true, bold = true },
    dock_label   = S{ bold = true },
    dock_dim     = S{ dim = true },
    dock_ok      = S{ fg = green, bold = true },
    dock_ok_dim  = S{ fg = green },
    dock_err     = S{ fg = red, reverse = true, bold = true },
    foot_key     = S{ bold = true },
    foot_label   = S{ dim = true },

    badge_action   = S{ fg = yellow, reverse = true, bold = true },
    badge_err      = S{ fg = red, reverse = true, bold = true },
    badge_stale    = S{ fg = yellow, reverse = true },
    badge_work     = S{ fg = green, bold = true },
    badge_done     = S{ fg = cyan, bold = true },
    badge_idle     = S{ dim = true },
    badge_scroll   = S{ fg = blue, reverse = true },
    badge_interact = S{ fg = blue, reverse = true, bold = true },

    cue_action   = S{ fg = yellow, reverse = true, bold = true },
    cue_err      = S{ fg = red, reverse = true, bold = true },
    cue_stale    = S{ fg = yellow, underline = true, bold = true },
    cue_subtle   = S{ fg = blue, underline = true },
    cue_dismiss  = S{ fg = red, underline = true, bold = true },

    rail_action  = S{ fg = yellow, bold = true },
    rail_err     = S{ fg = red, bold = true },
    rail_work    = S{ fg = green },
    rail_done    = S{ fg = cyan },
    rail_reply   = S{ fg = blue },
    rail_idle    = S{ dim = true },

    bar_fill     = S{ fg = green },
    bar_err      = S{ fg = red },
    bar_empty    = S{ dim = true },
    bar_stale    = S{ fg = yellow },
    bar_done     = S{ fg = cyan },

    sel_row      = S{ reverse = true },
    sel_row_bold = S{ reverse = true, bold = true },
    sel_marks = {
      working_hi  = S{ fg = green, reverse = true, bold = true },
      working_lo  = S{ fg = green, reverse = true },
      blocked_hi  = S{ fg = red, reverse = true, bold = true },
      blocked_lo  = S{ fg = yellow, reverse = true, bold = true },
      error       = S{ fg = red, reverse = true, bold = true },
      done_unread = S{ fg = cyan, reverse = true, bold = true },
      done        = S{ fg = cyan, reverse = true },
      muted       = S{ reverse = true },
    },
    agent = {},
    agent_by_name = {},
  }
  p.state = {
    blocked = p.warn_plain,
    error   = p.err_plain,
    working = p.working_dim,
    done    = p.done_dim,
    idle    = p.dim,
    unknown = p.dim,
  }
  p.state_sel = {
    blocked = p.warn,
    error   = p.err,
    working = p.working,
    done    = p.done,
    idle    = p.plain,
    unknown = p.plain,
  }
  for i = 1, 6 do
    local c = ansi(i)
    p.agent[i] = {
      normal    = S{ fg = c, bold = true },
      underline = S{ fg = c, bold = true, underline = true },
      pill      = S{ fg = c, reverse = true, bold = true },
      edge      = S{ fg = c },
    }
  end
  return p
end

-- NIGHTWIRE / Daylight Cyber / Adaptive TrueColor palettes.
local function build_cyber_palette(t)
  local S = theme.safe_style
  local bg = t.bg_void
  local ink_on_neon = t.ink_on_neon
  local p = {
    is_cyber     = true,
    tokens       = t,
    canvas       = S{ fg = t.ink_primary, bg = bg },
    surface      = S{ fg = t.ink_primary, bg = t.bg_surface },
    chrome       = S{ fg = t.ink_secondary, bg = t.bg_chrome },
    elevated     = S{ fg = t.ink_primary, bg = t.bg_elevated },
    plain        = S{ fg = t.ink_primary, bg = bg },
    strong       = S{ fg = t.ink_primary, bg = bg, bold = true },
    dim          = S{ fg = t.ink_muted, bg = bg },
    rule         = S{ fg = t.wire_dim, bg = bg },
    wire_glow    = S{ fg = t.wire_glow, bg = bg },
    wire_chrome  = S{ fg = t.wire_glow, bg = t.bg_chrome },
    accent       = S{ fg = t.cyan, bg = bg, bold = true },
    accent_plain = S{ fg = t.cyan, bg = bg },
    working      = S{ fg = t.acid, bg = bg, bold = true },
    working_dim  = S{ fg = t.acid_dim, bg = bg },
    done         = S{ fg = t.cyan, bg = bg, bold = true },
    done_dim     = S{ fg = t.cyan_dim, bg = bg },
    warn         = S{ fg = t.amber, bg = bg, bold = true },
    warn_plain   = S{ fg = t.amber, bg = bg },
    err          = S{ fg = t.crimson, bg = bg, bold = true },
    err_plain    = S{ fg = t.crimson, bg = bg },
    tool_verb    = S{ fg = t.violet, bg = bg, bold = true },
    tool_verb_d  = S{ fg = t.violet, bg = bg },

    hdr_strong   = S{ fg = t.ink_primary, bg = t.bg_chrome, bold = true },
    hdr_dim      = S{ fg = t.ink_muted, bg = t.bg_chrome },
    hdr_sec      = S{ fg = t.ink_secondary, bg = t.bg_chrome },
    hdr_accent   = S{ fg = t.cyan, bg = t.bg_chrome, bold = true },
    hdr_warn     = S{ fg = t.amber, bg = t.bg_chrome, bold = true },
    hdr_work     = S{ fg = t.acid, bg = t.bg_chrome, bold = true },
    hdr_done     = S{ fg = t.cyan_dim, bg = t.bg_chrome },
    hdr_err      = S{ fg = t.crimson, bg = t.bg_chrome, bold = true },

    tag_edge     = S{ fg = t.cyan, bg = bg },
    tag_body     = S{ fg = ink_on_neon, bg = t.cyan, bold = true },
    hdr_tag_edge = S{ fg = t.cyan, bg = t.bg_chrome },
    dock_bg      = S{ fg = t.ink_primary, bg = t.bg_chrome },
    dock_err_bg  = S{ fg = t.crimson, bg = t.bg_err },
    dock_key_edge = S{ fg = t.magenta, bg = t.bg_chrome },
    dock_key_body = S{ fg = ink_on_neon, bg = t.magenta, bold = true },
    dock_label   = S{ fg = t.ink_primary, bg = t.bg_chrome, bold = true },
    dock_dim     = S{ fg = t.ink_muted, bg = t.bg_chrome },
    dock_ok      = S{ fg = t.acid, bg = t.bg_chrome, bold = true },
    dock_ok_dim  = S{ fg = t.acid_dim, bg = t.bg_chrome },
    dock_err     = S{ fg = t.crimson, bg = t.bg_err, bold = true },
    dock_err_key_edge = S{ fg = t.crimson, bg = t.bg_err },
    dock_err_key_body = S{ fg = ink_on_neon, bg = t.crimson, bold = true },
    dock_err_label    = S{ fg = t.ink_primary, bg = t.bg_err, bold = true },
    dock_err_wire     = S{ fg = t.crimson, bg = t.bg_err },
    foot_key     = S{ fg = t.cyan, bg = t.bg_elevated, bold = true },
    foot_label   = S{ fg = t.ink_muted, bg = t.bg_chrome },

    badge_action   = S{ fg = ink_on_neon, bg = t.amber, bold = true },
    badge_err      = S{ fg = ink_on_neon, bg = t.crimson, bold = true },
    badge_stale    = S{ fg = t.amber, bg = t.bg_warn, bold = true },
    badge_work     = S{ fg = t.acid, bg = bg, bold = true },
    badge_done     = S{ fg = t.cyan, bg = bg, bold = true },
    badge_idle     = S{ fg = t.ink_muted, bg = bg },
    badge_scroll   = S{ fg = ink_on_neon, bg = t.cyan, bold = true },
    badge_interact = S{ fg = ink_on_neon, bg = t.magenta, bold = true },

    cue_action   = S{ fg = ink_on_neon, bg = t.amber, bold = true },
    cue_err      = S{ fg = ink_on_neon, bg = t.crimson, bold = true },
    cue_stale    = S{ fg = t.amber, bg = t.bg_warn, bold = true, underline = true },
    cue_subtle   = S{ fg = t.cyan, bg = bg, underline = true },
    cue_dismiss  = S{ fg = t.crimson, bg = bg, underline = true, bold = true },

    rail_action  = S{ fg = t.amber, bg = bg, bold = true },
    rail_err     = S{ fg = t.crimson, bg = bg, bold = true },
    rail_work    = S{ fg = t.acid, bg = bg },
    rail_done    = S{ fg = t.cyan, bg = bg },
    rail_reply   = S{ fg = t.cyan_dim, bg = bg },
    rail_idle    = S{ fg = t.wire_dim, bg = bg },

    bar_fill     = S{ fg = t.acid, bg = bg },
    bar_err      = S{ fg = t.crimson, bg = bg },
    bar_empty    = S{ fg = t.wire_dim, bg = bg },
    bar_stale    = S{ fg = t.amber, bg = bg },
    bar_done     = S{ fg = t.cyan, bg = bg },

    sel_row      = S{ fg = t.ink_primary, bg = t.bg_sel_focus },
    sel_row_bold = S{ fg = t.ink_primary, bg = t.bg_sel_focus, bold = true },
    sel_dim      = S{ fg = t.ink_secondary, bg = t.bg_sel_focus },
    sel_rail     = S{ fg = t.cyan, bg = t.bg_sel_focus, bold = true },
    sel_marks = {
      working_hi  = S{ fg = t.acid, bg = t.bg_sel_focus, bold = true },
      working_lo  = S{ fg = t.acid_dim, bg = t.bg_sel_focus },
      blocked_hi  = S{ fg = t.crimson, bg = t.bg_sel_focus, bold = true },
      blocked_lo  = S{ fg = t.amber, bg = t.bg_sel_focus, bold = true },
      error       = S{ fg = t.crimson, bg = t.bg_sel_focus, bold = true },
      done_unread = S{ fg = t.cyan, bg = t.bg_sel_focus, bold = true },
      done        = S{ fg = t.cyan_dim, bg = t.bg_sel_focus },
      muted       = S{ fg = t.ink_secondary, bg = t.bg_sel_focus },
    },
    agent = {},
    agent_by_name = {},
    hdr_agent = {},
  }
  p.state = {
    blocked = p.warn_plain,
    error   = p.err_plain,
    working = p.working_dim,
    done    = p.done_dim,
    idle    = p.dim,
    unknown = p.dim,
  }
  p.state_sel = {
    blocked = p.warn,
    error   = p.err,
    working = p.working,
    done    = p.done,
    idle    = p.plain,
    unknown = p.plain,
  }
  for i = 1, 6 do
    local c = t.fallback_agents[i]
    p.agent[i] = {
      normal    = S{ fg = c, bg = bg, bold = true },
      underline = S{ fg = c, bg = bg, bold = true, underline = true },
      pill      = S{ fg = ink_on_neon, bg = c, bold = true },
      edge      = S{ fg = c, bg = bg },
    }
    p.hdr_agent[i] = S{ fg = c, bg = t.bg_chrome, bold = true }
  end
  for name, c in pairs(t.agents) do
    p.agent_by_name[name] = {
      normal    = S{ fg = c, bg = bg, bold = true },
      underline = S{ fg = c, bg = bg, bold = true, underline = true },
      pill      = S{ fg = ink_on_neon, bg = c, bold = true },
      edge      = S{ fg = c, bg = bg },
      dock      = S{ fg = c, bg = t.bg_chrome, bold = true },
      hex       = c,
    }
  end
  return p
end

local palettes = {
  auto  = build_cyber_palette(theme.tokens("auto")),
  dark  = build_cyber_palette(theme.tokens("dark")),
  light = build_cyber_palette(theme.tokens("light")),
  ansi  = build_ansi_palette(),
}
local active_scheme = theme.DEFAULT_SCHEME
local P = palettes[active_scheme]
local MSG_P = P

local function activate_palette(scheme)
  active_scheme = theme.normalize_scheme(scheme)
  P = palettes[active_scheme]
  MSG_P = P
  return P
end

-- Keep the same CLI ANSI slots in the roster, activity feed, and Dev strip.
local AGENT_ANSI = {
  grok     = 1,
  codex    = 2,
  agy      = 3,
  claude   = 4,
  opencode = 5,
  pi       = 6,
}
local FALLBACK_ANSI = { 4, 2, 5, 6, 3, 1 }

local function hash_name(s)
  local h = 7
  for i = 1, #s do
    h = (h * 31 + s:byte(i)) % 4294967296
  end
  return h
end

local function agent_ansi_index(agent, state)
  if state == "error" then return 1 end
  if state == "unknown" then return 4 end
  local idx = AGENT_ANSI[agent]
  if idx then return idx end
  return FALLBACK_ANSI[(hash_name(tostring(agent or "agent")) % #FALLBACK_ANSI) + 1]
end

local function agent_style(agent, variant)
  local named = P.agent_by_name and P.agent_by_name[agent]
  if named then return named[variant or "normal"] end
  return P.agent[agent_ansi_index(agent)][variant or "normal"]
end

-- In agy the queen occupies 12×6 terminal cells and each member occupies 6×3.
-- Rex's Lua frame accepts styled text. Draw at that size with single-cell blocks.
local QUEEN_WIDTH, QUEEN_ROWS = 12, 6
local BEE_WIDTH, CARD_ROWS, MIN_CARD_WIDTH = 6, 3, 28
local CARD_TEXT = 2 + BEE_WIDTH + 1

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
-- Short Dev strips need a whole crown, not a crop of the six-row queen.
local queen_sprites = {
  [6] = QUEEN,
  [5] = {
    "....g.....", "..g.g.g...", "..ccrcc.ee", ".ohhhkewe.", ".hHHhkmkmo",
    "hhEhhkmkmo", "hbmmmkmkso", ".mmsmkmso.", "..ssskso..", "...oooo...",
  },
  [4] = {
    ".g.g.g..", ".ccrcc.e", ".hHhkewe", "hhHhkmko",
    "hEhhkmko", "hbmmkmso", ".mssks..", "..ooo...",
  },
  [3] = { "g.g.g.", "ccrcc.", "hHhkwe", "hEhkmo", "hbmks.", ".sso.." },
}
local queen_cells = {}
local function ensure_queen_cells(rows, scheme)
  local sc = theme.normalize_scheme(scheme or active_scheme)
  local key = sc .. ":" .. tostring(rows)
  if queen_cells[key] then return queen_cells[key] end
  local palette = theme.queen_colors(sc)
  local pal = palettes[sc] or palettes.auto
  local canvas_bg = pal.is_cyber and pal.tokens.bg_void or nil
  local sprite, cells = queen_sprites[rows], {}
  for row = 1, rows do
    local upper, lower = sprite[2 * row - 1], sprite[2 * row]
    for col = 1, #upper do
      local a = palette[upper:sub(col, col)]
      local b = palette[lower:sub(col, col)]
      if a or b then
        local ch = color_key(a) == color_key(b) and "█" or (a and "▀" or "▄")
        cells[#cells + 1] = { col - 1, row - 1, cached_style(a or b, (a and b) or canvas_bg, false, false)(ch) }
      end
    end
  end
  queen_cells[key] = cells
  return cells
end

local function draw_queen(inst, frame, x, y, rows)
  if inst.images then
    inst.images[#inst.images + 1] = { agent = "queen", pose = 1, x = x, y = y, cols = rows * 2, rows = rows }
    return
  end
  local cells = ensure_queen_cells(rows, active_scheme)
  for i = 1, #cells do
    local c = cells[i]
    frame:print(x + c[1], y + c[2], c[3])
  end
end

-- Quadrants keep the antennae, wing tips, eye and stinger distinct at six columns.
-- Each pose is built once. Only the top row changes between the two flight frames.
local bee_cache = {}
local function member_bee(agent, state, frame)
  local flying = state == "working" or state == "blocked"
  local down = flying and frame == 1
  local sc = active_scheme
  local key = table.concat({ sc, agent, state, down and "1" or "0" }, "|")
  if bee_cache[key] then return bee_cache[key] end

  local quiet = state == "idle" or state == "unknown"
  local body, hi, ink, wing, edge, canvas_bg
  if P.is_cyber then
    local t = P.tokens
    canvas_bg = t.bg_void
    local named = (t.bee_agents and t.bee_agents[agent]) or t.agents[agent]
    if state == "error" then
      body = t.crimson
      hi = t.bee_err_hi
    elseif state == "unknown" then
      body = t.cyan_dim
      hi = t.cyan
    else
      local idx = agent_ansi_index(agent, state)
      body = named or (t.fallback_bee_agents and t.fallback_bee_agents[idx]) or t.fallback_agents[idx]
      hi = quiet and t.ink_muted or body
    end
    ink = t.bee_ink
    wing = t.cyan
    edge = t.cyan_dim
  else
    local idx = agent_ansi_index(agent, state)
    body = idx
    hi = quiet and idx or (idx + 8)
    ink = 0
    wing = { light = 6, dark = 14 }
    edge = { light = 4, dark = 6 }
  end
  local function cell(ch, fg, back, is_dim)
    return cached_style(fg, back or canvas_bg, false, is_dim)(ch)
  end
  local blank = cell(" ")
  local tip_l = cell("▖", P.is_cyber and P.tokens.ink_muted or nil, nil, true)
  local top = { blank, tip_l, tip_l, cell("▟", wing), cell("▜", edge), blank }
  if down then
    top[4], top[5], top[6] = cell("▄", wing), cell("▄", edge), cell("▖", edge)
  elseif not flying and state ~= "error" then
    top[4], top[5] = cell("▄", edge), cell("▄", wing)
  end
  local face = state == "idle" and "▄" or "▖"
  if state == "idle" then top[1] = cell("z", P.is_cyber and P.tokens.ink_muted or nil, nil, true) end
  local middle = {
    cell("▗", body, nil, quiet), cell(face, ink, hi), cell("▘", hi, body),
    cell("█", ink, ink), cell("█", body, body, quiet), cell("▖", P.is_cyber and P.tokens.ink_muted or nil, nil, true),
  }
  local bottom = { blank, cell("▀", body, nil, true), cell("▀", body, nil, true), cell("▀", ink), cell("▀", body, nil, true), blank }
  if state == "error" then
    top = { blank, cell("▄", body, nil, true), cell("▄", body, nil, true), cell("▄", ink), cell("▄", body, nil, true), blank }
    middle[1], middle[2], middle[3], middle[6] = cell("▝", body, nil, quiet), cell("▘", ink, hi), cell("▖", hi, body), cell("▘", P.is_cyber and P.tokens.ink_muted or nil, nil, true)
    bottom = { blank, cell("▘", P.is_cyber and P.tokens.ink_muted or nil, nil, true), cell("▘", P.is_cyber and P.tokens.ink_muted or nil, nil, true), cell("▜", wing), cell("▟", edge), blank }
  end
  local bee = { top, middle, bottom }
  bee_cache[key] = bee
  return bee
end

local mark_cache = {}
local function state_mark(state, anim_frame, unread, is_sel)
  local key = active_scheme .. "|" .. (state or "unknown") .. (anim_frame == 1 and "1" or "0") .. (unread and "u" or "_") .. (is_sel and "s" or "_")
  local cached = mark_cache[key]
  if cached then return cached end
  local out
  if is_sel then
    local sm = P.sel_marks
    if state == "working" then
      out = (anim_frame == 1) and sm.working_lo("•") or sm.working_hi("●")
    elseif state == "blocked" then
      out = (anim_frame == 1) and sm.blocked_lo("!") or sm.blocked_hi("!")
    elseif state == "error" then
      out = sm.error("✕")
    elseif state == "done" then
      out = unread and sm.done_unread("●") or sm.done("✓")
    elseif state == "idle" then
      out = sm.muted("○")
    else
      out = sm.muted("?")
    end
  elseif state == "working" then
    out = (anim_frame == 1) and P.working_dim("•") or P.working("●")
  elseif state == "blocked" then
    out = (anim_frame == 1) and P.warn("!") or P.err("!")
  elseif state == "error" then
    out = P.err("✕")
  elseif state == "done" then
    out = unread and P.done("●") or P.done_dim("✓")
  elseif state == "idle" then
    out = P.dim("○")
  else
    out = P.dim("?")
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
  local msg, from_title = steps_mod.format_l1_message(best.title, best.msg)
  return {
    state = state,
    kind = kind,
    title = best.title,
    raw_msg = best.msg,
    progress = best.progress,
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

-- L3: conservative screen-tail fallback ONLY when L1 records are empty.
local function parse_l3_fallback(sid, bid, previous_viewport)
  local content = read_active_viewport_tail(sid, bid)
  return steps_mod.classify_l3_viewport(content ~= previous_viewport and content or "")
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
  prune_cache_table(shared_view_cache, now_m, PROBE_CACHE_SEC, MAX.SHARED_VIEW_CACHE)
  prune_cache_table(shared_proc_cache, now_m, PROBE_CACHE_SEC, MAX.SHARED_PROC_CACHE)
  prune_cache_table(l3_cache, now_m, L3_COOLDOWN_SEC, MAX.L3_CACHE)
end

local function mono_now()
  if rex.time and type(rex.time.monotonic) == "function" then
    return rex.time.monotonic()
  end
  return os.time()
end

local cached_local_host_id = nil
local function get_local_host_id()
  if cached_local_host_id ~= nil then return cached_local_host_id end
  local st = rex.call("server.status")
  cached_local_host_id = (st and st.host_id) or false
  return cached_local_host_id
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

local function probe_process(sid, bid, now_m, force)
  local cached = shared_proc_cache[bid]
  if not force and cached and now_m - cached.t < PROBE_CACHE_SEC then return cached.v end
  local info = rex.call("block.method", { session_id = sid, block_id = bid, method = "process" })
  shared_proc_cache[bid] = { t = now_m, v = info }
  return info
end

local function is_live_allowed(inst)
  return inst ~= nil and inst.dev_owner ~= nil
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
  local dev_owner = scope == "session" and opts and opts.dev_owner or nil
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
    dev_main = scope == "session" and opts and opts.dev_main or nil,
    dev_owner = dev_owner,
    width = 80,
    height = 24,
    mode = "wide",
    detail_open = false,
    help_open = false,
    scheme = theme.normalize_scheme(opts and opts.scheme or theme.DEFAULT_SCHEME),
    msg_scroll = 0,
    msg_max_scroll = 0,
    msg_expanded = false,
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
    message_mode = dev_owner and "live" or "steps",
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
    vt_poll_interval = VT.ACTIVE_POLL_SEC,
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
  if inst.dev_owner then dev.bind(inst, instances[inst.dev_owner]) end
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
  while #inst.live_order > MAX.LIVE_STEP_PANES do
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
  while #inst.vt_order > MAX.LIVE_STEP_PANES do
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
  inst.vt_poll_interval = VT.ACTIVE_POLL_SEC
  if notice then inst.notice = notice; changed = true end
  if changed then
    inst.render_seq = inst.render_seq + 1
  end
  return changed
end

local function estimate_msg_size(inst)
  if inst.dev_owner then return inst.width, math.max(1, inst.height - 1) end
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
      max_bytes = VT.FORMAT_MAX_BYTES,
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
    for _ = 1, VT.BLOB_MAX_PAGES do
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
local find_block_in_view, schedule_refresh, activate_dev, refresh_dev_view
local function sample_selected_vt(inst, trigger_redraw)
  if inst.closed or not is_live_allowed(inst) or not inst.interact then return false end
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
    inst.vt_poll_interval = inst.interact and VT.INTERACT_POLL_SEC or VT.ACTIVE_POLL_SEC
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
    inst.vt_poll_interval = (quiet > 2.0) and VT.INTERACT_IDLE_SEC or VT.INTERACT_POLL_SEC
  elseif quiet > 1.5 then
    inst.vt_poll_interval = VT.IDLE_POLL_SEC
  elseif quiet > 0.5 then
    inst.vt_poll_interval = VT.QUIET_POLL_SEC
  end
  return false
end

-- Steps samples only the selected pane and never sends it input.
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
  -- Selection and live ticks can run before the next roster scan after a process change.
  -- Never feed a replacement's viewport into the previous process's transcript.
  local agent, proc = identify_agent(probe_process(item.session_id, target_bid, mono_now()))
  if not proc or agent ~= item.agent or proc.pid ~= item.pid then
    schedule_refresh(inst)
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
  if content == item.previous_viewport then
    content = ""
  else
    item.previous_viewport = nil
  end
  local now_sec = os.time()
  -- Revalidate first. Revoking a transcript must not discard this tick's new viewport.
  local previous_session = st.bound_session_id
  steps_mod.ingest_local_stream(st, item, now_sec, { is_remote = item.is_remote == true, home_dir = HOME })
  steps_mod.ingest_frame(st, item.agent, content, now_sec)
  if previous_session and previous_session ~= st.bound_session_id then
    inst.msg_scroll, inst.msg_max_scroll = 0, 0
  end
  local fp = steps_mod.fingerprint(st, item, now_sec)
  if fp ~= inst.last_live_fp then
    inst.last_live_fp = fp
    if trigger_redraw then
      inst.render_seq = inst.render_seq + 1
      inst.stats.live_redraws = inst.stats.live_redraws + 1
      inst.block:redraw()
    end
    return true
  end
  return false
end

local function sample_selected_active(inst, trigger_redraw)
  if is_live_allowed(inst) and inst.message_mode == "live" then
    return sample_selected_vt(inst, trigger_redraw)
  end
  return sample_selected_live(inst, trigger_redraw)
end

local function schedule_vt_followup(inst)
  if inst.closed or not is_live_allowed(inst) or inst.message_mode ~= "live" then return end
  inst.vt_next_poll = 0
  if inst.vt_followup_timer then return end
  inst.vt_followup_timer = inst.block:after(VT.FOLLOWUP_SEC, function()
    inst.vt_followup_timer = nil
    if inst.closed or not is_live_allowed(inst) or inst.message_mode ~= "live" then return end
    sample_selected_vt(inst, true)
  end)
end

local function sync_live_timer(inst)
  if inst.dev_main then return end
  local item = not inst.closed and find_item_by_id(inst, inst.selected_id) or nil
  local active = item ~= nil and not item.exited and (not inst.dev_owner or inst.interact)
  if not active then
    if inst.live_timer then
      cancel_timer(inst.live_timer)
      inst.live_timer = nil
      inst.live_timer_mode = nil
    end
    return
  end
  local want_mode = (is_live_allowed(inst) and inst.message_mode == "live") and "live" or "steps"
  if inst.live_timer and inst.live_timer_mode == want_mode then return end
  if inst.live_timer then
    cancel_timer(inst.live_timer)
    inst.live_timer = nil
  end
  inst.live_timer_mode = want_mode
  if want_mode == "live" then
    inst.live_timer = inst.block:every(VT.TICK_SEC, function()
      if inst.closed or not is_live_allowed(inst) or inst.message_mode ~= "live" then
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
        inst.vt_next_poll = now_m + (inst.vt_poll_interval or VT.ACTIVE_POLL_SEC)
      end
    end)
  else
    inst.live_timer = inst.block:every(LIVE_SAMPLE_SEC, function()
      if inst.closed or is_live_allowed(inst) or inst.message_mode ~= "steps" then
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
  while #inst.retained_order > MAX.EXITED_ERRORS do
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
  if inst.dev_main and not inst.selected_id then inst.selected_id = inst.dev_main end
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
  local local_host = get_local_host_id()
  local now_m = mono_now()
  for _, blk in ipairs(list_window_blocks(w)) do
    local bid = blk.block_id
    if bid ~= inst.block_id and bid ~= inst.image_target and blk.creator_name == TERMINAL then
      seen_blocks[bid] = true
      local proc_info = probe_process(target_sid, bid, now_m, force_probe)
      if proc_info and proc_info.last_exit then
        exit_by_block[bid] = proc_info.last_exit
      end
      local agent, matched_proc, tree_pids = identify_agent(proc_info)
      if agent then
        seen_agents[bid] = true
        local prev = inst.tracked[bid] or inst.retained_errors[bid]
        local fg = proc_info.foreground
        local pid = matched_proc.pid
        local cwd = (fg and fg.cwd) or matched_proc.cwd or ""
        local replaced = prev and (prev.agent ~= agent or (prev.pid and pid and prev.pid ~= pid))
        -- An exec can change the process before the terminal repaints or replaces its OSC record.
        local previous_viewport = prev and prev.previous_viewport
        local previous_status = prev and prev.previous_status
        if remove_retained_error(inst, bid) or replaced then
          local old = inst.live_steps[bid]
          previous_viewport = previous_viewport or (old and old.last_raw)
          previous_status = prev.updated_at or previous_status
          drop_live_state(inst, bid)
          inst.dismissed_done[bid] = nil
          prev = nil  -- The previous process's timestamp and unread state do not apply.
          if bid == inst.selected_id then
            if inst.interact then exit_interact(inst, "Agent changed") end
            inst.vt_follow, inst.vt_pan_x, inst.vt_pan_y = true, 0, 0
            inst.msg_rect = nil
            inst.msg_scroll, inst.msg_max_scroll = 0, 0
            inst.last_live_fp = ""
          end
        end
        local sig = parse_l1_status(target_sid, bid, tree_pids)
        if sig and previous_status and sig.updated_at == previous_status then sig = nil end
        if not sig then
          local cached_l3 = l3_cache[bid]
          if not force_probe and not inst.force_l3 and cached_l3 and cached_l3.agent == agent
            and cached_l3.pid == pid and now_m - cached_l3.t < L3_COOLDOWN_SEC then
            sig = cached_l3.v
          else
            inst.stats.l3_format_calls = inst.stats.l3_format_calls + 1
            sig = parse_l3_fallback(target_sid, bid, previous_viewport)
            l3_cache[bid] = { t = now_m, v = sig, agent = agent, pid = pid }
          end
        else
          previous_status = nil
          l3_cache[bid] = nil
        end
        local subproc = nil
        if fg and matched_proc and fg.pid and matched_proc.pid and fg.pid ~= matched_proc.pid then
          local raw_sub = (fg.name and fg.name ~= "" and fg.name) or (fg.argv0 or "")
          raw_sub = raw_sub:gsub("^%-", ""):match("^(%S+)") or ""
          subproc = basename(raw_sub)
          if subproc == "" then subproc = nil end
        end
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
          subproc = subproc,
          host_id = blk.host_id,
          is_remote = (local_host == false) or (blk.host_id ~= nil and blk.host_id ~= local_host),
          pane_alive = true,
          updated_at = sig.updated_at,
          updated_at_sec = updated_at_sec,
          previous_viewport = previous_viewport,
          previous_status = previous_status,
          unread = unread,
          done_key = done_key,
          exited = false,
        }
        local st_live = not inst.dev_main and get_live_state(inst, bid, sig.source == "L1")
        if st_live then steps_mod.sync_identity(st_live, item) end
        if sig.source == "L1" and st_live then
          steps_mod.ingest_l1(st_live, {
            state = sig.state,
            kind = sig.kind,
            title = sig.title,
            msg = sig.raw_msg,
            progress = sig.progress,
            updated_at = sig.updated_at,
            updated_at_sec = updated_at_sec,
          }, now_sec)
        end
        if st_live then
          st_live.subproc = subproc
          st_live.exited = false
          st_live.exit_code = nil
          st_live.exit_error = nil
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
  inst.vt_cache, inst.vt_order = {}, {}
  cancel_timer(inst.vt_followup_timer)
  inst.vt_followup_timer = nil
  inst.msg_rect = nil
  exit_interact(inst)
  inst.last_live_fp = ""
  inst.stats.live_format_targets = {}
  inst.selected_id = nil
  inst.notice = nil
end

local function refresh_instance(inst, force_probe)
  if inst.closed then return false end
  if inst.dev_owner then return refresh_dev_view(inst, force_probe) end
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
        if not inst.dev_main and not still_open and is_error_exit then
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

  -- Keep Rex tab/pane order in the strip. Changing urgency must not shuffle bees.
  if not inst.dev_main then sort_items(live_items) end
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
  local selected_changed = inst.selected_id ~= prev_selected
  if inst.interact and (not sel_item or sel_item.exited or selected_changed) then
    exit_interact(inst)
  end
  if selected_changed then
    inst.msg_scroll, inst.msg_max_scroll = 0, 0
    inst.vt_follow, inst.vt_pan_x, inst.vt_pan_y = true, 0, 0
    inst.vt_next_poll = 0
  end
  if not inst.dev_main and sel_item and not sel_item.exited then
    local sample = selected_changed or force_probe
    local st = get_live_state(inst, inst.selected_id, true)
    if selected_changed then steps_mod.on_select(st, now_sec) end
    sample = sample or st.last_raw == nil
    if sample then sample_selected_active(inst, false) end
  end
  sync_live_timer(inst)
  sync_anim_timer(inst)
  prune_shared_caches(mono_now())

  -- Lightweight fingerprint covering all display-affecting fields to skip redundant redraws on idle ticks.
  local sel_st_now = inst.selected_id and inst.live_steps[inst.selected_id] or nil
  local sel_live_fp = sel_item and steps_mod.fingerprint(sel_st_now, sel_item, now_sec) or ""
  local sel_vt_key = ""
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
    local step_texts = steps_mod.steps_list(st, it, now_sec)
    local digest = steps_mod.build_digest(st, it, now_sec)
    digest.milestones = rex.json.array(digest.milestones or {})
    digest.blocks = rex.json.array(digest.blocks or {})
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
      subproc = it.subproc,
      pane_alive = (it.pane_alive ~= false),
      updated_at = it.updated_at,
      age = format_age(now_sec, it.updated_at_sec),
      unread = it.unread == true,
      exited = it.exited == true,
      exit_code = it.exit_code,
      steps = rex.json.array(step_texts),
      digest = digest,
    }
  end
  local live_targets_copy = {}
  for k, v in pairs(inst.stats.live_format_targets) do
    live_targets_copy[k] = v
  end
  return {
    session_id = inst.session_id,
    scope = inst.scope,
    dev_main = inst.dev_main,
    workspace_id = inst.workspace and inst.workspace.block_id,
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
    scheme = inst.scheme or theme.DEFAULT_SCHEME,
    msg_scroll = inst.msg_scroll or 0,
    msg_scrolled = (inst.msg_scroll or 0) > 0,
    msg_max_scroll = inst.msg_max_scroll or 0,
    msg_expanded = inst.msg_expanded == true,
    selected_id = inst.selected_id,
    anim_frame = inst.anim_frame,
    animating = (inst.anim_timer ~= nil),
    counts = inst.dev_owner and count_items(inst.items) or inst.counts,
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

schedule_refresh = function(inst)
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

-- Apply the same mode and selection rules to keys, mouse and controller calls.
local function select_agent(inst, bid)
  if inst.dev_main then
    inst.selected_id, inst.notice = bid, nil
    inst.render_seq = inst.render_seq + 1
    return
  end
  if inst.dev_owner then return end
  exit_interact(inst)
  if inst.selected_id ~= bid then
    inst.msg_scroll, inst.msg_max_scroll = 0, 0
    inst.msg_rect = nil
    inst.selected_id = bid
  end
  inst.vt_follow, inst.vt_pan_x, inst.vt_pan_y = true, 0, 0
  inst.vt_next_poll = 0
  inst.notice = nil
  if inst.message_mode == "steps" then
    steps_mod.on_select(get_live_state(inst, bid, true), os.time())
  end
  sample_selected_active(inst, false)
  sync_live_timer(inst)
  inst.render_seq = inst.render_seq + 1
end

local function move_selection(inst, delta, by_row)
  if #inst.items == 0 then return end
  local cur = sync_selection(inst)
  local columns = 1
  if by_row then
    if inst.dev_main then columns = dev.grid(inst).columns
    elseif not is_compact_board(inst) then columns = board_columns(inst.width) end
  end
  local row = math.floor((cur - 1) / columns) + delta
  if row < 0 or row * columns >= #inst.items then return end
  local next_i = math.min(#inst.items, cur + delta * columns)
  select_agent(inst, inst.items[next_i].block_id)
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
  if inst.dev_owner then return { ok = false, reason = "workspace" } end
  if not target_id then return { ok = false, reason = "no_selection" } end
  if inst.dev_main then return activate_dev(inst, target_id) end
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

-- Scope rendering helpers to keep the plugin chunk below Rex Lua's register limit.
local draw_agents
do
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
  local col = r:print(1, 1, is_sel and P.sel_row_bold("▸") or P.plain(" "))
  col = r:print(col, 1, state_mark(sprite_state, anim_frame, it.unread, is_sel))
  local age = format_age(now_sec, it.updated_at_sec)
  local age_w = rex.text.width(age)
  -- Always preserve at least 1 column gap before age.
  local right_x = math.max(col + 3, w - age_w + 1)

  local s_plain = is_sel and P.sel_row or P.plain
  local s_dim = is_sel and P.sel_row or P.dim
  local s_agent = is_sel and P.sel_row_bold or agent_style(it.agent, "normal")

  local agent_w = (w < 42) and 5 or 7
  local loc_w = (w < 42) and 7 or 9
  col = r:print(col, 1, s_plain(" "))
  local max_text_x = (age ~= "" and right_x <= w) and (right_x - 1) or (w + 1)
  if col < max_text_x then
    col = r:print(col, 1, s_agent(trunc(it.agent, math.min(agent_w, max_text_x - col))))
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
    r:print(right_x, 1, s_dim(age))
  end
end

-- Labels may include intentional spacing between separately styled runs.
local function fit(text, width)
  if width < 1 then return "" end
  if rex.text.width(text) <= width then return text end
  return rex.text.truncate(text, width, "…")
end

local function print_runs(ui, x, y, max_w, runs)
  local cx, rem = x, max_w
  for i = 1, #runs do
    if rem <= 0 then break end
    local run = runs[i]
    local text = run[1]
    if text and text ~= "" then
      local w = rex.text.width(text)
      if w > rem then
        text = fit(text, rem)
        w = rex.text.width(text)
      end
      if w > 0 then
        cx = ui:print(cx, y, run[2](text))
        rem = rem - w
      end
    end
  end
  return cx
end

local function divider(ui, y)
  ui:print(1, y, P.rule(string.rep("─", ui.width)))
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

local function counts_runs(c, compact, space_only)
  local sep = space_only and " " or " · "
  local items
  if compact then
    items = {
      { c.needs_action .. "!", c.needs_action > 0 and P.warn or P.dim },
      { c.working .. "●", c.working > 0 and P.working_dim or P.dim },
      { c.done .. "✓", c.done > 0 and P.done_dim or P.dim },
      { c.idle .. "○", P.dim },
    }
    if c.unknown and c.unknown > 0 then
      items[#items + 1] = { c.unknown .. "?", P.dim }
    end
  else
    items = {}
    if c.needs_action > 0 then
      items[#items + 1] = { c.needs_action == 1 and "1 needs action" or c.needs_action .. " need action", P.warn }
    end
    items[#items + 1] = { c.working .. " working", c.working > 0 and P.working_dim or P.dim }
    if c.done > 0 then items[#items + 1] = { c.done .. " done", P.done_dim } end
    if c.idle > 0 then items[#items + 1] = { c.idle .. " idle", P.dim } end
    if c.unknown > 0 then items[#items + 1] = { c.unknown .. " unknown", P.dim } end
  end
  local runs = {}
  for i = 1, #items do
    if i > 1 then runs[#runs + 1] = { sep, P.dim } end
    runs[#runs + 1] = items[i]
  end
  return runs
end

local function header_title(inst)
  if inst.scope == "tab" then
    return inst.window_label ~= "" and ("Tab · " .. inst.window_label) or "Tab",
      "No running agents in this tab"
  elseif inst.scope == "session" then
    return inst.session_label ~= "" and ("Session · " .. inst.session_label) or "Session",
      "No running agents in this session"
  end
  return "All sessions", "No running agents across sessions"
end

-- Single-line summary header for narrow Dev strips. Keep the session on the
-- left and use compact counts if the full labels would crowd it out.
local function dev_summary_line(inst, ui, title)
  local w = ui.width
  if P.is_cyber then ui:fill(P.chrome) end
  local err_st = P.is_cyber and P.hdr_err or P.err
  local acc_st = P.is_cyber and P.hdr_accent or P.accent
  local wire_st = P.is_cyber and P.wire_chrome or P.rule
  local pad = w >= 24 and 1 or 0
  local x0, x_right, iw = 1 + pad, w - pad, w - 2 * pad
  if inst.notice then
    ui:print(x0, 1, err_st(trunc(inst.notice, iw)))
    return
  end
  local label = "♛ " .. title
  local room = iw - math.min(20, rex.text.width(label)) - 2
  local compact = rex.text.width(counts_text(inst.counts)) > room
  local runs = counts_runs(inst.counts, compact, compact)
  if P.is_cyber then
    local mapped = {}
    for _, r in ipairs(runs) do
      local st = r[2]
      if st == P.warn then st = P.hdr_warn
      elseif st == P.working_dim or st == P.working then st = P.hdr_work
      elseif st == P.done_dim or st == P.done then st = P.hdr_done
      else st = P.hdr_dim end
      mapped[#mapped + 1] = { r[1], st }
    end
    runs = mapped
  end
  local size = 0
  for _, run in ipairs(runs) do size = size + rex.text.width(run[1]) end
  if size > room and inst.session_label ~= "" then
    label = "♛ " .. inst.session_label
    room = iw - math.min(7, rex.text.width(label)) - 2
  end
  if size > room then
    ui:print(x0, 1, acc_st(fit(label, iw)))
    return
  end
  local pos = ui:print(x0, 1, acc_st(fit(label, iw - size - 2)))
  local gap = (x_right - size) - pos - 1
  if gap > 0 then ui:print(pos + 1, 1, wire_st(string.rep(P.is_cyber and "┄" or "─", gap))) end
  print_runs(ui, x_right - size + 1, 1, size, runs)
end

local function render_header(inst, ui)
  local w, h = ui.width, ui.height
  local empty = #inst.items == 0
  local rows = (w >= 60 and h >= 34 or empty and w >= 30 and h >= QUEEN_ROWS) and QUEEN_ROWS or 0
  if inst.dev_main then
    -- Leave enough text beside a scaled queen for “Session · <name>”.
    local limit = math.max(3, math.floor((w - 18) / 2))
    rows = w >= 22 and h >= 3 and math.min(h, limit, QUEEN_ROWS) or 0
  end
  local x = rows > 0 and rows * 2 + (inst.dev_main and 2 or 3) or 1
  local y = rows > 0 and 3 or 1
  if rows > 0 then
    local top = inst.dev_main and 1 + math.floor((h - rows) / 2) or 1
    draw_queen(inst, ui, 1, top, rows)
  end
  local title, empty_msg = header_title(inst)
  local available = w - x + 1
  local suffix = (not empty and not inst.notice and (available >= 25 or inst.dev_main and available >= 14))
    and "  [live]" or ""
  local live_st = (inst.anim_frame == 1) and P.working_dim or P.working
  local room = available - 6 - rex.text.width(suffix)
  local stacked = inst.dev_main and h >= 3 and room < 2 + rex.text.width(title)
  if inst.dev_main then
    local want_bar = (not empty and not inst.notice and h >= 5 and available >= 12)
    local block_h = (stacked and 3 or 2) + (want_bar and 1 or 0)
    y = 1 + math.max(0, math.floor((h - block_h) / 2))
  end
  local is_counts = not empty and not inst.notice
  local message = inst.notice or (empty and empty_msg or counts_text(inst.counts))
  if y >= h and inst.notice then
    ui:print(x, y, P.err(trunc(message, available)))
    return rows > 0 and rows or math.min(h, 2)
  end
  if stacked then
    ui:print(x, y, P.accent("Agents"), live_st(suffix))
    y = y + 1
    ui:print(x, y, P.strong(fit(title, available)))
  elseif inst.dev_main and h < 3 then
    ui:print(x, y, P.accent(fit("♛ " .. title, available)))
  else
    ui:print(x, y, P.accent("Agents"), P.strong(fit("  " .. title, room)), live_st(suffix))
  end
  local compact_counts, space_only = false, false
  if is_counts and rex.text.width(message) > available then
    compact_counts = true
    local c = inst.counts
    message = string.format("%d! · %d● · %d✓ · %d○", c.needs_action, c.working, c.done, c.idle)
    if c.unknown and c.unknown > 0 then
      message = message .. " · " .. c.unknown .. "?"
    end
    if inst.dev_main and rex.text.width(message) > available then
      space_only = true
    end
  end
  if y < h then
    if is_counts then
      print_runs(ui, x, y + 1, available, counts_runs(inst.counts, compact_counts, space_only))
    else
      local style = inst.notice and P.err or P.dim
      ui:print(x, y + 1, style(trunc(message, available)))
    end
  end
  if inst.dev_main and is_counts and h >= 5 and y + 2 <= h and available >= 12 then
    local bar_w = math.min(10, math.max(5, available - 10))
    local segs = theme.activity_bar(inst.counts, bar_w)
    local cx = x
    for _, seg in ipairs(segs) do
      local st = P.bar_empty
      if seg.role == "blocked" then st = P.bar_stale
      elseif seg.role == "error" then st = P.bar_err
      elseif seg.role == "working" then st = P.bar_fill
      elseif seg.role == "done" then st = P.bar_done end
      cx = ui:print(cx, y + 2, st(seg.ch))
    end
    if cx + 2 <= w then
      local c = inst.counts
      local active_n = (c.needs_action or 0) + (c.working or 0)
      local tag = string.format(" %d/%d", active_n, #inst.items)
      ui:print(cx, y + 2, P.dim(fit(tag, w - cx + 1)))
    end
  end
  if empty and rows > 0 and not inst.dev_main then
    ui:print(x, y + 2, P.dim(trunc("pi · agy · codex · claude · opencode · grok", w - x + 1)))
  end
  return rows > 0 and rows or math.min(h, 2)
end

local function draw_bee(inst, ui, x, y, it, state)
  if inst.images then
    local flying = state == "working" or state == "blocked"
    local pose = flying and (1 + inst.anim_frame) or (state == "error" and 5 or state == "done" and 4 or 3)
    inst.images[#inst.images + 1] = {
      agent = it.agent, pose = pose, x = x, y = y, cols = BEE_WIDTH, rows = CARD_ROWS,
    }
  else
    local bee = member_bee(it.agent, state, inst.anim_frame)
    for row = 1, CARD_ROWS do
      ui:print(x, y + row - 1, unpack(bee[row]))
    end
  end
end

local function draw_dev_strip(inst, ui, sel)
  inst.hit_rows = {}
  if P.is_cyber then ui:fill(P.canvas) end
  local n = #inst.items
  if n == 0 then render_header(inst, ui); return end
  local grid = dev.grid(inst)
  local div_x, left, top, w, h = grid.div or 0, grid.left, grid.top, grid.width, grid.height
  if top > 0 then
    local header = ui:cut_top(top)
    dev_summary_line(inst, header, (header_title(inst)))
  elseif div_x > 0 then
    local header = ui:cut_left(div_x - 2)
    render_header(inst, header)
    local div_st = P.is_cyber and P.wire_glow or P.rule
    local div_ch = P.is_cyber and "┃" or "│"
    for row = 1, h do ui:print(div_x, row, div_st(div_ch)) end
  end
  local cols, rows, mode = grid.columns, grid.rows, grid.mode
  local width = math.floor(w / cols)
  local visible = math.max(1, math.floor(h / rows))
  local current = math.floor((sel - 1) / cols)
  local start = math.max(0, math.min(inst.strip_row or 0, current))
  start = math.max(start, current - visible + 1)
  start = math.min(start, math.max(0, math.ceil(n / cols) - visible))
  inst.strip_row = start
  local counts, numbers = {}, {}
  for i, it in ipairs(inst.items) do
    counts[it.agent] = (counts[it.agent] or 0) + 1
    numbers[i] = counts[it.agent]
  end
  local first, last = start * cols + 1, math.min(n, (start + visible) * cols)
  local has_footer = h % rows > 0
  local used_rows = math.ceil((last - first + 1) / cols) * rows
  local y0 = top > 0 and (top + 1)
    or (1 + math.max(0, math.floor((h - (has_footer and 1 or 0) - used_rows) / 2)))
  local arrow_y_bot = y0 + (visible - 1) * rows + rows - 1
  for i = first, last do
    local it = inst.items[i]
    local name = it.agent
    local x = left + 1 + ((i - first) % cols) * width
    local y = y0 + math.floor((i - first) / cols) * rows
    local selected = sel == i
    local active = inst.workspace and inst.workspace.target
    local is_active = active and active.block_id == it.block_id and active.pid == it.pid
    local state = it.exited and "error" or (it.state or "unknown")
    local status = it.exited and "exited" or state
    local st_style = selected and (P.state_sel[state] or P.plain) or (P.state[state] or P.dim)
    local mark = state_mark(state, inst.anim_frame, false, false)
    local variant = selected and "pill" or (is_active and "underline" or "normal")
    local suffix = counts[name] > 1 and ("·" .. numbers[i]) or ""
    local suffix_w = rex.text.width(suffix)
    if mode == "below" then
      local bx = x + math.floor((width - BEE_WIDTH) / 2)
      draw_bee(inst, ui, bx, y, it, state)
      if is_active then ui:print(x, y, P.working("◆")) end
      if selected then ui:print(x, y + 1, P.accent("›")) end
      local st_room = width - (width >= 10 and 1 or 0)
      local st_fit = trunc(status, math.max(0, st_room - 2))
      local st_w = st_fit ~= "" and (2 + rex.text.width(st_fit)) or 1
      local st_x = x + math.floor((width - st_w) / 2)
      if st_fit ~= "" then
        ui:print(st_x, y + CARD_ROWS, mark, st_style(" " .. st_fit))
      else
        ui:print(st_x, y + CARD_ROWS, mark)
      end
      local reserve_arrow = (last < n and i == last and x + width - 1 >= ui.width and y + CARD_ROWS + 1 == arrow_y_bot) and 1 or 0
      local lbl_budget = math.max(1, width - reserve_arrow)
      local label = trunc(name, lbl_budget - suffix_w) .. trunc(suffix, lbl_budget)
      if selected and rex.text.width(label) + 2 <= lbl_budget then label = " " .. label .. " " end
      local label_x = x + math.floor((lbl_budget - rex.text.width(label)) / 2)
      ui:print(label_x, y + CARD_ROWS + 1, agent_style(name, variant)(label))
    elseif mode == "side" then
      local bx = x + 1
      draw_bee(inst, ui, bx, y, it, state)
      if is_active then ui:print(x, y, P.working("◆")) end
      if selected then ui:print(x, y + 1, P.accent("›")) end
      local gap = width >= 18 and 1 or 0
      local right_edge = x + width - gap
      local text_x = bx + BEE_WIDTH + 1
      local room = math.max(0, right_edge - text_x)
      local at_right = (x + width - 1 >= ui.width)
      -- Keep a 1-column margin before the scroll arrows at col ui.width.
      local label_room = room
      if at_right and first > 1 and y == y0 then
        label_room = math.max(0, math.min(room, ui.width - text_x - 1))
      end
      local label = trunc(name, label_room - suffix_w) .. trunc(suffix, label_room)
      if selected and rex.text.width(label) + 2 <= label_room then label = " " .. label .. " " end
      ui:print(text_x, y, agent_style(name, variant)(label))
      local mark_x = width >= 16 and text_x or (bx + BEE_WIDTH)
      local st_room = math.max(0, right_edge - mark_x - 2)
      local st_fit = trunc(status, st_room)
      if st_fit ~= "" then
        ui:print(mark_x, y + 1, mark, st_style(" " .. st_fit))
      else
        ui:print(mark_x, y + 1, mark)
      end
      if it.kind and it.kind ~= "" and room >= 3 then
        local kind_room = room
        if at_right and last < n and i == last then
          kind_room = math.max(0, math.min(room, ui.width - text_x - 1))
        end
        ui:print(text_x, y + 2, (selected and P.warn or P.warn_plain)(trunc(it.kind, kind_room)))
      end
    else
      if selected then ui:print(x, y, P.accent("›"))
      elseif is_active then ui:print(x, y, P.working("◆")) end
      ui:print(x + 1, y, mark)
      local gap = width >= 14 and 1 or 0
      local right_lim = x + width - gap
      local has_arrow_here = (x + width - 1 >= ui.width)
        and ((first > 1 and y == y0) or (last < n and y == arrow_y_bot))
      if has_arrow_here then
        right_lim = math.min(right_lim, ui.width - 1)
      end
      local label_x = x + (width >= 12 and 3 or 2)
      local avail = math.max(0, right_lim - label_x)
      local st_w = rex.text.width(status)
      if avail >= 8 then
        local full_w = rex.text.width(name) + suffix_w
        local name_budget = (full_w + 1 + st_w <= avail) and full_w
          or math.min(full_w, math.max(4, avail - st_w - 1))
        local st_budget = math.max(0, avail - name_budget - 1)
        local label = trunc(name, name_budget - suffix_w) .. trunc(suffix, name_budget)
        local draw_x = label_x
        if selected and draw_x > x + 2 and rex.text.width(label) + 2 + 1 + st_w <= right_lim - (x + 2) then
          label = " " .. label .. " "
          draw_x = x + 2
        elseif selected and rex.text.width(label) + 2 + 1 + st_w <= avail then
          label = " " .. label .. " "
        end
        local pos = ui:print(draw_x, y, agent_style(name, variant)(label))
        local st_fit = trunc(status, math.min(st_budget, math.max(0, right_lim - (pos + 1))))
        if st_fit ~= "" then ui:print(pos + 1, y, st_style(st_fit)) end
      else
        local label = trunc(name, avail - suffix_w) .. trunc(suffix, avail)
        local draw_x = label_x
        if selected and draw_x > x + 2 and rex.text.width(label) + 2 <= right_lim - (x + 2) then
          label = " " .. label .. " "
          draw_x = x + 2
        elseif selected and rex.text.width(label) + 2 <= avail then
          label = " " .. label .. " "
        end
        ui:print(draw_x, y, agent_style(name, variant)(label))
      end
    end
    inst.hit_rows[#inst.hit_rows + 1] = { x1 = x, y1 = y, x2 = x + width - 1, y2 = y + rows - 1, block_id = it.block_id }
  end
  if first > 1 then ui:print(ui.width, y0, P.accent("↑")) end
  if last < n then
    local down_y = arrow_y_bot
    if mode == "text" and first > 1 and down_y == y0 then
      ui:print(ui.width, y0, P.accent("↕"))
    else
      ui:print(ui.width, down_y, P.accent("↓"))
    end
  end
  if has_footer then
    local it = inst.items[sel]
    local loc = it.window_named and it.window_label or it.cwd_base
    local foot_x = div_x > 0 and (div_x + 1) or 1
    local foot_w = ui.width - foot_x + 1
    if P.is_cyber then
      ui:print(foot_x, ui.height, P.chrome(string.rep(" ", foot_w)))
    end
    local f_dim = P.is_cyber and P.hdr_dim or P.dim
    local f_plain = P.is_cyber and P.hdr_sec or P.plain
    local f_agent = agent_style(it.agent, "normal")
    if P.is_cyber then
      local named = P.agent_by_name and P.agent_by_name[it.agent]
      f_agent = named and named.dock or P.hdr_agent[agent_ansi_index(it.agent, it.state)]
    end
    local f_state = P.state[it.state] or f_dim
    if P.is_cyber then
      if it.exited or it.state == "error" then f_state = P.hdr_err
      elseif it.state == "blocked" then f_state = P.hdr_warn
      elseif it.state == "working" then f_state = P.hdr_work
      elseif it.state == "done" then f_state = P.hdr_done
      else f_state = P.hdr_dim end
    end
    local runs = {
      { string.format(" %d/%d  ", sel, n), f_dim },
      { it.agent, f_agent },
      { " · ", f_dim },
      { loc, f_plain },
      { " · ", f_dim },
      { it.exited and "exited" or it.state, f_state },
    }
    local left_end = print_runs(ui, foot_x, ui.height, foot_w, runs)
    local hint = "[↵] jack-in "
    local hint_w = rex.text.width(hint)
    if P.is_cyber and foot_w >= 42 and left_end + hint_w + 1 <= ui.width then
      ui:print(ui.width - hint_w + 1, ui.height, P.hdr_accent(hint))
    end
  elseif inst.notice and div_x == 0 and top == 0 then
    ui:print(1, ui.height, P.is_cyber and P.canvas(string.rep(" ", ui.width)) or string.rep(" ", ui.width))
    ui:print(1, ui.height, P.err(trunc(inst.notice, ui.width)))
  end
end

local function draw_dev_view(inst, ui)
  if P.is_cyber then ui:fill(P.canvas) end
  local it = inst.items[1]
  local vt = it and inst.vt_cache[it.block_id]
  inst.msg_rect = nil
  local dock_ok = inst.interact and it
  if dock_ok then
    inst.msg_rect = { x1 = 1, y1 = 1, w = ui.width, h = ui.height - 1 }
    if vt then
      local vt_opts = { show_cursor = true }
      if P.is_cyber then
        vt_opts.canvas_style = P.canvas
        vt_opts.default_fg = P.tokens.ink_primary
        vt_opts.default_bg = P.tokens.bg_void
      end
      vt_mod.render(ui, vt.frame, inst.msg_rect, vt.sx, vt.sy, vt_opts)
    end
  elseif ui.height >= 3 then
    local mid = math.max(1, math.floor((ui.height - 1) / 2))
    local msg = "✕ " .. (inst.notice or "Agent unavailable")
    local mw = rex.text.width(msg)
    local mx = math.max(1, math.floor((ui.width - mw) / 2) + 1)
    ui:print(mx, mid, P.err(trunc(msg, ui.width)))
    if mid + 1 < ui.height then
      local sub = "Press Ctrl+] to return to Agents strip"
      local sw = rex.text.width(sub)
      local sx = math.max(1, math.floor((ui.width - sw) / 2) + 1)
      ui:print(sx, mid + 1, P.dim(trunc(sub, ui.width)))
    end
  end
  local dock_bg = dock_ok and P.dock_bg or P.dock_err_bg
  if P.is_cyber then
    ui:print(1, ui.height, dock_bg(string.rep(" ", ui.width)))
  end
  local runs
  if P.is_cyber then
    if dock_ok then
      local loc = it.window_named and it.window_label or it.cwd_base
      local named = P.agent_by_name and P.agent_by_name[it.agent]
      local a_st = named and named.dock or P.hdr_agent[agent_ansi_index(it.agent, it.state)]
      local pulse = (inst.anim_frame == 1) and P.dock_ok_dim or P.dock_ok
      runs = {
        { "◢", P.dock_key_edge },
        { " Ctrl+] ", P.dock_key_body },
        { "◤", P.dock_key_edge },
        { " Agents ", P.dock_label },
        { "┃ ", P.wire_chrome },
        { "● LINKED ", pulse },
        { it.agent, a_st },
        { " // ", P.dock_dim },
        { loc, P.dock_bg },
      }
    else
      runs = {
        { "◢", P.dock_err_key_edge },
        { " Ctrl+] ", P.dock_err_key_body },
        { "◤", P.dock_err_key_edge },
        { " Agents ", P.dock_err_label },
        { "┃ ", P.dock_err_wire },
        { "✕ " .. (inst.notice or "LINK LOST"), P.dock_err },
      }
    end
  else
    runs = {
      { " Ctrl+]", P.accent },
      { " Agents", P.strong },
      { "  ·  ", P.dim },
    }
    if dock_ok then
      local loc = it.window_named and it.window_label or it.cwd_base
      runs[#runs + 1] = { it.agent, agent_style(it.agent, "normal") }
      runs[#runs + 1] = { " · ", P.dim }
      runs[#runs + 1] = { loc, P.plain }
    else
      runs[#runs + 1] = { " " .. (inst.notice or "Agent unavailable") .. " ", P.dock_err }
    end
  end
  local end_x = print_runs(ui, 1, ui.height, ui.width, runs)
  if P.is_cyber and dock_ok then
    local hint = "[Esc in strip → exit] "
    if ui.width >= 68 and end_x + rex.text.width(hint) + 2 <= ui.width then
      ui:print(ui.width - rex.text.width(hint) + 1, ui.height, P.dock_dim(hint))
    end
  end
end

local function render_card(inst, ui, x, y, width, it, selected, now)
  if selected then
    ui:print(x, y, P.accent("┏"))
    ui:print(x, y + 1, P.accent("┃"))
    ui:print(x, y + 2, P.accent("┗"))
  end
  local state = it.exited and "error" or it.state
  draw_bee(inst, ui, x + 2, y, it, state)

  local text_x, room = x + CARD_TEXT, width - CARD_TEXT - 1
  local name = trunc(it.agent, room)
  local meta_st = selected and (P.is_cyber and P.sel_dim or P.plain) or P.dim
  local tab = item_location(inst, it)
  if selected then
    local pill_name = (P.is_cyber and rex.text.width(name) + 2 <= room) and (" " .. name .. " ") or name
    local rest = room - rex.text.width(pill_name)
    local tail = (tab ~= "" and rest >= 4) and " · " .. trunc(tab, rest - 3) or ""
    local used_w = rex.text.width(pill_name) + rex.text.width(tail)
    local pad = (room > used_w) and string.rep(" ", room - used_w) or ""
    local name_st = P.is_cyber and (P.agent_by_name and P.agent_by_name[it.agent] and P.agent_by_name[it.agent].pill or P.sel_row_bold) or P.sel_row_bold
    if P.is_cyber then
      ui:print(text_x, y, name_st(pill_name), P.sel_row(tail .. pad))
    else
      ui:print(text_x, y, P.sel_row_bold(name), P.sel_row(tail .. pad))
    end
  else
    local rest = room - rex.text.width(name)
    local tail = (tab ~= "" and rest >= 4) and " · " .. trunc(tab, rest - 3) or ""
    ui:print(text_x, y, agent_style(it.agent, "normal")(name), meta_st(tail))
  end

  local badge = trunc(it.exited and "exited" or state, room - 2)
  local st_style = (selected and P.state_sel[state] or P.state[state])
  local pos = ui:print(text_x, y + 1, state_mark(state, inst.anim_frame, it.unread, false),
    st_style(" " .. badge))
  local show_kind = it.kind and pos + rex.text.width(it.kind) + 3 <= text_x + room
  if show_kind then
    ui:print(pos + 1, y + 1, P.badge_action(" " .. it.kind .. " "))
  end
  local age = format_age(now, it.updated_at_sec)
  local ago = age == "0s" and "just now" or (age ~= "" and age .. " ago" or "")
  if it.unread then
    local runs = { { "unread", selected and P.done or P.done_dim } }
    if ago ~= "" then runs[#runs + 1] = { " · " .. ago, meta_st } end
    print_runs(ui, text_x, y + 2, room, runs)
  else
    local extra = not show_kind and it.kind
    if extra then ago = extra .. (ago ~= "" and " · " .. ago or "") end
    ui:print(text_x, y + 2, meta_st(trunc(ago, room)))
  end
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
    ui:print(1, y + 1, P.strong("Roster"), P.dim(fit(" · " .. count, ui.width - 6)))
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
  ui:print(1, y + 1, P.accent("Activity"), P.dim(fit(" · " .. total .. " total", w - 8)))
  local first = math.max(1, sel_idx - rows + 1)
  local digits = #tostring(total)
  for offset = 0, rows - 1 do
    local i = first + offset
    local it, line = inst.items[i], y + 2 + offset
    local selected = i == sel_idx
    if selected then
      ui:row(line):fill(P.sel_row)
    end
    local s_num = selected and P.sel_row_bold or P.dim
    local s_dim = selected and P.sel_row or P.dim
    local s_agent = selected and P.sel_row_bold or agent_style(it.agent, "normal")
    local s_msg = selected and P.sel_row_bold or P.dim
    local rest_num = string.format(" #%" .. digits .. "d  ", i)
    local x
    if selected and P.is_cyber then
      x = ui:print(1, line, P.sel_rail("┃"), s_num(rest_num))
    else
      x = ui:print(1, line, s_num((selected and "›" or " ") .. rest_num))
    end
    if w >= 36 then
      local time = it.updated_at_sec and os.date("%H:%M", it.updated_at_sec) or "--:--"
      x = ui:print(x, line, s_dim(time .. "  "))
    end
    local name = trunc(it.agent, 8)
    x = ui:print(x, line, s_agent(name))
    x = x + 10 - rex.text.width(name)
    if x <= w then ui:print(x, line, s_msg(trunc(activity_text(inst, it), w - x + 1))) end
    inst.hit_rows[#inst.hit_rows + 1] = { x1 = 1, x2 = w, y1 = line, y2 = line, block_id = it.block_id }
  end
  return y + rows + 2
end

local function display_directory(path)
  if type(path) ~= "string" or path == "" then return "" end
  if type(HOME) ~= "string" or HOME == "" then return path end
  if path == HOME then return "~" end
  if path:sub(1, #HOME + 1) == HOME .. "/" then return "~" .. path:sub(#HOME + 1) end
  return path
end

local function cap_word(s)
  if type(s) ~= "string" or s == "" then return "" end
  return s:sub(1, 1):upper() .. s:sub(2)
end

local function msg_fallback_summary(blocks, cur, fresh, att)
  local th_count, ok, fail, run = 0, 0, 0, 0
  local active_label
  local is_stalled = (fresh.status == "stalled" or att.level == "warn")
  local th_active = (cur.state == "working" and fresh.spinner_alive == true and not is_stalled)
  for _, b in ipairs(blocks or {}) do
    if b.type == "tool_call" then
      local c = math.max(1, tonumber(b.count) or 1)
      if b.status == "fail" then
        fail = fail + c
      elseif b.status == "running" then
        run = run + c
        active_label = (b.name or "Tool") .. ((b.target and b.target ~= "") and (" " .. b.target) or "")
      else
        ok = ok + c
      end
    elseif b.type == "thinking" then
      th_count = th_count + 1
    end
  end
  if th_active and th_count == 0 then th_count = 1 end
  return {
    thinking = { count = th_count, active = th_active },
    tools = { total = ok + fail + run, ok = ok, fail = fail, running = run, active_label = active_label },
  }
end

local function msg_summary_runs(th, tl, w)
  local runs = {}
  local wide = (w >= 60)
  local th_n = math.max(tonumber(th and th.count) or 0, (th and th.active) and 1 or 0)
  local tl_total = tonumber(tl and tl.total) or 0
  if th_n > 0 then
    local th_st = (th and th.active) and MSG_P.working or MSG_P.dim
    runs[#runs + 1] = { "◌ " .. tostring(th_n) .. (wide and " thinking" or ""), th_st }
  end
  if tl_total > 0 then
    if #runs > 0 then runs[#runs + 1] = { " · ", MSG_P.dim } end
    local noun = wide and (tl_total == 1 and " tool" or " tools") or ""
    runs[#runs + 1] = { "⚙ " .. tostring(tl_total) .. noun, MSG_P.plain }
    local ok = tonumber(tl.ok) or 0
    local fail = tonumber(tl.fail) or 0
    local run = tonumber(tl.running) or 0
    local parts = {}
    if ok > 0 then parts[#parts + 1] = { tostring(ok) .. "✓", MSG_P.done_dim } end
    if fail > 0 then parts[#parts + 1] = { tostring(fail) .. "✕", MSG_P.err } end
    if run > 0 then parts[#parts + 1] = { tostring(run) .. "●", MSG_P.working } end
    if #parts > 0 then
      runs[#runs + 1] = { " (", MSG_P.dim }
      for i = 1, #parts do
        if i > 1 then runs[#runs + 1] = { " ", MSG_P.dim } end
        runs[#runs + 1] = parts[i]
      end
      runs[#runs + 1] = { ")", MSG_P.dim }
    end
    if run > 0 and tl.active_label and tl.active_label ~= "" and w >= 72 then
      runs[#runs + 1] = { " · ", MSG_P.dim }
      runs[#runs + 1] = { steps_mod.shorten_path_in_text(tl.active_label, math.max(8, w - 42), HOME), MSG_P.dim }
    end
  end
  return runs
end

local function msg_progress_bar(pct, width, state)
  if type(pct) ~= "number" or width < 4 then return nil end
  local clamped = math.max(0, math.min(100, pct))
  local filled = math.floor((clamped / 100) * width + 0.5)
  filled = math.max(0, math.min(width, filled))
  local fill_st = (state == "error") and MSG_P.bar_err or MSG_P.bar_fill
  return fill_st(string.rep("━", filled)), MSG_P.bar_empty(string.rep("─", width - filled))
end

local function msg_state_visuals(d, it)
  local att = d.attention or {}
  local cur = d.current or {}
  local lvl = att.level or "none"
  if lvl == "action" then
    local kind_lbl = cap_word(att.kind or "permission")
    return {
      urgent = true,
      badge = MSG_P.badge_action,
      rail = MSG_P.rail_action,
      text = MSG_P.warn,
      cue = MSG_P.cue_action,
      pill_wide = " ACTION · " .. kind_lbl .. " ",
      pill_short = " ! ACTION ",
    }
  elseif lvl == "error" then
    local wide = cur.exited and (" EXITED " .. tostring(cur.exit_code or "?") .. " ") or " ERROR "
    return {
      urgent = true,
      badge = MSG_P.badge_err,
      rail = MSG_P.rail_err,
      text = MSG_P.err,
      cue = (att.handoff == "dismiss") and MSG_P.cue_dismiss or MSG_P.cue_err,
      pill_wide = wide,
      pill_short = " ✕ ERR ",
    }
  elseif lvl == "warn" then
    local sl = (d.freshness and d.freshness.silent_label ~= "" and d.freshness.silent_label) or "stale"
    return {
      urgent = true,
      badge = MSG_P.badge_stale,
      rail = MSG_P.rail_action,
      text = MSG_P.warn,
      cue = MSG_P.cue_stale,
      pill_wide = " STALLED · " .. sl .. " ",
      pill_short = " ⚠ " .. sl .. " ",
    }
  elseif cur.state == "done" then
    return {
      urgent = false,
      badge = MSG_P.badge_done,
      rail = MSG_P.rail_done,
      text = MSG_P.done,
      cue = MSG_P.cue_subtle,
      pill_wide = it.unread and "✓ DONE · unread" or "✓ DONE",
      pill_short = "✓ DONE",
    }
  elseif cur.state == "working" then
    local pct = cur.progress and cur.progress.pct
    return {
      urgent = false,
      badge = MSG_P.badge_work,
      rail = MSG_P.rail_work,
      text = MSG_P.working,
      cue = MSG_P.cue_subtle,
      pill_wide = pct and ("● WORKING " .. tostring(pct) .. "%") or "● WORKING",
      pill_short = pct and ("● " .. tostring(pct) .. "%") or "● WORK",
    }
  elseif cur.state == "idle" then
    return {
      urgent = false,
      badge = MSG_P.badge_idle,
      rail = MSG_P.rail_idle,
      text = MSG_P.dim,
      cue = MSG_P.cue_subtle,
      pill_wide = "○ IDLE",
      pill_short = "○ IDLE",
    }
  else
    return {
      urgent = false,
      badge = MSG_P.badge_idle,
      rail = MSG_P.rail_idle,
      text = MSG_P.dim,
      cue = MSG_P.cue_subtle,
      pill_wide = "? UNKNOWN",
      pill_short = "? UNKNOWN",
    }
  end
end

local MSG_CLOSING_PUNCT = {
  ["。"] = true, ["，"] = true, ["、"] = true, ["；"] = true, ["："] = true,
  ["！"] = true, ["？"] = true, ["）"] = true, ["】"] = true, ["》"] = true,
  ["」"] = true, ["』"] = true, ["."] = true, [","] = true, [";"] = true,
  [":"] = true, ["!"] = true, ["?"] = true, [")"] = true, ["]"] = true, ["}"] = true,
}

local function utf8_next_pos(s, i)
  local b = s:byte(i)
  if not b then return nil end
  if b < 0x80 then return i + 1
  elseif b < 0xE0 then return i + 2
  elseif b < 0xF0 then return i + 3
  else return i + 4 end
end

local function utf8_prev_pos(s, i)
  local p = i - 1
  while p > 1 do
    local b = s:byte(p)
    if not b or b < 0x80 or b >= 0xC0 then break end
    p = p - 1
  end
  return p
end

-- Display-width-exact UTF-8/CJK word wrapper with kinsoku widow pull-back (zero U+FFFD, zero overflow).
local function msg_wrap_lines(text, max_w, max_lines)
  local clean = steps_mod.strip_controls(text or "")
  if clean == "" or max_w < 1 or max_lines < 1 then return {} end
  if max_lines == 1 or rex.text.width(clean) <= max_w then
    return { fit(clean, max_w) }
  end
  local lines = {}
  local pos = 1
  local len = #clean
  while pos <= len and #lines < max_lines do
    while pos <= len and clean:sub(pos, pos) == " " do pos = pos + 1 end
    if pos > len then break end
    local rem = clean:sub(pos)
    if rex.text.width(rem) <= max_w then
      lines[#lines + 1] = rem
      pos = len + 1
      break
    end
    if #lines == max_lines - 1 then
      lines[#lines + 1] = fit(rem, max_w)
      pos = len + 1
      break
    end
    local cur = pos
    local cur_w = 0
    local last_space_end = nil
    local last_cjk_end = nil
    local last_fit = pos
    while cur <= len do
      local nxt = utf8_next_pos(clean, cur)
      if not nxt or nxt > len + 1 then break end
      local ch = clean:sub(cur, nxt - 1)
      local cw = rex.text.width(ch)
      if cur_w + cw > max_w then break end
      cur_w = cur_w + cw
      last_fit = nxt
      if ch == " " then
        last_space_end = cur
      elseif cw >= 2 then
        last_cjk_end = nxt
      end
      cur = nxt
    end
    local split_at
    if last_space_end and last_space_end > pos and (last_fit - last_space_end) <= 14 then
      split_at = last_space_end
    elseif last_cjk_end and last_cjk_end > pos then
      split_at = last_cjk_end
    elseif last_fit > pos then
      split_at = last_fit
    else
      split_at = utf8_next_pos(clean, pos) or (pos + 1)
    end
    -- CJK kinsoku / orphan-punctuation guard: never leave closing punctuation starting the next line.
    if split_at <= len then
      local nxt_end = utf8_next_pos(clean, split_at)
      local nxt_ch = nxt_end and clean:sub(split_at, nxt_end - 1) or ""
      if MSG_CLOSING_PUNCT[nxt_ch] then
        local pulled = utf8_prev_pos(clean, split_at)
        if pulled > pos then split_at = pulled end
      end
    end
    local seg = clean:sub(pos, split_at - 1):gsub("%s+$", "")
    lines[#lines + 1] = fit(seg, max_w)
    pos = split_at
  end
  return lines
end

local function msg_tool_visuals(status)
  if status == "fail" then return "✕", MSG_P.err_plain, MSG_P.err_plain
  elseif status == "running" then return "●", MSG_P.working, MSG_P.working_dim
  else return "✓", MSG_P.done_dim, MSG_P.dim end
end

-- Measure both columns before planning detail rows. A fully visible result needs no echo.
local function msg_tool_row(b, w, show_ts)
  local mark, mark_style, result_style = msg_tool_visuals(b.status)
  local stamp = (show_ts and b.ts) and os.date("%H:%M", b.ts) .. " " or ""
  local verb = b.name or "Tool"
  if b.count and b.count > 1 then verb = verb .. " ×" .. tostring(b.count) end
  local avail = w - 1 - rex.text.width(mark .. " " .. stamp .. verb .. " ")
  local target, result = b.target or "", ""
  local pct = b.progress and b.progress.pct
  if b.status == "running" and type(pct) == "number" and w >= 62 then
    result = tostring(pct) .. "%"
  elseif w >= 54 then
    result = b.result or ""
  end
  local result_w = 0
  if result ~= "" then
    local min_target = math.min(rex.text.width(target), math.max(8, math.floor(avail * 0.55)))
    local room = avail - min_target - 2
    result = room >= 4 and fit(result, room) or ""
    result_w = rex.text.width(result)
    if result_w > 0 then avail = avail - result_w - 2 end
  end
  return {
    kind = "tool", block = b, is_first = true,
    mark = mark, mark_style = mark_style, stamp = stamp, verb = verb,
    target = steps_mod.shorten_path_in_text(target, avail, HOME),
    result = result, result_style = result_style, result_x = w - result_w + 1,
  }
end

local function render_message(inst, ui, y, index)
  local it, w, h = inst.items[index], ui.width, ui.height
  if not it or y > h then return end
  inst.msg_rect = nil
  local now_sec = os.time()
  local st = inst.live_steps[it.block_id]
  local d = steps_mod.build_digest(st, it, now_sec)
  if it.block_id == inst.selected_id and d.meta and d.meta.fp then
    inst.last_live_fp = d.meta.fp
  end
  local v = msg_state_visuals(d, it)
  local att = d.attention or {}
  local cur = d.current or {}
  local fresh = d.freshness or {}
  local card = att.card
  local expanded = (inst.msg_expanded == true)
  local summary = d.summary or msg_fallback_summary(d.blocks, cur, fresh, att)
  local th = summary.thinking or { count = 0, active = false }
  local tl = summary.tools or { total = 0, ok = 0, fail = 0, running = 0 }
  local has_summary = (tonumber(th.count) or 0) > 0 or th.active == true or (tonumber(tl.total) or 0) > 0

  -- Row y: symbolic terminal-theme divider (zero hardcoded RGB)
  ui:print(1, y, MSG_P.rule(string.rep("─", w)))
  local hy = y + 1
  if hy > h then return end

  local body_start = hy + 1
  local body_rows = h - body_start + 1
  local tier = (body_rows <= 3) and "S" or (body_rows <= 8 and "M" or "L")
  local age_raw = format_age(now_sec, it.updated_at_sec)
  local age_ago = (age_raw == "0s") and "just now" or (age_raw ~= "" and (age_raw .. " ago") or "")
  local function fit_p(text, room)
    return steps_mod.shorten_path_in_text(text, math.max(1, room), HOME)
  end

  -- Plan vertical budgets BEFORE drawing header so conditional ↑N / SCROLL / DETAIL badge fits cleanly.
  local urgent_rows = 0
  local urgent_title, urgent_sub = "", nil
  if v.urgent and body_rows > 0 then
    if card and card.type == "prompt_card" then
      urgent_title = card.question or att.reason or ""
      if type(card.options) == "table" and #card.options > 0 then
        urgent_sub = table.concat(card.options, "  ·  ")
      end
    elseif card and card.type == "error_block" then
      urgent_title = card.title or att.reason or ""
      urgent_sub = (card.detail and card.detail ~= "") and card.detail or nil
    else
      urgent_title = att.reason or ""
      if att.level == "warn" and cur.action and cur.action ~= ""
        and cur.action ~= "Working" and cur.action ~= "Thinking" then
        urgent_title = urgent_title .. " — " .. cur.action
      end
      if att.level == "warn" then
        urgent_sub = "May be stuck or waiting on a hidden prompt"
      end
    end
    local compact_u = (tier == "S") or (inst.detail_open and body_rows <= 4)
    if compact_u then
      urgent_rows = 1
    elseif urgent_sub and urgent_sub ~= "" and body_rows >= 6 and not inst.detail_open then
      urgent_rows = 3
    else
      urgent_rows = math.min(2, body_rows)
    end
  end

  local detail_rows = 0
  if inst.detail_open and body_rows > urgent_rows then
    local rem_d = body_rows - urgent_rows
    if not v.urgent and rem_d >= 2 then
      -- Reserve 1 row for non-urgent Hero when short, up to 3 rows for detail metadata
      detail_rows = math.min(it.cwd ~= "" and 3 or 2, math.max(1, rem_d - 1))
    elseif rem_d == 1 then
      detail_rows = 1
    else
      detail_rows = math.min(it.cwd ~= "" and 3 or 2, rem_d)
    end
  end

  local show_tier_l_dir = (tier == "L" and not inst.detail_open and it.cwd ~= "" and body_rows > urgent_rows + 1)
  local dir_rows = show_tier_l_dir and 1 or 0
  local done_cue_rows = (not v.urgent and cur.state == "done" and it.unread and not inst.detail_open and (body_rows - dir_rows) >= 3) and 1 or 0
  local stream_budget = math.max(0, body_rows - urgent_rows - detail_rows - dir_rows - done_cue_rows)

  -- Error IDs contain only a short prefix. Distinct errors can share it.
  local stream_blocks = {}
  for _, b in ipairs(d.blocks or {}) do
    local pinned = card and b.type == card.type and (
      (b.type == "error_block" and b.title == card.title)
      or (b.type == "prompt_card" and (b.id == card.id or b.question == card.question))
    )
    if not pinned then
      stream_blocks[#stream_blocks + 1] = b
    end
  end

  -- Build flattened render rows for the Typed-Block Stream (strictly zero per-CLI branches).
  local flat_rows = {}
  local rendered_progress_bar = false
  local show_ts = (w >= 72)
  local show_auto_detail = (tier == "L" and w >= 72)

  if not expanded then
    -- S1 default collapsed mode: replies + non-pinned errors/prompts; tools & thinking collapse into pinned 1-line summary.
    local covered_tool_ids, covered_titles = {}, {}
    if card and card.type == "error_block" then
      if card.tool_id then covered_tool_ids[card.tool_id] = true end
      if card.title and card.title ~= "" then covered_titles[card.title] = true end
    end
    for _, b in ipairs(stream_blocks) do
      if b.type == "error_block" then
        if b.tool_id then covered_tool_ids[b.tool_id] = true end
        if b.title and b.title ~= "" then covered_titles[b.title] = true end
      end
    end
    for _, b in ipairs(stream_blocks) do
      if b.type == "assistant_reply" then
        local wrapped = msg_wrap_lines(b.text or "", math.max(8, w - 3), math.huge)
        for li, ln in ipairs(wrapped) do
          flat_rows[#flat_rows + 1] = {
            kind = "reply",
            text = ln,
            streaming = (b.streaming == true),
            is_first = (li == 1),
          }
        end
      elseif b.type == "error_block" then
        flat_rows[#flat_rows + 1] = { kind = "error_block", block = b, is_first = true }
        if b.detail and b.detail ~= "" and (show_auto_detail or w < 54) then
          for _, dl in ipairs(msg_wrap_lines(b.detail, math.max(8, w - 6), 2)) do
            flat_rows[#flat_rows + 1] = { kind = "detail", text = dl, fail = true, is_first = false }
          end
        end
      elseif b.type == "prompt_card" then
        flat_rows[#flat_rows + 1] = { kind = "prompt_card", block = b, is_first = true }
      elseif b.type == "tool_call" and b.status == "fail" then
        local reason = (b.result and b.result ~= "") and b.result or ((b.detail and b.detail ~= "") and b.detail or "failed")
        local covered = (b.id and covered_tool_ids[b.id]) or covered_titles[reason]
        if not covered then
          local label = (b.name or "Tool") .. ((b.target and b.target ~= "") and (" " .. b.target) or "")
          flat_rows[#flat_rows + 1] = {
            kind = "error_block",
            block = { title = label .. ": " .. reason, ts = b.ts },
            is_first = true,
          }
        end
      end
    end
    if not v.urgent and cur.state == "working" and cur.progress and type(cur.progress.pct) == "number"
      and (has_summary or #flat_rows > 0) and stream_budget >= (has_summary and 3 or 2) and w >= 48 then
      rendered_progress_bar = true
      local plbl = cap_word(cur.phase or "working")
      if cur.detail and cur.detail ~= "" then plbl = plbl .. " (" .. cur.detail .. ")" end
      flat_rows[#flat_rows + 1] = {
        kind = "progress",
        pct = cur.progress.pct,
        pstate = cur.progress.state or "normal",
        label = plbl,
        is_first = true,
      }
    end
    if has_summary and #flat_rows == 0 and not v.urgent and cur.state == "done"
      and cur.action and cur.action ~= "" and cur.action ~= "Completed" and cur.action ~= "Done" then
      for li, ln in ipairs(msg_wrap_lines(cur.action, math.max(8, w - 3), math.huge)) do
        flat_rows[#flat_rows + 1] = { kind = "reply", text = ln, streaming = false, is_first = (li == 1) }
      end
    end
  else
    -- Expanded mode (`e`): unfold full chronological tool calls, details, errors, replies, and thinking.
    local paired_error
    for i, b in ipairs(stream_blocks) do
      if b.type == "tool_call" then
        local row = msg_tool_row(b, w, show_ts)
        flat_rows[#flat_rows + 1] = row
        local pct = b.progress and b.progress.pct
        if b.status == "running" and type(pct) == "number" and stream_budget >= 3 and w >= 48 then
          rendered_progress_bar = true
          flat_rows[#flat_rows + 1] = {
            kind = "progress",
            pct = pct,
            pstate = b.progress.state or "normal",
            label = (b.result and b.result ~= "") and b.result or cap_word(cur.phase or "working"),
            is_first = false,
          }
        end
        local detail
        if type(b.items) == "table" and #b.items > 1 then
          detail = table.concat(b.items, ", ")
        else
          detail = (b.detail and b.detail ~= "") and b.detail or b.result
        end
        if detail and detail ~= "" and (b.status ~= "fail" or detail ~= row.result) then
          local lines = msg_wrap_lines(detail, math.max(8, w - 6), 2)
          for _, dl in ipairs(lines) do
            flat_rows[#flat_rows + 1] = { kind = "detail", text = dl, fail = (b.status == "fail") }
          end
        end
        -- A failed tool can also emit an adjacent error block. Keep independent errors,
        -- and keep the error when neither column nor detail can display its title.
        local following = stream_blocks[i + 1]
        if b.status == "fail" and following and following.type == "error_block"
          and (following.title == detail or following.title == row.result)
          and (not following.detail or following.detail == detail) then
          paired_error = following
        end
      elseif b.type == "assistant_reply" then
        local wrapped = msg_wrap_lines(b.text or "", math.max(8, w - 3), math.huge)
        for li, ln in ipairs(wrapped) do
          flat_rows[#flat_rows + 1] = {
            kind = "reply",
            text = ln,
            streaming = (b.streaming == true),
            is_first = (li == 1),
          }
        end
      elseif b.type == "error_block" and b ~= paired_error then
        flat_rows[#flat_rows + 1] = { kind = "error_block", block = b, is_first = true }
        if b.detail and b.detail ~= "" then
          for _, dl in ipairs(msg_wrap_lines(b.detail, math.max(8, w - 6), 2)) do
            flat_rows[#flat_rows + 1] = { kind = "detail", text = dl, fail = true, is_first = false }
          end
        end
      elseif b.type == "prompt_card" then
        flat_rows[#flat_rows + 1] = { kind = "prompt_card", block = b, is_first = true }
      elseif b.type == "thinking" then
        local is_stalled = (fresh.status == "stalled" or att.level == "warn")
        if not is_stalled then
          local ttxt = steps_mod.strip_spinner_and_timer(b.text or "")
          if ttxt == "" then ttxt = cap_word(b.phase or "thinking") end
          flat_rows[#flat_rows + 1] = { kind = "thinking", text = ttxt, is_first = true }
        end
      end
    end
    if not v.urgent and cur.state == "working" and cur.progress and type(cur.progress.pct) == "number"
      and not rendered_progress_bar and #flat_rows > 0 and stream_budget >= 2 and w >= 48 then
      local plbl = cap_word(cur.phase or "working")
      if cur.detail and cur.detail ~= "" then plbl = plbl .. " (" .. cur.detail .. ")" end
      flat_rows[#flat_rows + 1] = {
        kind = "progress",
        pct = cur.progress.pct,
        pstate = cur.progress.state or "normal",
        label = plbl,
        is_first = true,
      }
    end
  end

  local summary_rows = (not expanded and has_summary and (stream_budget >= 2 or #flat_rows == 0)) and 1 or 0
  local list_budget = math.max(0, stream_budget - summary_rows)

  -- Replies scroll one rendered line at a time, including the final line.
  local max_scroll = math.max(0, #flat_rows - list_budget)
  local eff_scroll = math.max(0, math.min(max_scroll, inst.msg_scroll or 0))
  inst.msg_scroll = eff_scroll
  inst.msg_max_scroll = max_scroll
  local end_i = #flat_rows - eff_scroll
  local start_i = math.max(1, end_i - list_budget + 1)

  if not expanded and eff_scroll == 0 and start_i > 1 and flat_rows[start_i]
    and not flat_rows[start_i].is_first and flat_rows[start_i].kind ~= "reply" then
    for k = start_i + 1, end_i do
      if flat_rows[k].is_first then start_i = k; break end
    end
  end

  local hidden_above = math.max(0, start_i - 1)
  local hidden_below = math.max(0, #flat_rows - end_i)
  local scroll_badge = nil
  if eff_scroll > 0 then
    scroll_badge = string.format("SCROLL ↑%d ↓%d", hidden_above, hidden_below)
  elseif expanded then
    scroll_badge = "DETAIL"
  elseif hidden_above > 0 then
    scroll_badge = string.format("↑%d", hidden_above)
  end

  -- Row y+1: Header with optional conditional badge + right-aligned semantic pill
  local loc = item_location(inst, it)
  local pill_str = (w >= 64) and v.pill_wide or v.pill_short
  local pill_w = rex.text.width(pill_str)
  local badge_str = (scroll_badge and w >= 66) and (" " .. scroll_badge .. " ") or ""
  local badge_w = (badge_str ~= "") and (rex.text.width(badge_str) + 1) or 0
  local src_tag = (w >= 64 and it.source and it.source ~= "") and (" · " .. it.source) or ""
  local src_w = rex.text.width(src_tag)
  local caption = " · #" .. index .. " " .. it.agent .. (loc ~= "" and (" · " .. loc) or "")
  local max_left = math.max(1, w - pill_w - badge_w - 1)
  local left_cap_room = math.max(0, max_left - 7 - src_w)
  local left_cap = fit(caption, left_cap_room)
  local left_end
  if src_w > 0 and 7 + rex.text.width(left_cap) + src_w < max_left then
    left_end = ui:print(1, hy, MSG_P.strong("Message"), MSG_P.dim(left_cap .. src_tag))
  else
    left_end = ui:print(1, hy, MSG_P.strong("Message"), MSG_P.dim(fit(caption, math.max(0, max_left - 7))))
  end
  local pill_x = w - pill_w + 1
  if badge_str ~= "" then
    local bx = pill_x - rex.text.width(badge_str) - 1
    if bx >= left_end then
      ui:print(bx, hy, MSG_P.badge_scroll(badge_str))
    end
  end
  if pill_x >= left_end then
    ui:print(pill_x, hy, v.badge(pill_str))
  end

  if body_rows <= 0 then return end
  local line = body_start

  -- ZONE 1: Top-Pinned Urgent Card (prompt_card / error_block / silent_stall; NEVER scrolls off!)
  if v.urgent and urgent_rows > 0 then
    local is_dismiss = (att.handoff == "dismiss")
    local cue_short = is_dismiss and " x Dismiss " or " ↵ Enter "
    if urgent_rows == 1 then
      local cw = rex.text.width(cue_short)
      ui:print(1, line, v.rail("┃ "), v.text(fit_p(urgent_title, math.max(6, w - 2 - cw - 1))))
      ui:print(w - cw + 1, line, v.cue(cue_short))
      line = line + 1
    else
      ui:print(1, line, v.rail("┃ "), v.text(fit_p(urgent_title, w - 2)))
      line = line + 1
      if urgent_rows >= 3 and urgent_sub and urgent_sub ~= "" and line <= h then
        ui:print(1, line, v.rail("┃ "), MSG_P.dim(fit_p(urgent_sub, w - 2)))
        line = line + 1
      end
      if line <= h then
        if is_dismiss then
          local rest = (w >= 54) and " Pane closed" or ""
          ui:print(1, line, v.rail("┃ "), v.cue(cue_short), MSG_P.plain(fit(rest, math.max(0, w - 2 - rex.text.width(cue_short)))))
        else
          local rest
          if att.handoff == "respond" then
            rest = (w >= 68) and " Jump to pane to respond (read-only view)" or " Open pane to respond"
          elseif att.handoff == "inspect" then
            rest = (w >= 68) and " Jump to pane to inspect failure" or " Inspect in pane"
          else
            rest = (w >= 68) and " Jump to pane to check progress" or " Check in pane"
          end
          local show_age = (att.level ~= "warn" and age_ago ~= "" and w >= 64)
          local age_w = show_age and (rex.text.width(age_ago) + 2) or 0
          local avail_rest = math.max(0, w - 2 - rex.text.width(cue_short) - age_w)
          ui:print(1, line, v.rail("┃ "), v.cue(cue_short), MSG_P.plain(fit(rest, avail_rest)))
          if show_age then
            ui:print(w - rex.text.width(age_ago) + 1, line, MSG_P.dim(age_ago))
          end
        end
        line = line + 1
      end
    end
  end

  -- Detail toggle (`d`): pinned directly below sticky Urgent Card (or top when non-urgent)
  if inst.detail_open and detail_rows > 0 and line <= h then
    local status = it.exited and ("exit " .. tostring(it.exit_code or "?")) or it.state
    local id_line = (inst.scope == "all") and (it.block_id .. " · " .. (it.session_id or "-")) or it.block_id
    if detail_rows == 1 then
      local one = id_line .. " · pid " .. tostring(it.pid or "-") .. " · " .. (it.source or "?")
      ui:print(3, line, MSG_P.dim(fit_p(one, w - 2)))
      line = line + 1
    else
      local meta1 = status .. (it.kind and (" · " .. it.kind) or "") .. " · pid " .. tostring(it.pid or "-") .. " · " .. (it.source or "?")
      ui:print(3, line, MSG_P.dim(fit_p(meta1, w - 2)))
      line = line + 1
      if line <= h then
        ui:print(3, line, MSG_P.dim(fit_p(id_line, w - 2)))
        line = line + 1
      end
      if detail_rows >= 3 and line <= h and it.cwd ~= "" then
        local dir_line = "Directory · " .. display_directory(it.cwd)
        ui:print(3, line, MSG_P.dim(trunc(dir_line, math.max(1, w - 2))))
        line = line + 1
      end
    end
  end

  local bottom_limit = show_tier_l_dir and (h - 1) or h

  -- ZONE 2: Pinned 1-line Collapsed Summary + Chronological Stream OR Calm Fallback Hero
  if (summary_rows > 0 or #flat_rows > 0) and stream_budget > 0 then
    local stream_end_row = bottom_limit - done_cue_rows
    if summary_rows > 0 and line <= stream_end_row then
      print_runs(ui, 2, line, math.max(1, w - 1), msg_summary_runs(th, tl, w))
      line = line + 1
    end
    for i = start_i, end_i do
      if line > stream_end_row then break end
      local r = flat_rows[i]
      if r.kind == "tool" then
        local b = r.block
        local body_st = (b.status == "running") and MSG_P.strong or ((b.status == "fail") and MSG_P.err_plain or MSG_P.plain)
        local verb_st = b.status == "running" and MSG_P.working or MSG_P.tool_verb_d
        local left_end = ui:print(2, line, r.mark_style(r.mark .. " "), MSG_P.dim(r.stamp),
          verb_st(r.verb .. " "), body_st(r.target))
        if r.result ~= "" and r.result_x > left_end then
          ui:print(r.result_x, line, r.result_style(r.result))
        end
      elseif r.kind == "error_block" then
        local b = r.block
        local x = ui:print(2, line, MSG_P.err("✕ "))
        if show_ts and b.ts then
          x = ui:print(x, line, MSG_P.dim(os.date("%H:%M", b.ts) .. " "))
        end
        local room = math.max(1, w - x + 1)
        ui:print(x, line, MSG_P.err(fit_p(b.title or "Error", room)))
      elseif r.kind == "prompt_card" then
        local b = r.block
        local x = ui:print(2, line, MSG_P.warn("! "))
        if show_ts and b.ts then
          x = ui:print(x, line, MSG_P.dim(os.date("%H:%M", b.ts) .. " "))
        end
        local room = math.max(1, w - x + 1)
        ui:print(x, line, MSG_P.warn(fit_p(b.question or "Prompt", room)))
      elseif r.kind == "progress" then
        local bw = math.min(18, math.max(8, math.floor(w * 0.22)))
        local f_seg, e_seg = msg_progress_bar(r.pct, bw, r.pstate)
        local suffix = string.format(" %d%% · %s", r.pct, r.label or "working")
        ui:print(4, line, f_seg, e_seg, MSG_P.dim(fit(suffix, math.max(1, w - 4 - bw))))
      elseif r.kind == "detail" then
        ui:print(4, line, (r.fail and MSG_P.err_plain or MSG_P.dim)("└ " .. fit_p(r.text, math.max(4, w - 6))))
      elseif r.kind == "reply" then
        local bar_st = r.streaming and MSG_P.rail_reply or MSG_P.rail_done
        local txt_st = (cur.state == "done") and MSG_P.strong or MSG_P.plain
        ui:print(2, line, bar_st("│ "), txt_st(r.text))
      elseif r.kind == "thinking" then
        ui:print(2, line, MSG_P.dim("◌ " .. fit(r.text, math.max(4, w - 4))))
      end
      line = line + 1
    end
    if done_cue_rows == 1 and line <= bottom_limit then
      local cue = (w >= 62) and "Enter ↵ review in pane · x dismiss" or "Enter ↵ review · x clear"
      ui:print(2, line, MSG_P.cue_subtle(fit(cue, math.max(1, w - 2))))
    end
  elseif not v.urgent and line <= bottom_limit then
    -- Clean empty-stream Hero (idle / unknown / L1-only working or done)
    local hero_txt = (cur.action and cur.action ~= "") and cur.action
      or (cur.state == "idle" and "Ready — waiting for prompt" or "Observing pane")
    local hero_st = (cur.state == "idle" or cur.state == "unknown") and MSG_P.plain or MSG_P.strong
    local show_enter_inline = (cur.state == "done" and it.unread and done_cue_rows == 0)
    local right = show_enter_inline and " ↵ Enter "
      or ((fresh.status == "quiet" and fresh.silent_label ~= "") and ("quiet " .. fresh.silent_label)
      or ((w >= 54) and age_ago or age_raw))
    local rw = (right ~= "") and (rex.text.width(right) + 1) or 0
    ui:print(1, line, v.rail("┃ "), hero_st(fit_p(hero_txt, math.max(6, w - 2 - rw))))
    if rw > 0 then
      ui:print(w - rex.text.width(right) + 1, line, show_enter_inline and v.cue(right) or MSG_P.dim(right))
    end
    line = line + 1
    if line <= bottom_limit then
      if cur.state == "working" and cur.progress and type(cur.progress.pct) == "number" and w >= 48 then
        local bw = math.min(18, math.max(8, math.floor(w * 0.22)))
        local f_seg, e_seg = msg_progress_bar(cur.progress.pct, bw, cur.progress.state)
        local suffix = string.format(" %d%% · %s", cur.progress.pct, cap_word(cur.phase or "working"))
        if cur.detail and cur.detail ~= "" then suffix = suffix .. " (" .. cur.detail .. ")" end
        ui:print(1, line, v.rail("┃ "), f_seg, e_seg, MSG_P.dim(fit(suffix, math.max(1, w - 2 - bw))))
        line = line + 1
      elseif cur.state == "working" and cur.detail and cur.detail ~= "" and (bottom_limit - line + 1) >= 2 then
        local info = cap_word(cur.phase or "running") .. " · " .. cur.detail
        ui:print(1, line, v.rail("┃ "), MSG_P.dim(fit(info, math.max(1, w - 2))))
        line = line + 1
      elseif cur.state == "done" and it.unread and done_cue_rows == 1 then
        local cue = (w >= 62) and "Enter ↵ review in pane · x dismiss" or "Enter ↵ review · x clear"
        ui:print(1, line, v.rail("┃ "), v.cue(fit(cue, math.max(1, w - 2))))
        line = line + 1
      end
    end
  end

  if show_tier_l_dir then
    local dir_text = "Directory · " .. display_directory(it.cwd)
    ui:print(3, h, MSG_P.dim(trunc(dir_text, math.max(1, w - 2))))
  end
end

local function render_help(ui)
  if P.is_cyber then ui:fill(P.canvas) end
  local items = {
    { "←→ / h l / j k", "Select previous / next agent" },
    { "↑ / ↓", "Move between card rows" },
    { "Enter / Dbl-click", "Jump to target pane" },
    { "[ ] / PgUp PgDn", "Scroll replies & steps by line / page" },
    { "e", "Expand / collapse tools & thinking" },
    { "c", "Cycle theme (auto / dark / light / ansi)" },
    { "d / x / r", "Details / dismiss / refresh" },
    { "? / Esc / q", "Help / back / close pane" },
  }
  ui:print(1, 1, P.accent(fit("Agents — Shortcuts", ui.width)))
  divider(ui, 2)
  local y = 3
  for _, it in ipairs(items) do
    if y > ui.height then break end
    local k_str = rex.text.pad(it[1], 19)
    ui:print(2, y, P.accent(trunc(k_str, math.max(1, ui.width - 2))))
    if ui.width > 22 then
      ui:print(22, y, P.plain(trunc(it[2], ui.width - 22)))
    end
    y = y + 1
  end
end

local function render_board(inst, ui, sel_idx)
  local h, w = ui.height, ui.width
  inst.hit_rows = {}
  if P.is_cyber then ui:fill(P.canvas) end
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
    ui:print(1, 1, P.err(trunc(inst.notice, w)))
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
      if i == sel_idx then row:fill(P.sel_row) end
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
  local hints = {
    { key = w < 56 and "↑↓" or "←→↑↓", label = "move" },
    { key = "Enter", label = "jump" },
  }
  if w >= 44 then hints[#hints + 1] = { key = "[]", label = "scroll" } end
  if w >= 52 then hints[#hints + 1] = { key = "e", label = inst.msg_expanded and "compact" or "expand" } end
  if w >= 60 then hints[#hints + 1] = { key = "d", label = inst.detail_open and "less" or "info" } end
  if w >= 68 then hints[#hints + 1] = { key = "x", label = "clear" } end
  if w >= 74 then hints[#hints + 1] = { key = "?", label = "help" } end
  if w >= 80 then hints[#hints + 1] = { key = "r", label = "refresh" } end
  if w >= 88 then hints[#hints + 1] = { key = "c", label = "theme" } end
  hints[#hints + 1] = { key = "q", label = "quit" }
  if P.is_cyber then
    ftr:fill(P.chrome)
    local function hint_width(it)
      return rex.text.width(" " .. it.key .. " ") + 1 + rex.text.width(it.label)
    end
    local quit_it = hints[#hints]
    local quit_w = hint_width(quit_it)
    local drawn = {}
    local used = 0
    for i = 1, #hints - 1 do
      local it = hints[i]
      local sw = hint_width(it)
      local gap_before = (#drawn > 0) and 1 or 0
      -- Reserve room for `q quit` (plus 1 separator col) so quit is never dropped.
      local need_with_quit = used + gap_before + sw + 1 + quit_w
      if need_with_quit <= w then
        drawn[#drawn + 1] = it
        used = used + gap_before + sw
      elseif i <= 2 and used + gap_before + sw <= w then
        drawn[#drawn + 1] = it
        used = used + gap_before + sw
      end
    end
    local quit_gap = (#drawn > 0) and 1 or 0
    if used + quit_gap + quit_w <= w then
      drawn[#drawn + 1] = quit_it
    end
    local x = 1
    for i, it in ipairs(drawn) do
      if i > 1 then x = ftr:print(x, 1, P.chrome(" ")) end
      x = ftr:print(x, 1, P.foot_key(" " .. it.key .. " "), P.chrome(" "), P.foot_label(it.label))
    end
  else
    ftr:hints(hints)
  end
end

draw_agents = function(inst, ui)
  activate_palette(inst.scheme)
  if inst.dev_owner then
    draw_dev_view(inst, ui)
  elseif inst.dev_main then
    draw_dev_strip(inst, ui, sync_selection(inst))
  else
    local board, ftr = ui:cut_bottom(1)
    local sel_idx = sync_selection(inst)
    render_board(inst, board, sel_idx)
    render_footer(inst, ftr, ui.width)
  end
end
end -- rendering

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
  if not ev_bid or not inst.tracked[ev_bid] then return end
  local now_sec = os.time()
  local changed = false
  local st = nil
  if ev_name == "terminal.program_status_changed" and type(payload) == "table" then
    local rec = payload.record or payload
    -- Ignore bare invalidation events ({ session_id, block_id, origin = "event" }) with no state;
    -- scan_window fetches the authoritative record via block.method("program_status").
    if type(rec) ~= "table" or rec.state == nil then return end
    st = get_live_state(inst, ev_bid, true)
    changed = steps_mod.ingest_l1(st, {
      state = rec.state,
      kind = rec.kind,
      title = rec.title,
      msg = rec.msg,
      progress = rec.progress,
      updated_at = rec.updated_at,
      updated_at_sec = parse_rfc3339(rec.updated_at) or now_sec,
    }, now_sec)
  elseif ev_name == "terminal.progress_report" and type(payload) == "table" then
    if payload.progress == nil and payload.state == nil then return end
    st = get_live_state(inst, ev_bid, true)
    changed = steps_mod.ingest_progress(st, payload, now_sec)
  elseif ev_name == "terminal.desktop_notification" and type(payload) == "table" then
    if payload.title == nil and payload.body == nil then return end
    st = get_live_state(inst, ev_bid, true)
    changed = steps_mod.ingest_notification(st, payload.title, payload.body, now_sec)
  elseif ev_name == "terminal.bell" or ev_name == "terminal.pwd_changed" then
    st = get_live_state(inst, ev_bid, true)
    changed = steps_mod.ingest_event(st, ev_name, type(payload) == "table" and payload or nil, now_sec)
  elseif ev_name == "terminal.process_changed" and type(payload) == "table" and payload.subproc ~= nil then
    st = get_live_state(inst, ev_bid, true)
    changed = steps_mod.ingest_event(st, ev_name, payload, now_sec)
  elseif ev_name == "terminal.child_exited" and type(payload) == "table"
    and (payload.exit_code ~= nil or payload.error ~= nil) then
    st = get_live_state(inst, ev_bid, true)
    changed = steps_mod.ingest_event(st, ev_name, payload, now_sec)
  end
  if st and ev_bid == inst.selected_id and inst.message_mode == "steps" then
    local sel_item = find_item_by_id(inst, ev_bid)
    local fp = steps_mod.fingerprint(st, sel_item, now_sec)
    if changed or fp ~= inst.last_live_fp then
      inst.last_live_fp = fp
      inst.render_seq = inst.render_seq + 1
      inst.block:redraw()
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
            if inst.dev_owner then
              exit_interact(inst, "Agent exited")
              inst.block:redraw()
            else
              exit_interact(inst)
            end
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
          if not inst.dev_main then capture_push_anchor(inst, ev_name, ev_bid, payload) end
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
    local host_sid, host_view, host_w = locate_host(inst, true)
    local dest = find_block_in_view(host_view, bid)
    if not host_sid or not dest then return nil, "out_of_scope" end
    if inst.dev_main or inst.dev_owner then
      if not host_w or host_sid ~= bind.session_id or dest.window_id ~= bind.window_id then
        return nil, "out_of_scope"
      end
      if inst.dev_owner and not dev.matches(instances[inst.dev_owner], host_view, host_w, inst.block_id) then
        return nil, "out_of_scope"
      end
    end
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

activate_dev = function(strip, bid)
  local item = find_item_by_id(strip, bid)
  if not item then return { ok = false, reason = "no_selection" } end
  local target, reason = verify_live_agent_target(strip, item)
  if not target then
    fail_interact(strip, strip.block, reason)
    return { ok = false, reason = reason }
  end
  local sid, view, window = locate_host(strip, true)
  local link, err = dev.open(strip, view, window, item)
  if not link then
    strip.notice = err
    strip.block:redraw()
    return { ok = false, reason = err }
  end
  local panel = instances[link.block_id]
  if panel then
    dev.bind(panel, strip)
    refresh_dev_view(panel, true)
    panel.block:redraw()
  end
  if item.unread then dismiss_item(strip, bid) end
  select_agent(strip, bid)
  strip.block:redraw()
  return { ok = true, session_id = sid, window_id = window.window_id, block_id = link.block_id, target_id = bid }
end

refresh_dev_view = function(inst, force)
  inst.last_refresh_ok = true
  if not inst.interact then
    sync_live_timer(inst)
    return false
  end
  local target, reason = verify_live_agent_target(inst, inst.interact_target)
  if not target then
    fail_interact(inst, inst.block, reason)
    sync_live_timer(inst)
    return true
  end
  local changed = (force or not inst.live_timer) and sample_selected_vt(inst, false)
  sync_live_timer(inst)
  return changed
end

local function set_message_mode(inst, mode)
  if inst.dev_owner or inst.dev_main then return { ok = false, message_mode = inst.message_mode } end
  if mode == "steps" then
    return { ok = true, message_mode = "steps", interact = false }
  end
  return { ok = false, message_mode = "steps", interact = false }
end

local function set_interact(inst, enabled)
  if not is_live_allowed(inst) then
    if not enabled then
      if exit_interact(inst) then inst.block:redraw() end
      return { ok = true, interact = false, message_mode = inst.message_mode }
    end
    return { ok = false, interact = false, reason = "live_disabled", message_mode = inst.message_mode }
  end
  return { ok = false, interact = inst.interact }
end

local function pan_vt(inst, dx, dy, follow)
  if not is_live_allowed(inst) or inst.message_mode ~= "live" then return false end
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

local function scroll_message(inst, delta)
  local max_s = inst.msg_max_scroll or 0
  local cur = inst.msg_scroll or 0
  local nxt = math.max(0, math.min(max_s, cur + delta))
  if nxt ~= cur then
    inst.msg_scroll = nxt
    inst.render_seq = inst.render_seq + 1
    inst.block:redraw()
  end
  return { msg_scroll = inst.msg_scroll, msg_max_scroll = max_s }
end

local function toggle_expand(inst)
  inst.msg_expanded = not inst.msg_expanded
  inst.msg_scroll = 0
  inst.render_seq = inst.render_seq + 1
  inst.block:redraw()
end

local function sync_workspace_scheme(inst)
  local panel = inst.workspace and instances[inst.workspace.block_id]
  if panel and not panel.closed then
    panel.scheme = inst.scheme
    panel.render_seq = panel.render_seq + 1
    panel.block:redraw()
  end
end

local function handle_key(b, ev)
  if type(ev) ~= "table" then return false end
  local inst = get_or_init_instance(b)
  local k = type(ev.key) == "string" and ev.key or ""
  local ch = type(ev.text) == "string" and ev.text or ""
  local k_low = k:lower()

  if inst.dev_owner then
    if k_low == "ctrl+]" or k_low == "ctrl+bracketright" then
      local _, view, w = locate_host(inst, true)
      dev.back(instances[inst.dev_owner], view, w, b.id)
      return true
    end
    if not inst.interact then return true end
  elseif inst.dev_main then
    if k_low == "esc" or k_low == "escape" then
      local _, _, w = locate_host(inst, true)
      dev.home(inst, w)
      b:redraw()
      return true
    end
    -- No hidden Message, interact or details modes on the short strip.
    if k_low ~= "enter" and k_low ~= "q" and k_low ~= "r" then
      if k_low == "c" and not ev.ctrl and not ev.alt and not ev.meta and not ev.super then
        inst.scheme = theme.cycle_scheme(inst.scheme)
        inst.render_seq = inst.render_seq + 1
        sync_workspace_scheme(inst)
        b:redraw()
      elseif k_low == "left" or k_low == "h" or k_low == "k" then move_selection(inst, -1)
      elseif k_low == "right" or k_low == "l" or k_low == "j" then move_selection(inst, 1)
      elseif k_low == "up" then move_selection(inst, -1, true)
      elseif k_low == "down" then move_selection(inst, 1, true) end
      return true
    end
  end

  if inst.interact and is_live_allowed(inst) then
    if k_low == "ctrl+]" or k_low == "ctrl+bracketright" then
      set_interact(inst, false)
      return true
    end
    forward_key_to_target(inst, ev)
    return true
  end

  if k_low == "e" then
    toggle_expand(inst)
    return true
  elseif k == "[" or ch == "[" or k_low == "pageup" then
    scroll_message(inst, k_low == "pageup" and 3 or 1)
    return true
  elseif k == "]" or ch == "]" or k_low == "pagedown" then
    scroll_message(inst, k_low == "pagedown" and -3 or -1)
    return true
  elseif k_low == "j" or k_low == "right" or k_low == "l" then
    move_selection(inst, 1)
    return true
  elseif k_low == "k" or k_low == "left" or k_low == "h" then
    move_selection(inst, -1)
    return true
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
    elseif inst.msg_scroll > 0 or inst.msg_expanded then
      inst.msg_scroll = 0
      inst.msg_expanded = false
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
  elseif k_low == "c" and not ev.ctrl and not ev.alt and not ev.meta and not ev.super then
    inst.scheme = theme.cycle_scheme(inst.scheme)
    inst.render_seq = inst.render_seq + 1
    b:redraw()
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
    draw_agents(inst, ui)
    inst.draw_seq = drawn_seq
  end,
  close = function(b)
    local inst = instances[b.id]
    if not inst then return end
    inst.closed = true
    if inst.workspace then dev.dismiss(inst) end
    local parent = instances[inst.dev_owner]
    if parent and parent.workspace and parent.workspace.block_id == b.id then
      parent.workspace = nil
      parent.render_seq = parent.render_seq + 1
      parent.block:redraw()
    end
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
    if #last_closed_order > MAX.CLOSED_STATS then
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
  local in_msg = (is_live_allowed(inst) and inst.message_mode == "live" and r and x and y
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
  if inst.dev_owner and (not inst.interact or not inst.msg_rect or not y or y > inst.msg_rect.h) then
    return true
  end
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
  local in_msg = (is_live_allowed(inst) and inst.message_mode == "live" and r and x and y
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
        inst.last_click_id = h.block_id
        inst.last_click_t = now_m
        select_agent(inst, h.block_id)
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

bt.methods["set_scheme"] = {
  description = "Switch Agents color scheme between auto, dark, light, and ansi.",
  args = { scheme = "string" },
  run = function(b, args)
    local inst = get_or_init_instance(b)
    local next_scheme = theme.normalize_scheme(args and args.scheme)
    inst.scheme = next_scheme
    inst.render_seq = inst.render_seq + 1
    sync_workspace_scheme(inst)
    b:redraw()
    return { ok = true, scheme = next_scheme }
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

bt.methods["dev_reset"] = {
  description = "Return a Dev strip to its original tiled workspace.",
  args = { main = "string" },
  run = function(b, args)
    local inst = get_or_init_instance(b)
    if not inst.dev_main or not dev.dismiss(inst) then return { ok = false } end
    inst.dev_main = args.main
    b:redraw()
    return { ok = true }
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
    local item
    if args.block_id and args.block_id ~= "" then
      item = find_item_by_id(inst, args.block_id)
    elseif args.index then
      item = inst.items[math.floor(args.index)]
    end
    if not item then return { ok = false, selected_id = inst.selected_id } end
    select_agent(inst, item.block_id)
    b:redraw()
    return { ok = true, selected_id = inst.selected_id }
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

bt.methods["toggle_expand"] = {
  description = "Toggle expanded tool details and replies in Message.",
  run = function(b)
    local inst = get_or_init_instance(b)
    toggle_expand(inst)
    return { msg_expanded = inst.msg_expanded }
  end,
}

bt.methods["scroll_message"] = {
  description = "Scroll the read-only Message stream by delta lines (+ up, - down).",
  args = { delta = "number" },
  run = function(b, args)
    return scroll_message(get_or_init_instance(b), math.floor(args.delta or 0))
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
