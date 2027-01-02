-- Native Tasks block: simple global 2-state Markdown checklist.
-- Supports adaptive NIGHTWIRE/Daylight Cyber ("auto" default), "dark", "light", and zero-RGB ("ansi").
local dir = rex.fs.script_dir()
local theme = dofile(dir .. "/rexue_theme.lua")
local store = dofile(dir .. "/rexue_tasks_store.lua")
local width, truncate = rex.text.width, rex.text.truncate

local DELETE_UNDO_SEC = 10.0
local DOUBLE_CLICK_SEC = 0.45
local ADD_ROW_ID = 0
local ADD_TEXT = "Add a task"
local rejected_input = "Input rejected. Use UTF-8 text without control characters."

local function clamp(n, low, high)
  if high < low then return low end
  return math.max(low, math.min(n, high))
end

local function text_width(s)
  if not s or s == "" then return 0 end
  return width(s)
end

local function fit(s, n)
  if not s or n <= 0 then return "" end
  if text_width(s) <= n then return s end
  return n == 1 and "…" or truncate(s, n - 1) .. "…"
end

local function now_sec()
  if type(rex) == "table" and type(rex.time) == "table" and type(rex.time.monotonic) == "function" then
    return rex.time.monotonic()
  end
  return os.time()
end

local function sanitize_display(s)
  if type(s) ~= "string" then s = tostring(s or "") end
  s = s:gsub("^.-%.lua:%d+: ", "")
  s = s:gsub("[\r\n\t]+", " "):gsub("[%z\1-\31\127]", ""):gsub("\194[\128-\159]", "")
  return s
end

--------------------------------------------------------------------------------
-- Multi-Theme Palette: Adaptive ("auto"), NIGHTWIRE ("dark"), Daylight Cyber ("light"), ANSI ("ansi")
--------------------------------------------------------------------------------
local function build_ansi_palette()
  local S = theme.safe_style
  local ansi = theme.ansi
  local red, yellow, blue = ansi(1), ansi(3), ansi(4)
  return {
    is_cyber        = false,
    plain           = S{ fg = "default", bg = "default" },
    hdr_bg          = S{ fg = "default", bg = "default" },
    hdr_strong      = S{ fg = "default", bg = "default", bold = true },
    hdr_accent      = S{ fg = blue, bg = "default", bold = true },
    hdr_dim         = S{ fg = "default", bg = "default", dim = true },
    hdr_tag_edge    = S{ fg = blue, bg = "default", bold = true },
    hdr_tag_body    = S{ fg = blue, bg = "default", reverse = true, bold = true },
    foot_bg         = S{ fg = "default", bg = "default" },
    strong          = S{ fg = "default", bg = "default", bold = true },
    dim             = S{ fg = "default", bg = "default", dim = true },
    accent          = S{ fg = blue, bg = "default", bold = true },
    accent_plain    = S{ fg = blue, bg = "default" },
    bar_fill        = S{ fg = blue, bg = "default", bold = true },
    bar_empty       = S{ fg = "default", bg = "default", dim = true },
    check_open      = S{ fg = "default", bg = "default", dim = true },
    check_done      = S{ fg = blue, bg = "default", reverse = true, bold = true },
    sel_row         = S{ fg = "default", bg = "default", reverse = true },
    sel_rail        = S{ fg = blue, bg = "default", reverse = true, bold = true },
    sel_check_open  = S{ fg = "default", bg = "default", dim = true, reverse = true },
    sel_check_done  = S{ fg = blue, bg = "default", reverse = true, bold = true },
    sel_text        = S{ fg = "default", bg = "default", reverse = true, bold = true },
    sel_done_text   = S{ fg = "default", bg = "default", reverse = true, dim = true },
    edit_bg         = S{ fg = "default", bg = "default" },
    edit_rail       = S{ fg = blue, bg = "default", bold = true },
    edit_text       = S{ fg = "default", bg = "default", bold = true },
    done_text       = S{ fg = "default", bg = "default", dim = true },
    cursor          = S{ fg = "default", bg = "default", reverse = true },
    err_bg          = S{ fg = red, bg = "default" },
    err             = S{ fg = red, bg = "default", bold = true },
    notice_bg       = S{ fg = blue, bg = "default" },
    notice          = S{ fg = blue, bg = "default" },
    warn_bg         = S{ fg = yellow, bg = "default" },
    notice_undo     = S{ fg = yellow, bg = "default" },
    notice_key      = S{ fg = yellow, bg = "default", bold = true },
    rail_track      = S{ fg = "default", bg = "default", dim = true },
    rail_thumb      = S{ fg = blue, bg = "default" },
    help_rail_track = S{ fg = "default", bg = "default", dim = true },
    help_rail_thumb = S{ fg = blue, bg = "default" },
    foot_key        = S{ fg = "default", bg = "default", reverse = true },
    foot_label      = S{ fg = "default", bg = "default", dim = true },
    help_title      = S{ fg = blue, bg = "default", bold = true },
    help_key        = S{ fg = blue, bg = "default", bold = true },
    help_text       = S{ fg = "default", bg = "default" },
    help_bg         = S{ fg = "default", bg = "default" },
  }
end

local function build_cyber_palette(t)
  local S = theme.safe_style
  local bg = t.bg_void
  local ink_on_neon = t.ink_on_neon
  return {
    is_cyber        = true,
    plain           = S{ fg = t.ink_primary, bg = bg },
    hdr_bg          = S{ fg = t.ink_primary, bg = t.bg_chrome },
    hdr_strong      = S{ fg = t.ink_primary, bg = t.bg_chrome, bold = true },
    hdr_accent      = S{ fg = t.cyan, bg = t.bg_chrome, bold = true },
    hdr_tag_edge    = S{ fg = t.cyan, bg = t.bg_chrome },
    hdr_tag_body    = S{ fg = ink_on_neon, bg = t.cyan, bold = true },
    hdr_dim         = S{ fg = t.ink_secondary, bg = t.bg_chrome },
    foot_bg         = S{ fg = t.ink_muted, bg = t.bg_chrome },
    strong          = S{ fg = t.ink_primary, bg = bg, bold = true },
    dim             = S{ fg = t.ink_muted, bg = bg },
    accent          = S{ fg = t.cyan, bg = bg, bold = true },
    accent_plain    = S{ fg = t.cyan, bg = bg },
    bar_fill        = S{ fg = t.acid, bg = t.bg_chrome, bold = true },
    bar_empty       = S{ fg = t.wire_dim, bg = t.bg_chrome },
    check_open      = S{ fg = t.cyan_dim, bg = bg },
    check_done      = S{ fg = t.acid, bg = bg, bold = true },
    sel_row         = S{ fg = t.ink_primary, bg = t.bg_sel_focus },
    sel_rail        = S{ fg = t.cyan, bg = t.bg_sel_focus, bold = true },
    sel_check_open  = S{ fg = t.cyan, bg = t.bg_sel_focus, bold = true },
    sel_check_done  = S{ fg = t.acid, bg = t.bg_sel_focus, bold = true },
    sel_text        = S{ fg = t.ink_primary, bg = t.bg_sel_focus, bold = true },
    sel_done_text   = S{ fg = t.ink_muted, bg = t.bg_sel_focus, strikethrough = true },
    edit_bg         = S{ fg = t.ink_primary, bg = t.bg_edit_bay },
    edit_rail       = S{ fg = t.cyan, bg = t.bg_edit_bay, bold = true },
    edit_text       = S{ fg = t.ink_primary, bg = t.bg_edit_bay, bold = true },
    done_text       = S{ fg = t.ink_muted, bg = bg, strikethrough = true },
    cursor          = S{ fg = ink_on_neon, bg = t.cyan, bold = true },
    err_bg          = S{ fg = t.crimson, bg = t.bg_err },
    err             = S{ fg = t.crimson, bg = t.bg_err, bold = true },
    notice_bg       = S{ fg = t.cyan, bg = t.bg_notice },
    notice          = S{ fg = t.cyan, bg = t.bg_notice },
    warn_bg         = S{ fg = t.amber, bg = t.bg_warn },
    notice_undo     = S{ fg = t.amber, bg = t.bg_warn },
    notice_key      = S{ fg = t.amber, bg = t.bg_warn, bold = true },
    rail_track      = S{ fg = t.wire_dim, bg = bg },
    rail_thumb      = S{ fg = t.cyan, bg = bg, bold = true },
    help_rail_track = S{ fg = t.wire_dim, bg = t.bg_surface },
    help_rail_thumb = S{ fg = t.cyan, bg = t.bg_surface, bold = true },
    foot_key        = S{ fg = t.cyan, bg = t.bg_elevated, bold = true },
    foot_label      = S{ fg = t.ink_secondary, bg = t.bg_chrome },
    help_title      = S{ fg = ink_on_neon, bg = t.cyan, bold = true },
    help_key        = S{ fg = t.cyan, bg = t.bg_surface, bold = true },
    help_text       = S{ fg = t.ink_primary, bg = t.bg_surface },
    help_bg         = S{ fg = t.ink_primary, bg = t.bg_surface },
  }
