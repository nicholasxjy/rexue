-- Native Studio Tasks block: vibrant global Markdown checklist with priority, tags,
-- live filtering, adaptive dark/light themes, and reactive sibling pane sync.
local dir = rex.fs.script_dir()
local store = dofile(dir .. "/rexue_tasks_store.lua")
local theme = dofile(dir .. "/rexue_studio_theme.lua")
local width, truncate = rex.text.width, rex.text.truncate

local DELETE_UNDO_SEC = 10.0
local DOUBLE_CLICK_SEC = 0.45
local ADD_ROW_ID = 0
local ADD_TEXT = "Add a task"
local rejected_input = "Input rejected. Use UTF-8 text without control characters."

-- Registry of live Tasks block instances for in-plugin reactive sibling sync.
local task_instances = {}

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

local function get_palette(c)
  return theme.palette(c.theme_mode or "auto")
end

--------------------------------------------------------------------------------
-- Grapheme-safe Offset-Preserving Wrapping & Cursor Helpers
--------------------------------------------------------------------------------
local function wrap_line_widths(line, first_cols, cont_cols)
  first_cols = math.max(1, first_cols)
  cont_cols = math.max(1, cont_cols or first_cols)
  line = line or ""
  local out = {}
  if line == "" then
    out[1] = { offset = 0, text = "" }
    return out
  end
  local start = 1
  local line_idx = 1
  repeat
    local columns = (line_idx == 1) and first_cols or cont_cols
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
    line_idx = line_idx + 1
  until start > #line
  return out
end

local function wrap_line(line, columns)
  return wrap_line_widths(line, columns, columns)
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

local function drop_last_utf8(s)
  if not s or #s == 0 then return "" end
  local p = utf8.offset(s, -1)
  if not p then return "" end
  return s:sub(1, p - 1)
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
  local lines = wrap_line(c.edit_text, c.text_w or 20)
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
-- Filtering, Tag Discovery & Task State Helpers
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

local function info_tasks_copy(tasks)
  local out = {}
  for i = 1, #tasks do
    local meta = store.parse_meta(tasks[i].text)
    out[i] = {
      text = tasks[i].text,
      done = tasks[i].done == true,
      priority = meta.priority,
      tags = rex.json.array(meta.tags),
    }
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

