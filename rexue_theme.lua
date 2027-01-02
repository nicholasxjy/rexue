-- Shared NIGHTWIRE (dark) & Daylight Cyber (light) theme tokens and TUI helpers.
-- Zero external dependencies. Loaded by rexue_agents, rexue_diff, and rexue_tasks.
local M = {}

M.DEFAULT_SCHEME = "auto"

local function ansi(index)
  return { light = index, dark = index + 8 }
end
M.ansi = ansi

-- Canonical cache key for strings, ANSI indices, and adaptive { dark, light } tables.
function M.color_key(c)
  if c == nil then return "_" end
  if type(c) == "table" then
    return tostring(c.light or "") .. "/" .. tostring(c.dark or "")
  end
  return tostring(c)
end

function M.safe_style(spec)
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
  if spec.underline then safe.underline = true end
  if spec.italic then safe.italic = true end
  return rex.tui.style(safe)
end

-- Normalize scheme names. Legacy "cyber" maps to "dark"; nil/unknown maps to "auto".
function M.normalize_scheme(scheme)
  if scheme == "auto" then return "auto" end
  if scheme == "dark" or scheme == "cyber" then return "dark" end
  if scheme == "light" then return "light" end
  if scheme == "ansi" then return "ansi" end
  return M.DEFAULT_SCHEME
end

-- Unified cycle: auto -> dark -> light -> ansi -> auto.
function M.cycle_scheme(cur)
  local s = M.normalize_scheme(cur)
  if s == "auto" then return "dark" end
  if s == "dark" then return "light" end
  if s == "light" then return "ansi" end
  return "auto"
end

-- Recursively pair matching dark/light token values into Rex adaptive { dark, light } tables.
function M.pair(dark_val, light_val)
  if type(dark_val) == "table" and type(light_val) == "table" then
    local out = {}
    for k, dv in pairs(dark_val) do
      out[k] = M.pair(dv, light_val[k])
    end
    return out
  end
  return { dark = dark_val, light = light_val }
end

-- Segmented progress bar using heavy/hollow horizontal parallelograms.
function M.progress_bar(done, total, width)
  width = math.max(0, math.floor(width or 5))
  if width == 0 then return "", "" end
  if not total or total <= 0 then
    return "", string.rep("▱", width)
  end
  local ratio = math.max(0, math.min(1, done / total))
  local filled = math.floor(ratio * width + 0.5)
  if done > 0 and filled == 0 then filled = 1 end
  if done < total and filled == width and width > 1 then filled = width - 1 end
  return string.rep("▰", filled), string.rep("▱", width - filled)
end

