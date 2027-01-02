-- Rexue Diff: read-only Winc-style diff viewer block plugin for Rex (luablock / luatui).
-- Strictly read-only: never stages, unstages, discards, or edits repository files.

local plugin_dir = rex.fs.script_dir()
local theme = dofile(plugin_dir .. "/rexue_theme.lua")
local git_mod = dofile(plugin_dir .. "/rexue_diff_git.lua")
local sbs = dofile(plugin_dir .. "/rexue_diff_sbs.lua")
local syntax = dofile(plugin_dir .. "/rexue_diff_syntax.lua")
-- rex.exec is a callable table in Rex's luablock VM, and rex.time_left() returns seconds.
git_mod.configure{
  exec = function(argv, opts) return rex.exec(argv, opts) end,
  exec_start = (type(rex.exec) == "table" and type(rex.exec.start) == "function")
    and function(argv, opts) return rex.exec.start(argv, opts) end or nil,
  fs = rex.fs,
  time_left = function()
    local sec = rex.time_left()
    if type(sec) == "number" then return sec * 1000 end
    return nil
  end,
}

local AUTO_SBS_MIN_RIGHT_W = 106
local STACK_BELOW_W = 80
local SPLIT_SIDEBAR_MIN_W = 104
local MIN_MINIMAP_RIGHT_W = 60
local HSCROLL_STEP = 4
local HSCROLL_FAST = 16
local DEBOUNCE_SEC = 0.08
local AUTO_REFRESH_SEC = 0.5
local PAINT_CACHE_MAX = 512
local DIFF_CACHE_MAX = 32
local WHEEL_SCROLL_LINES = 3
local MAX_FILES = (git_mod.constants and git_mod.constants.MAX_STATUS_ENTRIES) or 2000

local function basename(path)
  return (path and path:match("([^/]+)/?$")) or path or ""
end

--------------------------------------------------------------------------------
-- Adaptive, manual, and ANSI terminal palettes (sourced from rexue_theme.lua).
--------------------------------------------------------------------------------
local function copy_table(src)
  local out = {}
  for k, v in pairs(src) do out[k] = v end
  return out
end

local function build_code_palette(t, terminal)
  local S = rex.tui.style
  local roles = { "plain", "keyword", "constant", "type", "func", "number", "string", "comment" }
  local function tokens_for(tbl, surf_key)
    local out = {}
    for _, role in ipairs(roles) do
      out[role] = S{
        fg = t.syntax[role],
        bg = t[tbl][surf_key],
        italic = (role == "comment"),
      }
    end
    return out
  end
  local word_tokens = {
    ctx = tokens_for("surfaces", "ctx"),
    change = tokens_for("surfaces", "change_word"),
    add = tokens_for("surfaces", "add_word"),
    del = tokens_for("surfaces", "del_word"),
  }
  local p = {}
  for _, kind in ipairs({ "ctx", "change", "add", "del" }) do
    local base = tokens_for("surfaces", kind)
    local wbase = word_tokens[kind]
    local cbase = tokens_for("cursor_bg", kind)
    local edge = t.edge[kind]
    local function rule(bg)
      return S{ fg = (terminal or kind == "ctx") and t.border or bg, bg = bg, dim = terminal }
    end
    p[kind] = {
      text = base.plain,
      style = function(role, hl) return hl and wbase[role] or base[role] end,
      -- Word highlights take precedence over the cursor row tint.
      cursor_style = function(role, hl) return hl and wbase[role] or cbase[role] end,
      number = S{ fg = t.gutter[kind], bg = t.surfaces[kind], dim = terminal and kind == "ctx" },
      cursor = S{ fg = t.cursor[kind], bg = t.cursor_bg[kind], bold = true },
      cursor_bg = S{ fg = t.syntax.plain, bg = t.cursor_bg[kind] },
      rule = rule(t.surfaces[kind]),
      cursor_rule = rule(t.cursor_bg[kind]),
      edge = S{ fg = edge or t.border, bg = t.surfaces[kind] },
      sign = S{ fg = edge or t.gutter.ctx, bg = t.surfaces[kind], bold = (kind ~= "ctx") },
    }
  end
  return p
end

local function build_manual_palette(t, is_cyber)
  local S = rex.tui.style
  local badges_norm, badges_act, badges_pas = {}, {}, {}
  for k, fg in pairs(t.badges) do
    badges_norm[k] = S{ fg = fg, bg = t.side_bg, bold = true }
    badges_act[k] = S{ fg = fg, bg = t.side_sel_active, bold = true }
    badges_pas[k] = S{ fg = fg, bg = t.side_sel_passive, bold = true }
  end
  local rail_styles = {}
  for _, thumb in ipairs({ false, true }) do
    local bg = thumb and t.rail_thumb or t.rail_bg
    rail_styles[thumb] = {
      empty = S{ fg = t.rail_dot, bg = bg },
      change = S{ fg = t.rail_change, bg = bg, bold = thumb },
      add = S{ fg = t.rail_add, bg = bg, bold = thumb },
      del = S{ fg = t.rail_del, bg = bg, bold = thumb },
      conflict = S{ fg = t.rail_conflict, bg = bg, bold = true },
    }
  end
  local tag_ink = (t.help_title_fg or t.chrome_bg)
  return {
    is_cyber = is_cyber == true,
    hdr = S{ fg = t.chrome_fg, bg = t.chrome_bg, bold = true },
    hdr_dim = S{ fg = t.chrome_dim, bg = t.chrome_bg },
    hdr_accent = S{ fg = t.chrome_accent, bg = t.chrome_bg, bold = true },
    hdr_tag_edge = S{ fg = t.chrome_accent, bg = t.chrome_bg },
    hdr_tag_body = S{ fg = tag_ink, bg = t.chrome_accent, bold = true },
    hdr_chip = S{ fg = t.chip_fg, bg = t.chip_bg, bold = true },
    hdr_warn = S{ fg = t.notice_fg, bg = t.notice_bg, bold = true },
    hdr_stat_add = S{ fg = t.stat_add, bg = t.chrome_bg, bold = true },
    hdr_stat_del = S{ fg = t.stat_del, bg = t.chrome_bg, bold = true },
    sub = S{ fg = t.sub_dim, bg = t.sub_bg },
    sub_hi = S{ fg = t.sub_fg, bg = t.sub_bg, bold = true },
    sub_accent = S{ fg = t.chrome_accent, bg = t.sub_bg, bold = true },
    border_sub = S{ fg = t.border, bg = t.sub_bg },
    border_sub_active = S{ fg = t.border_active, bg = t.sub_bg, bold = true },
    foot = S{ fg = t.sub_dim, bg = t.chrome_bg },
    foot_key = S{ fg = t.foot_key_fg, bg = t.foot_key_bg, bold = true },
    foot_err = S{ fg = t.err_fg, bg = t.err_bg, bold = true },
    foot_msg = S{ fg = t.msg_fg, bg = t.chrome_bg },
    side_bg = S{ fg = t.side_file, bg = t.side_bg },
    side_sel_active = S{ fg = t.side_sel_active_fg, bg = t.side_sel_active, bold = true },
    side_sel_passive = S{ fg = t.side_sel_passive_fg, bg = t.side_sel_passive },
    side_rail_active = S{ fg = t.border_active, bg = t.side_sel_active, bold = true },
    sec_hdr = S{ fg = t.side_sec, bg = t.side_bg, bold = true },
    sec_hdr_act = S{ fg = t.side_sel_active_fg, bg = t.side_sel_active, bold = true },
    sec_hdr_pas = S{ fg = t.side_sel_passive_fg, bg = t.side_sel_passive, bold = true },
    dir = S{ fg = t.side_dir, bg = t.side_bg },
    dir_act = S{ fg = t.side_dir, bg = t.side_sel_active, bold = true },
    dir_pas = S{ fg = t.side_dir, bg = t.side_sel_passive },
    file = S{ fg = t.side_file, bg = t.side_bg },
    stat_add = S{ fg = t.stat_add, bg = t.side_bg },
    stat_add_act = S{ fg = t.stat_add, bg = t.side_sel_active, bold = true },
    stat_add_pas = S{ fg = t.stat_add, bg = t.side_sel_passive },
    stat_del = S{ fg = t.stat_del, bg = t.side_bg },
    stat_del_act = S{ fg = t.stat_del, bg = t.side_sel_active, bold = true },
    stat_del_pas = S{ fg = t.stat_del, bg = t.side_sel_passive },
    stat_dim = S{ fg = t.side_dim, bg = t.side_bg },
    stat_dim_act = S{ fg = t.side_dim, bg = t.side_sel_active },
    stat_dim_pas = S{ fg = t.side_dim, bg = t.side_sel_passive },
    badge = badges_norm,
    badge_act = badges_act,
    badge_pas = badges_pas,
    filter_bg = S{ fg = t.filter_fg, bg = t.filter_bg },
    filter_dim = S{ fg = t.filter_dim, bg = t.filter_bg },
    filter_prompt = S{ fg = t.filter_prompt, bg = t.filter_bg, bold = true },
    border = S{ fg = t.border, bg = t.surfaces.ctx },
    border_active = S{ fg = t.border_active, bg = t.surfaces.ctx, bold = true },
    ctx = S{ fg = t.syntax.plain, bg = t.surfaces.ctx },
    ctx_dim = S{ fg = t.side_dim, bg = t.surfaces.ctx },
    code = build_code_palette(t),
    fold = S{ fg = t.fold_fg, bg = t.fold_bg },
    fold_rule = S{ fg = t.fold_rule, bg = t.fold_bg },
    fold_focus = S{ fg = t.fold_focus_fg, bg = t.fold_focus_bg, bold = true },
    fold_focus_rule = S{ fg = t.border_active, bg = t.fold_focus_bg },
    spacer = S{ fg = t.spacer_fg, bg = t.spacer_bg },
    overflow = S{ fg = t.overflow_fg, bg = t.overflow_bg, bold = true },
    notice = S{ fg = t.notice_fg, bg = t.notice_bg },
    conflict = S{ fg = t.conflict_fg, bg = t.conflict_bg },
    conflict_sign = S{ fg = t.conflict_sign, bg = t.conflict_bg, bold = true },
    conflict_cur = S{ fg = t.conflict_fg, bg = t.conflict_bg, bold = true },
    rail = rail_styles,
    help_bg = S{ fg = t.help_fg, bg = t.help_bg },
    help_key = S{ fg = t.help_key, bg = t.help_bg, bold = true },
    help_title = S{ fg = t.help_title_fg, bg = t.help_title_bg, bold = true },
  }
end

-- Keep colors symbolic. Rex resolves these pairs and the terminal's default
-- foreground/background on theme changes, including spans already in the cache.
local function build_terminal_palette()
  local S = rex.tui.style
  local function ansi(index)
    return { light = index, dark = index + 8 }
  end
  local red, green, yellow = ansi(1), ansi(2), ansi(3)
  local blue, purple, cyan = ansi(4), ansi(5), ansi(6)
  local plain, dim, strong = S{}, S{ dim = true }, S{ bold = true }
  local selected = S{ reverse = true, bold = true }
  local passive = S{ underline = true }
  local accent, chip = S{ fg = blue }, S{ fg = purple }
  local add, del, warn = S{ fg = green }, S{ fg = red }, S{ fg = yellow }

  -- Rex supports adaptive colors but cannot blend an ANSI color with the
  -- current background. Reuse adaptive diff surface tints only where a row needs one.
  local adaptive = theme.diff_tokens("auto")
  local surfaces = copy_table(adaptive.surfaces)
  surfaces.ctx = "default"
  local code = build_code_palette({
    syntax = {
      plain = "default", keyword = red, constant = cyan, type = yellow,
      func = blue, number = purple, string = green, comment = "default",
    },
    surfaces = surfaces, cursor_bg = adaptive.cursor_bg, border = "default",
    edge = { change = blue, add = green, del = red },
    gutter = { ctx = "default", change = blue, add = green, del = red },
    cursor = { ctx = blue, change = blue, add = green, del = red },
  }, true)
  local conflict_bg = adaptive.conflict_bg
  local conflict_mark = S{ fg = yellow, bg = conflict_bg, bold = true }

  local badges = { M = warn, A = add, D = del, R = chip, C = chip, U = warn, ["??"] = accent }
  local selected_badges = {}
  for k in pairs(badges) do selected_badges[k] = selected end
  local rail = { empty = dim, change = accent, add = add, del = del, conflict = warn }
  return {
    is_cyber = false,
    hdr = strong, hdr_dim = plain, hdr_accent = accent, hdr_chip = chip, hdr_warn = warn,
    hdr_stat_add = add, hdr_stat_del = del, sub = plain, sub_hi = strong, sub_accent = accent,
    border_sub = dim, border_sub_active = accent,
    foot = plain, foot_key = strong, foot_err = del, foot_msg = accent,
    side_bg = plain, side_sel_active = selected, side_sel_passive = passive,
    side_rail_active = selected,
    sec_hdr = strong, sec_hdr_act = selected, sec_hdr_pas = passive,
    dir = accent, dir_act = selected, dir_pas = passive, file = plain,
    stat_add = add, stat_add_act = selected, stat_add_pas = add,
    stat_del = del, stat_del_act = selected, stat_del_pas = del,
    stat_dim = dim, stat_dim_act = selected, stat_dim_pas = dim,
    badge = badges, badge_act = selected_badges, badge_pas = badges,
    filter_bg = plain, filter_dim = dim, filter_prompt = accent,
    border = dim, border_active = accent, ctx = plain, ctx_dim = dim,
    code = code, cursor_mark = selected,
    fold = plain, fold_rule = dim, fold_focus = selected, fold_focus_rule = accent,
    spacer = dim, overflow = warn, notice = warn,
    conflict = S{ fg = yellow, bg = conflict_bg }, conflict_sign = conflict_mark,
    conflict_cur = conflict_mark,
    rail = { [false] = rail, [true] = rail },
    help_bg = plain, help_key = accent, help_title = selected,
  }