local function collect_tags(tasks)
  local tags, seen = {}, {}
  for i = 1, #tasks do
    local found = store.extract_tags(tasks[i].text)
    for j = 1, #found do
      local t = found[j]
      if not seen[t] then
        seen[t] = true
        tags[#tags + 1] = t
      end
    end
  end
  return tags
end

local function is_filter_active(c)
  return c.filter_mode == true
    or (c.filter_query ~= nil and c.filter_query ~= "")
    or (c.tag_filter ~= nil and c.tag_filter ~= "")
end

local function task_matches_filter(task, query, tag_filter)
  if tag_filter and tag_filter ~= "" then
    local tags = store.extract_tags(task.text)
    local matched = false
    for i = 1, #tags do
      if tags[i] == tag_filter then
        matched = true
        break
      end
    end
    if not matched then return false end
  end
  if query and query ~= "" then
    local needle = query:lower()
    if not (task.text or ""):lower():find(needle, 1, true) then
      return false
    end
  end
  return true
end

local function visible_indices(c)
  local out = {}
  local q = c.filter_query or ""
  local tf = c.tag_filter
  for i = 1, #c.tasks do
    if task_matches_filter(c.tasks[i], q, tf) then
      out[#out + 1] = i
    end
  end
  return out
end

local function selected_task(c)
  if c.on_add_row or not c.selected_index then return nil end
  return c.tasks[c.selected_index]
end

local function normalize_selection(c)
  local vis = visible_indices(c)
  if #vis == 0 then
    c.selected_index = nil
    c.on_add_row = true
    return
  end
  if c.on_add_row then
    c.selected_index = nil
    return
  end
  if c.selected_index then
    for i = 1, #vis do
      if vis[i] == c.selected_index then return end
    end
    -- Snap to nearest visible task at or after old index, else last visible.
    for i = 1, #vis do
      if vis[i] >= c.selected_index then
        c.selected_index = vis[i]
        return
      end
    end
    c.selected_index = vis[#vis]
    return
  end
  c.selected_index = vis[1]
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
  c.sibling_dirty = false
  if not c.notice_is_undo then clear_notice(c) end
  normalize_selection(c)
  return true
end

-- Reactive in-plugin sync across all open Tasks panes targeting the same store directory.
local function broadcast_save(self)
  local c = self.cache
  local my_dir = c.store and c.store.directory
  if not my_dir then return end
  local snapshot = payload_copy(c.tasks)
  for oid, other in pairs(task_instances) do
    if oid ~= self.id then
      local oc = other.cache
      if oc and oc.store and oc.store.directory == my_dir then
        if not oc.editing then
          oc.store:sync_from(c.store)
          oc.tasks = assign_reloaded_ids(oc, oc.tasks, snapshot)
          oc.error = nil
          oc.sibling_dirty = false
          normalize_selection(oc)
          other:redraw()
        else
          -- Never clobber an active draft or silently advance its conflict baseline.
          oc.sibling_dirty = true
          oc.notice = "Updated in another Tasks pane · Esc cancels & syncs"
          oc.notice_is_undo = false
          other:redraw()
        end
      end
    end
  end
end

local function start_add(c)
  c.filter_mode = false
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
  c.filter_mode = false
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
  if c.sibling_dirty then
    reload(c)
  else
    normalize_selection(c)
  end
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

  -- Canonicalize lowercase [p1]/[p2]/[p3] if user typed one inline.
  local parsed_p = store.parse_priority(trimmed)
  if parsed_p then
    trimmed = store.set_priority(trimmed, parsed_p)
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
    local new_task = { id = next_id(c), text = trimmed, done = false }
    c.tasks[#c.tasks + 1] = new_task
    -- If active filter would hide the newly added task, clear filter so it stays visible.
    if not task_matches_filter(new_task, c.filter_query, c.tag_filter) then
      c.filter_query = ""
      c.tag_filter = nil
    end
    c.selected_index = #c.tasks
    c.on_add_row = false
    c.error = nil
    c.sibling_dirty = false
    clear_notice(c)
    cancel_edit(c)
    c.follow_selection = true
    broadcast_save(self)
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
  c.sibling_dirty = false
  clear_notice(c)
  cancel_edit(c)
  c.follow_selection = true
  broadcast_save(self)
  return true
end

local function toggle_task(self, idx)
  local c = self.cache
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
  broadcast_save(self)
  return true
end

local function cycle_priority_selected(self)
  local c = self.cache
  local idx = c.selected_index
  local cur = selected_task(c)
  if not cur then return false end
  local updated_text, new_p = store.cycle_priority(cur.text)
  local candidate = payload_copy(c.tasks)
  candidate[idx].text = updated_text
  local ok, err = c.store:save(candidate)
  if not ok then
    c.error = err or "Failed to save tasks."
    return false
  end
  cur.text = updated_text
  c.error = nil
  c.notice = new_p and ("Priority: " .. new_p) or "Priority cleared"
  c.notice_is_undo = false
  c.follow_selection = true
  broadcast_save(self)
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
    normalize_selection(c)
  end
  c.follow_selection = true

  clear_deleted_backup(c)
  c.deleted_backup = {
    task = { id = removed.id, text = removed.text, done = removed.done },
    index = idx,
  }
  c.notice = 'Deleted "' .. fit(removed.text, 22) .. '" · u undo'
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
  broadcast_save(self)
  return true
end

local function undo_delete(self)
  local c = self.cache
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
  broadcast_save(self)
  return true
end

local function move_selected(self, delta)
  local c = self.cache
  if c.on_add_row or not c.selected_index then return false end
  local idx = c.selected_index
  local vis = visible_indices(c)
  local pos
  for i = 1, #vis do
    if vis[i] == idx then pos = i; break end
  end
  if not pos then return false end
  local dst_pos = pos + delta
  if dst_pos < 1 or dst_pos > #vis then return false end
  local dst = vis[dst_pos]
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
  broadcast_save(self)
  return true
end

local function cycle_tag_filter(c)
  local tags = collect_tags(c.tasks)
  if #tags == 0 then
    c.tag_filter = nil
    c.notice = "No #tags found"
    c.notice_is_undo = false
    normalize_selection(c)
    return true
  end
  if not c.tag_filter then
    c.tag_filter = tags[1]
  else
    local next_tag = nil
    for i = 1, #tags do
      if tags[i] == c.tag_filter then
        next_tag = tags[i + 1]
        break
      end
    end
    c.tag_filter = next_tag
  end
  c.notice = c.tag_filter and ("Tag filter: " .. c.tag_filter) or "Tag filter: All"
  c.notice_is_undo = false
  c.follow_selection = true
  normalize_selection(c)
  return true
end

local function cycle_theme_mode(c, explicit_mode)
  if explicit_mode ~= nil and explicit_mode ~= "" then
    c.theme_mode = theme.normalize_mode(explicit_mode)
  else
    c.theme_mode = theme.next_mode(c.theme_mode)
  end
  c.notice = "Theme: " .. c.theme_mode
  c.notice_is_undo = false
  return c.theme_mode
end

--------------------------------------------------------------------------------
-- Layout Metrics, Visual Row Builder & Scroll Anchoring
--------------------------------------------------------------------------------
local function layout_metrics(w, h)
  local pad_x = (w >= 36) and 2 or 1
  local rail_x = pad_x
  local check_x = rail_x + 2
  local gap_after_icon = (w >= 32) and 2 or 1
  local prefix_w = 1 + gap_after_icon
  local text_x = check_x + prefix_w
  local right_edge = math.max(text_x, w - math.max(pad_x, 2))
  local text_w = math.max(1, right_edge - text_x + 1)
  local row_x1 = rail_x
  local row_x2 = math.max(right_edge, w - 2)
  local row_w = math.max(1, row_x2 - row_x1 + 1)
  return {
    pad_x = pad_x,
    rail_x = rail_x,
    left_x = check_x,
    gap_after_icon = gap_after_icon,
    prefix_w = prefix_w,
    text_x = text_x,
    right_edge = right_edge,
    text_w = text_w,
    row_x1 = row_x1,
    row_x2 = row_x2,
    row_w = row_w,
    compact_prio = (w < 30),
    hdr_gap = (h >= 12) and 1 or 0,
    spacious = (h >= 20),
    add_gap = (h >= 10),
  }
end

local function prio_badge_text(prio, compact)
  if not prio then return nil, 0 end
  local lbl = compact and prio or (" " .. prio .. " ")
  return lbl, text_width(lbl) + 1
end

local function build_visual_rows(c, m)
  local text_w = m.text_w
  local rows = {}
  local selected_range = nil
  local cursor_visual_idx = nil
  local vis = visible_indices(c)

  for vi = 1, #vis do
    local i = vis[vi]
    if m.spacious and vi > 1 then
      rows[#rows + 1] = { is_spacer = true, task_id = nil, subline = 1, text = "" }
    end
    local t = c.tasks[i]
    local is_editing = c.editing and c.edit_kind == "edit" and c.selected_index == i
    local is_sel = (not c.on_add_row) and c.selected_index == i
    local first_v = #rows + 1

    if is_editing then
      local wrapped = wrap_line(c.edit_text, text_w)
      local cur_sub = cursor_wrapped_row(wrapped, c.edit_cursor)
      for s = 1, #wrapped do
        local wrow = wrapped[s]
        local vidx = #rows + 1
        rows[vidx] = {
          task_index = i,
          task_id = t.id,
          done = t.done,
          selected = is_sel,
          is_add = false,
          is_editing = true,
          subline = s,
          total_sublines = #wrapped,
          offset = wrow.offset,
          text = wrow.text,
        }
        if s == cur_sub then cursor_visual_idx = vidx end
      end
    else
      local meta = store.parse_meta(t.text)
      local badge_lbl, badge_slot = prio_badge_text(meta.priority, m.compact_prio)
      local first_w = math.max(1, text_w - badge_slot)
      local wrapped = wrap_line_widths(meta.body, first_w, text_w)
      for s = 1, #wrapped do
        local wrow = wrapped[s]
        local vidx = #rows + 1
        rows[vidx] = {
          task_index = i,
          task_id = t.id,
          done = t.done,
          priority = (s == 1) and meta.priority or nil,
          badge_lbl = (s == 1) and badge_lbl or nil,
          badge_slot = (s == 1) and badge_slot or 0,
          selected = is_sel,
          is_add = false,
          is_editing = false,
          subline = s,
          total_sublines = #wrapped,
          offset = wrow.offset,
          text = wrow.text,
        }
      end
    end
    if is_sel then
      selected_range = { first_v, #rows }
    end
  end

  if #vis == 0 and is_filter_active(c) and not c.editing then
    rows[#rows + 1] = { is_empty_filter = true, task_id = nil, subline = 1, text = "No matching tasks" }
  end

  if #vis > 0 and m.add_gap then
    rows[#rows + 1] = { is_spacer = true, task_id = nil, subline = 1, text = "" }
  end

  -- Bottom `+ Add a task` row (or inline add editor)
  if c.editing and c.edit_kind == "add" then
    local wrapped = wrap_line(c.edit_text, text_w)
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
      if s == cur_sub then cursor_visual_idx = vidx end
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
    if not r.is_spacer and not r.is_empty_filter and r.task_id == c.anchor_id then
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
  if top.is_spacer or top.is_empty_filter then
    for i = start + 1, #rows do
      if not rows[i].is_spacer and not rows[i].is_empty_filter then
        top = rows[i]
        break
      end
    end
  end
  if top and not top.is_spacer and not top.is_empty_filter then
    c.anchor_id = top.task_id
    c.anchor_subline = top.subline
  end
end

--------------------------------------------------------------------------------
-- Drawing
--------------------------------------------------------------------------------
local function draw_scrollbar(frame, x, y0, h, total, offset, P)
  if total <= h or h <= 0 then return end
  local thumb_h = math.max(1, math.floor(h * h / total + 0.5))
  local max_off = math.max(1, total - h)
  local thumb_y = math.floor((offset - 1) * (h - thumb_h) / max_off + 0.5)
  for i = 0, h - 1 do
    local is_thumb = i >= thumb_y and i < thumb_y + thumb_h
    frame:print(x, y0 + i, (is_thumb and P.rail_thumb or P.rail_track)(is_thumb and "┃" or "│"))
  end
end

-- Style inline #tag tokens inside a single rendered task line without shifting columns.
local function print_styled_task_line(frame, x, y, text, base_st, tag_st)
  if not text or text == "" then return x end
  local pos = 1
  local len = #text
  local cx = x
  local runs = {}
  while pos <= len do
    local hash = text:find("#", pos, true)
    if not hash then
      runs[#runs + 1] = base_st(text:sub(pos))
      break
    end
    local prev = hash > 1 and text:sub(hash - 1, hash - 1) or ""
    local boundary_ok = (hash == 1) or (prev:match("[%s%(%[{]") ~= nil)
    if boundary_ok then
      local stop = text:find("%s", hash) or (len + 1)
      local raw_tok = text:sub(hash, stop - 1)
      local lead_tag = raw_tok:gsub("[,.;:!?%)%]}\"'`]+$", "")
      local valid = (#lead_tag >= 2 and lead_tag:sub(2, 2) ~= "#" and not lead_tag:sub(2):match("^[%p]+$"))
      if valid then
        if hash > pos then
          runs[#runs + 1] = base_st(text:sub(pos, hash - 1))
        end
        runs[#runs + 1] = tag_st(lead_tag)
        local trail_len = #raw_tok - #lead_tag
        if trail_len > 0 then
          runs[#runs + 1] = base_st(raw_tok:sub(#lead_tag + 1))
        end
        pos = stop
      else
        runs[#runs + 1] = base_st(text:sub(pos, hash))
        pos = hash + 1
      end
    else
      runs[#runs + 1] = base_st(text:sub(pos, hash))
      pos = hash + 1
    end
  end
  if #runs > 0 then
    cx = frame:print(x, y, unpack(runs))
  end
  return cx
end

local function draw_header(c, frame, m, P)
  frame:fill(P.surface_alt)
  local w = frame.width
  local left_x = m.rail_x
  local right_edge = m.right_edge
  local is_term = (P.mode == "terminal")
  local alt_bg = (not is_term and P.raw) and P.raw.surface_alt_bg or "default"

  local bar_st = is_term and (c.focused and P.border_focus or P.border)
    or theme.style{ fg = c.focused and P.raw.border_focus or P.raw.border, bg = alt_bg, bold = c.focused }
  local title_st = is_term and (c.focused and P.accent or P.strong)
    or theme.style{ fg = c.focused and P.raw.accent or P.raw.fg_ink, bg = alt_bg, bold = true }
  local meta_st = is_term and P.dim
    or theme.style{ fg = P.raw.fg_muted, bg = alt_bg }
  local sub_st = is_term and P.dim
    or theme.style{ fg = P.raw.fg_subtle, bg = alt_bg }

  local total_n = #c.tasks
  local done_n = count_done(c.tasks)
  local count_full = string.format(" · %d/%d done", done_n, total_n)
  local count_short = string.format(" · %d/%d", done_n, total_n)

  local bar_glyph = c.focused and "┃" or "▎"
  local left_end = frame:print(left_x, 1, bar_st(bar_glyph), meta_st(" "), title_st("TASKS")) - 1

  -- Right-aligned micro progress bar + optional non-auto theme badge
  local right_x = right_edge + 1
  if c.theme_mode ~= "auto" and w >= 36 then
    local tlbl = (c.theme_mode == "terminal") and "term" or c.theme_mode
    local tw = text_width(tlbl)
    if right_x - tw - 2 > left_end + 6 then
      right_x = right_x - tw
      frame:print(right_x, 1, sub_st(tlbl))
      right_x = right_x - 1
    end
  end

  local bar_w = 5
  if total_n > 0 and right_x - bar_w - 2 > left_end + text_width(count_short) + 1 then
    local filled = math.floor((done_n / total_n) * bar_w + 0.5)
    filled = clamp(filled, 0, bar_w)
    right_x = right_x - bar_w
    frame:print(right_x, 1,
      P.bar_fill(string.rep("━", filled)),
      P.bar_empty(string.rep("─", bar_w - filled)))
    right_x = right_x - 1
  end

  local room_for_count = right_x - left_end - 1
  if room_for_count >= text_width(count_full) then
    frame:print(left_end + 1, 1, meta_st(count_full))
  elseif room_for_count >= text_width(count_short) then
    frame:print(left_end + 1, 1, meta_st(count_short))
  end
end

local function draw_filter_bar(c, frame, m, P, abs_y)
  frame:fill(P.filter_bar)
  local left_x = m.rail_x
  local right_edge = m.right_edge
  c.hit.filter_y = abs_y

  local vis = visible_indices(c)
  local clr = " × "
  local clr_w = text_width(clr)
  local clr_x = right_edge - clr_w + 1
  if clr_x > left_x + 4 then
    frame:print(clr_x, 1, P.filter_dim(clr))
    c.hit.filter_clear = { clr_x, clr_x + clr_w - 1 }
  else
    clr_x = right_edge + 1
  end

  local cnt = string.format("%d/%d", #vis, #c.tasks)
  local cnt_w = text_width(cnt)
  local cnt_x = clr_x - cnt_w - 1
  if cnt_x > left_x + 6 then
    frame:print(cnt_x, 1, P.filter_dim(cnt))
  else
    cnt_x = clr_x
  end

  local x = left_x
  if c.tag_filter and c.tag_filter ~= "" then
    local chip = " " .. c.tag_filter .. " "
    local max_chip = math.max(3, cnt_x - x - 2)
    x = frame:print(x, 1, P.filter_chip_active(fit(chip, max_chip)))
    if x < cnt_x then x = frame:print(x, 1, P.filter_bar(" ")) end
  end

  local q = c.filter_query or ""
  if c.filter_mode or q ~= "" then
    local avail = math.max(1, cnt_x - x - 1)
    if avail >= 3 then
      x = frame:print(x, 1, P.filter_prompt("/ "))
      local qroom = math.max(1, cnt_x - x - (c.filter_mode and 2 or 1))
      if q == "" then
        if c.filter_mode then
          frame:print(x, 1, P.filter_prompt("▏"), P.filter_dim(fit("filter or #tag", math.max(0, qroom - 1))))
        end
      else
        local qfit = fit(q, qroom)
        if c.filter_mode then
          frame:print(x, 1, P.filter_bar(qfit), P.filter_prompt("▏"))
        else
          frame:print(x, 1, P.filter_bar(qfit))
        end
      end
    end
  end
end

local function draw_notice(c, frame, m, abs_y, P)
  frame:fill(P.surface_alt)
  local left_x = m.rail_x
  local max_w = math.max(1, m.right_edge - left_x + 1)
  c.hit.notice_y = abs_y
  if c.error then
    local msg = sanitize_display(c.error)
    local st = (P.mode == "terminal") and P.err or P.badge_err
    frame:print(left_x, 1, st(fit(" " .. msg .. " ", max_w)))
    return
  end
  if c.notice then
    local msg = sanitize_display(c.notice)
    if c.notice_is_undo and c.deleted_backup then
      local prefix, suffix = msg:match("^(.-)%s*·%s*(u undo)$")
      if prefix and suffix then
        local suf_w = text_width(" · ") + text_width(suffix)
        if max_w > suf_w + 4 then
          local pre_fit = fit(prefix, max_w - suf_w)
          frame:print(left_x, 1, P.notice_undo(pre_fit), P.notice_undo(" · "), P.notice_key(suffix))
          return
        end
      end
      frame:print(left_x, 1, P.notice_undo(fit(msg, max_w)))
    else
      frame:print(left_x, 1, P.notice(fit(msg, max_w)))
    end
  end
end

local function measure_hint_row(items, gap, pad_key)
  local total = 0
  for i = 1, #items do
    local it = items[i]
    if i > 1 then total = total + gap end
    local kw = text_width(it[1]) + (pad_key and 2 or 0)
    total = total + kw + 1 + text_width(it[2])
  end
  return total
end

local function draw_hint_row(frame, y, abs_y, start_x, items, gap, pad_key, btns, P)
  local x = start_x
  for i = 1, #items do
    local it = items[i]
    local key_s = pad_key and (" " .. it[1] .. " ") or it[1]
    local lbl_s = it[2]
    local w_seg = text_width(key_s) + 1 + text_width(lbl_s)
    if x + w_seg - 1 > frame.width then break end
    frame:print(x, y, P.foot_key(key_s), P.foot_label(" " .. lbl_s))
    if it[3] then
      btns[#btns + 1] = { x1 = x, x2 = x + w_seg - 1, y = abs_y, action = it[3] }
    end
    x = x + w_seg + gap
  end
end

local function draw_footer(c, frame, m, abs_y1, P)
  frame:fill(P.surface_alt)
  local w = frame.width
  local left_x = m.rail_x
  local avail = math.max(1, w - left_x + 1)
  local btns = {}
  c.hit.footer_y1 = abs_y1
  c.hit.footer_y2 = abs_y1 + 1
  c.hit.footer_btns = btns

  if c.help then
    local items = w >= 32
      and { { "↑↓", "scroll", nil }, { "? / Esc", "close", "close_help" } }
      or { { "↑↓", "scroll", nil }, { "Esc", "close", "close_help" } }
    draw_hint_row(frame, 1, abs_y1, left_x, items, 2, w >= 34, btns, P)
    return
  end

  if c.filter_mode then
    local items = w >= 30
      and { { "↵", "apply", "apply_filter" }, { "Esc", "clear", "clear_filter" } }
      or { { "↵", "ok", "apply_filter" }, { "Esc", "clr", "clear_filter" } }
    draw_hint_row(frame, 1, abs_y1, left_x, items, 2, w >= 32, btns, P)
    return
  end

  if c.editing then
    local items = w >= 28
      and { { "Enter", "save", "save" }, { "Esc", "cancel", "cancel" } }
      or { { "↵", "save", "save" }, { "Esc", "cancel", "cancel" } }
    local pad_key = measure_hint_row(items, 2, true) <= avail
    draw_hint_row(frame, 1, abs_y1, left_x, items, 2, pad_key, btns, P)
    return
  end

  local tiers = {
    {
      gap = 2, pad = true,
      r1 = { { "a", "add", "add" }, { "e", "edit", "edit" }, { "␣", "done", "toggle" }, { "p", "prio", "priority" }, { "d", "del", "delete" } },
      r2 = { { "/", "find", "filter" }, { "f", "tag", "tag_filter" }, { "K", "up", "move_up" }, { "J", "dn", "move_down" }, { "c", "theme", "theme" } },
    },
    {
      gap = 2, pad = false,
      r1 = { { "a", "add", "add" }, { "e", "edit", "edit" }, { "␣", "done", "toggle" }, { "p", "prio", "priority" }, { "d", "del", "delete" } },
      r2 = { { "/", "find", "filter" }, { "f", "tag", "tag_filter" }, { "K", "up", "move_up" }, { "J", "dn", "move_down" }, { "c", "theme", "theme" } },
    },
    {
      gap = 1, pad = false,
      r1 = { { "a", "add", "add" }, { "e", "edit", "edit" }, { "␣", "done", "toggle" }, { "p", "prio", "priority" }, { "d", "del", "delete" } },
      r2 = { { "/", "find", "filter" }, { "f", "tag", "tag_filter" }, { "K", "up", "move_up" }, { "J", "dn", "move_down" }, { "c", "theme", "theme" } },
    },
    {
      gap = 1, pad = false,
      r1 = { { "a", "add", "add" }, { "e", "ed", "edit" }, { "␣", "ok", "toggle" }, { "p", "P", "priority" }, { "d", "del", "delete" } },
      r2 = { { "/", "find", "filter" }, { "f", "tag", "tag_filter" }, { "K/J", "mv", nil }, { "c", "thm", "theme" } },
    },
  }
  local chosen = tiers[#tiers]
  for i = 1, #tiers do
    local t = tiers[i]
    if measure_hint_row(t.r1, t.gap, t.pad) <= avail and measure_hint_row(t.r2, t.gap, t.pad) <= avail then
      chosen = t
      break
    end
  end
  draw_hint_row(frame, 1, abs_y1, left_x, chosen.r1, chosen.gap, chosen.pad, btns, P)
  draw_hint_row(frame, 2, abs_y1 + 1, left_x, chosen.r2, chosen.gap, chosen.pad, btns, P)
end

local function draw_help(c, frame, m, P)
  frame:fill(P.help_bg)
  local hdr, rest = frame:cut_top(1)
  local x = m.rail_x
  hdr:fill(P.help_title)
  hdr:print(x, 1, P.help_title(fit("Tasks — Shortcuts", math.max(1, hdr.width - x))))

  local narrow = rest.width < 36
  local items = narrow and {
    { "j / k", "Move" },
    { "a / n", "Add task" },
    { "e / ↵", "Edit task" },
    { "Space/x", "Toggle done" },
    { "p", "Cycle priority" },
    { "/", "Filter tasks" },
    { "f", "Cycle #tag" },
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
    { "p", "Cycle priority (P1 / P2 / P3 / none)" },
    { "/", "Live filter by text or #tag" },
    { "f", "Cycle #tag filter pills" },
    { "d / BS / Del", "Delete task (10s undo)" },
    { "u", "Undo recent delete" },
    { "K / Alt+↑", "Move task up" },
    { "J / Alt+↓", "Move task down" },
    { "c", "Cycle theme (auto/dark/light/term)" },
    { "r", "Reload from disk" },
    { "Esc", "Clear filter / cancel edit" },
    { "? / q", "Toggle help / close pane" },
  }
  local avail = math.max(1, rest.height)
  local max_scr = math.max(1, #items - avail + 1)
  local scr = clamp(c.help_scroll or 1, 1, max_scr)
  c.help_scroll = scr
  c.help_max_scroll = max_scr
  local key_col = narrow and 9 or 16
  local y = 1
  for i = scr, #items do
    if y > rest.height then break end
    local it = items[i]
    local k_txt = rex.text.pad(fit(it[1], key_col - 1), key_col)
    local d_txt = fit(it[2], math.max(1, rest.width - x - key_col))
    rest:print(x, y, P.help_key(k_txt), P.help_text(d_txt))
    y = y + 1
  end
end

local function draw_body(c, frame, m, P)
  local w, h = frame.width, frame.height
  local rail_x = m.rail_x
  local left_x = m.left_x
  local text_x = m.text_x
  local text_w = m.text_w
  local row_x1 = m.row_x1
  local row_blank = string.rep(" ", m.row_w)
  local is_term = (P.mode == "terminal")
  local card_bg = (not is_term and P.raw) and P.raw.card_bg or "default"
  local card_fill = is_term and P.plain or theme.style{ fg = P.raw.fg_ink, bg = card_bg }
  local card_text = is_term and P.plain or theme.style{ fg = P.raw.fg_ink, bg = card_bg }
  local card_rail_idle = is_term and P.rail_idle or theme.style{ fg = P.raw.border, bg = card_bg }
  local card_rail_sel = c.focused and P.rail_active
    or (is_term and P.sel_row or theme.style{ fg = P.raw.border, bg = P.raw.surface_focus_bg })

  c.left_x = left_x
  c.text_w = text_w
  c.text_x = text_x
  c.list_h = h
  c.layout_m = m
  c.hit.check_x1 = left_x
  c.hit.check_x2 = left_x + m.prefix_w - 1
  c.hit.rail_x = w

  local rows, selected_range, cursor_visual_idx = build_visual_rows(c, m)
  c.total_rows = #rows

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
      -- Vertical breathing row on P.surface
    elseif r.is_empty_filter then
      frame:print(left_x, y, P.subtle(fit(r.text, math.max(1, m.right_edge - left_x + 1))))
    elseif r.is_add and not r.is_editing then
      local label_fit = fit("+ " .. r.text, math.max(1, m.row_w - 2))
      if r.selected then
        frame:print(row_x1, y, P.sel_row(row_blank))
        frame:print(rail_x, y, card_rail_sel(c.focused and "┃" or "▎"))
        frame:print(left_x, y, P.sel_text(label_fit))
      else
        local pill = " " .. label_fit .. " "
        local pfit = fit(pill, math.max(1, m.row_w))
        frame:print(row_x1, y, P.add_pill(pfit))
      end
    elseif r.is_editing then
      frame:print(row_x1, y, P.sel_row(row_blank))
      frame:print(rail_x, y, P.rail_active("┃"))
      if r.subline == 1 then
        local glyph = r.is_add and "+" or "☐"
        frame:print(left_x, y, P.sel_check_open(glyph))
      end
      if r.text ~= "" then
        frame:print(text_x, y, P.sel_row_bold(r.text))
      end
      if cursor_visual_idx == i then
        local rel = c.edit_cursor - r.offset
        local cx = text_x + text_width(r.text:sub(1, rel))
        local ch = rel < #r.text and adjacent(r.text, rel, false) or " "
        frame:print(cx, y, P.cursor(ch))
      end
    else
      if r.selected then
        frame:print(row_x1, y, P.sel_row(row_blank))
        frame:print(rail_x, y, card_rail_sel(c.focused and "┃" or "▎"))
      else
        if not is_term then
          frame:print(row_x1, y, card_fill(row_blank))
        end
        frame:print(rail_x, y, card_rail_idle("▎"))
      end

      if r.subline == 1 then
        if r.done then
          frame:print(left_x, y, (r.selected and P.sel_check_done or P.check_done)("✓"))
        elseif r.selected then
          frame:print(left_x, y, P.sel_check_open("☐"))
        else
          frame:print(left_x, y, P.check_open("☐"))
        end
      end

      local tx = text_x
      if r.subline == 1 and r.priority and r.badge_lbl then
        local pst
        if r.priority == "P1" then
          pst = r.selected and P.prio_p1_sel or P.prio_p1
        elseif r.priority == "P2" then
          pst = r.selected and P.prio_p2_sel or P.prio_p2
        else
          pst = r.selected and P.prio_p3_sel or P.prio_p3
        end
        frame:print(tx, y, pst(r.badge_lbl))
        tx = tx + r.badge_slot
      end

      if r.text ~= "" then
        if r.done then
          local dst = r.selected and P.sel_done_text or P.done_text
          frame:print(tx, y, dst(r.text))
        else
          local base_st = r.selected and P.sel_text or card_text
          local tag_st = r.selected and P.tag_chip_sel or P.tag_chip
          print_styled_task_line(frame, tx, y, r.text, base_st, tag_st)
        end
      end
    end
  end
  c.rendered_rows = rendered

  if #rows > h then
    draw_scrollbar(frame, w, 1, h, #rows, c.scroll_row, P)
  end
end

local function draw(self, frame)
  local c = self.cache
  local w, h = frame.width, frame.height
  local P = get_palette(c)
  c.hit = {}
  c.last_width, c.last_height = w, h

  frame:fill(P.surface)
  if w < 5 or h < 4 then
    frame:print(1, 1, P.strong(fit("TASKS", math.max(1, w))))
    return
  end

  local m = layout_metrics(w, h)
  local rest = frame
  local head
  head, rest = rest:cut_top(1)
  draw_header(c, head, m, P)

  local body_top = 2
  if is_filter_active(c) and rest.height > 3 then
    local fbar
    fbar, rest = rest:cut_top(1)
    draw_filter_bar(c, fbar, m, P, body_top)
    body_top = body_top + 1
  elseif m.hdr_gap > 0 and rest.height > 4 then
    _, rest = rest:cut_top(m.hdr_gap)
    body_top = body_top + m.hdr_gap
  end

  local foot
  rest, foot = rest:cut_bottom(2)
  local foot_y1 = h - 1

  local has_notice = (c.error ~= nil) or (c.notice ~= nil)
  if has_notice and rest.height > 1 then
    local nbar
    rest, nbar = rest:cut_bottom(1)
    draw_notice(c, nbar, m, foot_y1 - 1, P)
  end

  c.hit.body_top = body_top
  c.hit.body_bot = body_top + rest.height - 1

  if c.help then
    c.rendered_rows = {}
    draw_help(c, rest, m, P)
  else
    draw_body(c, rest, m, P)
  end
  draw_footer(c, foot, m, foot_y1, P)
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
  local vis = visible_indices(c)
  local total = #vis + 1
  local cur_pos = total
  if not c.on_add_row and c.selected_index then
    for i = 1, #vis do
      if vis[i] == c.selected_index then
        cur_pos = i
        break
      end
    end
  end
  local next_pos = clamp(cur_pos + delta, 1, total)
  if next_pos == total then
    c.on_add_row = true
    c.selected_index = nil
  else
    c.on_add_row = false
    c.selected_index = vis[next_pos]
  end
  c.follow_selection = true
end

local function handle_filter_key(c, ev)
  local k = ev.key or ""
  local ch = ev.text or ""
  if k == "esc" then
    c.filter_mode = false
    c.filter_query = ""
    c.tag_filter = nil
    normalize_selection(c)
    c.follow_selection = true
    return true
  elseif k == "enter" then
    c.filter_mode = false
    normalize_selection(c)
    c.follow_selection = true
    return true
  elseif k == "backspace" then
    if #(c.filter_query or "") > 0 then
      c.filter_query = drop_last_utf8(c.filter_query)
      normalize_selection(c)
      c.follow_selection = true
    end
    return true
  elseif k == "ctrl+u" then
    c.filter_query = ""
    normalize_selection(c)
    c.follow_selection = true
    return true
  elseif k == "ctrl+w" then
    local q = c.filter_query or ""
    if #q > 0 then
      c.filter_query = q:gsub("%S*%s*$", "")
      normalize_selection(c)
      c.follow_selection = true
    end
    return true
  elseif k == "up" or k == "down" then
    move_selection(c, k == "up" and -1 or 1)
    return true
  elseif k == "space" and not ev.ctrl and not ev.alt and not ev.meta and not ev.super then
    c.filter_query = (c.filter_query or "") .. " "
    normalize_selection(c)
    c.follow_selection = true
    return true
  elseif ch ~= "" and not ev.ctrl and not ev.alt and not ev.meta and not ev.super and ch:byte(1) >= 0x20 and ch ~= "\x7f" then
    local cleaned = store.sanitize_text(ch)
    if cleaned and cleaned ~= "" then
      c.filter_query = (c.filter_query or "") .. cleaned
      normalize_selection(c)
      c.follow_selection = true
    end
    return true
  end
  return false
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

  if c.filter_mode then
    return handle_filter_key(c, ev)
  end

  if k == "esc" then
    if (c.filter_query or "") ~= "" or c.tag_filter ~= nil then
      c.filter_query = ""
      c.tag_filter = nil
      normalize_selection(c)
      c.follow_selection = true
    elseif c.notice and not c.notice_is_undo then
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
  if ch == "/" then
    c.filter_mode = true
    return true
  end
  if ch == "f" then
    return cycle_tag_filter(c)
  end
  if ch == "c" then
    cycle_theme_mode(c)
    return true
  end
  if ch == "p" then
    cycle_priority_selected(self)
    return true
  end
  if ch == "K" or (k == "k" and ev.shift) or k == "alt+up" or (k == "up" and ev.alt) then
    move_selected(self, -1)
    return true
  end
  if ch == "J" or (k == "j" and ev.shift) or k == "alt+down" or (k == "down" and ev.alt) then
    move_selected(self, 1)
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
    if c.on_add_row or not selected_task(c) then
      start_add(c)
    else
      start_edit(c)
    end
    return true
  end
  if (k == "space" or ch == " " or ch == "x") and not ev.ctrl and not ev.alt and not ev.meta and not ev.super then
    if not c.on_add_row and c.selected_index then
      toggle_task(self, c.selected_index)
    end
    return true
  end
  if ch == "d" or k == "backspace" or k == "delete" then
    delete_selected(self)
    return true
  end
  if ch == "u" then
    undo_delete(self)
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
    if not c.on_add_row and c.selected_index then toggle_task(self, c.selected_index) end
  elseif action == "priority" then
    cycle_priority_selected(self)
  elseif action == "delete" then
    delete_selected(self)
  elseif action == "move_up" then
    move_selected(self, -1)
  elseif action == "move_down" then
    move_selected(self, 1)
  elseif action == "filter" then
    c.filter_mode = true
  elseif action == "tag_filter" then
    cycle_tag_filter(c)
  elseif action == "apply_filter" then
    c.filter_mode = false
    normalize_selection(c)
  elseif action == "clear_filter" then
    c.filter_mode = false
    c.filter_query = ""
    c.tag_filter = nil
    normalize_selection(c)
  elseif action == "theme" then
    cycle_theme_mode(c)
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
  local m = c.layout_m or layout_metrics(c.last_width or 40, c.last_height or 20)
  local rows = build_visual_rows(c, m)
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

  if c.help then
    if ev.kind == "wheel" and ev.dy and ev.dy ~= 0 then
      local max_scr = c.help_max_scroll or 1
      c.help_scroll = clamp((c.help_scroll or 1) + (ev.dy > 0 and 2 or -2), 1, max_scr)
      return true
    end
    if ev.kind == "press" and ev.button == "left" then
      c.help = false
      c.help_scroll = 1
      return true
    end
    return false
  end

  local hit = c.hit or {}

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

  c.focused = true

  -- Filter bar click
  if hit.filter_y and y == hit.filter_y then
    local fc = hit.filter_clear
    if fc and x >= fc[1] and x <= fc[2] then
      c.filter_mode = false
      c.filter_query = ""
      c.tag_filter = nil
      normalize_selection(c)
    else
      c.filter_mode = true
    end
    return true
  end

  -- Undo notice click
  if hit.notice_y and y == hit.notice_y then
    if c.deleted_backup and not c.error and c.notice_is_undo then
      undo_delete(self)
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
    local m = c.layout_m or layout_metrics(c.last_width or 40, c.last_height or 20)
    local rows = build_visual_rows(c, m)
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
  if not row or row.is_spacer or row.is_empty_filter then return false end

  if c.editing then
    if row.is_editing then
      local rel_col = math.max(0, x - (c.text_x or 5))
      local part = rel_col == 0 and "" or truncate(row.text, rel_col)
      c.edit_cursor = clamp(row.offset + #part, 0, #c.edit_text)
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
    toggle_task(self, idx)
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
  local vis = visible_indices(c)
  return {
    studio = c.studio == true,
    theme_mode = c.theme_mode or "auto",
    focused = c.focused == true,
    mode = c.editing and "edit" or (c.help and "help" or (c.filter_mode and "filter" or "list")),
    count = #c.tasks,
    done_count = count_done(c.tasks),
    filter = {
      active = is_filter_active(c),
      typing = c.filter_mode == true,
      query = c.filter_query or "",
      tag = c.tag_filter,
      visible_count = #vis,
    },
    available_tags = rex.json.array(collect_tags(c.tasks)),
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
    help = c.help == true,
    last_width = c.last_width,
    last_height = c.last_height,
    tasks = rex.json.array(info_tasks_copy(c.tasks)),
  }
end

rex.block_type{
  name = "com.rexue.tasks.view",
  title = "Tasks",
  description = "Studio global Markdown task checklist with priority, tags, and live filtering.",
  create = function(self, options)
    local c = self.cache
    local opts = (type(options) == "table" and options) or (type(self.options) == "table" and self.options) or {}
    local store_dir = opts.dir or store.default_dir()
    c.store = store.open(store_dir)
    c.studio = (opts.studio == true)
    c.theme_mode = theme.normalize_mode(opts.theme_mode)
    c.focused = true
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
    c.filter_mode = false
    c.filter_query = ""
    c.tag_filter = nil
    c.sibling_dirty = false
    c.scroll_row = 1
    c.anchor_id = nil
    c.anchor_subline = 1
    c.follow_selection = true
    c.help = false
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
    task_instances[self.id] = self
    if reload(c) then
      if #c.tasks > 0 then
        c.selected_index = 1
        c.on_add_row = false
      end
    end
  end,
  close = function(self)
    task_instances[self.id] = nil
    clear_deleted_backup(self.cache)
  end,
  methods = {
    info = {
      description = "Report Tasks list, studio/theme/filter, selection, scroll, and editing state.",
      run = info,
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
    set_theme_mode = {
      description = "Set or cycle the Tasks palette mode (auto, dark, light, terminal).",
      args = { mode = "string?" },
      run = function(self, args)
        local mode = cycle_theme_mode(self.cache, args and args.mode or nil)
        self:redraw()
        return { theme_mode = mode }
      end,
    },
  },
  key = handle_key,
  on = {
    focus = function(self, ev)
      local c = self.cache
      if type(ev) == "table" and ev.focused ~= nil then
        c.focused = ev.focused == true
      elseif type(ev) == "boolean" then
        c.focused = ev
      end
      self:redraw()
    end,
    mouse = handle_mouse,
    paste = function(self, ev)
      local c = self.cache
      if not ev or type(ev.text) ~= "string" or ev.text == "" then return false end
      if c.editing then
        return insert_edit_text(c, ev.text)
      end
      if c.filter_mode then
        local cleaned = store.sanitize_text(ev.text)
        if cleaned and cleaned ~= "" then
          c.filter_query = (c.filter_query or "") .. cleaned
          normalize_selection(c)
          c.follow_selection = true
          return true
        end
      end
      return false
    end,
  },
  draw = draw,
}
