-- Rexue Diff: read-only Winc-style diff viewer block plugin for Rex (luablock / luatui).
-- Strictly read-only: never stages, unstages, discards, or edits repository files.

local plugin_dir = rex.fs.script_dir()
local git_mod = dofile(plugin_dir .. "/rexue_diff_git.lua")
local sbs = dofile(plugin_dir .. "/rexue_diff_sbs.lua")
local syntax = dofile(plugin_dir .. "/rexue_diff_syntax.lua")
-- rex.exec is a callable table in Rex's luablock VM, and rex.time_left() returns seconds.
git_mod.configure{
  exec = function(argv, opts) return rex.exec(argv, opts) end,
  fs = rex.fs,
  time_left = function()
    local sec = rex.time_left()
    if type(sec) == "number" then return sec * 1000 end
    return nil
  end,
}

local AUTO_SBS_MIN_RIGHT_W = 100
local HSCROLL_STEP = 4
local HSCROLL_FAST = 16
local MAX_FILES = (git_mod.constants and git_mod.constants.MAX_STATUS_ENTRIES) or 2000

local function basename(path)
  return (path and path:match("([^/]+)/?$")) or path or ""
end

local DARK_BG, LIGHT_BG = "#151a21", "#fafafc"

-- Build these styles once. The syntax foreground survives both the row tint
-- and the stronger background on the words that changed.
local function code_palette(dark)
  local S = rex.tui.style
  local colors = dark and {
    plain = "#e1e6ee", keyword = "#ff938b", constant = "#8ad9fa", type = "#8ad9fa",
    func = "#90baff", number = "#d7b5ff", string = "#a8dfa0", comment = "#a5b3c4",
    number_fg = "#96a4b6", rule = "#303846", focus = "#82baff",
    ctx = DARK_BG, change = "#213651", add = "#163930", del = "#48282e",
    word = "#375a84", edge = { change = "#84afff", add = "#68cfad", del = "#ff8c88" },
  } or {
    plain = "#252932", keyword = "#bf3028", constant = "#046b93", type = "#046b93",
    func = "#1056cf", number = "#6034ac", string = "#1b7024", comment = "#666f80",
    number_fg = "#8993a4", rule = "#e8ebf0", focus = "#2364d9",
    ctx = LIGHT_BG, change = "#d9e4f7", add = "#d8e9e4", del = "#f9dfdf",
    word = "#b9ceee", edge = { change = "#497ace", add = "#22876b", del = "#cc413b" },
  }
  local function tokens(bg)
    local result = {}
    for _, role in ipairs({"plain", "keyword", "constant", "type", "func", "number", "string", "comment"}) do
      result[role] = S{ fg = colors[role], bg = bg, italic = role == "comment" }
    end
    return result
  end
  local p = {}
  local word = tokens(colors.word)
  for _, kind in ipairs({"ctx", "change", "add", "del"}) do
    local bg, fg = colors[kind], colors.edge[kind]
    local base = tokens(bg)
    local line = {
      text = base.plain,
      style = function(role, hl) return hl and word[role] or base[role] end,
      number = S{ fg = colors.number_fg, bg = bg },
      cursor = S{ fg = colors.focus, bg = bg, bold = true },
      rule = S{ fg = kind == "ctx" and colors.rule or bg, bg = bg },
      edge = S{ fg = fg or colors.rule, bg = bg },
    }
    if fg then
      line.stat = S{ fg = fg, bg = colors.ctx }
      line.shades, line.cells = {}, {}
      -- Nine coverage levels for the antialiased edges of a connector.
      for i = 0, 8 do
        local rgb = "#"
        for j = 2, 6, 2 do
          local a = tonumber(colors.ctx:sub(j, j+1), 16)
          local b = tonumber(bg:sub(j, j+1), 16)
          local c = tonumber(fg:sub(j, j+1), 16)
          local tint = b + (c - b) * 0.18
          rgb = rgb .. string.format("%02x", math.floor(a + (tint - a) * i / 8 + 0.5))
        end
        line.shades[i] = rgb
      end
      line.symbol = S{ fg = fg, bg = line.shades[8], bold = true }
    end
    p[kind] = line
  end
  return p
end