end

local palettes = {
  auto = build_manual_palette(theme.diff_tokens("auto"), true),
  dark = build_manual_palette(theme.diff_tokens("dark"), true),
  light = build_manual_palette(theme.diff_tokens("light"), true),
  ansi = build_terminal_palette(),
}

local function get_palette(self)
  local mode = theme.normalize_scheme(self.state.scheme)
  if mode ~= self.cache.scheme then
    self.cache.scheme = mode
    self.cache.side_row_cache = {}
    self.cache.paint_cache = {}
    self.cache.paint_cache_count = 0
  end
  return palettes[mode]
end

--------------------------------------------------------------------------------
-- Text / UTF-8 / Formatting Helpers
--------------------------------------------------------------------------------
local function text_width(s)
  if not s or s == "" then return 0 end
  return rex.text.width(s)
end

local function smart_truncate_path(path, max_w)
  if not path or max_w <= 0 then return "" end
  if text_width(path) <= max_w then return path end
  if max_w == 1 then return "…" end
  return "…" .. rex.text.truncate_left(path, max_w - 1)
end

local function fit_text(s, max_w)
  if not s or max_w <= 0 then return "" end
  if text_width(s) <= max_w then return s end
  if max_w == 1 then return "…" end
  return rex.text.truncate(s, max_w - 1) .. "…"
end

