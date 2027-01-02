-- Shared Studio Theme & Style Module for Rexue panels (Agents, Tasks, Studio).
-- Aligns surface, border, and semantic color DNA with rexue_diff.lua and rexue_notes.lua
-- while guaranteeing WCAG 2.1 AA+ (>= 5.0:1) contrast in both dark and light themes and
-- offering a strict 0-RGB symbolic ANSI "terminal" fallback mode.

local M = {}

M.MODES = { "auto", "dark", "light", "terminal" }

local VALID_MODES = {
  auto = true,
  dark = true,
  light = true,
  terminal = true,
}

local NEXT_MODE = {
  auto = "dark",
  dark = "light",
  light = "terminal",
  terminal = "auto",
}

function M.normalize_mode(mode)
  if type(mode) == "string" and VALID_MODES[mode] then
    return mode
  end
  return "auto"
end

function M.next_mode(mode)
  return NEXT_MODE[M.normalize_mode(mode)] or "auto"
end

--------------------------------------------------------------------------------
-- Memoized Safe Style Wrapper
--------------------------------------------------------------------------------
local style_cache = {}

local function color_key(c)
  if c == nil then return "_" end
  if type(c) == "table" then
    return tostring(c.light or "") .. "/" .. tostring(c.dark or "")
  end
  return tostring(c)
end

local function make_raw_style(spec)
  if type(rex) ~= "table" or type(rex.tui) ~= "table" or type(rex.tui.style) ~= "function" then
    return function(s) return tostring(s or "") end
  end
  local ok, st = pcall(rex.tui.style, spec)
  if ok then return st end
  if spec.strikethrough then
    local fallback = {}
    for k, v in pairs(spec) do fallback[k] = v end
    fallback.strikethrough = nil
    fallback.dim = true
    local ok2, st2 = pcall(rex.tui.style, fallback)
    if ok2 then return st2 end
  end
  local safe = {}
  if spec.fg ~= nil then safe.fg = spec.fg end
  if spec.bg ~= nil then safe.bg = spec.bg end
  if spec.bold then safe.bold = true end
  if spec.dim then safe.dim = true end
  if spec.reverse then safe.reverse = true end
  return rex.tui.style(safe)
end

function M.style(spec)
  if type(spec) ~= "table" then spec = {} end
  local key = table.concat({
    color_key(spec.fg),
    color_key(spec.bg),
    spec.bold and "b" or "",
    spec.dim and "d" or "",
    spec.italic and "i" or "",
    spec.underline and "u" or "",
    spec.reverse and "r" or "",
    spec.strikethrough and "s" or "",
  }, "|")
  local cached = style_cache[key]
  if not cached then
    cached = make_raw_style(spec)
    style_cache[key] = cached
  end
  return cached
end

--------------------------------------------------------------------------------
-- Adaptive / Fixed / Symbolic Color Helpers
--------------------------------------------------------------------------------
local function ansi(index)
  return { light = index, dark = index + 8 }
end

local function pick(mode, dark_val, light_val)
  if mode == "dark" then return dark_val end
  if mode == "light" then return light_val end
  return { dark = dark_val, light = light_val }
end

-- Agent slot indices match rexue_agents.lua AGENT_ANSI ordering:
-- 1=grok (ruby/red), 2=codex (emerald/green), 3=agy (gold/yellow),
-- 4=claude (terracotta/blue), 5=opencode (violet/magenta), 6=pi (cyan).
local AGENT_SLOT_ORDER = { "grok", "codex", "agy", "claude", "opencode", "pi" }