end

local palettes = {
  auto  = build_cyber_palette(theme.tokens("auto")),
  dark  = build_cyber_palette(theme.tokens("dark")),
  light = build_cyber_palette(theme.tokens("light")),
  ansi  = build_ansi_palette(),
}
local P = palettes[theme.DEFAULT_SCHEME]

local function activate_palette(scheme)
  local mode = theme.normalize_scheme(scheme)
  P = palettes[mode]
  return P
end

--------------------------------------------------------------------------------
-- Grapheme-safe Offset-Preserving Wrapping & Cursor Helpers
--------------------------------------------------------------------------------
local function wrap_line(line, columns)
  columns = math.max(1, columns)
  line = line or ""
  local out = {}
  if line == "" then
    out[1] = { offset = 0, text = "" }
    return out
  end
  local start = 1
  repeat
    local size, part = columns * 4 + 32
    repeat
      local limit = start + size
      local last = limit > #line and #line or (utf8.offset(line, 0, limit) or (#line + 1)) - 1
      if last < start then last = #line end
      part = truncate(line:sub(start, last), columns)
      size = size * 2
    until last == #line or #part < last - start + 1
    if #part == 0 and start <= #line then
      part = line:sub(start, (utf8.offset(line, 2, start) or #line + 1) - 1)
    end
    if start + #part <= #line and part:sub(-1) ~= " " then
      local cut = part:match("^.* ()")
      if cut and cut > #part / 2 then
        part = truncate(part, text_width(part:sub(1, cut - 1)))
      end
    end
    out[#out + 1] = { offset = start - 1, text = part }
    start = start + #part
  until start > #line
  return out
end

local function adjacent(text, pos, backwards)
  if not text or #text == 0 then return "" end
  local fragment, clip
  if backwards then
    if pos <= 0 then return "" end
    fragment = text:sub(utf8.offset(text, -16, pos + 1) or 1, pos)
    clip = rex.text.truncate_left
  else
    if pos >= #text then return "" end
    local after = utf8.offset(text, 17, pos + 1) or (#text + 1)
    fragment = text:sub(pos + 1, after - 1)
    clip = truncate
  end
  local glyph = clip(fragment, 1)
  if glyph ~= "" then return glyph end
  glyph = clip(fragment, 2)
  if glyph ~= "" then return glyph end
  if backwards then
    local prev = utf8.offset(fragment, -1, #fragment + 1) or 1
    return fragment:sub(prev)
  end
  local nxt = utf8.offset(fragment, 2, 1) or (#fragment + 1)
  return fragment:sub(1, nxt - 1)
end

local function is_word_char(cp)
  if cp >= 0x4E00 and cp <= 0x9FFF then return true end
  if cp >= 0x3400 and cp <= 0x4DBF then return true end
  if cp >= 0x3040 and cp <= 0x30FF then return true end
  if cp >= 0xAC00 and cp <= 0xD7AF then return true end
  if cp < 128 then
    return (cp >= 48 and cp <= 57) or (cp >= 65 and cp <= 90) or (cp >= 97 and cp <= 122) or cp == 95
  end
  if (cp >= 0x2000 and cp <= 0x206F) or (cp >= 0x3000 and cp <= 0x303F)
    or (cp >= 0xFF00 and cp <= 0xFFEF) or (cp >= 0x1F000 and cp <= 0x1FFFF) then
    return false
  end
  return true
end

local function word_prev(text, pos)
  if pos <= 0 then return 0 end
  local i = pos
  local function step_back()
    local p = utf8.offset(text, -1, i + 1)
    if not p then return nil end
    return p - 1, utf8.codepoint(text, p)
  end
  local np, cp = step_back()
  while np and cp and (cp == 32 or cp == 9 or cp == 10) do
    i = np
    np, cp = step_back()
  end
  if not np then return 0 end
  local target = is_word_char(cp)
  while np and cp do
    if is_word_char(cp) ~= target or cp == 10 or cp == 32 or cp == 9 then break end
    i = np
    np, cp = step_back()
  end
  return i
end

local function word_next(text, pos)
  local len = #text
  if pos >= len then return len end
  local i = pos + 1
  local function step_fwd()
    if i > len then return nil end
    local cp = utf8.codepoint(text, i)
    local np = utf8.offset(text, 2, i) or (len + 1)
    return np, cp
  end
  local np, cp = step_fwd()
  while np and cp and (cp == 32 or cp == 9 or cp == 10) do
    i = np
    np, cp = step_fwd()
  end
  if not np then return len end
  local target = is_word_char(cp)
  while np and cp do
    if is_word_char(cp) ~= target or cp == 10 or cp == 32 or cp == 9 then break end
    i = np
    np, cp = step_fwd()
  end
  return i - 1
end

local function cursor_wrapped_row(lines, cursor)
  local low, high = 1, #lines
  while low < high do
    local mid = math.ceil((low + high) / 2)
    if lines[mid].offset <= cursor then low = mid else high = mid - 1 end
  end
  return low
end

local function place_cursor(c, lines, idx, col)
  local row = lines[clamp(idx, 1, #lines)]
  local part = col <= 0 and "" or truncate(row.text, col)
  local pos = row.offset + #part
  if lines[idx + 1] and pos == lines[idx + 1].offset then
    pos = pos - #adjacent(c.edit_text, pos, true)
  end
  c.edit_cursor = clamp(pos, 0, #c.edit_text)
end

local function move_edit_vertical(c, delta)
  local lines = wrap_line(c.edit_text, c.edit_text_w or math.max(1, (c.text_w or 20) - 1))
  local i = cursor_wrapped_row(lines, c.edit_cursor)
  local target = i + delta
  if target < 1 then
    c.edit_cursor = 0
    c.edit_column = nil
    c.follow_selection = true
    return
  end
  if target > #lines then
    c.edit_cursor = #c.edit_text
    c.edit_column = nil
    c.follow_selection = true
    return
  end
  c.edit_column = c.edit_column or text_width(lines[i].text:sub(1, c.edit_cursor - lines[i].offset))
  place_cursor(c, lines, target, c.edit_column)
  c.follow_selection = true
end

--------------------------------------------------------------------------------
-- Task State & Store Operations
--------------------------------------------------------------------------------
local function next_id(c)
  local id = c.next_id or 1
  c.next_id = id + 1
  return id
end

local function clear_deleted_backup(c)
  if c.undo_delete_timer then
    c.undo_delete_timer:stop()
    c.undo_delete_timer = nil
  end
  c.deleted_backup = nil
end

local function clear_notice(c)
  c.notice = nil
  c.notice_is_undo = false
end

local function payload_copy(tasks)
  local out = {}
  for i = 1, #tasks do
    out[i] = { text = tasks[i].text, done = tasks[i].done == true }
  end
  return out
end

local function count_done(tasks)
  local n = 0
  for i = 1, #tasks do
    if tasks[i].done then n = n + 1 end
  end
  return n
end

local function selected_task(c)
  if c.on_add_row or not c.selected_index then return nil end
  return c.tasks[c.selected_index]
end

local function normalize_selection(c)
  if #c.tasks == 0 then
    c.selected_index = nil
    c.on_add_row = true
    return
  end
  if c.on_add_row then
    c.selected_index = nil
    return
  end
  c.selected_index = clamp(c.selected_index or 1, 1, #c.tasks)
end

local function assign_reloaded_ids(c, old_tasks, loaded)
  local used = {}
  local out = {}
  for i = 1, #loaded do
    local item = loaded[i]
    local tid
    local old = old_tasks[i]
    if old and not used[i] and old.text == item.text then
      tid = old.id
      used[i] = true
    end
    out[i] = { id = tid, text = item.text, done = item.done == true }
  end
  local by_text = {}
  for i = 1, #old_tasks do
    if not used[i] then
      local t = old_tasks[i].text
      local bucket = by_text[t]
      if not bucket then bucket = {}; by_text[t] = bucket end
      bucket[#bucket + 1] = old_tasks[i].id
    end
  end
  for i = 1, #out do
    if not out[i].id then
      local bucket = by_text[out[i].text]
      if bucket and #bucket > 0 then
        out[i].id = table.remove(bucket, 1)
      else
        out[i].id = next_id(c)
      end
    end
  end
  return out
end

local function reload(c)
  local loaded, err = c.store:load()
  if not loaded then
    c.error = err or "Failed to load tasks."
    return false
  end
  c.tasks = assign_reloaded_ids(c, c.tasks, loaded)
  c.error = nil
  if not c.notice_is_undo then clear_notice(c) end
  normalize_selection(c)
  return true
end

local function start_add(c)
  c.editing = true
  c.edit_kind = "add"
  c.edit_text = ""
  c.edit_cursor = 0
  c.edit_orig_text = nil
  c.edit_column = nil
  c.on_add_row = true
  c.selected_index = nil
  c.follow_selection = true
  c.last_click = nil
  if not c.notice_is_undo then clear_notice(c) end
end

local function start_edit(c)
  local cur = selected_task(c)
  if not cur then
    start_add(c)
    return
  end
  c.editing = true
  c.edit_kind = "edit"
  c.edit_text = cur.text
  c.edit_cursor = #cur.text
  c.edit_orig_text = cur.text
  c.edit_column = nil
  c.follow_selection = true
  c.last_click = nil
  if not c.notice_is_undo then clear_notice(c) end
end

local function cancel_edit(c)
  c.editing = false
  c.edit_kind = nil
  c.edit_text = ""
  c.edit_cursor = 0
  c.edit_orig_text = nil
  c.edit_column = nil
  normalize_selection(c)
end

local function commit_edit(self)
  local c = self.cache
  local cleaned, serr = store.sanitize_text(c.edit_text or "")
  if not cleaned then
    c.notice = serr or rejected_input
    c.notice_is_undo = false
    return true
  end
  local trimmed = cleaned:match("^%s*(.-)%s*$")
  if trimmed == "" then
    local kind = c.edit_kind
    cancel_edit(c)
    if kind == "edit" then
      c.notice = "Empty task ignored — kept original"
      c.notice_is_undo = false
    end
    return true
  end

  if c.edit_kind == "add" then
    local candidate = payload_copy(c.tasks)
    candidate[#candidate + 1] = { text = trimmed, done = false }
    local ok, err = c.store:save(candidate)
    if not ok then
      c.error = err or "Failed to save tasks."
      clear_notice(c)
      return true
    end
    c.tasks[#c.tasks + 1] = { id = next_id(c), text = trimmed, done = false }
    c.selected_index = #c.tasks
    c.on_add_row = false
    c.error = nil
    clear_notice(c)
    cancel_edit(c)
    c.follow_selection = true
    return true
  end

  -- Edit existing task
  local idx = c.selected_index
  local cur = idx and c.tasks[idx]
  if not cur then
    cancel_edit(c)
    return true
  end
  if trimmed == cur.text then
    c.error = nil
    cancel_edit(c)
    c.follow_selection = true
    return true
  end
  local candidate = payload_copy(c.tasks)
  candidate[idx].text = trimmed
  local ok, err = c.store:save(candidate)
  if not ok then
    c.error = err or "Failed to save tasks."
    clear_notice(c)
    return true
  end
  cur.text = trimmed
  c.error = nil
  clear_notice(c)
  cancel_edit(c)
  c.follow_selection = true
  return true
end

local function toggle_task(c, idx)
  local cur = idx and c.tasks[idx]
  if not cur then return false end
  local prev = cur.done
  local candidate = payload_copy(c.tasks)
  candidate[idx].done = not prev
  local ok, err = c.store:save(candidate)
  if not ok then
    c.error = err or "Failed to save tasks."
    return false
  end
  cur.done = not prev
  c.error = nil
  return true
end

local function delete_selected(self)
  local c = self.cache
  local idx = c.selected_index
  local cur = selected_task(c)
  if not cur then return false end
  local candidate = payload_copy(c.tasks)
  table.remove(candidate, idx)
  local ok, err = c.store:save(candidate)
  if not ok then
    c.error = err or "Failed to save tasks."
    return false
  end
  local removed = table.remove(c.tasks, idx)
  c.error = nil
  if #c.tasks == 0 then
    c.selected_index = nil
    c.on_add_row = true
  else
    c.selected_index = clamp(idx, 1, #c.tasks)
    c.on_add_row = false
  end
  c.follow_selection = true

  clear_deleted_backup(c)
  c.deleted_backup = {
    task = { id = removed.id, text = removed.text, done = removed.done },
    index = idx,
  }
  c.notice = 'Deleted "' .. fit(removed.text, 24) .. '" · u undo'
  c.notice_is_undo = true
  c.undo_delete_timer = self:after(DELETE_UNDO_SEC, function()
    c.undo_delete_timer = nil
    c.deleted_backup = nil
    if c.notice_is_undo then
      c.notice = nil
      c.notice_is_undo = false
    end
    self:redraw()
  end)
  return true
end

local function undo_delete(c)
  local backup = c.deleted_backup
  if not backup then return false end
  local restore_idx = clamp(backup.index, 1, #c.tasks + 1)
  local candidate = payload_copy(c.tasks)
  table.insert(candidate, restore_idx, { text = backup.task.text, done = backup.task.done })
  local ok, err = c.store:save(candidate)
  if not ok then
    if c.undo_delete_timer then
      c.undo_delete_timer:stop()
      c.undo_delete_timer = nil
    end
    c.error = err or "Failed to restore task."
    c.notice = nil
    c.notice_is_undo = false
    return false
  end
  clear_deleted_backup(c)
  table.insert(c.tasks, restore_idx, {
    id = backup.task.id or next_id(c),
    text = backup.task.text,
    done = backup.task.done,
  })
  c.selected_index = restore_idx
  c.on_add_row = false
  c.error = nil
  c.notice = "Restored task"
  c.notice_is_undo = false
  c.follow_selection = true
  return true
end

local function move_selected(c, delta)
  if c.on_add_row or not c.selected_index then return false end
  local idx = c.selected_index
  local dst = idx + delta
  if dst < 1 or dst > #c.tasks then return false end
  local candidate = payload_copy(c.tasks)
  candidate[idx], candidate[dst] = candidate[dst], candidate[idx]
  local ok, err = c.store:save(candidate)
  if not ok then
    c.error = err or "Failed to save tasks."
    return false
  end
  c.tasks[idx], c.tasks[dst] = c.tasks[dst], c.tasks[idx]
  c.selected_index = dst
  c.error = nil
  c.follow_selection = true
  return true
end

--------------------------------------------------------------------------------
-- Layout Metrics, Visual Row Builder & Scroll Anchoring
--------------------------------------------------------------------------------
local function layout_metrics(w, h, help_mode, editing)
  local pad_x = (w >= 36) and 2 or ((w >= 24) and 1 or 0)
  local left_x = 1 + pad_x
  local chrome_right = math.max(left_x, w - pad_x)
  local gap_after_icon = (w >= 32) and 2 or 1
  local prefix_w = 1 + gap_after_icon
  local text_x = left_x + prefix_w
  local right_edge = math.max(left_x, w - math.max(pad_x, 2))
  local text_w = math.max(1, right_edge - text_x + 1)
  local edit_text_w = math.max(1, text_w - 1)
  local foot_h = (help_mode or editing or h <= 7 or w >= 54) and 1 or 2
  return {
    pad_x = pad_x,
    left_x = left_x,
    chrome_right = chrome_right,
    gap_after_icon = gap_after_icon,
    prefix_w = prefix_w,
    text_x = text_x,
    right_edge = right_edge,
    text_w = text_w,
    edit_text_w = edit_text_w,
    pill_x1 = 1,
    hdr_gap = (not help_mode and h >= 18) and 1 or 0,
    foot_h = foot_h,
    spacious = (h >= 22),
    add_gap = (h >= 10),
  }
end

local function build_visual_rows(c, text_w, edit_text_w, spacious, add_gap)
  edit_text_w = edit_text_w or math.max(1, text_w - 1)
  local rows = {}
  local selected_range = nil
  local cursor_visual_idx = nil

  for i = 1, #c.tasks do
    if spacious and i > 1 then
      rows[#rows + 1] = { is_spacer = true, task_id = nil, subline = 1, text = "" }
    end
    local t = c.tasks[i]
    local is_editing = c.editing and c.edit_kind == "edit" and c.selected_index == i
    local is_sel = (not c.on_add_row) and c.selected_index == i
    local src_text = is_editing and c.edit_text or t.text
    local wrapped = wrap_line(src_text, is_editing and edit_text_w or text_w)
    local first_v = #rows + 1
    local cur_sub = is_editing and cursor_wrapped_row(wrapped, c.edit_cursor) or nil
    for s = 1, #wrapped do
      local wrow = wrapped[s]
      local vidx = #rows + 1
      rows[vidx] = {
        task_index = i,
        task_id = t.id,
        done = t.done,
        selected = is_sel,
        is_add = false,
        is_editing = is_editing,
        subline = s,
        total_sublines = #wrapped,
        offset = wrow.offset,
        text = wrow.text,
      }
      if is_editing and s == cur_sub then
        cursor_visual_idx = vidx
      end
    end
    if is_sel then
      selected_range = { first_v, #rows }
    end
  end

  if #c.tasks > 0 and add_gap then
    rows[#rows + 1] = { is_spacer = true, task_id = nil, subline = 1, text = "" }
  end

  -- Bottom `+ Add a task` row (or inline add editor)
  if c.editing and c.edit_kind == "add" then
    local wrapped = wrap_line(c.edit_text, edit_text_w)
    local first_v = #rows + 1
    local cur_sub = cursor_wrapped_row(wrapped, c.edit_cursor)
    for s = 1, #wrapped do
      local wrow = wrapped[s]
      local vidx = #rows + 1
      rows[vidx] = {
        task_index = nil,
        task_id = ADD_ROW_ID,
        done = false,
        selected = true,
        is_add = true,
        is_editing = true,
        subline = s,
        total_sublines = #wrapped,
        offset = wrow.offset,
        text = wrow.text,
      }
      if s == cur_sub then
        cursor_visual_idx = vidx
      end
    end
    selected_range = { first_v, #rows }
  else
    local vidx = #rows + 1
    rows[vidx] = {
      task_index = nil,
      task_id = ADD_ROW_ID,
      done = false,
      selected = c.on_add_row == true,
      is_add = true,
      is_editing = false,
      subline = 1,
      total_sublines = 1,
      offset = 0,
      text = ADD_TEXT,
    }
    if c.on_add_row then
      selected_range = { vidx, vidx }
    end
  end

  return rows, selected_range, cursor_visual_idx
end

local function resolve_anchor_scroll(c, rows)
  if not c.anchor_id then return c.scroll_row or 1 end
  local last_for_id = nil
  for i = 1, #rows do
    local r = rows[i]
    if not r.is_spacer and r.task_id == c.anchor_id then
      last_for_id = i
      if r.subline == (c.anchor_subline or 1) then
        return i
      end
    end
  end
  if last_for_id then return last_for_id end
  return c.scroll_row or 1
end

local function update_anchor_from_scroll(c, rows)
  if #rows == 0 then
    c.anchor_id = nil
    c.anchor_subline = 1
    return
  end
  local start = clamp(c.scroll_row, 1, #rows)
  local top = rows[start]
  if top.is_spacer then
    for i = start + 1, #rows do
      if not rows[i].is_spacer then
        top = rows[i]
        break
      end
    end
  end
  if top and not top.is_spacer then
    c.anchor_id = top.task_id
    c.anchor_subline = top.subline
  end
end

--------------------------------------------------------------------------------
-- Drawing
--------------------------------------------------------------------------------
local function draw_scrollbar(frame, x, y0, h, total, offset, track_st, thumb_st)
  if total <= h or h <= 0 then return end
  track_st = track_st or P.rail_track
  thumb_st = thumb_st or P.rail_thumb
  local thumb_h = math.max(1, math.floor(h * h / total + 0.5))
  local max_off = math.max(1, total - h)
  local thumb_y = math.floor((offset - 1) * (h - thumb_h) / max_off + 0.5)
  for i = 0, h - 1 do
    local is_thumb = i >= thumb_y and i < thumb_y + thumb_h
    frame:print(x, y0 + i, (is_thumb and thumb_st or track_st)(is_thumb and "┃" or "│"))
  end
end

local function draw_header(c, frame, m)
  frame:fill(P.hdr_bg)
  local left_x = m.left_x
  local right_edge = m.chrome_right
  local avail = math.max(0, right_edge - left_x + 1)
  if avail <= 0 then return end
  local gap_s = string.rep(" ", m.gap_after_icon)

  if c.help then
    if P.is_cyber then
      if avail >= 10 then
        local left_end = frame:print(left_x, 1, P.hdr_tag_edge("◢"), P.hdr_tag_body(" TASKS "), P.hdr_tag_edge("◤")) - 1
        local rem = right_edge - left_end
        if rem >= 12 then
          frame:print(left_end + 1, 1, P.hdr_dim(fit(" · Shortcuts", rem)))
        elseif rem >= 5 then
          frame:print(left_end + 1, 1, P.hdr_dim(fit(" Keys", rem)))
        end
      else
        local title = fit("Keys", math.max(0, avail - 2))
        if title ~= "" then
          frame:print(left_x, 1, P.hdr_tag_edge("◈"), P.hdr_bg(" "), P.hdr_strong(title))
        else
          frame:print(left_x, 1, P.hdr_tag_edge("◈"))
        end
      end
    else
      local title = fit("Tasks — Shortcuts", math.max(0, avail - 1 - m.gap_after_icon))
      if title ~= "" then
        frame:print(left_x, 1, P.hdr_accent("◔"), P.hdr_bg(gap_s), P.hdr_strong(title))
      else
        frame:print(left_x, 1, P.hdr_accent("◔"))
      end
    end
    return
  end

  local left_end
  if P.is_cyber and avail >= 10 then
    left_end = frame:print(left_x, 1, P.hdr_tag_edge("◢"), P.hdr_tag_body(" TASKS "), P.hdr_tag_edge("◤")) - 1
  elseif P.is_cyber then
    local title = fit("Tasks", math.max(0, avail - 1 - m.gap_after_icon))
    if title ~= "" then
      left_end = frame:print(left_x, 1, P.hdr_tag_edge("◈"), P.hdr_bg(gap_s), P.hdr_strong(title)) - 1
    else
      left_end = frame:print(left_x, 1, P.hdr_tag_edge("◈")) - 1
    end
  else
    local title = fit("Tasks", math.max(0, avail - 1 - m.gap_after_icon))
    if title ~= "" then
      left_end = frame:print(left_x, 1, P.hdr_accent("◔"), P.hdr_bg(gap_s), P.hdr_strong(title)) - 1
    else
      left_end = frame:print(left_x, 1, P.hdr_accent("◔")) - 1
    end
  end
  local left_used = left_end - left_x + 1
  local done_n = count_done(c.tasks)
  local total_n = #c.tasks
  local dim_st = P.hdr_dim

  if P.is_cyber then
    local frac_s = string.format("%d/%d", done_n, total_n)
    local bar_w = 5
    if total_n > 0 then
      local filled, empty = theme.progress_bar(done_n, total_n, bar_w)
      local bar_vis_w = text_width(filled) + text_width(empty)
      local bar_need = left_used + 2 + bar_vis_w + 1 + text_width(frac_s)
      if bar_need <= avail then
        local lx = right_edge - (bar_vis_w + 1 + text_width(frac_s)) + 1
        frame:print(lx, 1, P.bar_fill(filled), P.bar_empty(empty), P.hdr_bg(" "), dim_st(frac_s))
        return
      end
    end
    if left_used + 1 + text_width(frac_s) <= avail then
      local lx = right_edge - text_width(frac_s) + 1
      frame:print(lx, 1, dim_st(frac_s))
    end
    return
  end

  local full_s = done_n .. " done"
  local short_s = tostring(done_n)
  local label = nil
  if left_used + 1 + text_width(full_s) <= avail then
    label = full_s
  elseif left_used + 1 + text_width(short_s) <= avail then
    label = short_s
  end
  if label then
    local lx = right_edge - text_width(label) + 1
    frame:print(lx, 1, dim_st(label))
  end
end

local function draw_notice(c, frame, m, abs_y)
  local left_x = m.left_x
  local max_w = math.max(1, m.chrome_right - left_x + 1)
  c.hit.notice_y = abs_y
  if c.error then
    frame:fill(P.err_bg)
    local msg = sanitize_display(c.error)
    local pre = P.is_cyber and "✕ " or ""
    frame:print(left_x, 1, P.err(fit(pre .. msg, max_w)))
    return
  end
  if c.notice then
    local msg = sanitize_display(c.notice)
    if c.notice_is_undo and c.deleted_backup then
      frame:fill(P.warn_bg)
      local pre = P.is_cyber and "↺ " or ""
      local prefix, suffix = msg:match("^(.-)%s*·%s*(u undo)$")
      if prefix and suffix then
        local sep = " · "
        local suf_w = text_width(sep) + text_width(suffix)
        local pre_budget = max_w - suf_w
        if pre_budget > 4 then
          local lead, quoted, tail = prefix:match('^(Deleted ")(.*)(")$')
          local pre_fit
          if lead and quoted and tail and text_width(pre .. prefix) > pre_budget then
            local inner_w = pre_budget - text_width(pre .. lead .. tail)
            if inner_w >= 1 then
              pre_fit = pre .. lead .. fit(quoted, inner_w) .. tail
            else
              pre_fit = fit(pre .. "Deleted", pre_budget)
            end
          else
            pre_fit = fit(pre .. prefix, pre_budget)
          end
          frame:print(left_x, 1, P.notice_undo(pre_fit), P.warn_bg(sep), P.notice_key(suffix))
          return
        end
      end
      frame:print(left_x, 1, P.notice_undo(fit(pre .. msg, max_w)))
    else
      frame:fill(P.notice_bg)
      local pre = P.is_cyber and "◈ " or ""
      frame:print(left_x, 1, P.notice(fit(pre .. msg, max_w)))
    end
  else
    frame:fill(P.plain)
  end
end

local function measure_hint_row(items, gap)
  local total = 0
  for i = 1, #items do
    local it = items[i]
    if i > 1 then total = total + gap end
    total = total + text_width(it[1]) + 1 + text_width(it[2])
  end
  return total
end

local function draw_hint_row(frame, y, abs_y, start_x, max_x, items, gap, btns)
  local x = start_x
  local limit = math.min(max_x, frame.width)
  for i = 1, #items do
    local it = items[i]
    local key_s = it[1]
    local lbl_s = it[2]
    local w_seg = text_width(key_s) + 1 + text_width(lbl_s)
    if x + w_seg - 1 > limit then break end
    frame:print(x, y, P.foot_key(key_s), P.foot_bg(" "), P.foot_label(lbl_s))
    if it[3] then
      btns[#btns + 1] = { x1 = x, x2 = x + w_seg - 1, y = abs_y, action = it[3] }
    end
    x = x + w_seg + gap
  end
end

local function flow_wrap_hints(items, avail, gap)
  local rows = { {}, {} }
  local row_w = { 0, 0 }
  local r_idx = 1
  local fits = true
  for i = 1, #items do
    local it = items[i]
    local item_w = text_width(it[1]) + 1 + text_width(it[2])
    local add_w = row_w[r_idx] == 0 and item_w or (gap + item_w)
    if r_idx == 1 and row_w[1] > 0 and row_w[1] + add_w > avail then
      r_idx = 2
      add_w = item_w
    end
    if row_w[r_idx] + add_w > avail then
      fits = false
    end
    rows[r_idx][#rows[r_idx] + 1] = it
    row_w[r_idx] = row_w[r_idx] + add_w
  end
  return rows, fits
end

local function draw_footer(c, frame, m, abs_y1)
  frame:fill(P.foot_bg)
  local left_x = m.left_x
  local max_x = m.chrome_right
  local avail = math.max(1, max_x - left_x + 1)
  local btns = {}
  c.hit.footer_y1 = abs_y1
  c.hit.footer_y2 = (m.foot_h >= 2) and (abs_y1 + 1) or nil
  c.hit.footer_btns = btns

  if c.help then
    local items = avail >= 25
      and { { "↑↓", "scroll", nil }, { "? / Esc", "close", "close_help" } }
      or { { "↑↓", "scroll", nil }, { "Esc", "close", "close_help" } }
    local gap = measure_hint_row(items, 2) <= avail and 2 or 1
    draw_hint_row(frame, 1, abs_y1, left_x, max_x, items, gap, btns)
    return
  end

  if c.editing then
    local items = avail >= 22
      and { { "Enter", "save", "save" }, { "Esc", "cancel", "cancel" } }
      or { { "↵", "save", "save" }, { "Esc", "cancel", "cancel" } }
    local gap = measure_hint_row(items, 3) <= avail and 3 or (measure_hint_row(items, 2) <= avail and 2 or 1)
    draw_hint_row(frame, 1, abs_y1, left_x, max_x, items, gap, btns)
    return
  end

  -- Single-row footer (wide standalone panes w >= 54 or very short panes h <= 7)
  if m.foot_h == 1 then
    local single_tiers = {
      {
        gap = 3,
        items = { { "a", "add", "add" }, { "e", "edit", "edit" }, { "␣", "done", "toggle" },
                  { "d", "delete", "delete" }, { "K", "move up", "move_up" }, { "J", "move down", "move_down" } },
      },
      {
        gap = 2,
        items = { { "a", "add", "add" }, { "e", "edit", "edit" }, { "␣", "done", "toggle" },
                  { "d", "delete", "delete" }, { "K", "move up", "move_up" }, { "J", "move down", "move_down" } },
      },
      {
        gap = 2,
        items = { { "a", "add", "add" }, { "e", "edit", "edit" }, { "␣", "done", "toggle" },
                  { "d", "delete", "delete" }, { "K", "up", "move_up" }, { "J", "down", "move_down" } },
      },
      {
        gap = 2,
        items = { { "a", "add", "add" }, { "e", "edit", "edit" }, { "␣", "done", "toggle" },
                  { "d", "del", "delete" }, { "K", "up", "move_up" }, { "J", "down", "move_down" } },
      },
      {
        gap = 1,
        items = { { "a", "add", "add" }, { "e", "edit", "edit" }, { "␣", "done", "toggle" },
                  { "d", "del", "delete" }, { "K", "up", "move_up" }, { "J", "down", "move_down" } },
      },
      {
        gap = 1,
        items = { { "a", "add", "add" }, { "e", "edit", "edit" }, { "␣", "done", "toggle" },
                  { "d", "del", "delete" }, { "K", "up", "move_up" }, { "J", "dn", "move_down" } },
      },
    }
    local chosen = single_tiers[#single_tiers]
    for i = 1, #single_tiers do
      if measure_hint_row(single_tiers[i].items, single_tiers[i].gap) <= avail then
        chosen = single_tiers[i]
        break
      end
    end
    draw_hint_row(frame, 1, abs_y1, left_x, max_x, chosen.items, chosen.gap, btns)
    return
  end

  -- Two-row footer for narrow Studio panes (w < 54, h >= 8)
  local tiers = {
    {
      gap = 3,
      r1 = { { "a", "add", "add" }, { "e", "edit", "edit" }, { "␣", "done", "toggle" }, { "d", "delete", "delete" } },
      r2 = { { "K", "move up", "move_up" }, { "J", "move down", "move_down" } },
    },
    {
      gap = 2,
      r1 = { { "a", "add", "add" }, { "e", "edit", "edit" }, { "␣", "done", "toggle" }, { "d", "delete", "delete" } },
      r2 = { { "K", "move up", "move_up" }, { "J", "move down", "move_down" } },
    },
    {
      gap = 2,
      r1 = { { "a", "add", "add" }, { "e", "edit", "edit" }, { "␣", "done", "toggle" }, { "d", "del", "delete" } },
      r2 = { { "K", "up", "move_up" }, { "J", "down", "move_down" } },
    },
    {
      gap = 1,
      r1 = { { "a", "add", "add" }, { "e", "edit", "edit" }, { "␣", "done", "toggle" }, { "d", "del", "delete" } },
      r2 = { { "K", "up", "move_up" }, { "J", "down", "move_down" } },
    },
  }
  for i = 1, #tiers do
    local t = tiers[i]
    if measure_hint_row(t.r1, t.gap) <= avail and measure_hint_row(t.r2, t.gap) <= avail then
      draw_hint_row(frame, 1, abs_y1, left_x, max_x, t.r1, t.gap, btns)
      draw_hint_row(frame, 2, abs_y1 + 1, left_x, max_x, t.r2, t.gap, btns)
      return
    end
  end

  -- Flow-wrap fallback for ultra-narrow widths (tries gap=2, then gap=1 so all 6 hints fit down to w=20)
  local all_items = {
    { "a", "add", "add" },
    { "e", "edit", "edit" },
    { "␣", "done", "toggle" },
    { "d", "del", "delete" },
    { "K", "up", "move_up" },
    { "J", "down", "move_down" },
  }
  local rows, fits = flow_wrap_hints(all_items, avail, 2)
  local gap = 2
  if not fits then
    rows = flow_wrap_hints(all_items, avail, 1)
    gap = 1
  end
  local gap1 = measure_hint_row(rows[1], gap) <= avail and gap or 1
  local gap2 = measure_hint_row(rows[2], gap) <= avail and gap or 1
  draw_hint_row(frame, 1, abs_y1, left_x, max_x, rows[1], gap1, btns)
  draw_hint_row(frame, 2, abs_y1 + 1, left_x, max_x, rows[2], gap2, btns)
end

local function draw_help(c, frame, m)
  frame:fill(P.help_bg)
  local x = m.left_x
  local narrow = frame.width < 36
  local items = narrow and {
    { "j / k", "Move" },
    { "a / n", "Add task" },
    { "e / ↵", "Edit task" },
    { "Space/x", "Toggle done" },
    { "d / BS", "Delete task" },
    { "u", "Undo delete" },
    { "K / J", "Move up/down" },
    { "c", "Cycle theme" },
    { "r", "Reload file" },
    { "? / q", "Help / Close" },
  } or {
    { "j / k / ↑ / ↓", "Move selection" },
    { "a / n", "Add a new task" },
    { "e / Enter", "Edit selected task" },
    { "Space / x", "Toggle done (stays in place)" },
    { "d / BS / Del", "Delete task (10s undo)" },
    { "u", "Undo recent delete" },
    { "K / Alt+↑", "Move task up" },
    { "J / Alt+↓", "Move task down" },
    { "c", "Cycle theme (auto/dark/light/ansi)" },
    { "r", "Reload from disk" },
    { "Esc", "Cancel edit / close help" },
    { "? / q", "Toggle help / close pane" },
  }
  local avail = math.max(1, frame.height)
  local max_scr = math.max(1, #items - avail + 1)
  local scr = clamp(c.help_scroll or 1, 1, max_scr)
  c.help_scroll = scr
  c.help_max_scroll = max_scr
  c.help_list_h = frame.height
  c.hit.rail_x = frame.width

  local has_scroll = #items > frame.height
  local text_right = has_scroll and math.max(x, frame.width - 2) or m.chrome_right
  local key_col = narrow and 9 or 16
  local desc_w = math.max(1, text_right - (x + key_col) + 1)
  local y = 1
  for i = scr, #items do
    if y > frame.height then break end
    local it = items[i]
    local k_txt = rex.text.pad(fit(it[1], key_col - 1), key_col)
    local d_txt = fit(it[2], desc_w)
    frame:print(x, y, P.help_key(k_txt), P.help_text(d_txt))
    y = y + 1
  end
  if has_scroll then
    draw_scrollbar(frame, frame.width, 1, frame.height, #items, scr, P.help_rail_track, P.help_rail_thumb)
  end
end

local function draw_body(c, frame, m)
  local w, h = frame.width, frame.height
  local left_x = m.left_x
  local text_x = m.text_x
  local text_w = m.text_w
  local edit_text_w = m.edit_text_w
  local pill_x1 = m.pill_x1

  c.left_x = left_x
  c.text_w = text_w
  c.edit_text_w = edit_text_w
  c.text_x = text_x
  c.list_h = h
  c.spacious = m.spacious
  c.add_gap = m.add_gap
  c.hit.check_x1 = left_x
  c.hit.check_x2 = left_x + m.prefix_w - 1
  c.hit.rail_x = w

  local rows, selected_range, cursor_visual_idx = build_visual_rows(c, text_w, edit_text_w, m.spacious, m.add_gap)
  c.total_rows = #rows

  local has_scroll = #rows > h
  local pill_x2 = has_scroll and math.max(1, w - 1) or w
  local pill_w = math.max(1, pill_x2 - pill_x1 + 1)
  local pill_blank = string.rep(" ", pill_w)

  local max_scroll = math.max(1, #rows - h + 1)
  if c.follow_selection then
    local target = resolve_anchor_scroll(c, rows)
    target = clamp(target, 1, max_scroll)
    if cursor_visual_idx then
      target = clamp(target, cursor_visual_idx - h + 1, cursor_visual_idx)
    elseif selected_range then
      local s1, s2 = selected_range[1], selected_range[2]
      if s2 - s1 + 1 <= h then
        target = clamp(target, s2 - h + 1, s1)
      else
        target = clamp(target, s1, s1)
      end
    end
    c.scroll_row = clamp(target, 1, max_scroll)
    c.follow_selection = false
  else
    c.scroll_row = clamp(resolve_anchor_scroll(c, rows), 1, max_scroll)
    if cursor_visual_idx then
      c.scroll_row = clamp(c.scroll_row, cursor_visual_idx - h + 1, cursor_visual_idx)
    end
  end
  update_anchor_from_scroll(c, rows)

  local rendered = {}
  local last_i = math.min(#rows, c.scroll_row + h - 1)
  for i = c.scroll_row, last_i do
    local r = rows[i]
    local y = i - c.scroll_row + 1
    rendered[y] = r

    if r.is_spacer then
      -- Blank vertical breathing row
    elseif r.is_add and not r.is_editing then
      local label_fit = fit(r.text, text_w)
      if r.selected then
        frame:print(pill_x1, y, P.sel_row(pill_blank))
        if P.is_cyber and pill_x1 < left_x then frame:print(pill_x1, y, P.sel_rail("┃")) end
        frame:print(left_x, y, P.sel_text("+"))
        frame:print(text_x, y, P.sel_text(label_fit))
      else
        frame:print(left_x, y, P.is_cyber and P.check_open("+") or P.dim("+"))
        frame:print(text_x, y, P.dim(label_fit))
      end
    elseif r.is_editing then
      if P.is_cyber then
        frame:print(pill_x1, y, P.edit_bg(pill_blank))
        if pill_x1 < left_x then frame:print(pill_x1, y, P.edit_rail("┃")) end
      end
      if r.subline == 1 then
        local glyph = r.is_add and "+" or (P.is_cyber and "▸" or "☐")
        frame:print(left_x, y, P.is_cyber and P.edit_rail(glyph) or P.accent(glyph))
      end
      if r.text ~= "" then
        frame:print(text_x, y, (P.is_cyber and P.edit_text or P.strong)(r.text))
      end
      if cursor_visual_idx == i then
        local rel = c.edit_cursor - r.offset
        local cx = text_x + text_width(r.text:sub(1, rel))
        local ch = rel < #r.text and adjacent(r.text, rel, false) or " "
        frame:print(cx, y, P.cursor(ch))
      end
    else
      if r.selected then
        frame:print(pill_x1, y, P.sel_row(pill_blank))
        if P.is_cyber and pill_x1 < left_x then frame:print(pill_x1, y, P.sel_rail("┃")) end
      end
      if r.subline == 1 then
        local open_ch = P.is_cyber and "◇" or "☐"
        local done_ch = P.is_cyber and "◆" or "✓"
        if r.done then
          local d_st = (r.selected and P.is_cyber) and P.sel_check_done or P.check_done
          frame:print(left_x, y, d_st(done_ch))
        elseif r.selected then
          frame:print(left_x, y, P.sel_check_open(open_ch))
        else
          frame:print(left_x, y, P.check_open(open_ch))
        end
      end
      if r.text ~= "" then
        local txt_st
        if r.selected then
          txt_st = r.done and P.sel_done_text or P.sel_text
        else
          txt_st = r.done and P.done_text or P.plain
        end
        frame:print(text_x, y, txt_st(r.text))
      end
    end
  end
  c.rendered_rows = rendered

  if has_scroll then
    draw_scrollbar(frame, w, 1, h, #rows, c.scroll_row)
  end
end

local function draw(self, frame)
  local c = self.cache
  activate_palette(c.scheme)
  local w, h = frame.width, frame.height
  c.hit = {}
  c.last_width, c.last_height = w, h

  frame:fill(P.plain)
  if w < 5 or h < 4 then
    frame:print(1, 1, P.strong(fit("Tasks", math.max(1, w))))
    return
  end

  local m = layout_metrics(w, h, c.help, c.editing)
  local rest = frame
  local head
  head, rest = rest:cut_top(1)
  if m.hdr_gap > 0 then
    _, rest = rest:cut_top(m.hdr_gap)
  end
  local foot
  rest, foot = rest:cut_bottom(m.foot_h)
  draw_header(c, head, m)

  local foot_y1 = h - m.foot_h + 1
  local has_notice = (not c.help) and ((c.error ~= nil) or (c.notice ~= nil))
  if has_notice and rest.height > 1 then
    local nbar
    rest, nbar = rest:cut_bottom(1)
    draw_notice(c, nbar, m, foot_y1 - 1)
  end

  c.hit.body_top = 1 + 1 + m.hdr_gap
  c.hit.body_bot = c.hit.body_top + rest.height - 1

  if c.help then
    c.rendered_rows = {}
    draw_help(c, rest, m)
  else
    draw_body(c, rest, m)
  end
  draw_footer(c, foot, m, foot_y1)
end

--------------------------------------------------------------------------------
-- Input Handling
--------------------------------------------------------------------------------
local function insert_edit_text(c, text)
  if not text or text == "" then return false end
  local cleaned, err = store.sanitize_text(text)
  if not cleaned then
    c.notice = err or rejected_input
    c.notice_is_undo = false
    return true
  end
  if cleaned == "" then return true end
  c.edit_text = c.edit_text:sub(1, c.edit_cursor) .. cleaned .. c.edit_text:sub(c.edit_cursor + 1)
  c.edit_cursor = c.edit_cursor + #cleaned
  c.edit_column = nil
  c.follow_selection = true
  if not c.notice_is_undo then clear_notice(c) end
  return true
end

local function handle_edit_key(self, ev)
  local c = self.cache
  local k = ev.key or ""
  local pos = c.edit_cursor

  if k == "esc" then
    cancel_edit(c)
    return true
  end
  if k == "enter" then
    return commit_edit(self)
  end
  if k == "up" or k == "down" then
    move_edit_vertical(c, k == "up" and -1 or 1)
    return true
  end
  c.edit_column = nil
  c.follow_selection = true

  if (k == "left" and (ev.alt or ev.ctrl)) or k == "alt+left" or k == "ctrl+left" then
    c.edit_cursor = word_prev(c.edit_text, pos)
  elseif (k == "right" and (ev.alt or ev.ctrl)) or k == "alt+right" or k == "ctrl+right" then
    c.edit_cursor = word_next(c.edit_text, pos)
  elseif k == "ctrl+w" or k == "alt+backspace" or (k == "backspace" and ev.alt) then
    if pos > 0 then
      local prev = word_prev(c.edit_text, pos)
      c.edit_text = c.edit_text:sub(1, prev) .. c.edit_text:sub(pos + 1)
      c.edit_cursor = prev
    end
  elseif k == "ctrl+u" then
    if pos > 0 then
      c.edit_text = c.edit_text:sub(pos + 1)
      c.edit_cursor = 0
    end
  elseif k == "ctrl+k" then
    if pos < #c.edit_text then
      c.edit_text = c.edit_text:sub(1, pos)
    end
  elseif k == "left" then
    if pos > 0 then
      c.edit_cursor = pos - #adjacent(c.edit_text, pos, true)
    end
  elseif k == "right" then
    if pos < #c.edit_text then
      c.edit_cursor = pos + #adjacent(c.edit_text, pos, false)
    end
  elseif k == "backspace" then
    if pos > 0 then
      local prev = pos - #adjacent(c.edit_text, pos, true)
      c.edit_text = c.edit_text:sub(1, prev) .. c.edit_text:sub(pos + 1)
      c.edit_cursor = prev
    end
  elseif k == "delete" then
    if pos < #c.edit_text then
      local after = pos + #adjacent(c.edit_text, pos, false)
      c.edit_text = c.edit_text:sub(1, pos) .. c.edit_text:sub(after + 1)
    end
  elseif k == "home" or k == "ctrl+a" then
    c.edit_cursor = 0
  elseif k == "end" or k == "ctrl+e" then
    c.edit_cursor = #c.edit_text
  elseif k == "space" and not ev.ctrl and not ev.alt and not ev.meta and not ev.super then
    return insert_edit_text(c, " ")
  elseif ev.ctrl or ev.alt or ev.meta or ev.super or (k ~= "" and k:match("^%a+%+")) then
    return false
  elseif ev.text and ev.text ~= "" then
    return insert_edit_text(c, ev.text)
  else
    return false
  end
  return true
end

local function move_selection(c, delta)
  local total = #c.tasks + 1
  local cur_pos = c.on_add_row and total or clamp(c.selected_index or 1, 1, math.max(1, #c.tasks))
  local next_pos = clamp(cur_pos + delta, 1, total)
  if next_pos == total then
    c.on_add_row = true
    c.selected_index = nil
  else
    c.on_add_row = false
    c.selected_index = next_pos
  end
  c.follow_selection = true
end

local function handle_key(self, ev)
  local c = self.cache
  local k = ev.key or ""
  local ch = (ev.text and #ev.text > 0) and ev.text or k

  if c.help then
    if ch == "?" or k == "esc" or ch == "q" then
      c.help = false
      c.help_scroll = 1
      return true
    end
    local max_scr = c.help_max_scroll or 1
    if k == "down" or ch == "j" then
      c.help_scroll = math.min(max_scr, (c.help_scroll or 1) + 1)
    elseif k == "up" or ch == "k" then
      c.help_scroll = math.max(1, (c.help_scroll or 1) - 1)
    end
    return true
  end

  if c.editing then
    return handle_edit_key(self, ev)
  end

  if k == "esc" then
    if c.notice and not c.notice_is_undo then
      clear_notice(c)
    end
    return true
  end
  if ch == "?" then
    c.help = true
    c.help_scroll = 1
    return true
  end
  if ch == "q" then
    self:close()
    return true
  end
  if ch == "K" or (k == "k" and ev.shift) or k == "alt+up" or (k == "up" and ev.alt) then
    move_selected(c, -1)
    return true
  end
  if ch == "J" or (k == "j" and ev.shift) or k == "alt+down" or (k == "down" and ev.alt) then
    move_selected(c, 1)
    return true
  end
  if k == "j" or k == "down" then
    move_selection(c, 1)
    return true
  end
  if k == "k" or k == "up" then
    move_selection(c, -1)
    return true
  end
  if ch == "a" or ch == "n" then
    start_add(c)
    return true
  end
  if ch == "e" or k == "enter" then
    if c.on_add_row or #c.tasks == 0 then
      start_add(c)
    else
      start_edit(c)
    end
    return true
  end
  if (k == "space" or ch == " " or ch == "x") and not ev.ctrl and not ev.alt and not ev.meta and not ev.super then
    if not c.on_add_row and c.selected_index then
      toggle_task(c, c.selected_index)
    end
    return true
  end
  if ch == "d" or k == "backspace" or k == "delete" then
    delete_selected(self)
    return true
  end
  if ch == "u" then
    undo_delete(c)
    return true
  end
  if ch == "c" and not ev.ctrl and not ev.alt and not ev.meta and not ev.super then
    c.scheme = theme.cycle_scheme(c.scheme)
    if c.notice_is_undo and c.deleted_backup then
      c.notice = "Theme: " .. c.scheme .. " · u undo"
    else
      c.notice = "Theme: " .. c.scheme
      c.notice_is_undo = false
    end
    return true
  end
  if ch == "r" then
    reload(c)
    return true
  end
  return false
end

local function run_footer_action(self, action)
  local c = self.cache
  if action == "add" then
    start_add(c)
  elseif action == "edit" then
    start_edit(c)
  elseif action == "toggle" then
    if not c.on_add_row and c.selected_index then toggle_task(c, c.selected_index) end
  elseif action == "delete" then
    delete_selected(self)
  elseif action == "move_up" then
    move_selected(c, -1)
  elseif action == "move_down" then
    move_selected(c, 1)
  elseif action == "save" then
    commit_edit(self)
  elseif action == "cancel" then
    cancel_edit(c)
  elseif action == "close_help" then
    c.help = false
    c.help_scroll = 1
  end
end

local function scroll_by(c, delta)
  local rows = build_visual_rows(c, c.text_w or 20, c.edit_text_w, c.spacious, c.add_gap)
  local list_h = c.list_h or 1
  local max_scroll = math.max(1, #rows - list_h + 1)
  c.scroll_row = clamp((c.scroll_row or 1) + delta, 1, max_scroll)
  c.follow_selection = false
  update_anchor_from_scroll(c, rows)
end

local function handle_mouse(self, ev)
  local c = self.cache
  if not ev or not ev.x or not ev.y then return false end
  local x, y = tonumber(ev.x), tonumber(ev.y)
  if not x or not y then return false end

  local hit = c.hit or {}

  if c.help then
    if ev.kind == "wheel" and ev.dy and ev.dy ~= 0 then
      local max_scr = c.help_max_scroll or 1
      c.help_scroll = clamp((c.help_scroll or 1) + (ev.dy > 0 and 2 or -2), 1, max_scr)
      return true
    end
    if ev.kind == "press" and ev.button == "left" then
      local max_scr = c.help_max_scroll or 1
      if max_scr > 1 and hit.rail_x and x == hit.rail_x
        and hit.body_top and hit.body_bot and y >= hit.body_top and y <= hit.body_bot then
        local body_y = y - hit.body_top + 1
        local list_h = c.help_list_h or 1
        local target = 1 + math.floor((body_y - 1) * (max_scr - 1) / math.max(1, list_h - 1) + 0.5)
        c.help_scroll = clamp(target, 1, max_scr)
        return true
      end
      c.help = false
      c.help_scroll = 1
      return true
    end
    return false
  end

  -- Wheel scrolls viewport without jumping selection
  if ev.kind == "wheel" and ev.dy and ev.dy ~= 0 then
    if hit.body_top and hit.body_bot and y >= hit.body_top and y <= hit.body_bot then
      scroll_by(c, ev.dy > 0 and 3 or -3)
      return true
    end
    return false
  end

  if ev.kind ~= "press" or ev.button ~= "left" then
    return false
  end

  -- Undo notice click
  if hit.notice_y and y == hit.notice_y then
    if c.deleted_backup and not c.error and c.notice_is_undo then
      undo_delete(c)
      return true
    end
    return false
  end

  -- Footer hints click
  if (hit.footer_y1 and y == hit.footer_y1) or (hit.footer_y2 and y == hit.footer_y2) then
    for _, btn in ipairs(hit.footer_btns or {}) do
      if y == btn.y and x >= btn.x1 and x <= btn.x2 then
        run_footer_action(self, btn.action)
        return true
      end
    end
    return false
  end

  if not hit.body_top or y < hit.body_top or y > hit.body_bot then
    return false
  end
  local body_y = y - hit.body_top + 1

  -- Scrollbar rail click
  if hit.rail_x and x == hit.rail_x then
    local rows = build_visual_rows(c, c.text_w or 20, c.edit_text_w, c.spacious, c.add_gap)
    local list_h = c.list_h or 1
    if #rows > list_h then
      local max_off = #rows - list_h
      local target = 1 + math.floor((body_y - 1) * max_off / math.max(1, list_h - 1) + 0.5)
      c.scroll_row = clamp(target, 1, max_off + 1)
      c.follow_selection = false
      update_anchor_from_scroll(c, rows)
      return true
    end
  end

  local row = c.rendered_rows and c.rendered_rows[body_y]
  if not row or row.is_spacer then return false end

  if c.editing then
    if row.is_editing then
      local rel_col = math.max(0, x - (c.text_x or 5))
      local part = rel_col == 0 and "" or truncate(row.text, rel_col)
      local pos = row.offset + #part
      if row.subline < row.total_sublines and pos == row.offset + #row.text and #row.text > 0 then
        pos = pos - #adjacent(c.edit_text, pos, true)
      end
      c.edit_cursor = clamp(pos, 0, #c.edit_text)
      c.edit_column = nil
      return true
    end
    return false
  end

  if row.is_add then
    start_add(c)
    return true
  end

  local idx = row.task_index
  if not idx or not c.tasks[idx] then return false end

  -- Checkbox click toggles done immediately
  if row.subline == 1 and hit.check_x1 and hit.check_x2 and x >= hit.check_x1 and x <= hit.check_x2 then
    c.selected_index = idx
    c.on_add_row = false
    toggle_task(c, idx)
    return true
  end

  local now = now_sec()
  local lc = c.last_click
  c.selected_index = idx
  c.on_add_row = false
  if lc and (now - lc.t) <= DOUBLE_CLICK_SEC and lc.task_id == row.task_id then
    c.last_click = nil
    start_edit(c)
  else
    c.last_click = { t = now, task_id = row.task_id }
  end
  return true
end

--------------------------------------------------------------------------------
-- Block Method Snapshot & Registration
--------------------------------------------------------------------------------
local function info(self)
  local c = self.cache
  local cur = selected_task(c)
  return {
    mode = c.editing and "edit" or (c.help and "help" or "list"),
    count = #c.tasks,
    done_count = count_done(c.tasks),
    selected_index = c.on_add_row and nil or c.selected_index,
    selected_id = (not c.on_add_row and cur) and cur.id or nil,
    on_add_row = c.on_add_row == true,
    editing = c.editing == true,
    edit_kind = c.edit_kind,
    edit_text = c.editing and c.edit_text or nil,
    edit_cursor = c.editing and c.edit_cursor or nil,
    scroll_row = c.scroll_row or 1,
    anchor_id = c.anchor_id,
    anchor_subline = c.anchor_subline or 1,
    can_undo_delete = c.deleted_backup ~= nil,
    error = c.error,
    notice = c.notice,
    scheme = c.scheme or theme.DEFAULT_SCHEME,
    help = c.help == true,
    last_width = c.last_width,
    last_height = c.last_height,
    tasks = payload_copy(c.tasks),
  }
end

rex.block_type{
  name = "com.rexue.tasks.view",
  title = "Tasks",
  description = "Simple global Markdown task checklist.",
  create = function(self, options)
    local c = self.cache
    local store_dir = (options and options.dir) or store.default_dir()
    c.store = store.open(store_dir)
    c.tasks = {}
    c.next_id = 1
    c.selected_index = nil
    c.on_add_row = true
    c.editing = false
    c.edit_kind = nil
    c.edit_text = ""
    c.edit_cursor = 0
    c.edit_orig_text = nil
    c.edit_column = nil
    c.scroll_row = 1
    c.anchor_id = nil
    c.anchor_subline = 1
    c.follow_selection = true
    c.help = false
    c.scheme = theme.normalize_scheme(options and options.scheme or theme.DEFAULT_SCHEME)
    c.help_scroll = 1
    c.help_max_scroll = 1
    c.error = nil
    c.notice = nil
    c.notice_is_undo = false
    c.deleted_backup = nil
    c.undo_delete_timer = nil
    c.last_click = nil
    c.hit = {}
    c.rendered_rows = {}
    if reload(c) then
      if #c.tasks > 0 then
        c.selected_index = 1
        c.on_add_row = false
      end
    end
  end,
  close = function(self)
    clear_deleted_backup(self.cache)
  end,
  methods = {
    info = {
      description = "Report Tasks list, selection, scroll, and editing state.",
      run = info,
    },
    set_scheme = {
      description = "Switch Tasks color scheme between auto, dark, light, and ansi.",
      args = { scheme = "string" },
      run = function(self, args)
        self.cache.scheme = theme.normalize_scheme(args and args.scheme)
        self:redraw()
        return info(self)
      end,
    },
    refresh = {
      description = "Reload tasks from disk when not editing and redraw.",
      run = function(self)
        if not self.cache.editing then
          reload(self.cache)
        end
        self:redraw()
        return info(self)
      end,
    },
  },
  key = handle_key,
  on = {
    mouse = handle_mouse,
    paste = function(self, ev)
      local c = self.cache
      if not c.editing then return false end
      if not ev or type(ev.text) ~= "string" or ev.text == "" then return false end
      return insert_edit_text(c, ev.text)
    end,
  },
  draw = draw,
}