local function make_palettes()
  -- A pane can use a different palette from the surrounding terminal.
  local background = DARK_BG
  local function S(opts)
    opts.bg = opts.bg or background
    return rex.tui.style(opts)
  end
  local dark = {
    hdr = S{ fg = "#e6edf3", bg = "#1f242c", bold = true },
    hdr_dim = S{ fg = "#8b949e", bg = "#1f242c" },
    hdr_accent = S{ fg = "#79c0ff", bg = "#1f242c", bold = true },
    hdr_chip = S{ fg = "#d2a8ff", bg = "#2a313c", bold = true },
    sub = S{ fg = "#8b949e", bg = "#161b22" },
    sub_hi = S{ fg = "#c9d1d9", bg = "#161b22", bold = true },
    foot = S{ fg = "#8b949e", bg = "#161b22" },
    foot_err = S{ fg = "#ff7b72", bg = "#2d1618", bold = true },
    foot_msg = S{ fg = "#79c0ff", bg = "#161b22" },
    border = S{ fg = "#30363d" },
    border_active = S{ fg = "#58a6ff", bold = true },
    gutter = S{ fg = "#6e7681" },
    gutter_add = S{ fg = "#56d364", bg = "#122618" },
    gutter_del = S{ fg = "#f85149", bg = "#2c1416" },
    cursor_mark = S{ fg = "#58a6ff", bold = true },
    ctx = S{ fg = "#c9d1d9" },
    add = S{ fg = "#c9f5d3", bg = "#122618" },
    add_hl = S{ fg = "#ffffff", bg = "#236432", bold = true },
    add_sign = S{ fg = "#3fb950", bg = "#122618", bold = true },
    del = S{ fg = "#ffd6d8", bg = "#2c1416" },
    del_hl = S{ fg = "#ffffff", bg = "#78262b", bold = true },
    del_sign = S{ fg = "#f85149", bg = "#2c1416", bold = true },
    code = code_palette(true),
    fold = S{ fg = "#8b949e", bg = "#1b222c" },
    fold_focus = S{ fg = "#e6edf3", bg = "#263344", bold = true },
    notice = S{ fg = "#d29922", bg = "#251f11" },
    sec_hdr = S{ fg = "#c9d1d9", bold = true },
    dir = S{ fg = "#79c0ff" },
    file = S{ fg = "#e6edf3" },
    stat_add = S{ fg = "#3fb950" },
    stat_del = S{ fg = "#f85149" },
    stat_dim = S{ fg = "#8b949e" },
    badge = {
      M = S{ fg = "#e3b341", bold = true },
      A = S{ fg = "#3fb950", bold = true },
      D = S{ fg = "#f85149", bold = true },
      R = S{ fg = "#d2a8ff", bold = true },
      C = S{ fg = "#d2a8ff", bold = true },
      U = S{ fg = "#ff7b72", bold = true },
      ["??"] = S{ fg = "#58a6ff", bold = true },
    },
    help_bg = S{ fg = "#e6edf3", bg = "#1b222c" },
    help_key = S{ fg = "#79c0ff", bg = "#1b222c", bold = true },
    help_title = S{ fg = "#ffffff", bg = "#253142", bold = true },
  }
  background = LIGHT_BG
  local light = {
    hdr = S{ fg = "#1f2328", bg = "#eaeef2", bold = true },
    hdr_dim = S{ fg = "#57606a", bg = "#eaeef2" },
    hdr_accent = S{ fg = "#0969da", bg = "#eaeef2", bold = true },
    hdr_chip = S{ fg = "#8250df", bg = "#dfe6ee", bold = true },
    sub = S{ fg = "#57606a", bg = "#f6f8fa" },
    sub_hi = S{ fg = "#1f2328", bg = "#f6f8fa", bold = true },
    foot = S{ fg = "#57606a", bg = "#f6f8fa" },
    foot_err = S{ fg = "#cf222e", bg = "#ffebe9", bold = true },
    foot_msg = S{ fg = "#0969da", bg = "#f6f8fa" },
    border = S{ fg = "#d0d7de" },
    border_active = S{ fg = "#0969da", bold = true },
    gutter = S{ fg = "#6e7781" },
    gutter_add = S{ fg = "#1a7f37", bg = "#e6ffec" },
    gutter_del = S{ fg = "#cf222e", bg = "#ffebe9" },
    cursor_mark = S{ fg = "#0969da", bold = true },
    ctx = S{ fg = "#1f2328" },
    add = S{ fg = "#113c1d", bg = "#e6ffec" },
    add_hl = S{ fg = "#0a2912", bg = "#abf2bc", bold = true },
    add_sign = S{ fg = "#1a7f37", bg = "#e6ffec", bold = true },
    del = S{ fg = "#5b1218", bg = "#ffebe9" },
    del_hl = S{ fg = "#3c090d", bg = "#ffcecb", bold = true },
    del_sign = S{ fg = "#cf222e", bg = "#ffebe9", bold = true },
    code = code_palette(false),
    fold = S{ fg = "#57606a", bg = "#eef2f6" },
    fold_focus = S{ fg = "#1f2328", bg = "#dbe7f5", bold = true },
    notice = S{ fg = "#9a6700", bg = "#fff8c5" },
    sec_hdr = S{ fg = "#1f2328", bold = true },
    dir = S{ fg = "#0969da" },
    file = S{ fg = "#1f2328" },
    stat_add = S{ fg = "#1a7f37" },
    stat_del = S{ fg = "#cf222e" },
    stat_dim = S{ fg = "#57606a" },
    badge = {
      M = S{ fg = "#9a6700", bold = true },
      A = S{ fg = "#1a7f37", bold = true },
      D = S{ fg = "#cf222e", bold = true },
      R = S{ fg = "#8250df", bold = true },
      C = S{ fg = "#8250df", bold = true },
      U = S{ fg = "#cf222e", bold = true },
      ["??"] = S{ fg = "#0969da", bold = true },
    },
    help_bg = S{ fg = "#1f2328", bg = "#f6f8fa" },
    help_key = S{ fg = "#0969da", bg = "#f6f8fa", bold = true },
    help_title = S{ fg = "#1f2328", bg = "#dfe6ee", bold = true },
  }
  return { dark = dark, light = light }
end

local palettes = make_palettes()

local function get_palette(self, frame)
  -- Some Rex builds omit frame.dark. Let the user choose per pane there too.
  local scheme = self.state.scheme or (frame.dark == false and "light" or "dark")
  if scheme ~= self.cache.scheme then
    self.cache.scheme = scheme
    self.cache.tree_ver = (self.cache.tree_ver or 0) + 1
  end
  return palettes[scheme]
end

local function text_width(s)
  if not s or s == "" then return 0 end
  return rex.text.width(s)
end