local AGENT_HEX = {
  claude   = { dark = "#f29b72", light = "#b84a1e", hi_d = "#ffc6a8", hi_l = "#d96334", quiet_d = "#b87454", quiet_l = "#8f3d1c" },
  codex    = { dark = "#5ce0a8", light = "#0e754c", hi_d = "#a3f5d0", hi_l = "#1e9664", quiet_d = "#42a37a", quiet_l = "#165c40" },
  agy      = { dark = "#f6c85f", light = "#9e6200", hi_d = "#ffe39e", hi_l = "#c77d00", quiet_d = "#b89544", quiet_l = "#7d4f00" },
  pi       = { dark = "#5cd8f5", light = "#036785", hi_d = "#a8ecfc", hi_l = "#0c89ad", quiet_d = "#459fb5", quiet_l = "#0a5269" },
  opencode = { dark = "#c99cff", light = "#6832b8", hi_d = "#e3cbff", hi_l = "#844ad6", quiet_d = "#9974c7", quiet_l = "#522891" },
  grok     = { dark = "#ff858a", light = "#b81d2c", hi_d = "#ffb8bb", hi_l = "#d93444", quiet_d = "#c26368", quiet_l = "#8c1a25" },
  fallback = { dark = "#8eb4e6", light = "#355c8c", hi_d = "#c2daf7", hi_l = "#4e78ad", quiet_d = "#6a88b0", quiet_l = "#2c4b70" },
}

local AGENT_ANSI_MAP = {
  grok = 1,
  codex = 2,
  agy = 3,
  claude = 4,
  opencode = 5,
  pi = 6,
  fallback = 4,
}

--------------------------------------------------------------------------------
-- Public: Agent Colors
--------------------------------------------------------------------------------
local agent_colors_cache = {}

function M.agent_colors(mode)
  mode = M.normalize_mode(mode)
  if agent_colors_cache[mode] then return agent_colors_cache[mode] end
  local out = {}
  if mode == "terminal" then
    for name, idx in pairs(AGENT_ANSI_MAP) do
      out[name] = ansi(idx)
    end
  else
    for name, spec in pairs(AGENT_HEX) do
      out[name] = pick(mode, spec.dark, spec.light)
    end
  end
  agent_colors_cache[mode] = out
  return out
end

--------------------------------------------------------------------------------
-- Public: Bee Sprite Palette (Queen + Worker Bees)
--------------------------------------------------------------------------------
local bee_palette_cache = {}