local function pad_num(n, width)
  if n == nil or n == "" then return string.rep(" ", width) end
  local s = tostring(n)
  if #s >= width then return s:sub(#s - width + 1) end
  return string.rep(" ", width - #s) .. s
end

local function is_conflict_marker(text)
  if not text or #text < 7 then return false end
  local prefix = text:sub(1, 7)
  return prefix == "<<<<<<<" or prefix == "=======" or prefix == ">>>>>>>" or prefix == "|||||||"
end

local function drop_last_utf8(s)
  if not s or s == "" then return "" end
  local i = #s
  while i > 1 and s:byte(i) >= 0x80 and s:byte(i) <= 0xBF do
    i = i - 1
  end
  return s:sub(1, i - 1)
end

local function repeat_spacer(w)
  if not w or w <= 0 then return "" end
  local pairs = math.floor(w / 2)
  return string.rep("· ", pairs) .. ((w % 2 == 1) and "·" or "")
end

-- Fast ASCII path + early-exit display-width check: O(limit) even on multi-KB lines.
local function exceeds_cols(text, limit)
  if not text or text == "" or limit < 0 then return false end
  if not text:find("[\t\128-\255]") then
    -- Check control chars only when length could exceed limit.
    if #text <= limit then return false end
    if not text:find("%c") then return true end
  end
  local tabstop = (git_mod.constants and git_mod.constants.TABSTOP) or 4
  local col = 0
  local i = 1
  local len = #text
  while i <= len do
    local b = text:byte(i)
    local w
    if b == 9 then
      w = tabstop - (col % tabstop)
      i = i + 1
    elseif b < 0x80 then
      w = (b < 0x20 or b == 0x7F) and 0 or 1
      i = i + 1
    else
      local ni
      if b >= 0xC2 and b <= 0xDF and i + 1 <= len then ni = i + 2
      elseif b >= 0xE0 and b <= 0xEF and i + 2 <= len then ni = i + 3
      elseif b >= 0xF0 and b <= 0xF4 and i + 3 <= len then ni = i + 4
      else ni = i + 1 end
      w = rex.text.width(text:sub(i, ni - 1))
      i = ni
    end
    col = col + w
    if col > limit then return true end
  end
  return false
end

local function format_sidebar_label(r)
  if r.entry and r.entry.orig_path then
    return "→ " .. basename(r.entry.path)
  end
  return r.label or (r.entry and basename(r.entry.path)) or ""
end

--------------------------------------------------------------------------------
-- Layout / Breakpoint Rules
--------------------------------------------------------------------------------
local function effective_layout(self, right_w)
  local pref = self.state.layout_pref or "auto"
  if pref == "sbs" or pref == "unified" then return pref end
  return right_w < AUTO_SBS_MIN_RIGHT_W and "unified" or "sbs"
end

local function sidebar_width(frame_w)
  if frame_w >= SPLIT_SIDEBAR_MIN_W then
    return math.min(30, math.max(22, math.floor(frame_w * 0.24)))
  end
  return math.min(26, math.max(20, math.floor(frame_w * 0.25)))
end

local function narrow_frame(self)
  return (self.cache.last_width or 0) < STACK_BELOW_W
end

local function auto_collapsed_band(self)
  local fw = self.cache.last_width or 0
  return fw >= STACK_BELOW_W and fw < SPLIT_SIDEBAR_MIN_W
end

local function file_list_fits(self)
  -- Leave room for a filter, a filename and a code row alongside the three bars.
  return not narrow_frame(self) or (self.cache.last_height or 6) >= 6
end

local function filter_visible(self)
  return self.cache.filter_mode or (self.cache.filter_query or "") ~= ""
end

local function sidebar_visible(self)
  if self.state.show_sidebar == false or not file_list_fits(self) then return false end
  if auto_collapsed_band(self) then
    if self.cache.sidebar_band_override ~= nil then
      return self.cache.sidebar_band_override
    end
    return filter_visible(self)
  end
  return true
end

local function stacked_list_height(self, body_h)
  local rows = math.max(1, #self.cache.tree_rows) + (filter_visible(self) and 1 or 0)
  if not filter_visible(self) and body_h <= 10 then
    return math.min(rows, 1, body_h - 2)
  end
  -- Let short lists give space back to the preview. Reserve its title and at least one code row.
  return math.min(rows, math.max(2, math.floor((body_h - 1) / 3)), body_h - 2)
end

local function split_widths(w)
  local gap = w >= 3 and 1 or 0
  local left = math.floor((w - gap) / 2)
  return left, gap, w - left - gap
end

--------------------------------------------------------------------------------
-- Cancellable Debounced Loader (self:after / timer:stop())
--------------------------------------------------------------------------------
local function cancel_pending_load(self)
  local t = self.cache.pending_timer
  self.cache.pending_timer = nil
  self.cache.pending_key = nil
  if t then
    pcall(function() t:stop() end)
  end
end

local function current_tree_row(self)
  local rows = self.cache.tree_rows or {}
  if #rows == 0 then return nil end
  local idx = self.cache.file_sel or 1
  if idx < 1 then idx = 1 end
  if idx > #rows then idx = #rows end
  self.cache.file_sel = idx
  return rows[idx]
end

local function current_entry(self)
  return self.cache.active_entry
end

local function ensure_file_visible(self, list_h)
  local rows = self.cache.tree_rows or {}
  local total = #rows
  local h = math.max(1, list_h or self.cache.last_side_h or 10)
  if total == 0 then
    self.cache.file_sel = 1
    self.cache.file_scroll = 1
    return
  end
  local sel = math.max(1, math.min(self.cache.file_sel or 1, total))
  local scr = math.max(1, self.cache.file_scroll or 1)
  if sel < scr then
    scr = sel
  elseif sel >= scr + h then
    scr = sel - h + 1
  end
  local max_scr = math.max(1, total - h + 1)
  if scr > max_scr then scr = max_scr end
  self.cache.file_sel = sel
  self.cache.file_scroll = scr
end

-- Filter built tree rows preserving parent group/dir headers for matching files.
local function filter_tree_rows(rows, query)
  if not query or query == "" then return rows end
  local needle = query:lower()
  local keep = {}
  local cur_group, cur_dirs = nil, {}
  local matched = 0
  for i, r in ipairs(rows) do
    if r.kind == "group" then
      cur_group = i
      cur_dirs = {}
    elseif r.kind == "dir" then
      local d = r.depth or 0
      cur_dirs[d] = i
      for k in pairs(cur_dirs) do
        if k > d then cur_dirs[k] = nil end
      end
    elseif r.kind == "file" and r.entry then
      local path = (r.entry.path or ""):lower()
      local orig = (r.entry.orig_path or ""):lower()
      if path:find(needle, 1, true) or (orig ~= "" and orig:find(needle, 1, true)) then
        keep[i] = true
        matched = matched + 1
        if cur_group then keep[cur_group] = true end
        for _, di in pairs(cur_dirs) do keep[di] = true end
      end
    end
  end
  local out = {}
  for i, r in ipairs(rows) do
    if keep[i] then out[#out + 1] = r end
  end
  return out, matched
end

local function rebuild_tree(self, prefer_key)
  local data = self.cache.repo_data
  self.cache.side_row_cache = {}
  if not data then
    self.cache.tree_rows_all = {}
    self.cache.tree_rows = {}
    self.cache.filter_match_count = 0
    self.cache.file_sel = 1
    self.cache.file_scroll = 1
    self.cache.tree_ver = (self.cache.tree_ver or 0) + 1
    return
  end
  local q = self.cache.filter_query or ""
  local all_rows
  if q ~= "" then
    -- Reuse cached uncollapsed row list while filtering so typing never re-sorts the trie.
    local sig = tostring(self.cache.refresh_count or 0) .. ":" .. tostring(self.state.flat == true)
    if self.cache.filter_base_sig ~= sig or not self.cache.filter_base_rows then
      self.cache.filter_base_sig = sig
      self.cache.filter_base_rows = git_mod.build_tree_rows(data.groups or {}, {}, self.state.flat == true)
    end
    all_rows = self.cache.filter_base_rows
  else
    all_rows = git_mod.build_tree_rows(data.groups or {}, self.cache.collapsed_groups or {}, self.state.flat == true)
  end
  self.cache.tree_rows_all = all_rows
  local rows, matched
  if q ~= "" then
    rows, matched = filter_tree_rows(all_rows, q)
    self.cache.filter_match_count = matched or 0
  else
    rows = all_rows
    self.cache.filter_match_count = nil
  end
  self.cache.tree_rows = rows
  self.cache.tree_ver = (self.cache.tree_ver or 0) + 1
  local target_key = prefer_key or self.state.selected_key
  local matched_idx = nil
  if target_key then
    for i, r in ipairs(rows) do
      if r.key == target_key or (r.entry and r.entry.key == target_key) then
        matched_idx = i
        break
      end
    end
  end
  if matched_idx then
    self.cache.file_sel = matched_idx
  elseif #rows > 0 then
    local first_file = nil
    for i, r in ipairs(rows) do
      if r.kind == "file" then
        first_file = i
        break
      end
    end
    self.cache.file_sel = first_file or math.min(self.cache.file_sel or 1, #rows)
  else
    self.cache.file_sel = 1
  end
  ensure_file_visible(self)
end

local function clear_paint_cache(self)
  self.cache.paint_cache = {}
  self.cache.paint_cache_prev = {}
  self.cache.paint_cache_count = 0
end

local function row_anchor(rows, idx)
  local r = rows and rows[idx]
  if not r then return nil end
  return { kind = r.kind, old_ln = r.old_ln, new_ln = r.new_ln, fold_id = r.fold_id }
end

local function find_anchor(rows, a)
  if not a or not rows or #rows == 0 then return nil end
  local best, best_score = nil, -1
  for i, r in ipairs(rows) do
    local score = -1
    if a.fold_id and r.fold_id == a.fold_id and r.kind == "fold" then
      score = 100
    elseif a.old_ln and a.new_ln and r.old_ln == a.old_ln and r.new_ln == a.new_ln then
      score = 100
    elseif a.new_ln and r.new_ln == a.new_ln and (r.kind == a.kind or a.kind == "change" or r.kind == "change") then
      score = 80
    elseif a.old_ln and r.old_ln == a.old_ln and (r.kind == a.kind or a.kind == "change" or r.kind == "change") then
      score = 75
    elseif a.new_ln and r.new_ln == a.new_ln then
      score = 60
    elseif a.old_ln and r.old_ln == a.old_ln then
      score = 55
    end
    if score > best_score then
      best_score = score
      best = i
      if score == 100 then return best end
    end
  end
  if best then return best end
  local target_ln = a.new_ln or a.old_ln
  if target_ln then
    local best_dist = math.huge
    for i, r in ipairs(rows) do
      local ln = r.new_ln or r.old_ln
      if ln then
        local dist = math.abs(ln - target_ln)
        if dist < best_dist then
          best_dist = dist
          best = i
        end
      end
    end
  end
  return best
end

local function rebuild_view(self, layout, preserve_scroll)
  local prev_rows = self.cache.view_rows or {}
  local prev_cur = self.cache.diff_cursor or 1
  local prev_scr = self.cache.diff_scroll or 1
  local rel_y = prev_cur - prev_scr
  local cur_anchor = preserve_scroll and row_anchor(prev_rows, prev_cur) or nil
  self.cache.sbs = nil
  clear_paint_cache(self)
  self.cache.minimap_bins = nil
  self.cache.minimap_key = nil
  self.cache.view_ver = (self.cache.view_ver or 0) + 1
  local diff_data = self.cache.active_diff
  if not diff_data then
    self.cache.view_rows = {}
    self.cache.view_hunks = {}
    self.cache.view_mode_built = layout
    self.cache.diff_cursor = 1
    self.cache.diff_scroll = 1
    return
  end
  local folds = self.cache.expanded_folds[diff_data.entry.key] or {}
  local view_rows, hunks = git_mod.build_view_rows(diff_data, layout, folds)
  self.cache.view_rows = view_rows or {}
  local max_line = 1
  for _, row in ipairs(self.cache.view_rows) do
    max_line = math.max(max_line, row.old_ln or 0, row.new_ln or 0)
  end
  self.cache.gutter_width = math.max(3, #tostring(max_line))
  if layout == "sbs" then self.cache.sbs = sbs.build(self.cache.view_rows) end
  self.cache.view_hunks = hunks or {}
  self.cache.view_mode_built = layout
  local total = #self.cache.view_rows
  if total == 0 then
    self.cache.diff_cursor = 1
    self.cache.diff_scroll = 1
  elseif preserve_scroll then
    local mapped = find_anchor(self.cache.view_rows, cur_anchor) or math.max(1, math.min(prev_cur, total))
    self.cache.diff_cursor = mapped
    local vh = math.max(1, self.cache.last_diff_h or 10)
    local clamped_rel = math.max(0, math.min(rel_y, vh - 1))
    local max_scr = math.max(1, total - vh + 1)
    self.cache.diff_scroll = math.max(1, math.min(max_scr, mapped - clamped_rel))
  else
    self.cache.diff_cursor = 1
    self.cache.diff_scroll = 1
  end
end

local function ensure_cursor_visible(self)
  local h = math.max(1, self.cache.last_diff_h or 10)
  local total = #(self.cache.view_rows or {})
  if total == 0 then
    self.cache.diff_cursor = 1
    self.cache.diff_scroll = 1
    return
  end
  local cur = math.max(1, math.min(self.cache.diff_cursor or 1, total))
  local scr = math.max(1, self.cache.diff_scroll or 1)
  if cur < scr then
    scr = cur
  elseif cur >= scr + h then
    scr = cur - h + 1
  end
  local max_scr = math.max(1, total - h + 1)
  if scr > max_scr then scr = max_scr end
  self.cache.diff_cursor = cur
  self.cache.diff_scroll = scr
end

local function put_diff_cache(self, key, data)
  local cache = self.cache.diff_cache
  local order = self.cache.diff_cache_order
  if not order then
    order = {}
    self.cache.diff_cache_order = order
  end
  if not cache[key] then
    order[#order + 1] = key
    if #order > DIFF_CACHE_MAX then
      local evict = table.remove(order, 1)
      if evict then cache[evict] = nil end
    end
  end
  cache[key] = data
end

local function load_entry_diff(self, entry, force, preserve_scroll)
  cancel_pending_load(self)
  if not entry then
    self.cache.active_entry = nil
    self.cache.active_diff = nil
    rebuild_view(self, self.cache.view_mode_built or "unified", false)
    return
  end
  self.state.selected_key = entry.key
  self.cache.active_entry = entry
  local cached = not force and self.cache.diff_cache[entry.key]
  if not cached then
    local ok, data = pcall(git_mod.load_file_diff, self.state.repo, entry, {
      expanded_folds = self.cache.expanded_folds[entry.key] or {},
    })
    if not ok then
      self.cache.error_msg = tostring(data)
      cached = {
        entry = entry,
        left_label = entry.left_label or "",
        right_label = entry.right_label or "",
        notice = "Failed to load diff: " .. tostring(data),
        lines = { { kind = "notice", text = "Failed to load diff: " .. tostring(data) } },
        hunks = {},
        stats = { add = entry.add or 0, del = entry.del or 0 },
      }
    else
      cached = data
      local saved_folds = self.cache.expanded_folds[entry.key]
      if saved_folds and next(saved_folds) and git_mod.expand_fold then
        for fid, on in pairs(saved_folds) do
          if on then pcall(git_mod.expand_fold, self.state.repo, data, fid) end
        end
      end
      put_diff_cache(self, entry.key, data)
    end
  end
  self.cache.active_diff = cached
  local rw = self.cache.last_right_w or 100
  rebuild_view(self, effective_layout(self, rw), preserve_scroll)
end

local function flush_pending_load(self)
  local pending_key = self.cache.pending_key
  if not pending_key then return end
  cancel_pending_load(self)
  for _, r in ipairs(self.cache.tree_rows or {}) do
    if r.kind == "file" and r.entry and r.entry.key == pending_key then
      load_entry_diff(self, r.entry, false, false)
      return
    end
  end
end

-- Schedule a cold diff load with 80ms debounce; warm cache hits load immediately.
local function schedule_entry_diff(self, entry)
  if not entry then
    load_entry_diff(self, nil, false, false)
    return
  end
  if self.cache.diff_cache[entry.key] or type(self.after) ~= "function" then
    load_entry_diff(self, entry, false, false)
    return
  end
  cancel_pending_load(self)
  self.state.selected_key = entry.key
  self.cache.pending_key = entry.key
  local target_entry = entry
  local ok, timer = pcall(function()
    return self:after(DEBOUNCE_SEC, function()
      self.cache.pending_timer = nil
      if self.cache.pending_key ~= target_entry.key then return end
      self.cache.pending_key = nil
      load_entry_diff(self, target_entry, false, false)
      pcall(function() self:redraw() end)
    end)
  end)
  if ok and timer then
    self.cache.pending_timer = timer
  else
    load_entry_diff(self, entry, false, false)
  end
end

local function preview_row(self, idx)
  self.cache.file_sel = idx
  ensure_file_visible(self)
  local row = current_tree_row(self)
  if row and row.kind == "file" and row.entry.key ~= self.state.selected_key then
    self.cache.hscroll = 0
    schedule_entry_diff(self, row.entry)
  end
end

local function update_title(self)
  local repo = self.state.repo or ""
  local name = basename(repo)
  local scope = self.state.scope == "combined" and "Combined" or "Diff"
  if name ~= "" then
    pcall(function() self:set_title(name .. " · " .. scope) end)
  else
    pcall(function() self:set_title("Rexue " .. scope) end)
  end
end

local function invalidate_previews(self, changed)
  if not changed then
    self.cache.diff_cache = {}
    self.cache.diff_cache_order = {}
    return
  end
  local order = self.cache.diff_cache_order
  for i = #order, 1, -1 do
    local key = order[i]
    local entry = self.cache.diff_cache[key].entry
    if changed[entry.path] then
      self.cache.diff_cache[key] = nil
      table.remove(order, i)
    end
  end
end

local function refresh_repo(self, automatic)
  local repo = self.state.repo
  if not repo or repo == "" then
    self.cache.error_msg = "Missing repository path"
    return false
  end
  local prev_entry = current_entry(self)
  local previous = automatic and self.cache.repo_data or nil
  local ok, data, load_err, changed = pcall(git_mod.load_repo, repo, self.state.scope or "grouped", {
    previous = previous,
    active_path = prev_entry and prev_entry.path,
  })
  if not ok or not data then
    local msg = tostring(not ok and data or load_err or "Failed to load repository status")
    if automatic and self.cache.error_msg == msg then return false end
    self.cache.error_msg = msg
    -- Keep the last good view through transient failures during a Git operation.
    if not previous then
      cancel_pending_load(self)
      self.cache.repo_data = nil
      self.cache.active_entry = nil
      self.cache.active_diff = nil
      rebuild_tree(self)
      rebuild_view(self, self.cache.view_mode_built or "unified", false)
    end
    return true
  end
  if data == previous then
    if not self.cache.error_msg then return false end
    self.cache.error_msg = nil
    return true
  end

  local prev_key = self.state.selected_key
  local prev_row = automatic and current_tree_row(self)
  cancel_pending_load(self)
  self.cache.error_msg = nil
  if not automatic then self.cache.status_msg = nil end
  self.cache.repo_data = data
  invalidate_previews(self, changed)
  self.cache.filter_base_sig = nil
  self.cache.filter_base_rows = nil
  if not automatic then syntax.clear_cache() end
  self.cache.refresh_count = (self.cache.refresh_count or 0) + 1

  -- Keep the preview independent from a selected directory/group header.
  -- A stage/unstage can move the same path to a different section.
  local selected, same_path
  for _, entry in ipairs(data.entries) do
    if entry.key == prev_key then selected = entry break end
    if prev_entry and entry.path == prev_entry.path then same_path = entry end
  end
  if automatic and not selected then selected = same_path end
  local header = prev_row and prev_row.kind ~= "file" and prev_row.key
  rebuild_tree(self, header or (selected and selected.key) or prev_key)
  local row = current_tree_row(self)
  local next_entry = row and row.entry or selected or data.entries[1]
  local preserve = prev_entry and next_entry and (prev_entry.key == next_entry.key
    or (automatic and prev_entry.path == next_entry.path))
  if preserve and prev_entry.key ~= next_entry.key then
    self.cache.expanded_folds[next_entry.key] = self.cache.expanded_folds[prev_entry.key]
  end
  if not preserve or self.cache.diff_cache[next_entry.key] ~= self.cache.active_diff then
    load_entry_diff(self, next_entry, false, preserve)
  end
  if not automatic then update_title(self) end
  return true
end

-- Block-bound timers implicitly redraw even on a no-op. Use a Rex timer and
-- request a frame only on change. Rearm after each pass so polls never overlap.
local function schedule_refresh(self)
  local timer
  timer = rex.after(AUTO_REFRESH_SEC, function()
    if self.cache.refresh_timer ~= timer then return end
    local redraw = refresh_repo(self, true)
    if self.cache.refresh_timer ~= timer then return end
    if redraw then pcall(function() self:redraw() end) end
    schedule_refresh(self)
  end)
  self.cache.refresh_timer = timer
end

local function step_file(self, delta)
  local rows = self.cache.tree_rows or {}
  if #rows == 0 then return end
  local start = self.cache.file_sel or 1
  local cur_row = rows[start]
  if (not cur_row or cur_row.kind ~= "file") and self.cache.active_entry then
    local active_key = self.cache.active_entry.key
    for i, r in ipairs(rows) do
      if r.kind == "file" and r.entry and r.entry.key == active_key then
        start = i
        break
      end
    end
  end
  local idx = start
  for _ = 1, #rows do
    idx = idx + delta
    if idx < 1 then idx = #rows
    elseif idx > #rows then idx = 1 end
    local r = rows[idx]
    if r and r.kind == "file" then
      self.cache.file_sel = idx
      ensure_file_visible(self)
      self.cache.hscroll = 0
      load_entry_diff(self, r.entry, false, false)
      return
    end
  end
end

local function upper_bound_idx(list, cur, get_val)
  local lo, hi, ans = 1, #list, 1
  while lo <= hi do
    local mid = math.floor((lo + hi) / 2)
    if get_val(list[mid]) <= cur then
      ans = mid
      lo = mid + 1
    else
      hi = mid - 1
    end
  end
  return ans
end

local function current_hunk_index(self)
  local hunks = self.cache.view_hunks or {}
  if #hunks == 0 then return 0, 0 end
  return upper_bound_idx(hunks, self.cache.diff_cursor or 1, function(v) return v end), #hunks
end

local function current_change(self)
  local blocks = self.cache.sbs and self.cache.sbs.blocks or {}
  if #blocks == 0 then return 0, 0 end
  return upper_bound_idx(blocks, self.cache.diff_cursor or 1, function(b) return b.first end), #blocks
end

local function jump_hunk(self, delta)
  if self.cache.sbs and #self.cache.sbs.blocks > 0 then
    local index, count = current_change(self)
    local blocks = self.cache.sbs.blocks
    local cur = self.cache.diff_cursor or 1
    if delta > 0 and cur >= blocks[index].first then
      index = index % count + 1
    elseif delta < 0 and cur <= blocks[index].first then
      index = (index - 2) % count + 1
    end
    self.cache.diff_cursor = blocks[index].first
    ensure_cursor_visible(self)
    return
  end
  local hunks = self.cache.view_hunks or {}
  if #hunks == 0 then return end
  local cur = self.cache.diff_cursor or 1
  local target = nil
  if delta > 0 then
    for _, pos in ipairs(hunks) do
      if pos > cur then
        target = pos
        break
      end
    end
    if not target then target = hunks[1] end
  else
    for i = #hunks, 1, -1 do
      if hunks[i] < cur then
        target = hunks[i]
        break
      end
    end
    if not target then target = hunks[#hunks] end
  end
  self.cache.diff_cursor = target
  ensure_cursor_visible(self)
end

local function toggle_fold_at_cursor(self)
  local diff_data = self.cache.active_diff
  local rows = self.cache.view_rows or {}
  local cur = self.cache.diff_cursor or 1
  local r = rows[cur]
  if not diff_data or not r or not r.fold_id then return false end
  local fold_id = r.fold_id
  local key = diff_data.entry.key
  local folds = self.cache.expanded_folds[key] or {}
  local expanding = not folds[fold_id]
  if expanding and git_mod.expand_fold then
    local ok, expanded = pcall(git_mod.expand_fold, self.state.repo, diff_data, fold_id)
    if not ok or not expanded then
      self.cache.status_msg = "Cannot expand unchanged lines"
      return false
    end
  end
  local rel_y = cur - (self.cache.diff_scroll or 1)
  folds[fold_id] = expanding or nil
  self.cache.expanded_folds[key] = folds
  local layout = effective_layout(self, self.cache.last_right_w or 100)
  rebuild_view(self, layout, true)
  if not expanding then
    for i, vr in ipairs(self.cache.view_rows or {}) do
      if vr.kind == "fold" and vr.fold_id == fold_id then
        self.cache.diff_cursor = i
        local h = math.max(1, self.cache.last_diff_h or 10)
        local max_scr = math.max(1, #(self.cache.view_rows or {}) - h + 1)
        self.cache.diff_scroll = math.max(1, math.min(max_scr, i - rel_y))
        break
      end
    end
  end
  ensure_cursor_visible(self)
  return true
end

local function toggle_all_folds(self)
  local diff_data = self.cache.active_diff
  if not diff_data or not diff_data.lines then return end
  local key = diff_data.entry.key
  local folds = self.cache.expanded_folds[key] or {}
  local any_collapsed = false
  local fold_ids = {}
  for _, ln in ipairs(diff_data.lines) do
    if ln.kind == "fold" and ln.fold_id then
      fold_ids[#fold_ids + 1] = ln.fold_id
      if not folds[ln.fold_id] then any_collapsed = true end
    end
  end
  if #fold_ids == 0 then return end
  if any_collapsed then
    if git_mod.expand_all_folds then
      local ok, cnt = pcall(git_mod.expand_all_folds, self.state.repo, diff_data)
      if not ok or (cnt or 0) == 0 then
        -- Check whether any fold already had expanded_lines before reporting failure.
        local any_ready = false
        for _, ln in ipairs(diff_data.lines) do
          if ln.kind == "fold" and ln.expanded_lines then any_ready = true; break end
        end
        if not any_ready then
          self.cache.status_msg = "Cannot expand unchanged lines"
          return
        end
      end
    end
    for _, ln in ipairs(diff_data.lines) do
      if ln.kind == "fold" and ln.fold_id and ln.expanded_lines then
        folds[ln.fold_id] = true
      end
    end
    self.cache.status_msg = "Expanded all unchanged regions"
  else
    folds = {}
    self.cache.status_msg = "Collapsed unchanged regions"
  end
  self.cache.expanded_folds[key] = folds
  local layout = effective_layout(self, self.cache.last_right_w or 100)
  rebuild_view(self, layout, true)
  ensure_cursor_visible(self)
end

local function toggle_tree_row(self, row, force_state)
  if not row then return false end
  if row.kind ~= "group" and row.kind ~= "dir" then return false end
  local id = row.key
  local cur = self.cache.collapsed_groups[id] == true
  local target
  if force_state ~= nil then
    target = force_state
  else
    target = not cur
  end
  if target == cur then return false end
  self.cache.collapsed_groups[id] = target or nil
  rebuild_tree(self, id)
  return true
end

--------------------------------------------------------------------------------
-- Bounded Shared Syntax Paint Cache (sbs + unified)
--------------------------------------------------------------------------------
local function cached_paint(self, cache_key, path, text, spans, start_col, code_w, style_fn, is_cur)
  local sig = (self.cache.scheme or "auto") .. ":" .. tostring(self.cache.hscroll or 0)
  if self.cache.paint_sig ~= sig then
    self.cache.paint_sig = sig
    clear_paint_cache(self)
  end
  local full_key = (is_cur and "c:" or "") .. tostring(start_col) .. ":" .. tostring(code_w) .. ":" .. tostring(cache_key)
  local cache = self.cache.paint_cache
  local hit = cache and cache[full_key]
  if hit then return hit end
  local prev = self.cache.paint_cache_prev
  if prev then
    hit = prev[full_key]
    if hit then
      cache[full_key] = hit
      self.cache.paint_cache_count = (self.cache.paint_cache_count or 0) + 1
      return hit
    end
  end
  local parts = syntax.paint(path, text, spans, start_col, code_w, git_mod, style_fn, true)
  if cache then
    if (self.cache.paint_cache_count or 0) >= PAINT_CACHE_MAX then
      -- Two-generation swap cache prevents full-wipe cliff spikes while scrolling.
      self.cache.paint_cache_prev = cache
      cache = {}
      self.cache.paint_cache = cache
      self.cache.paint_cache_count = 0
    end
    cache[full_key] = parts
    self.cache.paint_cache_count = (self.cache.paint_cache_count or 0) + 1
  end
  return parts
end

--------------------------------------------------------------------------------
-- Steady 3-Row Chrome: 1-row Header + 1-row Subheader + 1-row Footer
--------------------------------------------------------------------------------
local function draw_header(self, hdr, p, layout, stacked)
  hdr:fill(p.hdr)
  local w = hdr.width
  local data = self.cache.repo_data
  local entry = current_entry(self)
  local stats = (self.cache.active_diff and self.cache.active_diff.stats) or {}
  local add = (entry and entry.add) or stats.add or 0
  local del = (entry and entry.del) or stats.del or 0
  local is_trunc = data and data.truncated == true
  local pref = self.state.layout_pref or "auto"
  local layout_lbl = pref == "auto"
    and ("auto·" .. (layout == "sbs" and "sbs" or "uni"))
    or (layout == "sbs" and "sbs" or "uni")
  local hi, hc
  if layout == "sbs" and self.cache.sbs then
    hi, hc = current_change(self)
  else
    hi, hc = current_hunk_index(self)
  end

  local chips = {}
  local function add_chip(st, text, req, padded)
    chips[#chips + 1] = { sp = st(text), w = text_width(text), req = req, padded = padded == true }
  end
  if is_trunc then
    local lbl = (w < 68) and (" ⚠" .. MAX_FILES .. "+ ") or (" truncated(" .. MAX_FILES .. "+) ")
    add_chip(p.hdr_warn, lbl, true, true)
  elseif stacked and data then
    local count = #data.entries
    add_chip(p.hdr_dim, count .. (count == 1 and " file" or " files"), false, false)
  end
  if hc > 0 and (not stacked or hc > 1) then add_chip(p.hdr_dim, hi .. " / " .. hc, false, false) end
  if not stacked then
    if add > 0 then add_chip(p.hdr_stat_add, "+" .. add, false, false) end
    if del > 0 then add_chip(p.hdr_stat_del, "-" .. del, false, false) end
  end
  if not (stacked and w < 44) then
    add_chip(p.hdr_chip, " " .. layout_lbl .. " ", false, true)
  end
  if w >= 92 then
    local scope_lbl = self.state.scope == "combined" and "combined" or "grouped"
    add_chip(p.hdr_dim, scope_lbl, false, false)
  end

  local min_left = (w >= 64) and 22 or ((p.is_cyber and stacked) and 12 or (w >= 48 and 14 or 8))
  local used_chips, right_len = {}, 0
  for _, c in ipairs(chips) do
    local cw = c.w
    local sep_w = (#used_chips > 0) and 1 or 0
    local trail_w = c.padded and 0 or 1
    if c.req or right_len + sep_w + cw + trail_w <= w - min_left then
      used_chips[#used_chips + 1] = c
      right_len = right_len + sep_w + cw
    end
  end
  local right_spans = {}
  for i, c in ipairs(used_chips) do
    if i > 1 then right_spans[#right_spans + 1] = p.hdr_dim(" ") end
    right_spans[#right_spans + 1] = c.sp
  end
  local last_chip = used_chips[#used_chips]
  if not (last_chip and last_chip.padded) then
    right_spans[#right_spans + 1] = p.hdr(" ")
    right_len = right_len + 1
  end

  local repo_name = basename(self.state.repo)
  local branch = data and data.branch or (data and data.unborn and "unborn" or "")
  local path = entry and (entry.orig_path and (entry.orig_path .. " → " .. entry.path) or entry.path) or ""
  if stacked and layout == "unified" then path = "" end -- The preview title already names the file.
  local avail = math.max(0, w - right_len - 1)
  local prefix = repo_name .. (branch ~= "" and (" (" .. branch .. ")") or "")
  if stacked and text_width(prefix) > avail then prefix = repo_name end
  if avail > 0 then
    local tag_w = 8 -- "◢ DIFF ◤"
    if p.is_cyber and avail >= tag_w + 2 and path ~= "" then
      local p_avail = math.max(0, avail - tag_w - 1)
      if text_width(prefix) + 3 + math.min(text_width(path), 10) <= p_avail then
        local path_avail = p_avail - text_width(prefix) - 3
        hdr:print(1, 1,
          p.hdr_tag_edge("◢"), p.hdr_tag_body(" DIFF "), p.hdr_tag_edge("◤"),
          p.hdr(" " .. prefix),
          p.hdr_dim(" · "),
          p.hdr_accent(smart_truncate_path(path, path_avail))
        )
      else
        hdr:print(1, 1,
          p.hdr_tag_edge("◢"), p.hdr_tag_body(" DIFF "), p.hdr_tag_edge("◤"),
          p.hdr_accent(" " .. smart_truncate_path(path, p_avail))
        )
      end
    elseif p.is_cyber and avail >= tag_w then
      local rest_w = math.max(0, avail - tag_w - 1)
      local lbl = stacked and (branch ~= "" and branch or repo_name) or prefix
      if rest_w > 0 and lbl ~= "" then
        hdr:print(1, 1,
          p.hdr_tag_edge("◢"), p.hdr_tag_body(" DIFF "), p.hdr_tag_edge("◤"),
          p.hdr(" " .. fit_text(lbl, rest_w))
        )
      else
        hdr:print(1, 1, p.hdr_tag_edge("◢"), p.hdr_tag_body(" DIFF "), p.hdr_tag_edge("◤"))
      end
    elseif path ~= "" and text_width(prefix) + 3 + math.min(text_width(path), 10) <= math.max(0, avail - 1) then
      local p_avail = avail - 1 - text_width(prefix) - 3
      hdr:print(1, 1,
        p.hdr(" " .. prefix),
        p.hdr_dim(" · "),
        p.hdr_accent(smart_truncate_path(path, p_avail))
      )
    elseif path ~= "" then
      hdr:print(1, 1, p.hdr_accent(" " .. smart_truncate_path(path, math.max(0, avail - 1))))
    else
      hdr:print(1, 1, p.hdr(" " .. fit_text(prefix, math.max(0, avail - 1))))
    end
  end
  if #right_spans > 0 and right_len <= w then
    hdr:print_right(1, unpack(right_spans))
  end
end

local function draw_diff_subheader(self, sub, p, layout, rail_w)
  sub:fill(p.sub)
  local inner_w = math.max(1, sub.width - (rail_w or 0))
  local data = self.cache.repo_data
  local diff_data = self.cache.active_diff
  local entry = current_entry(self)
  local err = self.cache.error_msg or (diff_data and diff_data.error) or nil
  if not entry then
    if err then
      sub:fill(p.foot_err)
      sub:print(1, 1, p.foot_err(rex.text.truncate(" Error: " .. err, math.max(1, sub.width))))
    else
      local msg = p.is_cyber and "◈ WORKTREE CLEAN // NO DELTA" or "Working tree is clean"
      sub:print(2, 1, p.sub(fit_text(msg, math.max(1, sub.width - 2))))
    end
    return
  end
  if diff_data and diff_data.error then
    sub:fill(p.foot_err)
    local path_str = entry.orig_path and (entry.orig_path .. " → " .. entry.path) or entry.path
    sub:print(1, 1, p.foot_err(rex.text.truncate(" " .. path_str .. " — Error: " .. diff_data.error, math.max(1, sub.width))))
    return
  end
  local ll = (diff_data and diff_data.left_label) or entry.left_label or "Old"
  local rl = (diff_data and diff_data.right_label) or entry.right_label or "New"
  local hash = (ll == "HEAD" and data and data.head) and (" · " .. data.head:sub(1, 7)) or ""
  local hs = (self.cache.hscroll or 0) > 0 and (" col+" .. tostring(self.cache.hscroll) .. " ") or ""
  local hs_w = text_width(hs)
  if layout == "sbs" then
    local lw, gw, rw = split_widths(inner_w)
    local left_lbl = ll .. hash
    if text_width(left_lbl) + 2 > lw then left_lbl = ll end
    sub:print(1, 1, p.sub_hi(rex.text.truncate(" " .. left_lbl, math.max(1, lw))))
    if gw > 0 then
      local mid_x = lw + 1
      if mid_x >= 1 and mid_x <= inner_w then sub:print(mid_x, 1, p.border_sub("│")) end
    end
    if rw > 0 then
      local rx = lw + gw + 1
      sub:print(rx, 1, p.sub_hi(rex.text.truncate(" " .. rl, math.max(1, rw))))
      if hs_w > 0 and text_width(rl) + 2 + hs_w <= rw then
        sub:print(rx + rw - hs_w, 1, p.overflow(hs))
      end
    end
  else
    local path = entry.orig_path and (entry.orig_path .. " → " .. entry.path) or entry.path
    local hint = ""
    if auto_collapsed_band(self) and not sidebar_visible(self) and data then
      local count = #(data.entries or {})
      hint = " [b " .. count .. (count == 1 and " file]" or " files]")
    end
    local tag = "[" .. ll .. hash .. " → " .. rl .. "]" .. hint
    local tag_w = text_width(tag)
    local is_diff_focus = self.state.focus == "diff"
    local lead_sp = (p.is_cyber and is_diff_focus) and p.sub_accent("▸ ") or p.sub(" ")
    local lead_w = (p.is_cyber and is_diff_focus) and 2 or 1
    local r_pad = ((rail_w or 0) == 0 and hs_w == 0) and 1 or 0
    local right_w = tag_w + (hs_w > 0 and (1 + hs_w) or 0) + r_pad
    local show_tag = (not narrow_frame(self) and inner_w >= right_w + lead_w + 10)
      or (narrow_frame(self) and inner_w >= lead_w + text_width(path) + 1 + right_w)
    if show_tag then
      local path_w = math.max(1, inner_w - lead_w - right_w - 1)
      sub:print(1, 1, lead_sp, p.sub_hi(smart_truncate_path(path, path_w)))
      local rx = inner_w - right_w + 1
      if hs_w > 0 then
        sub:print(rx, 1, p.sub(tag .. " "), p.overflow(hs))
      else
        sub:print(rx, 1, p.sub(tag))
      end
    elseif hs_w > 0 and inner_w >= lead_w + hs_w + 6 then
      local path_w = math.max(1, inner_w - lead_w - hs_w - 1)
      sub:print(1, 1, lead_sp, p.sub_hi(smart_truncate_path(path, path_w)))
      sub:print(inner_w - hs_w + 1, 1, p.overflow(hs))
    else
      local path_w = math.max(1, inner_w - lead_w - ((rail_w or 0) == 0 and 1 or 0))
      sub:print(1, 1, lead_sp, p.sub_hi(smart_truncate_path(path, path_w)))
    end
  end
end

--------------------------------------------------------------------------------
-- Viewport-Only Cached Sidebar (replaces frame:list, 0 warnings, O(height))
--------------------------------------------------------------------------------
local function fmt_stats_row(p, add, del, binary, sel_state)
  local st_add = sel_state == "active" and p.stat_add_act or (sel_state == "passive" and p.stat_add_pas or p.stat_add)
  local st_del = sel_state == "active" and p.stat_del_act or (sel_state == "passive" and p.stat_del_pas or p.stat_del)
  local st_dim = sel_state == "active" and p.stat_dim_act or (sel_state == "passive" and p.stat_dim_pas or p.stat_dim)
  if binary then return { st_dim("bin") }, 3 end
  local out, w = {}, 0
  if add and add > 0 then
    local s = "+" .. tostring(add)
    out[#out + 1] = st_add(s)
    w = w + #s
  end
  if add and add > 0 and del and del > 0 then
    out[#out + 1] = st_dim(" ")
    w = w + 1
  end
  if del and del > 0 then
    local s = "-" .. tostring(del)
    out[#out + 1] = st_del(s)
    w = w + #s
  end
  return out, w
end

local function build_sidebar_row_entry(p, r, list_w, sel_state, stacked)
  local indent = string.rep(" ", math.max(0, r.depth or 0))
  local is_act = (sel_state == "active")
  local is_pas = (sel_state == "passive")
  local bg_st = is_act and p.side_sel_active or (is_pas and p.side_sel_passive or p.side_bg)
  local rail_sp = (p.is_cyber and is_act) and p.side_rail_active("┃") or bg_st(" ")

  -- Compute per-row stats first so 0-stat rows use full width and large stats never collide.
  local stat_spans, stat_len
  if r.kind == "group" then
    stat_spans, stat_len = fmt_stats_row(p, r.add, r.del, false, sel_state)
  elseif r.kind == "dir" then
    stat_spans, stat_len = {}, 0
  else
    stat_spans, stat_len = fmt_stats_row(p, r.add, r.del, r.entry and r.entry.binary, sel_state)
  end

  -- Fixed 4-col prefix: rail(1) + lead(2) + sep(1); right reserves gap(1)+stat+margin(1) or margin(1).
  local show_stat = stat_len > 0 and (list_w - 4 - stat_len - 2) >= 4
  local right_reserve = show_stat and (stat_len + 2) or 1
  local name_w = math.max(1, list_w - 4 - right_reserve)
  if show_stat then
    stat_spans[#stat_spans + 1] = bg_st(" ")
  end

  local lead_sp, name_sp
  if r.kind == "group" then
    local arrow = r.collapsed and "▸" or "▾"
    local st = is_act and p.sec_hdr_act or (is_pas and p.sec_hdr_pas or p.sec_hdr)
    lead_sp = st(arrow .. " ")
    name_sp = st(fit_text(r.label or r.key or "", name_w))
  elseif r.kind == "dir" then
    local arrow = r.collapsed and "▸" or "▾"
    local st = is_act and p.dir_act or (is_pas and p.dir_pas or p.dir)
    lead_sp = st(arrow .. " ")
    name_sp = st(fit_text(indent .. (r.label or ""), name_w))
  else
    local badge = r.badge or (r.entry and r.entry.status) or "M"
    local bmap = is_act and p.badge_act or (is_pas and p.badge_pas or p.badge)
    local bst = bmap[badge] or (is_act and p.stat_dim_act or (is_pas and p.stat_dim_pas or p.stat_dim))
    local pad_b = (#badge == 1) and (badge .. " ") or badge
    lead_sp = bst(pad_b)
    local label = indent .. format_sidebar_label(r)
    name_sp = bg_st(stacked and smart_truncate_path(label, name_w) or fit_text(label, name_w))
  end
  return {
    bg = bg_st,
    rail = rail_sp,
    lead = lead_sp,
    name = name_sp,
    stat = stat_spans,
    show_stat = show_stat,
  }
end

local function draw_file_list(self, pane, p, hit)
  pane:fill(p.side_bg)
  local data = self.cache.repo_data
  local pane_h = pane.height
  -- Stacked layouts already show the truncation count in the top bar.
  if not hit.stacked and data and data.truncated and pane.height >= 2 then
    local banner
    banner, pane = pane:cut_top(1)
    banner:fill(p.notice)
    banner:print(1, 1, p.notice(rex.text.truncate(" ⚠ Truncated at " .. MAX_FILES .. " files", banner.width)))
  end

  local q = self.cache.filter_query or ""
  if filter_visible(self) and (pane.height >= 2 or self.cache.filter_mode) then
    local fbar
    if pane.height >= 2 then
      fbar, pane = pane:cut_top(1)
    else
      fbar = pane
    end
    fbar:fill(p.filter_bg)
    local count_str = self.cache.filter_match_count ~= nil and (" " .. tostring(self.cache.filter_match_count) .. " ") or ""
    local max_q = math.max(0, fbar.width - 3 - #count_str - (self.cache.filter_mode and 1 or 0))
    local shown_q = q
    if text_width(shown_q) > max_q then shown_q = rex.text.truncate_left(shown_q, max_q) end
    local cursor_ch = self.cache.filter_mode and "▏" or ""
    if shown_q == "" and not self.cache.filter_mode then
      fbar:print(1, 1, p.filter_prompt(" / "), p.filter_dim("filter"))
    else
      fbar:print(1, 1, p.filter_prompt(" /"), p.filter_bg(" " .. shown_q), p.filter_prompt(cursor_ch))
    end
    if count_str ~= "" and #count_str < fbar.width - 4 then
      fbar:print_right(1, p.filter_dim(count_str))
    end
    if pane == fbar then
      hit.side_row0 = 2 + pane_h
      hit.side_w = pane.width
      hit.side_h = 0
      return
    end
  end

  local list_w, list_h = pane.width, pane.height
  hit.side_row0 = 2 + (pane_h - list_h)
  hit.side_w = list_w
  hit.side_h = list_h

  local rows = self.cache.tree_rows or {}
  if #rows == 0 then
    local msg
    if q ~= "" then msg = "No matching files"
    elseif self.cache.error_msg then msg = "Error loading status"
    else msg = "No changes" end
    pane:print(2, math.max(1, math.min(2, list_h)), p.stat_dim(rex.text.truncate(msg, math.max(1, list_w - 2))))
    return
  end

  self.cache.last_side_h = list_h
  ensure_file_visible(self, list_h)
  local top = self.cache.file_scroll or 1
  local sel = self.cache.file_sel or 1
  local focus_state = (self.state.focus == "files") and "active" or "passive"
  local cache_sig = (self.cache.tree_ver or 0) .. ":" .. (self.cache.scheme or "auto") .. ":" .. list_w .. ":" .. tostring(hit.stacked)
  if self.cache.side_cache_sig ~= cache_sig then
    self.cache.side_cache_sig = cache_sig
    self.cache.side_row_cache = {}
  end
  local rcache = self.cache.side_row_cache

  local rest = pane
  for y = 1, math.min(list_h, #rows - top + 1) do
    local idx = top + y - 1
    local r = rows[idx]
    local line
    line, rest = rest:cut_top(1)
    local sel_state = (idx == sel) and focus_state or "none"
    local ckey = idx .. ":" .. sel_state
    local built = rcache[ckey]
    if not built then
      built = build_sidebar_row_entry(p, r, list_w, sel_state, hit.stacked)
      rcache[ckey] = built
    end
    line:fill(built.bg)
    line:print(1, 1, built.rail, built.lead, built.bg(" "), built.name)
    if built.show_stat then
      line:print_right(1, unpack(built.stat))
    end
  end
end

--------------------------------------------------------------------------------
-- Fold Rows, Binary Card, Minimap Rail & Diff Rendering
--------------------------------------------------------------------------------
local function draw_fold_row(line, p, label, is_cur)
  local w = line.width
  local st = is_cur and p.fold_focus or p.fold
  local rst = is_cur and p.fold_focus_rule or p.fold_rule
  line:fill(st)
  local core
  if p.is_cyber then
    local clean = (label or ""):gsub("^⋯%s*", ""):gsub("%s*⋯$", "")
    core = " " .. (is_cur and "▸ " or "◈ ") .. clean .. " ◈ "
  else
    core = " " .. (is_cur and "▸ " or "") .. (label or "") .. " "
  end
  local cw = text_width(core)
  if cw >= w then
    line:print(1, 1, st(fit_text(core, w)))
    return
  end
  local rule_ch = p.is_cyber and "┄" or "─"
  local left_rule = math.floor((w - cw) / 2)
  local right_rule = w - cw - left_rule
  line:print(1, 1, rst(string.rep(rule_ch, left_rule)), st(core), rst(string.rep(rule_ch, right_rule)))
end

local function draw_binary_card(body, p, msg)
  local w, h = body.width, body.height
  local y = math.max(1, math.floor((h - 3) / 2) + 1)
  local pad = (w >= 36) and "  " or " "
  local inner = pad .. msg .. pad
  local box_w = math.min(w - 2, math.max(20, text_width(inner) + 2))
  local x = math.max(1, math.floor((w - box_w) / 2) + 1)
  if box_w >= 8 and h >= 3 then
    local tl, tr, bl, br, hz, vt = "╭", "╮", "╰", "╯", "─", "│"
    if p.is_cyber then tl, tr, bl, br, hz, vt = "┏", "┓", "┗", "┛", "━", "┃" end
    local inner_w = box_w - 2
    local content = (text_width(inner) <= inner_w)
      and inner
      or (pad .. fit_text(msg, math.max(1, inner_w - 2 * #pad)) .. pad)
    body:print(x, y, p.fold_rule(tl .. string.rep(hz, inner_w) .. tr))
    body:print(x, y + 1,
      p.fold_rule(vt),
      p.fold(rex.text.pad(content, inner_w)),
      p.fold_rule(vt)
    )
    body:print(x, y + 2, p.fold_rule(bl .. string.rep(hz, inner_w) .. br))
  else
    body:print(2, math.max(1, y), p.ctx_dim(fit_text(msg, math.max(1, w - 2))))
  end
end

-- A paired change may contain a conflict marker on just one side.
local function rail_kind(r)
  local k = r.kind
  if k == "change" then
    if is_conflict_marker(r.old_text) or is_conflict_marker(r.new_text) then return "conflict" end
  elseif k == "add" or k == "del" then
    if is_conflict_marker(r.text or r.new_text or r.old_text) then return "conflict" end
  else
    return "empty"
  end
  return k
end

-- Build binned minimap densities once per (view_ver, rail_h) -> O(height) draw!
local function get_minimap_bins(self, rail_h)
  local key = (self.cache.view_ver or 0) .. ":" .. tostring(rail_h)
  if self.cache.minimap_key == key and self.cache.minimap_bins then
    return self.cache.minimap_bins
  end
  local rows = self.cache.view_rows or {}
  local total = #rows
  local bins = {}
  if total == 0 or rail_h <= 0 then
    self.cache.minimap_key = key
    self.cache.minimap_bins = bins
    return bins
  end
  -- Priority: conflict > change > both(add+del) > add > del > empty
  if total <= rail_h then
    for y = 1, total do
      bins[y] = rail_kind(rows[y])
    end
    for y = total + 1, rail_h do bins[y] = "none" end
  else
    for y = 1, rail_h do
      local first = math.floor((y - 1) * total / rail_h) + 1
      local last = math.max(first, math.min(total, math.floor(y * total / rail_h)))
      local has_add, has_del, has_chg, has_conf = false, false, false, false
      for i = first, last do
        local k = rail_kind(rows[i])
        if k == "conflict" then
          has_conf = true
          break
        elseif k == "change" then has_chg = true
        elseif k == "add" then has_add = true
        elseif k == "del" then has_del = true end
      end
      if has_conf then bins[y] = "conflict"
      elseif has_chg or (has_add and has_del) then bins[y] = "change"
      elseif has_add then bins[y] = "add"
      elseif has_del then bins[y] = "del"
      else bins[y] = "empty" end
    end
  end
  self.cache.minimap_key = key
  self.cache.minimap_bins = bins
  return bins
end

local function draw_minimap(self, rail, p)
  local h = rail.height
  local rows = self.cache.view_rows or {}
  local total = #rows
  local bins = get_minimap_bins(self, h)
  local scr = math.max(1, self.cache.diff_scroll or 1)
  local view_h = math.max(1, self.cache.last_diff_h or h)
  local thumb_top, thumb_bot = 1, h
  if total > 0 and h > 0 then
    if total <= h then
      thumb_top, thumb_bot = 1, total
    else
      thumb_top = math.max(1, math.min(h, math.floor((scr - 1) * h / total) + 1))
      thumb_bot = math.max(thumb_top, math.min(h, math.ceil((scr + view_h - 1) * h / total)))
    end
  end
  for y = 1, h do
    local b = bins[y] or "none"
    if b == "none" then
      rail:print(1, y, p.rail[false].empty(" "))
    else
      local in_thumb = (y >= thumb_top and y <= thumb_bot)
      local st = p.rail[in_thumb][b]
      local ch = (b == "empty") and (in_thumb and "│" or " ") or (in_thumb and "█" or "▐")
      rail:print(1, y, st(ch))
    end
  end
end

-- Resolve the row and gutter together so the sign and rule don't cut holes in the tint.
local function row_styles(p, st, is_cur, is_conflict)
  if is_conflict then
    local text = is_cur and p.conflict_cur or p.conflict
    return text, text, p.conflict_sign, p.conflict
  end
  if is_cur then return st.cursor_bg, st.cursor, st.cursor, st.cursor_rule end
  return st.text, st.number, st.sign, st.rule
end

local function draw_unified_row(self, line_frame, p, r, idx, gw, is_cur, hscroll, path)
  local w = line_frame.width
  local kind = r.kind
  local compact = narrow_frame(self)
  if kind == "fold" then
    draw_fold_row(line_frame, p, r.text or r.label or ("⋯ " .. tostring(r.count or 0) .. " unchanged lines ⋯"), is_cur)
    return
  end
  if kind == "meta" then
    local side_code = (r.side == "add" and p.code.add) or (r.side == "del" and p.code.del) or nil
    local st, rule_st, mark
    if side_code then
      st = is_cur and side_code.cursor or side_code.number
      rule_st = is_cur and side_code.cursor_rule or side_code.rule
      mark = is_cur and side_code.cursor("▎") or st(" ")
    else
      st = is_cur and p.fold_focus or p.fold
      rule_st = is_cur and p.fold_focus_rule or p.fold_rule
      mark = is_cur and st("▎") or st(" ")
    end
    line_frame:fill(st)
    if compact then
      line_frame:print(1, 1, mark, st(rex.text.truncate(r.text or "", math.max(0, w - 1))))
      return
    end
    local blank = string.rep(" ", gw)
    local code_w = math.max(0, w - (1 + gw + 1 + gw + 1))
    line_frame:print(1, 1, mark, st(blank), rule_st("│"), st(blank), st(" "), st(rex.text.truncate(r.text or "", code_w)))
    return
  end
  if kind == "notice" or kind == "header" then
    local st = kind == "notice" and p.notice or p.sub
    line_frame:fill(st)
    line_frame:print(1, 1, st(rex.text.truncate(" " .. (r.text or ""), w)))
    return
  end

  local code_st = p.code[kind] or p.code.ctx
  local is_conflict = (kind == "add" or kind == "del") and is_conflict_marker(r.text)
  local row_bg_st, num_st, sign_st, rule_st = row_styles(p, code_st, is_cur, is_conflict)
  line_frame:fill(row_bg_st)
  local mark
  if is_cur then
    mark = num_st("▎")
  elseif p.is_cyber and (kind == "add" or kind == "del") then
    mark = (is_conflict and p.conflict_sign or code_st.edge)("▎")
  else
    mark = num_st(" ")
  end
  local sign_ch = kind == "add" and "+" or kind == "del" and "-" or " "
  -- Exact column accounting: mark(1) + old(gw) + │(1) + new(gw) + " "(1) + sign(2) = 2*gw + 5.
  local prefix_w = compact and (gw + 4) or (2 * gw + 5)
  local code_w = math.max(0, w - prefix_w)

  local raw_txt = r.text or ""
  local clip_l = hscroll > 0 and code_w >= 4 and raw_txt ~= ""
  local clip_r = code_w >= 4 and exceeds_cols(raw_txt, hscroll + code_w)
  local inner_w = code_w - (clip_l and 1 or 0) - (clip_r and 1 or 0)
  local start_col = hscroll + (clip_l and 1 or 0)
  local parts = {}
  if clip_l then parts[#parts + 1] = p.overflow("◂") end
  if is_conflict then
    local txt = git_mod.slice_cols(raw_txt, start_col, inner_w, rex.text.width, rex.text.truncate)
    parts[#parts + 1] = row_bg_st(txt)
  else
    local style_fn = is_cur and code_st.cursor_style or code_st.style
    local painted = cached_paint(self, idx, path, raw_txt, r.spans, start_col, inner_w, style_fn, is_cur)
    for i = 1, #painted do parts[#parts + 1] = painted[i] end
  end
  if compact then
    -- Show the new line number for context and additions, the original for deletions.
    line_frame:print(1, 1, mark, num_st(pad_num(r.new_ln or r.old_ln, gw)),
      row_bg_st(" "), sign_st(sign_ch .. " "), unpack(parts))
    if clip_r then line_frame:print(w, 1, p.overflow("▸")) end
    return
  end
  line_frame:print(1, 1,
    mark,
    num_st(pad_num(r.old_ln, gw)),
    rule_st("│"),
    num_st(pad_num(r.new_ln, gw)),
    row_bg_st(" "),
    sign_st(sign_ch .. " "),
    unpack(parts)
  )
  if clip_r then line_frame:print(w, 1, p.overflow("▸")) end
end

local function draw_sbs_aligned_row(self, line_frame, p, r, idx, gw, is_cur, hscroll, path, left_w, gap_w, right_w)
  local kind = r.kind
  if kind == "fold" then
    draw_fold_row(line_frame, p, r.text or r.label or ("⋯ " .. tostring(r.count or 0) .. " unchanged lines ⋯"), is_cur)
    return
  end
  if kind == "notice" or kind == "header" then
    local st = kind == "notice" and p.notice or p.sub
    line_frame:fill(st)
    line_frame:print(1, 1, st(rex.text.truncate(" " .. (r.text or ""), line_frame.width)))
    return
  end
  local left_f, rest = line_frame:cut_left(left_w)
  local right_f = rest
  if gap_w > 0 then
    local div_f
    div_f, right_f = rest:cut_left(gap_w)
    local div_st = is_cur and p.border_active or p.border
    div_f:fill(div_st)
    div_f:print(1, 1, div_st("│"))
  end

  local function draw_side(pane, is_old)
    local w = pane.width
    if w <= 0 then return end
    local has_side = true
    if kind == "add" and is_old then has_side = false end
    if kind == "del" and not is_old then has_side = false end
    if kind == "meta" then
      local mtxt = is_old and r.old_text or r.new_text
      if not mtxt then has_side = false end
    end
    if not has_side then
      pane:fill(p.spacer)
      pane:print(1, 1, p.spacer(repeat_spacer(w)))
      return
    end
    -- Unified red/green semantics across both layouts: old=del (-), new=add (+).
    local skind = kind
    if kind == "change" or kind == "meta" then
      skind = is_old and "del" or "add"
    end
    local st = p.code[skind] or p.code.ctx
    local text = is_old and r.old_text or r.new_text
    local num = is_old and r.old_ln or r.new_ln
    local spans = is_old and r.old_spans or r.new_spans
    local is_conflict = (kind == "add" or kind == "del" or kind == "change") and is_conflict_marker(text)
    local bg_st, num_st, sign_st = row_styles(p, st, is_cur, is_conflict)
    pane:fill(bg_st)
    local mark
    if is_cur then
      -- In auto the red/green edge and cursor share an ANSI slot.
      mark = (p.cursor_mark or num_st)("▎")
    elseif skind ~= "ctx" then
      mark = (is_conflict and p.conflict_sign or st.edge)("▎")
    else
      mark = st.number(" ")
    end
    if kind == "meta" then
      pane:print(1, 1, mark, num_st(string.rep(" ", gw)), bg_st(" "), num_st(rex.text.truncate(text or "", math.max(0, w - gw - 2))))
      return
    end
    local sign_ch = skind == "add" and "+" or skind == "del" and "-" or " "
    local prefix_w = gw + 4
    local code_w = math.max(0, w - prefix_w)
    local raw_txt = text or ""
    local clip_l = hscroll > 0 and code_w >= 4 and raw_txt ~= ""
    local clip_r = code_w >= 4 and exceeds_cols(raw_txt, hscroll + code_w)
    local inner_w = code_w - (clip_l and 1 or 0) - (clip_r and 1 or 0)
    local start_col = hscroll + (clip_l and 1 or 0)
    local parts = {}
    if clip_l then parts[#parts + 1] = p.overflow("◂") end
    if code_w > 0 and raw_txt ~= "" then
      if is_conflict then
        local txt = git_mod.slice_cols(raw_txt, start_col, inner_w, rex.text.width, rex.text.truncate)
        parts[#parts + 1] = bg_st(txt)
      else
        local cur_e = current_entry(self)
        local side_path = is_old and ((cur_e and cur_e.orig_path) or path) or path
        local style_fn = is_cur and st.cursor_style or st.style
        local painted = cached_paint(self, is_old and -idx or idx, side_path, raw_txt, spans, start_col, inner_w, style_fn, is_cur)
        for i = 1, #painted do parts[#parts + 1] = painted[i] end
      end
    end
    pane:print(1, 1, mark, num_st(pad_num(num, gw)), bg_st(" "), sign_st(sign_ch .. " "), unpack(parts))
    if clip_r then pane:print(w, 1, p.overflow("▸")) end
  end

  draw_side(left_f, true)
  draw_side(right_f, false)
end

local function draw_diff_body(self, body, p, layout, hit, show_rail)
  self.cache.last_diff_h = body.height
  ensure_cursor_visible(self)
  local diff_data = self.cache.active_diff
  local rows = self.cache.view_rows or {}
  local is_notice_only = (#rows == 1 and rows[1].kind == "notice")
  local use_rail = show_rail and diff_data and #rows > 0 and not is_notice_only and body.height >= 3 and body.width >= 8
  local rail_pane
  if use_rail then
    body, rail_pane = body:cut_right(1)
    hit.rail_w = 1
    hit.rail_h = rail_pane.height
    hit.rail_x = body.width + (hit.diff_x_base or 0) + 1
  end
  hit.diff_w = body.width
  hit.diff_h = body.height

  if not diff_data then
    local msg = self.cache.error_msg
      or ((self.cache.repo_data and #(self.cache.repo_data.entries or {}) == 0)
          and "No modified files in this worktree"
          or "Select a file to inspect its diff")
    body:print(2, math.min(2, body.height), p.ctx_dim(fit_text(msg, math.max(1, body.width - 2))))
    return
  end
  if #rows == 0 then
    local msg = diff_data.notice or "No differences"
    body:print(2, math.min(2, body.height), p.ctx_dim(fit_text(msg, math.max(1, body.width - 2))))
    return
  end
  if is_notice_only then
    draw_binary_card(body, p, rows[1].text or "Binary file")
    return
  end
  local gw = self.cache.gutter_width or 3
  local scr = math.max(1, self.cache.diff_scroll or 1)
  local cur = self.cache.diff_cursor or 1
  local is_diff_focus = self.state.focus == "diff"
  local hscroll = self.cache.hscroll or 0
  local path = current_entry(self) and current_entry(self).path
  local rest = body
  if layout == "sbs" then
    local left_w, gap_w, right_w = split_widths(body.width)
    hit.sbs = true
    hit.sbs_left_w = left_w
    hit.sbs_gap_w = gap_w
    for i = 1, body.height do
      local ln
      ln, rest = rest:cut_top(1)
      local idx = scr + i - 1
      local r = rows[idx]
      if r then
        draw_sbs_aligned_row(self, ln, p, r, idx, gw, is_diff_focus and (idx == cur), hscroll, path, left_w, gap_w, right_w)
      end
    end
  else
    hit.sbs = false
    for i = 1, body.height do
      local ln
      ln, rest = rest:cut_top(1)
      local idx = scr + i - 1
      local r = rows[idx]
      if r then
        draw_unified_row(self, ln, p, r, idx, gw, is_diff_focus and (idx == cur), hscroll, path)
      end
    end
  end
  if use_rail and rail_pane then
    draw_minimap(self, rail_pane, p)
  end
end

local HELP_ITEMS = {
  { "Tab", "Switch focus between file list and diff" },
  { "j / k / ↑ / ↓", "Move selection or scroll diff" },
  { "d / u / PgDn/Up", "Scroll half-page down / up" },
  { "g / G", "Jump to top / bottom" },
  { "] / [", "Next / previous change (unified: hunk)" },
  { "n / p  (} / {)", "Next / previous file" },
  { "Enter / Space", "Open file or toggle group / dir / fold" },
  { "/", "Live file filter in sidebar" },
  { "z / f", "Expand / collapse all unchanged regions" },
  { "m", "Toggle Grouped / Combined (HEAD vs WT)" },
  { "t", "Toggle Tree / Flat file list" },
  { "b", "Show / hide file list" },
  { "v", "Cycle layout: auto → sbs → unified" },
  { "c", "Cycle theme: auto → dark → light → ansi" },
  { "h / l  (H / L)", "Horizontal scroll 4 cols (16 cols)" },
  { "0", "Reset horizontal scroll" },
  { "Mouse", "Wheel scroll; click file, line, fold, rail" },
  { "r", "Refresh repository status and diff" },
  { "? / Esc / q", "Toggle help / clear filter or msg / close" },
}

local function draw_help(self, body, p)
  body:fill(p.help_bg)
  local hdr, rest = body:cut_top(1)
  hdr:fill(p.help_title)
  local start_y = (rest.height <= 4) and 1 or 2
  local avail = math.max(1, rest.height - start_y + 1)
  local max_scroll = math.max(1, #HELP_ITEMS - avail + 1)
  local scr = math.max(1, math.min(max_scroll, self.cache.help_scroll or 1))
  self.cache.help_scroll = scr
  self.cache.help_max_scroll = max_scroll
  local page_str = ""
  if max_scroll > 1 then
    page_str = string.format(" %d-%d/%d ", scr, math.min(#HELP_ITEMS, scr + avail - 1), #HELP_ITEMS)
  end
  local title = p.is_cyber and "◢ DIFF ◤ — Keyboard Shortcuts (read-only)" or "Rexue Diff — Keyboard Shortcuts (read-only)"
  if hdr.width < 46 then
    title = p.is_cyber and "◢ DIFF ◤ Shortcuts" or "Diff Shortcuts"
  end
  local title_max = math.max(1, hdr.width - text_width(page_str) - 2)
  hdr:print(2, 1, p.help_title(fit_text(title, title_max)))
  if page_str ~= "" and text_width(page_str) < hdr.width - 2 then
    hdr:print_right(1, p.help_title(page_str))
  end
  local pad_x = (rest.width < 44) and 2 or 3
  local key_w = (rest.width < 44) and 13 or 18
  local desc_w = math.max(1, rest.width - pad_x - key_w)
  local y = start_y
  for idx = scr, #HELP_ITEMS do
    if y > rest.height then break end
    local it = HELP_ITEMS[idx]
    local k_txt = fit_text(it[1], key_w - 1)
    rest:print(pad_x, y, p.help_key(rex.text.pad(k_txt, key_w)), p.help_bg(fit_text(it[2], desc_w)))
    y = y + 1
  end
end

local function draw_footer(self, foot, p)
  local err = self.cache.error_msg or (self.cache.active_diff and self.cache.active_diff.error) or nil
  if err then
    foot:fill(p.foot_err)
    foot:print(1, 1, p.foot_err(rex.text.truncate(" " .. err, foot.width)))
    return
  end
  if self.cache.status_msg then
    foot:fill(p.foot_msg)
    foot:print(1, 1, p.foot_msg(rex.text.truncate(" " .. self.cache.status_msg, foot.width)))
    return
  end
  foot:fill(p.foot)
  local w = foot.width
  local items
  if self.cache.filter_mode then
    items = {
      { key = "type", label = "filter" },
      { key = "↑/↓", label = "move" },
      { key = "↵", label = "open" },
      { key = "Esc", label = "clear" },
    }
  else
    local side_ok = sidebar_visible(self)
    if self.state.focus == "files" and side_ok then
      if w < 64 then
        items = {
          { key = "Tab", label = "diff" },
          { key = "/", label = "filter" },
          { key = "b", label = "hide" },
          { key = "?", label = "help" },
          { key = "q", label = "close" },
        }
      elseif w < 90 then
        items = {
          { key = "Tab", label = "diff" },
          { key = "j/k", label = "sel" },
          { key = "↵", label = "open" },
          { key = "/", label = "filter" },
          { key = "v", label = "mode" },
          { key = "?", label = "help" },
          { key = "q", label = "close" },
        }
      elseif w < 114 then
        items = {
          { key = "Tab", label = "diff" },
          { key = "j/k", label = "sel" },
          { key = "↵", label = "open" },
          { key = "/", label = "filter" },
          { key = "m", label = "scope" },
          { key = "v", label = "layout" },
          { key = "r", label = "refresh" },
          { key = "?", label = "help" },
          { key = "q", label = "close" },
        }
      else
        items = {
          { key = "Tab", label = "diff" },
          { key = "j/k", label = "select" },
          { key = "↵", label = "open/fold" },
          { key = "/", label = "filter" },
          { key = "m", label = "scope" },
          { key = "t", label = "tree" },
          { key = "b", label = "sidebar" },
          { key = "v", label = "layout" },
          { key = "r", label = "refresh" },
          { key = "?", label = "help" },
          { key = "q", label = "close" },
        }
      end
    else
      local nav_key = side_ok and "Tab" or (file_list_fits(self) and "b" or "n/p")
      local jump_lbl = self.cache.sbs and "change" or "hunk"
      local jump_short = self.cache.sbs and "chg" or "hunk"
      if w < 64 then
        items = {
          { key = nav_key, label = "files" },
          { key = "]/[", label = jump_short },
          { key = "v", label = "mode" },
          { key = "?", label = "help" },
          { key = "q", label = "close" },
        }
      elseif w < 90 then
        items = {
          { key = nav_key, label = "files" },
          { key = "j/k", label = "scroll" },
          { key = "]/[", label = jump_short },
          { key = "n/p", label = "file" },
          { key = "v", label = "mode" },
          { key = "?", label = "help" },
          { key = "q", label = "close" },
        }
      elseif w < 114 then
        items = {
          { key = nav_key, label = "files" },
          { key = "j/k", label = "scroll" },
          { key = "]/[", label = jump_short },
          { key = "n/p", label = "file" },
          { key = "z", label = "folds" },
          { key = "v", label = "layout" },
          { key = "r", label = "refresh" },
          { key = "?", label = "help" },
          { key = "q", label = "close" },
        }
      else
        items = {
          { key = nav_key, label = "files" },
          { key = "j/k", label = "scroll" },
          { key = "]/[", label = jump_lbl },
          { key = "n/p", label = "file" },
          { key = "↵", label = "fold" },
          { key = "z", label = "folds" },
          { key = "h/l", label = "pan" },
          { key = "v", label = "layout" },
          { key = "c", label = "theme" },
          { key = "r", label = "refresh" },
          { key = "?", label = "help" },
          { key = "q", label = "close" },
        }
      end
    end
  end
  local gap_str = (w < 44) and " " or "  "
  local gap_w = #gap_str
  local spans = { p.foot(" ") }
  local used = 1
  for i, it in ipairs(items) do
    local seg_w = text_width(it.key) + 1 + text_width(it.label) + (i > 1 and gap_w or 0)
    if used + seg_w > w then break end
    if i > 1 then spans[#spans + 1] = p.foot(gap_str) end
    spans[#spans + 1] = p.foot_key(it.key)
    spans[#spans + 1] = p.foot(" " .. it.label)
    used = used + seg_w
  end
  foot:print(1, 1, unpack(spans))
end

--------------------------------------------------------------------------------
-- Keyboard & Mouse Input Handling
--------------------------------------------------------------------------------
local function handle_filter_key(self, ev)
  local k = ev.key or ""
  local ch = ev.text or ""
  if k == "esc" then
    self.cache.filter_mode = false
    self.cache.filter_query = ""
    rebuild_tree(self, self.state.selected_key)
    return true
  end
  if k == "enter" then
    self.cache.filter_mode = false
    local r = current_tree_row(self)
    if r and r.kind == "file" then
      self.cache.hscroll = 0
      load_entry_diff(self, r.entry, false, false)
      self.state.focus = "diff"
    elseif r and (r.kind == "group" or r.kind == "dir") then
      toggle_tree_row(self, r)
    end
    return true
  end
  if k == "backspace" then
    local q = self.cache.filter_query or ""
    if #q > 0 then
      local prev_key = self.state.selected_key
      self.cache.filter_query = drop_last_utf8(q)
      rebuild_tree(self, self.state.selected_key)
      local r = current_tree_row(self)
      if r and r.kind == "file" and r.entry and r.entry.key ~= prev_key then
        schedule_entry_diff(self, r.entry)
      end
    end
    return true
  end
  if k == "down" or k == "up" then
    preview_row(self, self.cache.file_sel + (k == "down" and 1 or -1))
    return true
  end
  if ch ~= "" and not ev.ctrl and not ev.alt and ch:byte(1) >= 0x20 and ch ~= "\x7f" then
    self.cache.filter_query = (self.cache.filter_query or "") .. ch
    rebuild_tree(self, self.state.selected_key)
    local r = current_tree_row(self)
    if r and r.kind == "file" then
      schedule_entry_diff(self, r.entry)
    end
    return true
  end
  return false
end

local function handle_key(self, ev)
  local k = ev.key or ""
  local has_mod = (ev.ctrl == true) or (ev.alt == true) or (ev.super == true)
  local ch = (not has_mod and ev.text and #ev.text > 0) and ev.text or k

  if self.cache.help then
    if (not has_mod and ch == "?") or k == "esc" or (not has_mod and ch == "q") then
      self.cache.help = false
      self.cache.help_scroll = 1
      return true
    end
    local max_scr = self.cache.help_max_scroll or 1
    if k == "down" or (not has_mod and ch == "j") then
      self.cache.help_scroll = math.min(max_scr, (self.cache.help_scroll or 1) + 1)
      return true
    elseif k == "up" or (not has_mod and ch == "k") then
      self.cache.help_scroll = math.max(1, (self.cache.help_scroll or 1) - 1)
      return true
    end
    return true
  end

  if self.cache.filter_mode then
    return handle_filter_key(self, ev)
  end

  if has_mod then
    return false
  end

  if ch == "?" then
    self.cache.help = true
    self.cache.help_scroll = 1
    return true
  end
  if k == "esc" then
    if (self.cache.filter_query or "") ~= "" then
      self.cache.filter_query = ""
      rebuild_tree(self, self.state.selected_key)
      return true
    end
    self.cache.status_msg = nil
    return true
  end
  if ch == "q" then
    cancel_pending_load(self)
    self:close()
    return true
  end
  if ch == "/" then
    if not file_list_fits(self) then return false end
    self.state.show_sidebar = true
    if auto_collapsed_band(self) then self.cache.sidebar_band_override = true end
    self.state.focus = "files"
    self.cache.filter_mode = true
    return true
  end
  if k == "tab" then
    local side_ok = sidebar_visible(self)
    if side_ok then
      if self.state.focus == "files" then
        flush_pending_load(self)
        self.state.focus = "diff"
      else
        self.state.focus = "files"
      end
    else
      flush_pending_load(self)
      self.state.focus = "diff"
    end
    return true
  end
  if ch == "r" then
    refresh_repo(self)
    if not self.cache.error_msg then
      self.cache.status_msg = "Refreshed"
    end
    return true
  end
  if ch == "m" then
    self.state.scope = (self.state.scope == "combined") and "grouped" or "combined"
    self.cache.collapsed_groups = {}
    self.cache.expanded_folds = {}
    refresh_repo(self)
    if not self.cache.error_msg then
      self.cache.status_msg = self.state.scope == "combined" and "Combined mode (HEAD vs Working Tree)" or "Grouped mode"
    end
    return true
  end
  if ch == "t" then
    local cur_row = current_tree_row(self)
    local prefer_key = cur_row and cur_row.key or nil
    self.state.flat = not self.state.flat
    rebuild_tree(self, prefer_key)
    local after_row = current_tree_row(self)
    if after_row and after_row.kind == "file" and after_row.entry and after_row.entry.key ~= self.state.selected_key then
      load_entry_diff(self, after_row.entry, false, false)
    end
    self.cache.status_msg = self.state.flat and "Flat file list" or "Tree file list"
    return true
  end
  if ch == "b" then
    if auto_collapsed_band(self) and self.state.show_sidebar ~= false then
      local now_visible = sidebar_visible(self)
      self.cache.sidebar_band_override = not now_visible
      if now_visible then
        self.state.focus = "diff"
        self.cache.filter_mode = false
      end
    else
      self.state.show_sidebar = not self.state.show_sidebar
      self.cache.sidebar_band_override = nil
      if not self.state.show_sidebar then
        self.state.focus = "diff"
        self.cache.filter_mode = false
      end
    end
    return true
  end
  if ch == "c" then
    local nxt = theme.cycle_scheme(self.state.scheme)
    self.state.scheme = nxt
    self.cache.status_msg = "Theme: " .. nxt
    return true
  end
  if ch == "v" then
    local pref = self.state.layout_pref or "auto"
    if pref == "auto" then pref = "sbs"
    elseif pref == "sbs" then pref = "unified"
    else pref = "auto" end
    self.state.layout_pref = pref
    local rw = self.cache.last_right_w or 100
    rebuild_view(self, effective_layout(self, rw), true)
    ensure_cursor_visible(self)
    self.cache.status_msg = "Layout: " .. pref .. " (" .. effective_layout(self, rw) .. ")"
    return true
  end
  if ch == "]" then
    jump_hunk(self, 1)
    return true
  end
  if ch == "[" then
    jump_hunk(self, -1)
    return true
  end
  if ch == "n" or ch == "}" then
    step_file(self, 1)
    return true
  end
  if ch == "p" or ch == "{" then
    step_file(self, -1)
    return true
  end
  if ch == "z" or ch == "f" then
    toggle_all_folds(self)
    return true
  end
  if ch == "0" then
    self.cache.hscroll = 0
    return true
  end
  if ch == "H" then
    self.cache.hscroll = math.max(0, (self.cache.hscroll or 0) - HSCROLL_FAST)
    return true
  end
  if ch == "L" then
    self.cache.hscroll = (self.cache.hscroll or 0) + HSCROLL_FAST
    return true
  end

  local side_ok = sidebar_visible(self)
  if self.state.focus == "files" and not side_ok then
    self.state.focus = "diff"
  end

  if self.state.focus == "files" and side_ok then
    local rows = self.cache.tree_rows or {}
    if k == "down" or ch == "j" then
      preview_row(self, self.cache.file_sel + 1)
      return true
    elseif k == "up" or ch == "k" then
      preview_row(self, self.cache.file_sel - 1)
      return true
    elseif ch == "g" or ch == "G" then
      preview_row(self, ch == "g" and 1 or #rows)
      return true
    elseif k == "enter" or k == "space" then
      local r = current_tree_row(self)
      if not r then return true end
      if r.kind == "group" or r.kind == "dir" then
        toggle_tree_row(self, r)
      elseif r.kind == "file" then
        self.cache.hscroll = 0
        load_entry_diff(self, r.entry, false, false)
        self.state.focus = "diff"
      end
      return true
    elseif k == "right" or ch == "l" then
      local r = current_tree_row(self)
      if r and (r.kind == "group" or r.kind == "dir") then
        toggle_tree_row(self, r, false)
      elseif r and r.kind == "file" then
        flush_pending_load(self)
        self.state.focus = "diff"
      end
      return true
    elseif k == "left" or ch == "h" then
      local r = current_tree_row(self)
      if r and (r.kind == "group" or r.kind == "dir") then
        toggle_tree_row(self, r, true)
      end
      return true
    end
  else
    local total = #(self.cache.view_rows or {})
    local page = math.max(1, math.floor((self.cache.last_diff_h or 10) / 2))
    if k == "down" or ch == "j" then
      if total > 0 then
        self.cache.diff_cursor = math.min(total, (self.cache.diff_cursor or 1) + 1)
        ensure_cursor_visible(self)
      end
      return true
    elseif k == "up" or ch == "k" then
      if total > 0 then
        self.cache.diff_cursor = math.max(1, (self.cache.diff_cursor or 1) - 1)
        ensure_cursor_visible(self)
      end
      return true
    elseif k == "pagedown" or ch == "d" then
      if total > 0 then
        self.cache.diff_cursor = math.min(total, (self.cache.diff_cursor or 1) + page)
        ensure_cursor_visible(self)
      end
      return true
    elseif k == "pageup" or ch == "u" then
      if total > 0 then
        self.cache.diff_cursor = math.max(1, (self.cache.diff_cursor or 1) - page)
        ensure_cursor_visible(self)
      end
      return true
    elseif ch == "g" then
      self.cache.diff_cursor = 1
      self.cache.diff_scroll = 1
      return true
    elseif ch == "G" then
      if total > 0 then
        self.cache.diff_cursor = total
        ensure_cursor_visible(self)
      end
      return true
    elseif k == "enter" or k == "space" then
      toggle_fold_at_cursor(self)
      return true
    elseif k == "left" or ch == "h" then
      self.cache.hscroll = math.max(0, (self.cache.hscroll or 0) - HSCROLL_STEP)
      return true
    elseif k == "right" or ch == "l" then
      self.cache.hscroll = (self.cache.hscroll or 0) + HSCROLL_STEP
      return true
    end
  end
  return false
end

local function handle_mouse(self, ev)
  if type(ev) ~= "table" then return false end
  local kind, x, y = ev.kind, tonumber(ev.x), tonumber(ev.y)
  if self.cache.help then
    if kind == "wheel" then
      local dy = tonumber(ev.dy)
      if dy and dy ~= 0 then
        local max_scr = self.cache.help_max_scroll or 1
        self.cache.help_scroll = math.max(1, math.min(max_scr, (self.cache.help_scroll or 1) + (dy > 0 and 2 or -2)))
        return true
      end
    elseif kind == "press" and ev.button == "left" then
      self.cache.help = false
      self.cache.help_scroll = 1
      return true
    end
    return false
  end
  if not x or not y then return false end
  local hit = self.cache.hit
  if not hit then return false end

  local in_side = hit.side_w and hit.side_w > 0
    and x >= 1 and x <= hit.side_w
    and y >= (hit.side_row0 or 2) and y <= (hit.side_row0 or 2) + (hit.side_h or 0) - 1

  local in_rail = hit.rail_w and hit.rail_w > 0
    and x == hit.rail_x
    and y >= (hit.diff_row0 or 3) and y <= (hit.diff_row0 or 3) + (hit.rail_h or 0) - 1

  local in_diff = hit.diff_w and hit.diff_w > 0
    and x >= (hit.diff_x_base or 0) + 1 and x <= (hit.diff_x_base or 0) + hit.diff_w
    and y >= (hit.diff_row0 or 3) and y <= (hit.diff_row0 or 3) + (hit.diff_h or 0) - 1

  if kind == "move" and hit.stacked and in_side and not self.cache.filter_mode and ev.button ~= "right" and ev.button ~= "middle" then
    local idx = self.cache.file_scroll + y - hit.side_row0
    local row = self.cache.tree_rows[idx]
    if not row or row.kind ~= "file" or idx == self.cache.file_sel then return false end
    preview_row(self, idx)
    return true
  end

  if kind == "wheel" then
    local dy = tonumber(ev.dy)
    if not dy or dy == 0 then return false end
    local delta = (dy > 0) and WHEEL_SCROLL_LINES or -WHEEL_SCROLL_LINES
    if in_side then
      local rows = self.cache.tree_rows or {}
      local max_scr = math.max(1, #rows - (hit.side_h or 1) + 1)
      local old_scroll = self.cache.file_scroll
      self.cache.file_scroll = math.max(1, math.min(max_scr, old_scroll + delta))
      if hit.stacked and self.cache.file_scroll ~= old_scroll then
        preview_row(self, self.cache.file_scroll + y - hit.side_row0)
      end
      return true
    elseif in_diff or in_rail then
      local total = #(self.cache.view_rows or {})
      if total == 0 then return false end
      local h = math.max(1, hit.diff_h or self.cache.last_diff_h or 10)
      local max_scr = math.max(1, total - h + 1)
      self.cache.diff_scroll = math.max(1, math.min(max_scr, (self.cache.diff_scroll or 1) + delta))
      local cur = self.cache.diff_cursor or 1
      if cur < self.cache.diff_scroll then self.cache.diff_cursor = self.cache.diff_scroll
      elseif cur >= self.cache.diff_scroll + h then self.cache.diff_cursor = self.cache.diff_scroll + h - 1 end
      return true
    end
    return false
  end

  if kind == "press" and ev.button == "left" then
    if in_side then
      local idx = (self.cache.file_scroll or 1) + (y - (hit.side_row0 or 2))
      local rows = self.cache.tree_rows or {}
      local r = rows[idx]
      if not r then return false end
      self.cache.file_sel = idx
      ensure_file_visible(self, hit.side_h)
      self.state.focus = "files"
      self.cache.filter_mode = false
      if r.kind == "group" or r.kind == "dir" then
        toggle_tree_row(self, r)
      elseif r.kind == "file" then
        self.cache.hscroll = 0
        load_entry_diff(self, r.entry, false, false)
      end
      return true
    elseif in_rail then
      local total = #(self.cache.view_rows or {})
      local rh = math.max(1, hit.rail_h or 1)
      if total == 0 then return false end
      local rel = math.max(0, math.min(rh - 1, y - (hit.diff_row0 or 3)))
      local target = (total <= rh)
        and math.max(1, math.min(total, rel + 1))
        or math.max(1, math.min(total, math.floor(rel * total / rh) + 1))
      self.cache.diff_cursor = target
      local h = math.max(1, hit.diff_h or self.cache.last_diff_h or 10)
      local max_scr = math.max(1, total - h + 1)
      self.cache.diff_scroll = math.max(1, math.min(max_scr, target - math.floor(h / 2)))
      self.state.focus = "diff"
      self.cache.filter_mode = false
      return true
    elseif in_diff then
      local rows = self.cache.view_rows or {}
      local ry = y - (hit.diff_row0 or 3) + 1
      local target = (self.cache.diff_scroll or 1) + ry - 1
      if target and rows[target] then
        self.cache.diff_cursor = target
        self.state.focus = "diff"
        self.cache.filter_mode = false
        if rows[target].kind == "fold" then
          toggle_fold_at_cursor(self)
        end
        return true
      end
    end
  end
  return false
end

--------------------------------------------------------------------------------
-- Public Block Info Contract (32 exact keys)
--------------------------------------------------------------------------------
local function build_info(self)
  local data = self.cache.repo_data
  local entry = current_entry(self)
  local diff_data = self.cache.active_diff
  local hi, hc = current_hunk_index(self)
  local expanded_count = 0
  if entry and self.cache.expanded_folds[entry.key] then
    for _, v in pairs(self.cache.expanded_folds[entry.key]) do
      if v then expanded_count = expanded_count + 1 end
    end
  end
  local list_trunc = data and data.truncated == true or false
  local diff_trunc = diff_data and diff_data.truncated == true or false
  local rw = self.cache.last_right_w or 0
  return {
    repo = self.state.repo,
    branch = data and data.branch or nil,
    unborn = data and data.unborn == true or false,
    scope = self.state.scope,
    scheme = theme.normalize_scheme(self.state.scheme),
    flat = self.state.flat == true,
    show_sidebar = self.state.show_sidebar ~= false,
    layout_pref = self.state.layout_pref or "auto",
    effective_layout = effective_layout(self, rw),
    focus = self.state.focus,
    selected_key = self.state.selected_key,
    selected_path = entry and entry.path or nil,
    group_count = data and #(data.groups or {}) or 0,
    file_count = data and #(data.entries or {}) or 0,
    tree_row_count = #(self.cache.tree_rows or {}),
    view_row_count = #(self.cache.view_rows or {}),
    hunk_count = hc,
    current_hunk = hi,
    diff_cursor = self.cache.diff_cursor or 1,
    diff_scroll = self.cache.diff_scroll or 1,
    hscroll = self.cache.hscroll or 0,
    expanded_fold_count = expanded_count,
    refresh_count = self.cache.refresh_count or 0,
    last_width = self.cache.last_width or 0,
    last_height = self.cache.last_height or 0,
    last_right_w = rw,
    binary = diff_data and diff_data.binary == true or false,
    list_truncated = list_trunc,
    diff_truncated = diff_trunc,
    truncated = list_trunc or diff_trunc,
    notice = diff_data and diff_data.notice or nil,
    error = self.cache.error_msg or (diff_data and diff_data.error) or nil,
  }
end

rex.block_type{
  name = "com.rexue.diff.view",
  title = "Rexue Diff",
  description = "Read-only side-by-side and unified Git diff viewer.",
  options = {
    type = "object",
    properties = {
      repo = { type = "string" },
      scope = { type = "string", enum = { "grouped", "combined" } },
    },
  },
  create = function(self)
    local opts = self.options or {}
    if not self.state.repo and opts.repo then
      self.state.repo = opts.repo
    end
    if not self.state.scope then
      self.state.scope = (opts.scope == "combined") and "combined" or "grouped"
    end
    if self.state.flat == nil then self.state.flat = false end
    if self.state.show_sidebar == nil then self.state.show_sidebar = true end
    if not self.state.layout_pref then self.state.layout_pref = "auto" end
    if not self.state.scheme then self.state.scheme = theme.DEFAULT_SCHEME end
    if not self.state.focus then self.state.focus = "files" end
    self.cache.collapsed_groups = {}
    self.cache.expanded_folds = {}
    self.cache.diff_cache = {}
    self.cache.tree_rows_all = {}
    self.cache.tree_rows = {}
    self.cache.view_rows = {}
    self.cache.view_hunks = {}
    self.cache.side_row_cache = {}
    self.cache.paint_cache = {}
    self.cache.paint_cache_count = 0
    self.cache.filter_mode = false
    self.cache.filter_query = ""
    self.cache.file_sel = 1
    self.cache.file_scroll = 1
    self.cache.diff_cursor = 1
    self.cache.diff_scroll = 1
    self.cache.hscroll = 0
    self.cache.tree_ver = 0
    self.cache.view_ver = 0
    self.cache.refresh_count = 0
    refresh_repo(self)
    schedule_refresh(self)
  end,
  close = function(self)
    local timer = self.cache.refresh_timer
    self.cache.refresh_timer = nil
    if timer then timer:stop() end
    cancel_pending_load(self)
  end,
  methods = {
    refresh = {
      description = "Reload Git status and the active file diff (read-only).",
      run = function(self)
        refresh_repo(self)
        self:redraw()
        return build_info(self)
      end,
    },
    set_scheme = {
      description = "Switch Diff color scheme between auto, dark, light, and ansi.",
      args = { scheme = "string" },
      run = function(self, args)
        local mode = theme.normalize_scheme(args and args.scheme)
        self.state.scheme = mode
        self:redraw()
        return { scheme = mode }
      end,
    },
    info = {
      description = "Return read-only state snapshot of the diff viewer.",
      run = function(self)
        return build_info(self)
      end,
    },
  },
  key = function(self, ev)
    if not self.cache.filter_mode then
      if ev.key ~= "r" and ev.text ~= "m" and ev.text ~= "t" and ev.text ~= "v" and ev.text ~= "c" then
        self.cache.status_msg = nil
      end
    end
    return handle_key(self, ev)
  end,
  on = {
    mouse = handle_mouse,
  },
  draw = function(self, frame)
    local p = get_palette(self)
    frame:fill(p.ctx)
    local fw, fh = frame.width, frame.height
    self.cache.last_width = fw
    self.cache.last_height = fh
    if not auto_collapsed_band(self) then
      self.cache.sidebar_band_override = nil
    end
    local show_side = sidebar_visible(self)
    local stacked = show_side and narrow_frame(self)
    if not show_side and self.state.focus == "files" then
      self.state.focus = "diff"
      self.cache.filter_mode = false
    end
    local sw = show_side and not stacked and sidebar_width(fw) or 0
    local right_w = sw > 0 and fw - sw - 1 or fw
    self.cache.last_right_w = right_w

    local layout = effective_layout(self, right_w)
    if self.cache.active_diff and self.cache.view_mode_built ~= layout then
      rebuild_view(self, layout, true)
    end

    -- Steady 3-row chrome: 1-row top header + 1-row diff subheader + 1-row footer.
    local hdr, body = frame:cut_top(1)
    local foot
    body, foot = body:cut_bottom(1)
    draw_header(self, hdr, p, layout, stacked)
    draw_footer(self, foot, p)

    if self.cache.help then
      self.cache.hit = nil
      draw_help(self, body, p)
      return
    end

    local hit = { stacked = stacked, diff_x_base = fw - right_w, diff_row0 = 3 }
    local right_pane = body
    if stacked then
      local files
      files, right_pane = body:cut_top(stacked_list_height(self, body.height))
      hit.diff_row0 = hit.diff_row0 + files.height
      draw_file_list(self, files, p, hit)
    elseif show_side then
      local left_pane, sep_and_right = body:cut_left(sw)
      local sep_pane
      sep_pane, right_pane = sep_and_right:cut_left(1)
      draw_file_list(self, left_pane, p, hit)
      local is_files_focus = self.state.focus == "files"
      local sep_top_st = is_files_focus and p.border_sub_active or p.border_sub
      local border_st = is_files_focus and p.border_active or p.border
      sep_pane:fill(border_st)
      for y = 1, sep_pane.height do
        sep_pane:print(1, y, (y == 1 and sep_top_st or border_st)("│"))
      end
    end

    local sub_hdr
    sub_hdr, right_pane = right_pane:cut_top(1)
    local show_rail = right_w >= MIN_MINIMAP_RIGHT_W
    local rail_reserved = 0
    if show_rail and self.cache.active_diff and #(self.cache.view_rows or {}) > 0
      and not (#(self.cache.view_rows or {}) == 1 and self.cache.view_rows[1].kind == "notice")
      and right_pane.height >= 3 and right_pane.width >= 8 then
      rail_reserved = 1
    end
    draw_diff_subheader(self, sub_hdr, p, layout, rail_reserved)
    draw_diff_body(self, right_pane, p, layout, hit, show_rail)
    self.cache.hit = hit
  end,
}