-- Render sliced styled spans returned by git_mod.slice_spans / slice_cols.
local function render_sliced_spans(spans, fallback_text, start_col, max_cols, base_style, hl_style)
  if max_cols <= 0 then return {}, 0 end
  local width_fn = rex.text.width
  if spans and #spans > 0 then
    local sliced, used = git_mod.slice_spans(spans, start_col, max_cols, width_fn)
    local out = {}
    for i, sp in ipairs(sliced) do
      local st = sp.hl and hl_style or base_style
      out[i] = st(sp.text or "")
    end
    return out, used or 0
  end
  if not fallback_text or fallback_text == "" then return {}, 0 end
  local txt, used = git_mod.slice_cols(fallback_text, start_col, max_cols, width_fn, rex.text.truncate)
  if txt == "" then return {}, 0 end
  return { base_style(txt) }, used or 0
end

local function fmt_stats_spans(p, add, del, binary)
  if binary then return { p.stat_dim("bin") } end
  local out = {}
  if add and add > 0 then out[#out + 1] = p.stat_add("+" .. tostring(add)) end
  if add and add > 0 and del and del > 0 then out[#out + 1] = p.stat_dim(" ") end
  if del and del > 0 then out[#out + 1] = p.stat_del("-" .. tostring(del)) end
  if #out == 0 then return "" end
  return out
end

local function pad_num(n, width)
  if n == nil or n == "" then return string.rep(" ", width) end
  local s = tostring(n)
  if #s >= width then return s:sub(#s - width + 1) end
  return string.rep(" ", width - #s) .. s
end

local function effective_layout(self, right_w)
  local pref = self.state.layout_pref or "auto"
  if pref == "sbs" or pref == "unified" then return pref end
  return right_w < AUTO_SBS_MIN_RIGHT_W and "unified" or "sbs"
end

local function sidebar_width(frame_w)
  if frame_w >= 160 then return 32 end
  if frame_w >= 90 then return 28 end
  return math.max(20, math.floor(frame_w * 0.34))
end

local function sidebar_visible(self, fw)
  return self.state.show_sidebar ~= false and (fw == 0 or fw >= 52)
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

local function rebuild_tree(self, prefer_key)
  local data = self.cache.repo_data
  if not data then
    self.cache.tree_rows = {}
    self.cache.file_sel = 1
    self.cache.tree_ver = (self.cache.tree_ver or 0) + 1
    return
  end
  local rows = git_mod.build_tree_rows(data.groups or {}, self.cache.collapsed_groups or {}, self.state.flat == true)
  self.cache.tree_rows = rows
  self.cache.tree_ver = (self.cache.tree_ver or 0) + 1
  local target_key = prefer_key or self.state.selected_key
  local matched = nil
  if target_key then
    for i, r in ipairs(rows) do
      if r.key == target_key or (r.entry and r.entry.key == target_key) then
        matched = i
        break
      end
    end
  end
  if matched then
    self.cache.file_sel = matched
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
end

local function rebuild_view(self, layout, preserve_scroll)
  self.cache.sbs = nil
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
  -- Expanded folds may include numbers with more digits than any hunk.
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
    self.cache.diff_cursor = math.max(1, math.min(self.cache.diff_cursor or 1, total))
    self.cache.diff_scroll = math.max(1, math.min(self.cache.diff_scroll or 1, total))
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

local function load_entry_diff(self, entry, force, preserve_scroll)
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
      self.cache.diff_cache[entry.key] = data
    end
  end
  self.cache.active_diff = cached
  local rw = self.cache.last_right_w or 100
  rebuild_view(self, effective_layout(self, rw), preserve_scroll)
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

local function refresh_repo(self, keep_msg)
  local repo = self.state.repo
  if not repo or repo == "" then
    self.cache.error_msg = "Missing repository path"
    return
  end
  if not keep_msg then
    self.cache.error_msg = nil
    self.cache.status_msg = nil
  end
  local prev_key = self.state.selected_key
  local ok, data, load_err = pcall(git_mod.load_repo, repo, self.state.scope or "grouped")
  if not ok then
    self.cache.error_msg = tostring(data)
    self.cache.repo_data = nil
    self.cache.active_entry = nil
    self.cache.active_diff = nil
    rebuild_tree(self)
    rebuild_view(self, self.cache.view_mode_built or "unified", false)
    return
  end
  if not data then
    self.cache.error_msg = tostring(load_err or "Failed to load repository status")
    self.cache.repo_data = nil
    self.cache.active_entry = nil
    self.cache.active_diff = nil
    rebuild_tree(self)
    rebuild_view(self, self.cache.view_mode_built or "unified", false)
    return
  end
  self.cache.repo_data = data
  self.cache.diff_cache = {}
  self.cache.refresh_count = (self.cache.refresh_count or 0) + 1
  rebuild_tree(self, prev_key)
  local row = current_tree_row(self)
  local next_entry = nil
  if row and row.kind == "file" then
    next_entry = row.entry
  elseif data.entries and #data.entries > 0 then
    next_entry = data.entries[1]
  end
  load_entry_diff(self, next_entry, true, prev_key and next_entry and prev_key == next_entry.key)
  update_title(self)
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
      self.cache.hscroll = 0
      load_entry_diff(self, r.entry, false, false)
      return
    end
  end
end

local function current_hunk_index(self)
  local hunks = self.cache.view_hunks or {}
  if #hunks == 0 then return 0, 0 end
  local cur = self.cache.diff_cursor or 1
  local active = 1
  for i, pos in ipairs(hunks) do
    if cur >= pos then active = i end
  end
  return active, #hunks
end

local function current_change(self)
  local blocks = self.cache.sbs.blocks
  local cur = self.cache.diff_cursor or 1
  local index = 1
  for i, block in ipairs(blocks) do
    if block.first > cur then break end
    index = i
  end
  return index, #blocks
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
  local r = rows[self.cache.diff_cursor or 1]
  if not diff_data or not r or not r.fold_id then return false end
  local fold_id = r.fold_id
  local key = diff_data.entry.key
  local folds = self.cache.expanded_folds[key] or {}
  local expanding = not folds[fold_id]
  folds[fold_id] = expanding or nil
  self.cache.expanded_folds[key] = folds
  if git_mod.expand_fold and expanding then
    pcall(git_mod.expand_fold, self.state.repo, diff_data, fold_id)
  end
  local layout = effective_layout(self, self.cache.last_right_w or 100)
  rebuild_view(self, layout, true)
  if not expanding then
    for i, vr in ipairs(self.cache.view_rows or {}) do
      if vr.kind == "fold" and vr.fold_id == fold_id then
        self.cache.diff_cursor = i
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
    for _, fid in ipairs(fold_ids) do
      folds[fid] = true
    end
    if git_mod.expand_all_folds then
      pcall(git_mod.expand_all_folds, self.state.repo, diff_data)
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
  if target then
    self.cache.collapsed_groups[id] = true
  else
    self.cache.collapsed_groups[id] = nil
  end
  rebuild_tree(self, id)
  return true
end

-- The header and body use the same split, including on odd-width frames.
local function split_widths(w)
  local gap = math.min(w, w >= 120 and 8 or w >= 90 and 6 or w >= 40 and 4 or 1)
  local left = math.floor((w - gap) / 2)
  return left, gap, w - left - gap
end

local function draw_sbs_header(self, hdr, p, right_w)
  local data, entry = self.cache.repo_data, current_entry(self)
  local code = p.code
  local main, dim = code.ctx.text, code.ctx.number
  hdr:fill(main)
  if hdr.width > right_w then
    local side
    side, hdr = hdr:cut_left(hdr.width - right_w)
    local label = basename(self.state.repo) .. (data.branch and " (" .. data.branch .. ")" or "")
    side:print(1, 1, p.hdr(rex.text.pad(rex.text.truncate(" " .. label, side.width), side.width)))
  end

  local left_w, gap, right = split_widths(right_w)
  local ll, rl = entry.left_label or "Old", entry.right_label or "New"
  local hash = ll == "HEAD" and data.head and (" · " .. data.head:sub(1, 7)) or ""
  local path = entry.orig_path and (entry.orig_path .. " → " .. entry.path) or entry.path
  local prefix = " " .. ll
  if text_width(prefix .. hash) + 6 > left_w then hash = "" end
  local avail = left_w - text_width(prefix .. hash) - 2
  if avail > 1 and text_width(path) > avail then
    path = "…" .. rex.text.truncate_left(path, avail - 1)
  end
  local name = avail > 0 and "  " .. rex.text.truncate_left(path, avail) or ""
  if left_w > 0 then
    hdr:print(1, 1, main(rex.text.truncate(prefix, left_w)), dim(hash .. name))
  end

  local i, total = current_change(self)
  local count = total > 0 and (i .. " / " .. total .. "  ") or ""
  local stats = self.cache.active_diff.stats or {}
  local add, del = entry.add or stats.add or 0, entry.del or stats.del or 0
  local plus = add > 0 and ("+" .. add .. " ") or ""
  local minus = del > 0 and ("-" .. del .. " ") or ""
  local mode = self.state.layout_pref == "auto" and "auto·sbs" or "sbs"
  local tag = "  " .. mode .. " "
  local warning = data.truncated and ("truncated(" .. MAX_FILES .. "+) ") or ""
  local room = right - text_width(rl) - 2
  local keys = total > 0 and "  [ ]  p n" or ""
  if text_width(count .. plus .. minus .. keys .. tag .. warning) <= room - 6 then
    tag = keys .. tag
  end
  if text_width(count .. plus .. minus .. tag .. warning) > room then count = "" end
  if text_width(plus .. minus .. tag .. warning) > room then plus, minus = "", "" end
  if text_width(tag .. warning) > right then tag = "" end
  local label_room = right - text_width(count .. plus .. minus .. tag .. warning)
  if label_room > 1 then
    local pad = math.min(7, math.max(1, label_room - text_width(rl) - 1))
    hdr:print(left_w + gap + pad + 1, 1, main(rex.text.truncate(rl, label_room - pad)))
  end
  hdr:print_right(1, dim(count), code.add.stat(plus), code.del.stat(minus), dim(tag), p.notice(warning))
end

local function draw_header(self, hdr, p, right_w)
  hdr:fill(p.hdr)
  local w = hdr.width
  local data = self.cache.repo_data
  local repo_name = basename(self.state.repo)
  local branch = data and data.branch or (data and data.unborn and "unborn" or "")
  local entry = current_entry(self)
  local layout = effective_layout(self, right_w)
  local pref = self.state.layout_pref or "auto"
  local layout_tag = pref == "auto" and ("auto·" .. layout) or pref
  local scope_tag = self.state.scope == "combined" and "combined" or "grouped"
  local tree_tag = self.state.flat and "flat" or "tree"
  local hi, hcount = current_hunk_index(self)
  local hunk_tag = hcount > 0 and ("hunk " .. hi .. "/" .. hcount) or ""

  local is_trunc = data and data.truncated == true
  local right_parts = {}
  if is_trunc then right_parts[#right_parts + 1] = "truncated(" .. MAX_FILES .. "+)" end
  right_parts[#right_parts + 1] = scope_tag
  if hunk_tag ~= "" then right_parts[#right_parts + 1] = hunk_tag end
  right_parts[#right_parts + 1] = layout_tag
  right_parts[#right_parts + 1] = tree_tag

  local min_left = (w >= 28) and math.min(18, math.floor(w / 2)) or 0
  local min_items = is_trunc and 1 or 0
  local right_str = #right_parts > 0 and (" " .. table.concat(right_parts, " · ") .. " ") or ""
  while #right_parts > min_items and text_width(right_str) > (w - min_left) do
    table.remove(right_parts)
    right_str = #right_parts > 0 and (" " .. table.concat(right_parts, " · ") .. " ") or ""
  end
  if is_trunc and text_width(right_str) > w then
    right_str = rex.text.truncate(" ⚠" .. MAX_FILES .. "+ ", w)
  end
  local rw = text_width(right_str)

  local left_parts = { repo_name }
  if branch and branch ~= "" then left_parts[#left_parts + 1] = "(" .. branch .. ")" end
  if entry then
    left_parts[#left_parts + 1] = "·"
    left_parts[#left_parts + 1] = entry.path
  end
  local left_str = " " .. table.concat(left_parts, " ")
  local avail = math.max(0, w - rw)
  if avail > 0 then
    if text_width(left_str) > avail then
      left_str = rex.text.truncate(left_str, avail)
    end
    hdr:print(1, 1, p.hdr(left_str))
  end
  if right_str ~= "" and rw <= w then
    hdr:print_right(1, p.hdr_chip(right_str))
  end
end

local function draw_file_list(self, pane, p)
  local data = self.cache.repo_data
  if data and data.truncated and pane.height >= 2 then
    local banner
    banner, pane = pane:cut_top(1)
    banner:fill(p.notice)
    banner:print(1, 1, p.notice(rex.text.truncate(" ⚠ Truncated at " .. MAX_FILES .. " files", banner.width)))
  end
  local rows = self.cache.tree_rows or {}
  if #rows == 0 then
    local msg = self.cache.error_msg and "Error loading status" or "No changes"
    pane:print(2, 2, p.stat_dim(msg))
    self.cache.list_handle = nil
    return
  end
  local items = {}
  for i, r in ipairs(rows) do
    local indent = string.rep("  ", math.max(0, (r.depth or 0)))
    if r.kind == "group" then
      local arrow = r.collapsed and "▸" or "▾"
      items[i] = {
        p.sec_hdr(arrow),
        p.sec_hdr(r.label or r.key or ""),
        fmt_stats_spans(p, r.add, r.del, false),
      }
    elseif r.kind == "dir" then
      local arrow = r.collapsed and "▸" or "▾"
      items[i] = {
        p.dir(arrow),
        p.dir(indent .. (r.label or "")),
        "",
      }
    else
      local badge = r.badge or (r.entry and r.entry.status) or "M"
      local bst = p.badge[badge] or p.stat_dim
      local name_label = r.label or (r.entry and basename(r.entry.path)) or ""
      items[i] = {
        bst(badge),
        p.file(indent .. name_label),
        fmt_stats_spans(p, r.add, r.del, r.entry and r.entry.binary),
      }
    end
  end
  local list_w = pane.width
  local stat_w = math.min(9, math.max(5, math.floor(list_w * 0.3)))
  local focus_tag = (self.state.focus == "files") and "F" or "D"
  local ver = (self.cache.tree_ver or 0)
  local lst = pane:list{
    style = p.ctx,
    selected_style = p.fold_focus,
    columns = {
      { width = 2 },
      { width = "auto" },
      { width = stat_w, align = "right" },
    },
    items = items,
    selected = self.cache.file_sel or 1,
    scroll = self.cache.file_scroll,
    row_version = function(i) return ver .. ":" .. focus_tag .. ":" .. i end,
  }
  self.cache.list_handle = lst
  if lst and lst.scroll then
    self.cache.file_scroll = lst.scroll
  end
end

local function draw_diff_subheader(self, sub, p, layout)
  sub:fill(p.sub)
  local diff_data = self.cache.active_diff
  local entry = current_entry(self)
  local err = self.cache.error_msg or (diff_data and diff_data.error) or nil
  if not entry then
    if err then
      sub:fill(p.foot_err)
      sub:print(1, 1, p.foot_err(rex.text.truncate(" Error: " .. err, math.max(1, sub.width))))
    else
      sub:print(2, 1, p.sub("Working tree is clean"))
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
  if layout == "sbs" then
    local w = sub.width
    local sep = 3
    local half = math.floor((w - sep) / 2)
    local left_txt = rex.text.truncate(" " .. ll, math.max(1, half))
    local right_txt = rex.text.truncate(" " .. rl, math.max(1, w - half - sep))
    sub:print(1, 1, p.sub_hi(left_txt))
    sub:print(1 + half, 1, p.border(" │ "))
    sub:print(1 + half + sep, 1, p.sub_hi(right_txt))
  else
    local path_str = entry.orig_path and (entry.orig_path .. " → " .. entry.path) or entry.path
    local text = " " .. path_str .. "  [" .. ll .. " → " .. rl .. "]"
    sub:print(1, 1, p.sub_hi(rex.text.truncate(text, math.max(1, sub.width))))
  end
end

local function draw_unified_row(line_frame, p, r, gw, is_cur, hscroll)
  local w = line_frame.width
  local kind = r.kind
  if kind == "fold" then
    local st = is_cur and p.fold_focus or p.fold
    line_frame:fill(st)
    local label = r.text or r.label or ("⋯ " .. tostring(r.count or 0) .. " unchanged lines ⋯")
    if is_cur then label = "▸ " .. label else label = "  " .. label end
    local lpad = math.max(1, math.floor((w - text_width(label)) / 2))
    line_frame:print(lpad, 1, st(rex.text.truncate(label, w)))
    return
  end
  if kind == "meta" then
    local st = p.fold
    if r.side == "add" then st = p.gutter_add
    elseif r.side == "del" then st = p.gutter_del end
    line_frame:fill(st)
    local mark = is_cur and p.cursor_mark("▎") or st(" ")
    local blank = string.rep(" ", gw)
    local code_w = math.max(0, w - (1 + gw + 1 + gw + 1))
    line_frame:print(1, 1,
      mark,
      st(blank),
      p.border("│"),
      st(blank),
      st(" "),
      st(rex.text.truncate(r.text or "", code_w))
    )
    return
  end
  if kind == "notice" or kind == "header" then
    local st = kind == "notice" and p.notice or p.sub
    line_frame:fill(st)
    local text = " " .. (r.text or "")
    line_frame:print(1, 1, st(rex.text.truncate(text, w)))
    return
  end

  local row_st, hl_st, sign_st, g_st, sign_ch
  if kind == "add" then
    row_st, hl_st, sign_st, g_st, sign_ch = p.add, p.add_hl, p.add_sign, p.gutter_add, "+"
  elseif kind == "del" then
    row_st, hl_st, sign_st, g_st, sign_ch = p.del, p.del_hl, p.del_sign, p.gutter_del, "-"
  else
    row_st, hl_st, sign_st, g_st, sign_ch = p.ctx, p.ctx, p.gutter, p.gutter, " "
  end

  line_frame:fill(row_st)
  local mark = is_cur and p.cursor_mark("▎") or g_st(" ")
  local old_s = pad_num(r.old_ln, gw)
  local new_s = pad_num(r.new_ln, gw)
  local prefix_w = 1 + gw + 1 + gw + 1 + 2 -- mark + old + │ + new + space + "+ "
  local code_w = math.max(0, w - prefix_w)
  local sliced = render_sliced_spans(r.spans, r.text, hscroll, code_w, row_st, hl_st)
  line_frame:print(1, 1,
    mark,
    g_st(old_s),
    p.border("│"),
    g_st(new_s),
    row_st(" "),
    sign_st(sign_ch .. " "),
    unpack(sliced)
  )
end

local fractions = { "▁", "▂", "▃", "▄", "▅", "▆", "▇" }

-- Approximate two smooth curves with the foreground/background of fractional
-- block characters. Average four samples across a cell to soften steep edges.
local function ribbon_cell(style, top, bottom, y)
  local edge = (top[2] + top[3]) / 2 - y
  if edge <= 0 then edge = (bottom[2] + bottom[3]) / 2 - y end
  local split = math.max(1, math.min(7, math.floor(edge * 8 + 0.5)))
  local mid = split / 8
  local upper, lower = 0, 0
  for k = 1, 4 do
    local a, b = top[k] - y, bottom[k] - y
    upper = upper + math.max(0, math.min(mid, b) - math.max(0, a))
    lower = lower + math.max(0, math.min(1, b) - math.max(mid, a))
  end
  local hi = math.floor(upper * 2 / mid + 0.5)
  local lo = math.floor(lower * 2 / (1 - mid) + 0.5)
  if hi == 0 and lo == 0 then return nil end
  local key = hi * 9 + lo
  if not style.cells[key] then
    style.cells[key] = rex.tui.style{ fg = style.shades[lo], bg = style.shades[hi] }
  end
  return style.cells[key](hi == lo and " " or fractions[8 - split])
end

local function draw_ribbons(gap, code, blocks, old_skip, new_skip)
  local w, h = gap.width, gap.height
  local top, bottom = {}, {}
  for _, block in ipairs(blocks) do
    local a, b = block.a - old_skip, block.b - new_skip
    local c, d = block.c - old_skip, block.d - new_skip
    if a >= h and b >= h then break end
    if c > 0 or d > 0 then
      local style = code[block.kind]
      for x = 1, w do
        for k = 1, 4 do
          local t = (x - 1 + (k - 0.5) / 4) / w
          t = t * t * (3 - 2 * t)
          top[k], bottom[k] = a + (b - a) * t, c + (d - c) * t
        end
        local first = math.max(0, math.floor(math.min(top[1], top[4])))
        local last = math.min(h, math.ceil(math.max(bottom[1], bottom[4])))
        for y = first, last - 1 do
          local cell = ribbon_cell(style, top, bottom, y)
          if cell then gap:print(x, y + 1, cell) end
        end
      end
      local added = block.kind == "add"
      local y = added and b or a
      if y >= 0 and y < h then
        local mark = added and "+" or block.kind == "del" and "−" or "»"
        gap:print(added and w or 1, y + 1, style.symbol(mark))
      end
    end
  end
end

local function draw_column(self, body, p, indices, skip, old, gw)
  local w = body.width
  if w == 0 then return end
  local diff = self.cache
  local entry = current_entry(self)
  local path = old and entry.orig_path or entry.path
  local code = p.code
  local cursor = self.state.focus == "diff" and diff.diff_cursor
  -- Leave room for the inner line-number gutter, rule and margin.
  local gutter_w = math.min(gw + 3, math.max(0, w - 2))
  local code_w = math.max(0, w - gutter_w - 2)
  for y = 1, math.min(body.height, #indices - skip) do
    local idx = indices[skip + y]
    local row = diff.view_rows[idx]
    local selected = idx == cursor
    local line
    line, body = body:cut_top(1)
    local kind = row.kind
    if kind == "fold" then
      local st = selected and p.fold_focus or p.fold
      local label = (selected and "▸ " or "") .. row.text
      line:fill(st)
      line:print(math.max(1, math.floor((w - text_width(label)) / 2)), 1, st(rex.text.truncate(label, w)))
    elseif kind == "header" or kind == "notice" then
      local st = kind == "notice" and p.notice or p.sub
      line:fill(st)
      line:print(1, 1, st(rex.text.truncate(" " .. row.text, w)))
    else
      local st = code[kind] or code.ctx
      local text = old and row.old_text or row.new_text
      local num = old and row.old_ln or row.new_ln
      local spans = old and row.old_spans or row.new_spans
      line:fill(st.text)
      if gutter_w >= 4 then
        local number = selected and st.cursor or st.number
        local rule = selected and st.cursor("▎") or st.rule("│")
        local label = number(" " .. pad_num(num, gutter_w - 3) .. " ")
        if old then
          line:print(w - gutter_w + 1, 1, rule, label)
        else
          line:print(1, 1, label, rule)
        end
      end
      local x = old and 2 or gutter_w + 2
      if kind == "meta" and code_w > 0 then
        line:print(x, 1, p.fold(rex.text.truncate(text or "", code_w)))
      elseif code_w > 0 and text and text ~= "" then
        local parts = syntax.paint(path, text, spans, diff.hscroll or 0, code_w, git_mod, st.style)
        if #parts > 0 then line:print(x, 1, unpack(parts)) end
      end
      if kind == "add" or kind == "del" or kind == "change" then
        if not old or kind == "del" then line:print(old and 1 or w, 1, st.edge("▎")) end
      end
    end
  end
end

local function draw_sbs(self, body, p, gw)
  local model = self.cache.sbs
  local old_skip, new_skip = sbs.offsets(model, self.cache.diff_scroll, self.cache.diff_cursor, body.height)
  local left_w, gap_w = split_widths(body.width)
  body:fill(p.code.ctx.text)
  local left, rest = body:cut_left(left_w)
  local gap, right = rest:cut_left(gap_w)
  draw_column(self, left, p, model.left, old_skip, true, gw)
  draw_column(self, right, p, model.right, new_skip, false, gw)
  draw_ribbons(gap, p.code, model.blocks, old_skip, new_skip)
end

local function draw_diff_body(self, body, p, layout)
  self.cache.last_diff_h = body.height
  ensure_cursor_visible(self)
  local diff_data = self.cache.active_diff
  if not diff_data then
    local msg = self.cache.error_msg or "Select a file to inspect its diff"
    body:print(2, 2, p.stat_dim(msg))
    return
  end
  local rows = self.cache.view_rows or {}
  if #rows == 0 then
    local msg = diff_data.notice or "No differences"
    body:print(2, 2, p.stat_dim(msg))
    return
  end
  local gw = self.cache.gutter_width
  -- A file-level notice (e.g. a binary file) spans the whole diff.
  if layout == "sbs" and not (#rows == 1 and rows[1].kind == "notice") then
    draw_sbs(self, body, p, gw)
    return
  end
  local scr = math.max(1, self.cache.diff_scroll or 1)
  local cur = self.cache.diff_cursor or 1
  local is_diff_focus = self.state.focus == "diff"
  local hscroll = self.cache.hscroll or 0
  local rest = body
  for i = 1, body.height do
    local ln
    ln, rest = rest:cut_top(1)
    local idx = scr + i - 1
    local r = rows[idx]
    if r then
      local is_cur = is_diff_focus and (idx == cur)
      draw_unified_row(ln, p, r, gw, is_cur, hscroll)
    end
  end
end

local function draw_help(body, p)
  local items = {
    { "Tab", "Switch focus between file list and diff" },
    { "j / k / ↑ / ↓", "Move selection or scroll diff" },
    { "] / [", "Next / previous change (unified: hunk)" },
    { "n / p  (} / {)", "Next / previous file" },
    { "Enter / Space", "Open file or toggle group / dir / fold" },
    { "z / f", "Expand / collapse all unchanged regions" },
    { "m", "Toggle Grouped / Combined (HEAD vs WT)" },
    { "t", "Toggle Tree / Flat file list" },
    { "b", "Show / hide left file sidebar" },
    { "v", "Cycle layout: auto → sbs → unified" },
    { "c", "Switch light / dark colors" },
    { "h / l  (H / L)", "Horizontal scroll 4 cols (16 cols)" },
    { "0", "Reset horizontal scroll" },
    { "r", "Refresh repository status and diff" },
    { "? / Esc / q", "Toggle help / clear message / close" },
  }
  body:fill(p.help_bg)
  local hdr, rest = body:cut_top(1)
  hdr:fill(p.help_title)
  hdr:print(2, 1, p.help_title("Rexue Diff — Keyboard Shortcuts (read-only)"))
  local y = 2
  for _, it in ipairs(items) do
    if y > rest.height then break end
    rest:print(3, y, p.help_key(rex.text.pad(it[1], 18)), p.help_bg(it[2]))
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
  local side_ok = sidebar_visible(self, self.cache.last_width or 0)
  if self.state.focus == "files" and not side_ok then
    self.state.focus = "diff"
  end

  if self.state.focus == "files" and side_ok then
    foot:hints{
      { key = "Tab", label = "diff" },
      { key = "j/k", label = "select" },
      { key = "↵", label = "open/fold" },
      { key = "m", label = "scope" },
      { key = "t", label = "tree" },
      { key = "b", label = "sidebar" },
      { key = "v", label = "layout" },
      { key = "r", label = "refresh" },
      { key = "?", label = "help" },
      { key = "q", label = "close" },
    }
  else
    foot:hints{
      { key = "Tab", label = "files" },
      { key = "j/k", label = "scroll" },
      { key = "]/[", label = self.cache.sbs and "change" or "hunk" },
      { key = "n/p", label = "file" },
      { key = "↵", label = "fold" },
      { key = "z", label = "folds" },
      { key = "h/l", label = "pan" },
      { key = "v", label = "layout" },
      { key = "r", label = "refresh" },
      { key = "q", label = "close" },
    }
  end
end

local function handle_key(self, ev)
  local k = ev.key or ""
  local ch = (ev.text and #ev.text > 0) and ev.text or k

  if self.cache.help then
    if ch == "?" or k == "esc" or ch == "q" then
      self.cache.help = false
      return true
    end
    return false
  end

  if ch == "?" then
    self.cache.help = true
    return true
  end
  if k == "esc" then
    self.cache.status_msg = nil
    return true
  end
  if ch == "q" then
    self:close()
    return true
  end
  if k == "tab" then
    local side_ok = sidebar_visible(self, self.cache.last_width or 0)
    if side_ok then
      self.state.focus = (self.state.focus == "files") and "diff" or "files"
    else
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
    self.state.show_sidebar = not self.state.show_sidebar
    if not self.state.show_sidebar then self.state.focus = "diff" end
    return true
  end
  if ch == "c" then
    self.state.scheme = self.cache.scheme == "light" and "dark" or "light"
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

  local side_ok = sidebar_visible(self, self.cache.last_width or 0)
  if self.state.focus == "files" and not side_ok then
    self.state.focus = "diff"
  end

  if self.state.focus == "files" and side_ok then
    local rows = self.cache.tree_rows or {}
    if k == "down" or ch == "j" then
      if #rows > 0 then
        self.cache.file_sel = math.min(#rows, (self.cache.file_sel or 1) + 1)
        if self.cache.list_handle then pcall(function() self.cache.list_handle:move(1) end) end
        local r = rows[self.cache.file_sel]
        if r and r.kind == "file" then
          self.cache.hscroll = 0
          load_entry_diff(self, r.entry, false, false)
        end
      end
      return true
    elseif k == "up" or ch == "k" then
      if #rows > 0 then
        self.cache.file_sel = math.max(1, (self.cache.file_sel or 1) - 1)
        if self.cache.list_handle then pcall(function() self.cache.list_handle:move(-1) end) end
        local r = rows[self.cache.file_sel]
        if r and r.kind == "file" then
          self.cache.hscroll = 0
          load_entry_diff(self, r.entry, false, false)
        end
      end
      return true
    elseif ch == "g" then
      if #rows > 0 then
        self.cache.file_sel = 1
        local r = rows[1]
        if r and r.kind == "file" then load_entry_diff(self, r.entry, false, false) end
      end
      return true
    elseif ch == "G" then
      if #rows > 0 then
        self.cache.file_sel = #rows
        local r = rows[#rows]
        if r and r.kind == "file" then load_entry_diff(self, r.entry, false, false) end
      end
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
    if not self.state.focus then self.state.focus = "files" end
    self.cache.collapsed_groups = {}
    self.cache.expanded_folds = {}
    self.cache.diff_cache = {}
    self.cache.tree_rows = {}
    self.cache.view_rows = {}
    self.cache.view_hunks = {}
    self.cache.file_sel = 1
    self.cache.diff_cursor = 1
    self.cache.diff_scroll = 1
    self.cache.hscroll = 0
    self.cache.tree_ver = 0
    self.cache.refresh_count = 0
    refresh_repo(self)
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
    info = {
      description = "Return read-only state snapshot of the diff viewer.",
      run = function(self)
        return build_info(self)
      end,
    },
  },
  key = function(self, ev)
    -- Clear transient status on navigation keys so hints return smoothly.
    if ev.key ~= "r" and ev.text ~= "m" and ev.text ~= "t" and ev.text ~= "v" and ev.text ~= "z" and ev.text ~= "f" then
      self.cache.status_msg = nil
    end
    return handle_key(self, ev)
  end,
  draw = function(self, frame)
    local p = get_palette(self, frame)
    frame:fill(p.ctx)
    local fw, fh = frame.width, frame.height
    self.cache.last_width = fw
    self.cache.last_height = fh
    local show_side = sidebar_visible(self, fw)
    if not show_side and self.state.focus == "files" then
      self.state.focus = "diff"
    end
    local sw = show_side and sidebar_width(fw) or 0
    local right_w = show_side and math.max(1, fw - sw - 1) or fw
    self.cache.last_right_w = right_w

    local layout = effective_layout(self, right_w)
    if self.cache.active_diff and self.cache.view_mode_built ~= layout then
      rebuild_view(self, layout, true)
    end

    local hdr, body = frame:cut_top(1)
    local compact = layout == "sbs" and right_w >= 50 and current_entry(self)
      and self.cache.active_diff and not self.cache.active_diff.error and not self.cache.error_msg
    if compact then
      draw_sbs_header(self, hdr, p, right_w)
    else
      draw_header(self, hdr, p, right_w)
    end
    if show_side or not compact or self.cache.status_msg or self.cache.help then
      local foot
      body, foot = body:cut_bottom(1)
      draw_footer(self, foot, p)
    end

    if self.cache.help then
      draw_help(body, p)
      return
    end

    local right_pane = body
    if show_side then
      local left_pane, sep_and_right = body:cut_left(sw)
      local sep_pane
      sep_pane, right_pane = sep_and_right:cut_left(1)
      draw_file_list(self, left_pane, p)
      local border_st = (self.state.focus == "files") and p.border_active or p.border
      for y = 1, sep_pane.height do
        sep_pane:print(1, y, border_st("│"))
      end
    end

    if not compact then
      local sub_hdr
      sub_hdr, right_pane = right_pane:cut_top(1)
      draw_diff_subheader(self, sub_hdr, p, layout)
    end
    draw_diff_body(self, right_pane, p, layout)
  end,
}