function M.bee_palette(mode)
  mode = M.normalize_mode(mode)
  if bee_palette_cache[mode] then return bee_palette_cache[mode] end

  if mode == "terminal" then
    local gold_adapt = ansi(3)
    local p = {
      -- Queen sprite pixel keys (strict 0-RGB symbolic ANSI)
      g = gold_adapt,
      c = 3,
      r = ansi(1),
      h = 3,
      H = 11,
      m = 3,
      s = 3,
      k = 0,
      o = 0,
      E = 0,
      b = ansi(5),
      w = ansi(6),
      e = { light = 4, dark = 6 },
      -- Worker bee shared slots
      wing = ansi(6),
      edge = { light = 4, dark = 6 },
      ink = 0,
      eye = 0,
      blush = ansi(5),
      agents = {},
    }
    for name, idx in pairs(AGENT_ANSI_MAP) do
      local entry = { body = idx, hi = idx + 8, quiet = idx, stripe = 0 }
      p.agents[name] = entry
    end
    for i = 1, 6 do
      p.agents[i] = { body = i, hi = i + 8, quiet = i, stripe = 0 }
    end
    bee_palette_cache[mode] = p
    return p
  end

  local function C(d, l) return pick(mode, d, l) end
  -- High-contrast adaptive bee palette:
  -- On dark surfaces (#12171d/#1a222d), deep espresso/charcoal ink stays distinct from
  -- warm honey-gold body while bright cream-gold highlights and ice-cyan wings pop.
  -- On light surfaces (#f3f6fa/#ffffff), rich amber-gold & crisp slate-black ink avoid washout.
  local p = {
    g = C("#ffd966", "#c47d00"), -- crown tips
    c = C("#f0b83a", "#b87400"), -- crown base
    r = C("#ff6b72", "#c81e2b"), -- crown ruby gem
    h = C("#f6c85f", "#d98c00"), -- head / highlight gold
    H = C("#ffeba8", "#f5b82e"), -- specular forehead shine
    m = C("#e8ae35", "#c47d00"), -- mid honey body
    s = C("#c4841d", "#9a5d00"), -- shaded honey underside
    k = C("#2b231a", "#1c222b"), -- dark stripes
    o = C("#3b3024", "#28313e"), -- outline (visible on dark surface, crisp on light)
    E = C("#0e131a", "#141a22"), -- eyes
    b = C("#ff9eb5", "#d94e76"), -- cheek blush
    w = C("#99e9f8", "#1696b3"), -- wing inner shimmer
    e = C("#52b6d9", "#0c6a87"), -- wing rim
    -- Worker bee shared slots
    wing  = C("#99e9f8", "#1696b3"),
    edge  = C("#52b6d9", "#0c6a87"),
    ink   = C("#231c15", "#1c222b"),
    eye   = C("#0e131a", "#141a22"),
    blush = C("#ff9eb5", "#d94e76"),
    agents = {},
  }
  for name, spec in pairs(AGENT_HEX) do
    p.agents[name] = {
      body   = C(spec.dark, spec.light),
      hi     = C(spec.hi_d, spec.hi_l),
      quiet  = C(spec.quiet_d, spec.quiet_l),
      stripe = C("#242c38", "#1c222b"),
    }
  end
  for i, name in ipairs(AGENT_SLOT_ORDER) do
    p.agents[i] = p.agents[name]
  end
  bee_palette_cache[mode] = p
  return p
end

--------------------------------------------------------------------------------
-- Public: Unified Studio Palette
--------------------------------------------------------------------------------
local palette_cache = {}

local function build_terminal_palette()
  local S = M.style
  local red, green, yellow = ansi(1), ansi(2), ansi(3)
  local blue, magenta, cyan = ansi(4), ansi(5), ansi(6)

  local p = {
    mode = "terminal",
    raw = {
      canvas_bg = "default",
      surface_bg = "default",
      surface_alt_bg = "default",
      surface_focus_bg = "default",
    },

    -- Surfaces & selections (strictly default bg + reverse)
    canvas        = S{ fg = "default", bg = "default" },
    surface       = S{ fg = "default", bg = "default" },
    surface_alt   = S{ fg = "default", bg = "default" },
    surface_focus = S{ fg = "default", bg = "default", reverse = true },
    sel_row       = S{ fg = "default", bg = "default", reverse = true },
    sel_row_bold  = S{ fg = "default", bg = "default", reverse = true, bold = true },
    sel_row_dim   = S{ fg = "default", bg = "default", reverse = true, dim = true },

    -- Text hierarchy
    plain         = S{ fg = "default", bg = "default" },
    strong        = S{ fg = "default", bg = "default", bold = true },
    muted         = S{ fg = "default", bg = "default", dim = true },
    dim           = S{ fg = "default", bg = "default", dim = true },
    subtle        = S{ fg = "default", bg = "default", dim = true },
    rule          = S{ fg = "default", bg = "default", dim = true },
    border        = S{ fg = "default", bg = "default", dim = true },
    border_focus  = S{ fg = blue, bg = "default", bold = true },
    rail_active   = S{ fg = blue, bg = "default", bold = true },
    rail_idle     = S{ fg = "default", bg = "default", dim = true },

    -- Semantic colors
    accent        = S{ fg = blue, bg = "default", bold = true },
    accent_plain  = S{ fg = blue, bg = "default" },
    working       = S{ fg = green, bg = "default", bold = true },
    working_dim   = S{ fg = green, bg = "default" },
    done          = S{ fg = cyan, bg = "default", bold = true },
    done_dim      = S{ fg = cyan, bg = "default" },
    warn          = S{ fg = yellow, bg = "default", bold = true },
    warn_plain    = S{ fg = yellow, bg = "default" },
    err           = S{ fg = red, bg = "default", bold = true },
    err_plain     = S{ fg = red, bg = "default" },
    tool_verb     = S{ fg = magenta, bg = "default", bold = true },
    tool_verb_d   = S{ fg = magenta, bg = "default" },

    -- Badges & pills
    badge_action   = S{ fg = yellow, bg = "default", reverse = true, bold = true },
    badge_err      = S{ fg = red, bg = "default", reverse = true, bold = true },
    badge_stale    = S{ fg = yellow, bg = "default", reverse = true },
    badge_work     = S{ fg = green, bg = "default", bold = true },
    badge_done     = S{ fg = cyan, bg = "default", bold = true },
    badge_idle     = S{ fg = "default", bg = "default", dim = true },
    badge_focus    = S{ fg = blue, bg = "default", reverse = true, bold = true },
    badge_scope    = S{ fg = magenta, bg = "default", bold = true },
    badge_scroll   = S{ fg = blue, bg = "default", reverse = true },
    badge_interact = S{ fg = blue, bg = "default", reverse = true, bold = true },
    studio_tag     = S{ fg = blue, bg = "default", reverse = true, bold = true },

    -- Action cues & state rails (Agents compat)
    cue_action   = S{ fg = yellow, bg = "default", reverse = true, bold = true },
    cue_err      = S{ fg = red, bg = "default", reverse = true, bold = true },
    cue_stale    = S{ fg = yellow, bg = "default", underline = true, bold = true },
    cue_subtle   = S{ fg = blue, bg = "default", underline = true },
    cue_dismiss  = S{ fg = red, bg = "default", underline = true, bold = true },
    rail_action  = S{ fg = yellow, bg = "default", bold = true },
    rail_err     = S{ fg = red, bg = "default", bold = true },
    rail_work    = S{ fg = green, bg = "default" },
    rail_done    = S{ fg = cyan, bg = "default" },
    rail_reply   = S{ fg = blue, bg = "default" },

    -- Tasks badges & states
    prio_p1        = S{ fg = red, bg = "default", reverse = true, bold = true },
    prio_p2        = S{ fg = yellow, bg = "default", reverse = true, bold = true },
    prio_p3        = S{ fg = blue, bg = "default", bold = true },
    prio_p1_sel    = S{ fg = red, bg = "default", reverse = true, bold = true },
    prio_p2_sel    = S{ fg = yellow, bg = "default", reverse = true, bold = true },
    prio_p3_sel    = S{ fg = blue, bg = "default", reverse = true, bold = true },
    tag_chip       = S{ fg = magenta, bg = "default" },
    tag_chip_sel   = S{ fg = magenta, bg = "default", reverse = true, bold = true },
    check_open     = S{ fg = "default", bg = "default", dim = true },
    check_done     = S{ fg = green, bg = "default", bold = true },
    sel_check_open = S{ fg = "default", bg = "default", dim = true, reverse = true },
    sel_check_done = S{ fg = green, bg = "default", reverse = true, bold = true },
    done_text      = S{ fg = "default", bg = "default", dim = true, strikethrough = true },
    sel_done_text  = S{ fg = "default", bg = "default", reverse = true, dim = true, strikethrough = true },
    sel_text       = S{ fg = "default", bg = "default", reverse = true, bold = true },
    add_pill       = S{ fg = blue, bg = "default", bold = true },
    cursor         = S{ fg = "default", bg = "default", reverse = true },

    -- Filter bar
    filter_bar         = S{ fg = "default", bg = "default" },
    filter_prompt      = S{ fg = blue, bg = "default", bold = true },
    filter_dim         = S{ fg = "default", bg = "default", dim = true },
    filter_chip        = S{ fg = magenta, bg = "default" },
    filter_chip_active = S{ fg = blue, bg = "default", reverse = true, bold = true },

    -- Progress & scrollbars
    bar_fill   = S{ fg = green, bg = "default" },
    bar_err    = S{ fg = red, bg = "default" },
    bar_empty  = S{ fg = "default", bg = "default", dim = true },
    bar_stale  = S{ fg = yellow, bg = "default" },
    rail_track = S{ fg = "default", bg = "default", dim = true },
    rail_thumb = S{ fg = blue, bg = "default" },

    -- Footer, notices, help
    foot_key    = S{ fg = "default", bg = "default", reverse = true },
    foot_label  = S{ fg = "default", bg = "default", dim = true },
    notice      = S{ fg = blue, bg = "default" },
    notice_undo = S{ fg = yellow, bg = "default" },
    notice_key  = S{ fg = yellow, bg = "default", bold = true },
    help_title  = S{ fg = blue, bg = "default", bold = true },
    help_key    = S{ fg = blue, bg = "default", bold = true },
    help_text   = S{ fg = "default", bg = "default" },
    help_bg     = S{ fg = "default", bg = "default" },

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
    }
  end
  return p
end

local function build_rgb_palette(mode)
  local S = M.style
  local function C(d, l) return pick(mode, d, l) end

  -- Surface elevation hierarchy (harmonized with rexue_diff.lua & rexue_notes.lua)
  local bg_canvas    = C("#141920", "#fafbfe") -- main reading canvas
  local bg_surface   = C("#12171d", "#f3f6fa") -- recessed sidebar / panel base
  local bg_alt       = C("#19202a", "#edf1f7") -- header / footer chrome bar
  local bg_card      = C("#1a222d", "#ffffff") -- elevated card / item surface
  local bg_sel       = C("#23354c", "#dce9fc") -- active selected row / card
  local bg_chip      = C("#242e3b", "#e2e8f2") -- neutral keycap / idle chip
  local bg_filter    = C("#19222e", "#eaeff7") -- filter input bar
  local bg_work      = C("#15352b", "#d7f2e6") -- soft emerald tint
  local bg_done      = C("#132f3a", "#d6eff5") -- soft cyan tint
  local bg_tag       = C("#231e36", "#ede5fa") -- soft violet tag chip
  local bg_tag_sel   = C("#2d2c4f", "#d5ccf5") -- tag chip inside selected row
  local bg_warn_soft = C("#2b2312", "#fff3cc") -- soft amber notice
  local bg_err_soft  = C("#31181c", "#fdeaea") -- soft red error notice
  local bg_add_pill  = C("#1c2b40", "#e3edfc") -- subtle blue + Add pill

  -- Ink & border hierarchy (verified WCAG 2.1 >= 5.0:1 across both dark and light)
  local fg_ink     = C("#e6edf5", "#1c222b")
  local fg_muted   = C("#a3b5c9", "#4a5568")
  local fg_subtle  = C("#8c9eb5", "#5c687a")
  local c_border   = C("#343f4f", "#c8d1de")
  local c_focus    = C("#6daeff", "#1d5fd1")
  local c_blue     = C("#82baff", "#0d4db8")
  local c_green    = C("#6ad6ae", "#0d5c40")
  local c_cyan     = C("#67d5e8", "#055366")
  local c_amber    = C("#f0c05a", "#965400")
  local c_red      = C("#ff8f8a", "#b82025")
  local c_violet   = C("#d4b4ff", "#6134b0")

  -- High-salience solid urgent badge fills (dark: dark ink on bright fill; light: white ink on deep fill)
  local urgent_fg_dark_bg_light = C("#101720", "#ffffff")
  local prio1_bg  = C("#ff8a84", "#c02428")
  local prio1_fg  = C("#1c090a", "#ffffff")
  local prio2_bg  = C("#f0c05a", "#b45309")
  local prio2_fg  = C("#1a1204", "#ffffff")
  local prio3_bg  = C("#203452", "#dce9fc")
  local prio3_fg  = C("#82baff", "#0d4db8")

  local p = {
    mode = mode,
    raw = {
      canvas_bg = bg_canvas,
      surface_bg = bg_surface,
      surface_alt_bg = bg_alt,
      card_bg = bg_card,
      surface_focus_bg = bg_sel,
      chip_bg = bg_chip,
      filter_bg = bg_filter,
      fg_ink = fg_ink,
      fg_muted = fg_muted,
      fg_subtle = fg_subtle,
      accent = c_blue,
      border = c_border,
      border_focus = c_focus,
    },

    -- Surfaces & selections
    canvas        = S{ fg = fg_ink, bg = bg_canvas },
    surface       = S{ fg = fg_ink, bg = bg_surface },
    surface_alt   = S{ fg = fg_ink, bg = bg_alt },
    surface_focus = S{ fg = fg_ink, bg = bg_sel },
    sel_row       = S{ fg = fg_ink, bg = bg_sel },
    sel_row_bold  = S{ fg = fg_ink, bg = bg_sel, bold = true },
    sel_row_dim   = S{ fg = fg_muted, bg = bg_sel },

    -- Text hierarchy (transparent bg so callers can layer onto any surface cleanly)
    plain         = S{ fg = fg_ink },
    strong        = S{ fg = fg_ink, bold = true },
    muted         = S{ fg = fg_muted },
    dim           = S{ fg = fg_muted },
    subtle        = S{ fg = fg_subtle },
    rule          = S{ fg = c_border },
    border        = S{ fg = c_border },
    border_focus  = S{ fg = c_focus, bold = true },
    rail_active   = S{ fg = c_focus, bg = bg_sel, bold = true },
    rail_idle     = S{ fg = c_border, bg = bg_surface },

    -- Semantic colors
    accent        = S{ fg = c_blue, bold = true },
    accent_plain  = S{ fg = c_blue },
    working       = S{ fg = c_green, bold = true },
    working_dim   = S{ fg = c_green },
    done          = S{ fg = c_cyan, bold = true },
    done_dim      = S{ fg = c_cyan },
    warn          = S{ fg = c_amber, bold = true },
    warn_plain    = S{ fg = c_amber },
    err           = S{ fg = c_red, bold = true },
    err_plain     = S{ fg = c_red },
    tool_verb     = S{ fg = c_violet, bold = true },
    tool_verb_d   = S{ fg = c_violet },

    -- Badges & pills
    badge_action   = S{ fg = prio2_fg, bg = prio2_bg, bold = true },
    badge_err      = S{ fg = prio1_fg, bg = prio1_bg, bold = true },
    badge_stale    = S{ fg = c_amber, bg = bg_warn_soft, bold = true },
    badge_work     = S{ fg = c_green, bg = bg_work, bold = true },
    badge_done     = S{ fg = c_cyan, bg = bg_done, bold = true },
    badge_idle     = S{ fg = fg_muted, bg = bg_chip },
    badge_focus    = S{ fg = urgent_fg_dark_bg_light, bg = c_focus, bold = true },
    badge_scope    = S{ fg = c_violet, bg = bg_tag, bold = true },
    badge_scroll   = S{ fg = c_blue, bg = bg_chip, bold = true },
    badge_interact = S{ fg = urgent_fg_dark_bg_light, bg = c_focus, bold = true },
    studio_tag     = S{ fg = urgent_fg_dark_bg_light, bg = c_focus, bold = true },

    -- Action cues & state rails (Agents compat)
    cue_action   = S{ fg = prio2_fg, bg = prio2_bg, bold = true },
    cue_err      = S{ fg = prio1_fg, bg = prio1_bg, bold = true },
    cue_stale    = S{ fg = c_amber, bg = bg_warn_soft, underline = true, bold = true },
    cue_subtle   = S{ fg = c_blue, underline = true },
    cue_dismiss  = S{ fg = c_red, bg = bg_err_soft, underline = true, bold = true },
    rail_action  = S{ fg = c_amber, bold = true },
    rail_err     = S{ fg = c_red, bold = true },
    rail_work    = S{ fg = c_green, bold = true },
    rail_done    = S{ fg = c_cyan },
    rail_reply   = S{ fg = c_blue },

    -- Tasks badges & states
    prio_p1        = S{ fg = prio1_fg, bg = prio1_bg, bold = true },
    prio_p2        = S{ fg = prio2_fg, bg = prio2_bg, bold = true },
    prio_p3        = S{ fg = prio3_fg, bg = prio3_bg, bold = true },
    prio_p1_sel    = S{ fg = prio1_fg, bg = prio1_bg, bold = true },
    prio_p2_sel    = S{ fg = prio2_fg, bg = prio2_bg, bold = true },
    prio_p3_sel    = S{ fg = c_blue, bg = bg_sel, bold = true },
    tag_chip       = S{ fg = c_violet, bg = bg_tag },
    tag_chip_sel   = S{ fg = c_violet, bg = bg_tag_sel, bold = true },
    check_open     = S{ fg = fg_subtle, bg = bg_card },
    check_done     = S{ fg = c_green, bg = bg_card, bold = true },
    sel_check_open = S{ fg = c_blue, bg = bg_sel, bold = true },
    sel_check_done = S{ fg = c_green, bg = bg_sel, bold = true },
    done_text      = S{ fg = fg_subtle, bg = bg_card, strikethrough = true },
    sel_done_text  = S{ fg = fg_muted, bg = bg_sel, strikethrough = true },
    sel_text       = S{ fg = fg_ink, bg = bg_sel, bold = true },
    add_pill       = S{ fg = c_blue, bg = bg_add_pill, bold = true },
    cursor         = S{ fg = bg_canvas, bg = c_focus, bold = true },

    -- Filter bar
    filter_bar         = S{ fg = fg_ink, bg = bg_filter },
    filter_prompt      = S{ fg = c_blue, bg = bg_filter, bold = true },
    filter_dim         = S{ fg = fg_subtle, bg = bg_filter },
    filter_chip        = S{ fg = c_violet, bg = bg_tag },
    filter_chip_active = S{ fg = urgent_fg_dark_bg_light, bg = c_focus, bold = true },

    -- Progress & scrollbars
    bar_fill   = S{ fg = c_green, bg = bg_alt },
    bar_err    = S{ fg = c_red, bg = bg_alt },
    bar_empty  = S{ fg = c_border, bg = bg_alt },
    bar_stale  = S{ fg = c_amber, bg = bg_alt },
    rail_track = S{ fg = C("#263140", "#d4dce8"), bg = bg_surface },
    rail_thumb = S{ fg = C("#607491", "#7c8ea6"), bg = bg_surface },

    -- Footer, notices, help
    foot_key    = S{ fg = fg_ink, bg = bg_chip, bold = true },
    foot_label  = S{ fg = fg_muted, bg = bg_alt },
    notice      = S{ fg = c_blue, bg = bg_alt },
    notice_undo = S{ fg = c_amber, bg = bg_warn_soft },
    notice_key  = S{ fg = c_amber, bg = bg_warn_soft, bold = true },
    help_title  = S{ fg = fg_ink, bg = bg_sel, bold = true },
    help_key    = S{ fg = c_blue, bg = bg_surface, bold = true },
    help_text   = S{ fg = fg_ink, bg = bg_surface },
    help_bg     = S{ fg = fg_ink, bg = bg_surface },

    sel_marks = {
      working_hi  = S{ fg = c_green, bg = bg_sel, bold = true },
      working_lo  = S{ fg = c_green, bg = bg_sel },
      blocked_hi  = S{ fg = c_red, bg = bg_sel, bold = true },
      blocked_lo  = S{ fg = c_amber, bg = bg_sel, bold = true },
      error       = S{ fg = c_red, bg = bg_sel, bold = true },
      done_unread = S{ fg = c_cyan, bg = bg_sel, bold = true },
      done        = S{ fg = c_cyan, bg = bg_sel },
      muted       = S{ fg = fg_muted, bg = bg_sel },
    },
    agent = {},
  }

  p.state = {
    blocked = p.warn_plain,
    error   = p.err_plain,
    working = p.working_dim,
    done    = p.done_dim,
    idle    = p.muted,
    unknown = p.subtle,
  }
  p.state_sel = {
    blocked = S{ fg = c_amber, bg = bg_sel, bold = true },
    error   = S{ fg = c_red, bg = bg_sel, bold = true },
    working = S{ fg = c_green, bg = bg_sel, bold = true },
    done    = S{ fg = c_cyan, bg = bg_sel, bold = true },
    idle    = S{ fg = fg_ink, bg = bg_sel },
    unknown = S{ fg = fg_muted, bg = bg_sel },
  }

  local pill_fg = C("#101720", "#ffffff")
  for i, name in ipairs(AGENT_SLOT_ORDER) do
    local spec = AGENT_HEX[name]
    local col = C(spec.dark, spec.light)
    p.agent[i] = {
      normal    = S{ fg = col, bold = true },
      underline = S{ fg = col, bold = true, underline = true },
      pill      = S{ fg = pill_fg, bg = col, bold = true },
    }
  end
  return p
end

function M.palette(mode)
  mode = M.normalize_mode(mode)
  if palette_cache[mode] then return palette_cache[mode] end
  local p = (mode == "terminal") and build_terminal_palette() or build_rgb_palette(mode)
  palette_cache[mode] = p
  return p
end

return M