-- Ordered segmented activity bar for the Agents Studio Strip Command Core.
-- Returns array of { ch = "▰"|"▱", role = "blocked"|"error"|"working"|"done"|"idle"|"empty" }.
function M.activity_bar(counts, width)
  width = math.max(0, math.floor(width or 6))
  if width == 0 or not counts then return {} end
  local blocked = math.max(0, tonumber(counts.blocked) or 0)
  local err = math.max(0, tonumber(counts.error) or 0)
  local working = math.max(0, tonumber(counts.working) or 0)
  local done = math.max(0, tonumber(counts.done) or 0)
  local idle = math.max(0, (tonumber(counts.idle) or 0) + (tonumber(counts.unknown) or 0))
  -- Fallback if caller only provides needs_action.
  if blocked == 0 and err == 0 and (tonumber(counts.needs_action) or 0) > 0 then
    blocked = tonumber(counts.needs_action) or 0
  end
  local total = blocked + err + working + done + idle
  local out = {}
  if total <= 0 then
    for i = 1, width do out[i] = { ch = "▱", role = "empty" } end
    return out
  end
  local buckets = {
    { count = blocked, role = "blocked", ch = "▰" },
    { count = err, role = "error", ch = "▰" },
    { count = working, role = "working", ch = "▰" },
    { count = done, role = "done", ch = "▰" },
    { count = idle, role = "idle", ch = "▱" },
  }
  local active_total = blocked + err + working + done
  local used = 0
  if active_total > 0 then
    for i = 1, 4 do
      local b = buckets[i]
      if b.count > 0 then
        local slots = math.max(1, math.floor((b.count / total) * width + 0.5))
        if used + slots > width then slots = width - used end
        for _ = 1, slots do
          out[#out + 1] = { ch = b.ch, role = b.role }
        end
        used = used + slots
        if used >= width then break end
      end
    end
  end
  while #out < width do
    out[#out + 1] = { ch = "▱", role = "idle" }
  end
  return out
end

-- Core NIGHTWIRE (dark cyberpunk 24-bit TrueColor) tokens — WCAG 2.1 AA verified.
M.NIGHTWIRE = {
  bg_void = "#07090F",
  bg_surface = "#0C101B",
  bg_chrome = "#101626",
  bg_elevated = "#162036",
  bg_sel_focus = "#0D2538",
  bg_sel_passive = "#111829",
  bg_edit_bay = "#112238",
  bg_err = "#300E1B",
  bg_warn = "#2B1E08",
  bg_notice = "#0B2233",

  cyan = "#00F0FF",
  cyan_dim = "#35B6CE",
  magenta = "#FF4D94",
  acid = "#00FF9D",
  acid_dim = "#2CC48E",
  amber = "#FFB800",
  crimson = "#FF526E",
  violet = "#C084FF",
  orange = "#FF8A3D",

  ink_primary = "#E4F0FF",
  ink_secondary = "#9CB2D4",
  ink_muted = "#7C90B0",
  wire_dim = "#52688C",
  wire_glow = "#289BB8",

  ink_on_neon = "#07090F",
  bee_ink = "#07090F",
  bee_outline = "#141C2E",
  bee_err_hi = "#FF7A92",

  agents = {
    claude = "#FF8A3D",
    codex = "#00FF9D",
    agy = "#FFB800",
    pi = "#00F0FF",
    opencode = "#DF75FF",
    grok = "#FF526E",
  },
  fallback_agents = { "#00F0FF", "#00FF9D", "#DF75FF", "#FF8A3D", "#FFB800", "#FF526E" },
  bee_agents = {
    claude = "#FF8A3D",
    codex = "#00FF9D",
    agy = "#FFB800",
    pi = "#00F0FF",
    opencode = "#DF75FF",
    grok = "#FF526E",
  },
  fallback_bee_agents = { "#00F0FF", "#00FF9D", "#DF75FF", "#FF8A3D", "#FFB800", "#FF526E" },
}

-- Daylight Cyber (light 24-bit TrueColor) tokens — WCAG 2.1 AA verified.
M.CYBER_LIGHT = {
  bg_void = "#F7F9FD",
  bg_surface = "#EDF2F9",
  bg_chrome = "#E4ECF7",
  bg_elevated = "#D8E4F2",
  bg_sel_focus = "#D5ECFA",
  bg_sel_passive = "#E5EDF7",
  bg_edit_bay = "#DCF1FC",
  bg_err = "#FDE6EA",
  bg_warn = "#FFF5D6",
  bg_notice = "#E2F4FC",

  cyan = "#005E82",
  cyan_dim = "#14637D",
  magenta = "#B01055",
  acid = "#036348",
  acid_dim = "#12634C",
  amber = "#924200",
  crimson = "#B31732",
  violet = "#5E21C2",
  orange = "#A33508",

  ink_primary = "#0F172A",
  ink_secondary = "#334663",
  ink_muted = "#4F5F78",
  wire_dim = "#7687A1",
  wire_glow = "#006E96",

  ink_on_neon = "#FFFFFF",
  bee_ink = "#0F172A",
  bee_outline = "#334155",
  bee_err_hi = "#D92647",

  agents = {
    claude = "#A33508",
    codex = "#036348",
    agy = "#924200",
    pi = "#005E82",
    opencode = "#6B1DB5",
    grok = "#AD1036",
  },
  fallback_agents = { "#005E82", "#036348", "#6B1DB5", "#A33508", "#924200", "#AD1036" },
  bee_agents = {
    claude = "#EA580C",
    codex = "#059669",
    agy = "#D97706",
    pi = "#0284C7",
    opencode = "#9333EA",
    grok = "#E11D48",
  },
  fallback_bee_agents = { "#0284C7", "#059669", "#9333EA", "#EA580C", "#D97706", "#E11D48" },
}

-- Diff dark token table matching rexue_diff.lua's build_manual_palette(t) schema — WCAG 2.1 AA verified.
M.DIFF_CYBER = {
  syntax = {
    plain = "#E4F0FF", keyword = "#FF7EB3", constant = "#2EEBFF", type = "#FFD166",
    func = "#6AD0FF", number = "#D8AAFF", string = "#6EFFB3", comment = "#A3B6D4",
  },
  surfaces = {
    ctx = "#07090F", change = "#0C1E36", add = "#07241D", del = "#2A0D19",
    change_word = "#163961", add_word = "#0D4536", del_word = "#4E152D",
  },
  edge = { change = "#00F0FF", add = "#00FF9D", del = "#FF4D94" },
  gutter = { ctx = "#7C90B0", change = "#6AD0FF", add = "#2CC48E", del = "#F279AA" },
  cursor = { ctx = "#00F0FF", change = "#00F0FF", add = "#00FF9D", del = "#FF5C9E" },
  cursor_bg = { ctx = "#0E1C2E", change = "#122B4A", add = "#0B3329", del = "#3B1323" },
  chrome_bg = "#101626", chrome_fg = "#E4F0FF", chrome_dim = "#9CB2D4", chrome_accent = "#00F0FF",
  chip_fg = "#C996FF", chip_bg = "#162036",
  sub_bg = "#0C101B", sub_fg = "#E4F0FF", sub_dim = "#9CB2D4",
  foot_key_fg = "#00F0FF", foot_key_bg = "#162036",
  side_bg = "#0C101B", side_file = "#E4F0FF", side_dir = "#5CD0FF", side_sec = "#9CB2D4", side_dim = "#8CA2C4",
  side_sel_active = "#0D2538", side_sel_passive = "#111829",
  side_sel_active_fg = "#E4F0FF", side_sel_passive_fg = "#C2D2EA",
  filter_bg = "#162036", filter_fg = "#E4F0FF", filter_dim = "#8CA2C4", filter_prompt = "#00F0FF",
  border = "#52688C", border_active = "#00F0FF",
  fold_fg = "#9CB2D4", fold_bg = "#0C101B", fold_rule = "#52688C",
  fold_focus_fg = "#00F0FF", fold_focus_bg = "#0D2538",
  spacer_fg = "#52688C", spacer_bg = "#06080D",
  overflow_fg = "#FFB800", overflow_bg = "#162036",
  notice_fg = "#FFB800", notice_bg = "#2B1E08",
  err_fg = "#FF526E", err_bg = "#300E1B",
  msg_fg = "#00F0FF",
  conflict_fg = "#FFD166", conflict_bg = "#2B1D08", conflict_sign = "#FFB800",
  stat_add = "#00FF9D", stat_del = "#FF5C9E",
  rail_bg = "#07090F", rail_thumb = "#162B42", rail_dot = "#52688C",
  rail_change = "#00F0FF", rail_add = "#00FF9D", rail_del = "#FF5C9E", rail_conflict = "#FFB800",
  badges = { M = "#FFB800", A = "#00FF9D", D = "#FF5C9E", R = "#C996FF", C = "#C996FF", U = "#FF7552", ["??"] = "#00F0FF" },
  help_fg = "#E4F0FF", help_bg = "#0C101B", help_key = "#00F0FF", help_title_fg = "#07090F", help_title_bg = "#00F0FF",
}

-- Diff light token table (Daylight Cyber) — WCAG 2.1 AA verified.
M.DIFF_LIGHT = {
  syntax = {
    plain = "#0F172A", keyword = "#9E0E4D", constant = "#005373", type = "#733C00",
    func = "#025382", number = "#5A1EC2", string = "#035C42", comment = "#415066",
  },
  surfaces = {
    ctx = "#F7F9FD", change = "#DFEEFC", add = "#DCF5EB", del = "#FDE6EF",
    change_word = "#C5E2FA", add_word = "#BAEBD8", del_word = "#FACCE0",
  },
  edge = { change = "#005E82", add = "#036348", del = "#B01055" },
  gutter = { ctx = "#4F5F78", change = "#025382", add = "#035C42", del = "#941049" },
  cursor = { ctx = "#005E82", change = "#005373", add = "#035C42", del = "#9E0E4D" },
  cursor_bg = { ctx = "#E8F2FC", change = "#D2E8FB", add = "#CBEFE0", del = "#FBD9E7" },
  chrome_bg = "#E4ECF7", chrome_fg = "#0F172A", chrome_dim = "#334663", chrome_accent = "#005E82",
  chip_fg = "#5A1EC2", chip_bg = "#D8E4F2",
  sub_bg = "#EDF2F9", sub_fg = "#0F172A", sub_dim = "#334663",
  foot_key_fg = "#005373", foot_key_bg = "#D8E4F2",
  side_bg = "#EDF2F9", side_file = "#0F172A", side_dir = "#005E82", side_sec = "#334663", side_dim = "#475870",
  side_sel_active = "#D5ECFA", side_sel_passive = "#E5EDF7",
  side_sel_active_fg = "#0F172A", side_sel_passive_fg = "#1E293B",
  filter_bg = "#D8E4F2", filter_fg = "#0F172A", filter_dim = "#3D4E66", filter_prompt = "#005373",
  border = "#7A8CA6", border_active = "#005E82",
  fold_fg = "#334663", fold_bg = "#EDF2F9", fold_rule = "#73859E",
  fold_focus_fg = "#005373", fold_focus_bg = "#D5ECFA",
  spacer_fg = "#7486A0", spacer_bg = "#F1F5FA",
  overflow_fg = "#823A00", overflow_bg = "#D8E4F2",
  notice_fg = "#7A3D00", notice_bg = "#FFF5D6",
  err_fg = "#B31732", err_bg = "#FDE6EA",
  msg_fg = "#005E82",
  conflict_fg = "#703800", conflict_bg = "#FFF2D4", conflict_sign = "#8C4000",
  stat_add = "#036348", stat_del = "#B01055",
  rail_bg = "#F7F9FD", rail_thumb = "#CFE4F5", rail_dot = "#7A8CA6",
  rail_change = "#005E82", rail_add = "#036348", rail_del = "#B01055", rail_conflict = "#924200",
  badges = { M = "#8A3E00", A = "#036348", D = "#B01055", R = "#5A1EC2", C = "#5A1EC2", U = "#9E3308", ["??"] = "#005E82" },
  help_fg = "#0F172A", help_bg = "#EDF2F9", help_key = "#005E82", help_title_fg = "#FFFFFF", help_title_bg = "#005E82",
}

local ADAPTIVE_CORE = M.pair(M.NIGHTWIRE, M.CYBER_LIGHT)
local ADAPTIVE_DIFF = M.pair(M.DIFF_CYBER, M.DIFF_LIGHT)

-- Resolve core tokens for a scheme: "auto" -> paired { dark, light }, "dark" -> NIGHTWIRE,
-- "light" -> CYBER_LIGHT, "ansi" -> nil (zero-RGB terminal palette).
function M.tokens(scheme)
  local s = M.normalize_scheme(scheme)
  if s == "auto" then return ADAPTIVE_CORE end
  if s == "dark" then return M.NIGHTWIRE end
  if s == "light" then return M.CYBER_LIGHT end
  return nil
end

-- Resolve diff tokens for a scheme: "auto" -> paired { dark, light }, "dark" -> DIFF_CYBER,
-- "light" -> DIFF_LIGHT, "ansi" -> nil (terminal palette).
function M.diff_tokens(scheme)
  local s = M.normalize_scheme(scheme)
  if s == "auto" then return ADAPTIVE_DIFF end
  if s == "dark" then return M.DIFF_CYBER end
  if s == "light" then return M.DIFF_LIGHT end
  return nil
end

local QUEEN_DARK = {
  g = M.NIGHTWIRE.amber, c = M.NIGHTWIRE.amber, r = M.NIGHTWIRE.magenta,
  h = M.NIGHTWIRE.amber, H = "#FFD966", m = M.NIGHTWIRE.orange, s = "#C98200",
  k = M.NIGHTWIRE.bee_ink, o = M.NIGHTWIRE.bee_outline, E = M.NIGHTWIRE.bee_ink, b = M.NIGHTWIRE.magenta,
  w = M.NIGHTWIRE.cyan, e = M.NIGHTWIRE.cyan_dim,
}
local QUEEN_LIGHT = {
  g = "#D97706", c = "#D97706", r = M.CYBER_LIGHT.magenta,
  h = "#D97706", H = "#F59E0B", m = "#EA580C", s = M.CYBER_LIGHT.amber,
  k = M.CYBER_LIGHT.bee_ink, o = M.CYBER_LIGHT.bee_outline, E = M.CYBER_LIGHT.bee_ink, b = M.CYBER_LIGHT.magenta,
  w = M.CYBER_LIGHT.cyan, e = M.CYBER_LIGHT.cyan_dim,
}
local QUEEN_AUTO = M.pair(QUEEN_DARK, QUEEN_LIGHT)
local QUEEN_ANSI = {
  g = { light = 3, dark = 11 }, c = 3, r = { light = 1, dark = 9 },
  h = 3, H = 11, m = 3, s = 3,
  k = 0, o = 0, E = 0, b = { light = 5, dark = 13 },
  w = { light = 6, dark = 14 }, e = { light = 4, dark = 6 },
}

-- Resolve Queen sprite palette for a scheme ("auto" returns adaptive { dark, light } pairs).
function M.queen_colors(scheme)
  local s = M.normalize_scheme(scheme)
  if s == "auto" then return QUEEN_AUTO end
  if s == "dark" then return QUEEN_DARK end
  if s == "light" then return QUEEN_LIGHT end
  return QUEEN_ANSI
end

return M
