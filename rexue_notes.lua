-- Native Notes block. Page 1 is the note list; Page 2 is the full-pane
-- Markdown preview; the editor owns a raw Markdown buffer. The list and
-- preview are projections of that buffer and never become the saved text.
local dir = rex.fs.script_dir()
local store = dofile(dir .. "/rexue_notes_store.lua")
local markdown = dofile(dir .. "/rexue_notes_markdown.lua")
local width, truncate = rex.text.width, rex.text.truncate

local INLINE_LIST_WIDTH = 88
local UNDO_LIMIT = 100
local UNDO_COALESCE_SEC = 0.8
local DELETE_UNDO_SEC = 10.0
local DOUBLE_CLICK_SEC = 0.45
local rejected_input = "Input rejected. Use UTF-8 text without control characters."

local function clamp(n, low, high)
  if high < low then return low end
  return math.max(low, math.min(n, high))
end

local function fit(s, n)
  if not s or n <= 0 then return "" end
  if width(s) <= n then return s end
  return n == 1 and "…" or truncate(s, n - 1) .. "…"
end

local function selected(c)
  return c.notes[c.index]
end

local function clear_deleted_backup(c)
  if c.undo_delete_timer then c.undo_delete_timer:stop(); c.undo_delete_timer = nil end
  c.deleted_backup = nil
end

local function stop_timer(c)
  if c.timer then c.timer:stop(); c.timer = nil end
end

local function reset_history(c)
  c.undo_stack = {}
  c.redo_stack = {}
  c.last_edit_time = 0
  c.last_edit_kind = nil
end

local function select_note(c, index, mode)
  c.index, c.mode = index, mode
  if mode ~= "list" then c.filter_mode = false end
  if mode == "edit" and not index then c.filter_query = "" end
  c.text = selected(c) and selected(c).text or ""
  c.cursor, c.column, c.top, c.scroll = #c.text, nil, 1, 1
  c.confirm_delete, c.notice = false, nil
  c.notice_is_undo = false
  c.list_scroll_pinned, c.top_pinned = false, false
  c.src_cache = nil
  c.last_click = nil
  reset_history(c)
end

local function line_start_0(text, pos)
  local i = pos
  while i > 0 do
    if text:byte(i) == 10 then return i end
    i = i - 1
  end
  return 0
end

local function bump_notes(c)
  c.notes_ver = (c.notes_ver or 0) + 1
  c.vis_cache = nil
end

local function visible_notes(c)
  local q = (c.filter_query or ""):lower()
  local dirty_sig = c.dirty and c.text or nil
  local vc = c.vis_cache
  if vc and vc.ver == (c.notes_ver or 0) and vc.q == q and vc.dirty_idx == (c.dirty and c.index or -1) and vc.dirty_text == dirty_sig then
    return vc.out
  end
  local out = {}
  if q == "" then
    for i, note in ipairs(c.notes) do
      out[i] = { note = note, index = i }
    end
  else
    for i, note in ipairs(c.notes) do
      local low
      if c.index == i and c.dirty then
        low = c.text:lower()
      else
        low = note._lower
        if not low then
          low = note.text:lower()
          note._lower = low
        end
      end
      if low:find(q, 1, true) then
        out[#out + 1] = { note = note, index = i }
      end
    end
  end
  c.vis_cache = { ver = c.notes_ver or 0, q = q, dirty_idx = c.dirty and c.index or -1, dirty_text = dirty_sig, out = out }
  return out
end

-- A filtered list may only act on a visible result. After removal, prefer
-- the next match at the old position, then the preceding match.
local function ensure_filtered_selection(c, removed_index)
  local vis = visible_notes(c)
  local target = vis[1]
  for _, item in ipairs(vis) do
    if removed_index then
      target = item
      if item.index >= removed_index then break end
    elseif item.index == c.index then
      return
    end
  end
  select_note(c, target and target.index, "list")
end

local function save(c, copy)
  stop_timer(c)
  if not c.dirty then return true end
  local id
  if not copy and selected(c) then id = selected(c).id end
  local record, err = c.store:save(id, c.text)
  if not record then
    c.error = err
    return false
  end
  if id then table.remove(c.notes, c.index) end
  table.insert(c.notes, 1, record)
  c.index, c.dirty, c.error = 1, false, nil
  bump_notes(c)
  return true
end

local function refresh(c)
  -- list() also updates the store's conflict baseline. Never advance it past
  -- an unsaved local edit, including when the palette reopens this block.
  if not save(c) then return end
  local notes, err = c.store:list({ force = true })
  if not notes then c.error = err; return end
  local old = selected(c)
  c.notes, c.error, c.confirm_delete = notes, nil, false
  bump_notes(c)
  if old then
    for i, note in ipairs(notes) do
      if note.id == old.id then
        -- The store has accepted this version as its new conflict baseline.
        -- Undo and redo from the old version would now overwrite it silently.
        if note.text ~= old.text then
          reset_history(c)
          c.column, c.last_click = nil, nil
          c.src_cache, c.stats_cache, c.dirty_summary_cache = nil, nil, nil
        end
        c.index, c.text = i, note.text
        c.cursor = utf8.offset(c.text, 0, math.min(c.cursor, #c.text) + 1) - 1
        if c.mode == "list" then ensure_filtered_selection(c) end
        return
      end
    end
    if c.mode == "edit" then
      -- Never reinterpret the next keystrokes as commands on a different note.
      select_note(c, nil, "edit")
      c.notice = "Note deleted elsewhere. Start typing a new note."
    else
      ensure_filtered_selection(c, c.index)
    end
  elseif c.mode == "list" then
    ensure_filtered_selection(c)
  end
end

local function schedule_save(self, c)
  if not c.timer then
    c.timer = self:after(0.35, function()
      c.timer = nil
      save(c)
      self:redraw()
    end)
  end
end

local function show_list(c, filtering)
  -- Filter changes can replace the selected buffer immediately.
  if not save(c) then return false end
  c.mode, c.filter_mode = "list", filtering == true
  ensure_filtered_selection(c)
  return true
end

local function leave_edit(c)
  if selected(c) or c.dirty then
    if save(c) then
      c.mode, c.scroll = "preview", 1
      return true
    end
    return false
  end
  return show_list(c)
end

local function start_edit(c)
  if not selected(c) then return false end
  c.filter_mode, c.mode, c.top_pinned = false, "edit", false
  return true
end

local function start_delete(c)
  if not selected(c) or not save(c) then return false end
  c.confirm_delete = true
  return true
end

local function remove(self)
  local c = self.cache
  local cur = selected(c)
  if not cur then return end
  local backup_text = cur.text
  local backup_title = markdown.summary(backup_text)
  local ok, err = c.store:delete(cur.id)
  if not ok then c.error = err; return end
  table.remove(c.notes, c.index)
  bump_notes(c)
  c.error = nil
  ensure_filtered_selection(c, c.index)
  clear_deleted_backup(c)
  c.deleted_backup = { text = backup_text, title = backup_title }
  c.notice = 'Deleted "' .. fit(backup_title, 28) .. '"  ·  u undo'
  c.notice_is_undo = true
  c.undo_delete_timer = self:after(DELETE_UNDO_SEC, function()
    c.undo_delete_timer = nil
    c.deleted_backup = nil
    if c.notice_is_undo then c.notice = nil; c.notice_is_undo = false end
    self:redraw()
  end)
end

local function undo_delete(c)
  if not c.deleted_backup then return false end
  if not save(c) then return true end
  local record, err = c.store:save(nil, c.deleted_backup.text)
  if not record then
    -- Once recovery was requested, keep the only copy available for retry.
    if c.undo_delete_timer then c.undo_delete_timer:stop(); c.undo_delete_timer = nil end
    c.error = err
    c.notice = nil
    c.notice_is_undo = false
    return true
  end
  local prev_mode = c.mode
  clear_deleted_backup(c)
  table.insert(c.notes, 1, record)
  bump_notes(c)
  c.error = nil
  select_note(c, 1, prev_mode == "preview" and "preview" or "list")
  c.notice = "Restored note"
  c.notice_is_undo = false
  return true
end

local function now_sec()
  if type(rex) == "table" and type(rex.time) == "table" and type(rex.time.monotonic) == "function" then
    return rex.time.monotonic()
  end
  return os.time()
end

local function push_undo(c, kind, first, last, insert_text)
  local now = now_sec()
  local contiguous = true
  if kind == "insert" and c.last_edit_pos ~= nil then
    contiguous = (first == c.last_edit_pos)
  elseif kind == "delete" and c.last_edit_pos ~= nil then
    contiguous = (last == c.last_edit_pos)
  end
  local coalesce = kind and (kind == "insert" or kind == "delete")
    and contiguous and c.last_edit_kind == kind and (now - (c.last_edit_time or 0)) < UNDO_COALESCE_SEC
  if not coalesce then
    c.undo_stack = c.undo_stack or {}
    c.undo_stack[#c.undo_stack + 1] = { text = c.text, cursor = c.cursor }
    if #c.undo_stack > UNDO_LIMIT then table.remove(c.undo_stack, 1) end
  end
  c.redo_stack = {}
  c.last_edit_time = now
  c.last_edit_kind = kind
  if first and insert_text then
    c.last_edit_pos = first + #insert_text
  else
    c.last_edit_pos = nil
  end
end

local function apply_text(self, c, text, cursor)
  c.text, c.cursor, c.column, c.top_pinned = text, clamp(cursor, 0, #text), nil, false
  local original = selected(c)
  c.dirty = original and text ~= original.text or not original and text:find("%S") ~= nil
  if not c.dirty then stop_timer(c); c.error = nil; return end
  schedule_save(self, c)
end

local function do_undo(self)
  local c = self.cache
  if not c.undo_stack or #c.undo_stack == 0 then return true end
  local snap = table.remove(c.undo_stack)
  c.redo_stack = c.redo_stack or {}
  c.redo_stack[#c.redo_stack + 1] = { text = c.text, cursor = c.cursor }
  c.last_edit_kind = nil
  apply_text(self, c, snap.text, snap.cursor)
  return true
end

local function do_redo(self)
  local c = self.cache
  if not c.redo_stack or #c.redo_stack == 0 then return true end
  local snap = table.remove(c.redo_stack)
  c.undo_stack = c.undo_stack or {}
  c.undo_stack[#c.undo_stack + 1] = { text = c.text, cursor = c.cursor }
  c.last_edit_kind = nil
  apply_text(self, c, snap.text, snap.cursor)
  return true
end

local function change(self, first, last, insert_text, kind)
  local c = self.cache
  local text = c.text:sub(1, first) .. insert_text .. c.text:sub(last + 1)
  if text == c.text then
    c.cursor, c.column, c.top_pinned = first + #insert_text, nil, false
    return
  end
  if not kind then
    -- Count UTF-8 codepoints so multi-byte CJK typing coalesces like ASCII.
    local cp_len = utf8.len(insert_text)
    if cp_len == 1 and first == last and insert_text ~= "\n" then kind = "insert"
    elseif #insert_text == 0 and last - first <= 4 then kind = "delete"
    else kind = "other" end
  end
  push_undo(c, kind, first, last, insert_text)
  -- A Rex submit sends Enter immediately after its paste.
  if insert_text ~= "\n" or c.notice ~= rejected_input then c.notice = nil; c.notice_is_undo = false end
  apply_text(self, c, text, first + #insert_text)
end

local function insert(self, text, kind)
  local c = self.cache
  if not text or text == "" then return false end
  text = text:gsub("\r\n", "\n"):gsub("\r", "\n")
  if not utf8.len(text) or text:find("[%z\1-\8\11-\31\127]") or text:find("\194[\128-\159]") then
    c.notice = rejected_input
    c.notice_is_undo = false
    return true
  end
  change(self, c.cursor, c.cursor, text, kind)
  return true
end

local function doc_stats(c)
  if c.mode == "edit" and c.src_cache and c.src_cache.text == c.text then
    return { words = c.src_cache.words, lines = c.src_cache.lines }
  end
  if not c.stats_cache or c.stats_cache.text ~= c.text then
    c.stats_cache = { text = c.text, stats = markdown.stats(c.text) }
  end
  return c.stats_cache.stats
end

-- Offsets are zero-based byte positions between UTF-8 characters. Screen
-- columns are measured by Rex, including wide glyphs and combining marks.
local function rows(c)
  local edit = c.mode == "edit"
  local columns = math.max(2, (c.columns or 60) - (edit and 1 or 0))
  local layout = c.layout
  if not layout or layout.edit ~= edit or layout.text ~= c.text or layout.columns ~= columns then
    if edit then
      local r, sc = markdown.source_incremental(c.src_cache, c.text, columns)
      sc.text = c.text
      c.src_cache = sc
      c.stats_cache = { text = c.text, stats = { words = sc.words, lines = sc.lines } }
      layout = { edit = true, text = c.text, columns = columns, rows = r }
    else
      layout = { edit = false, text = c.text, columns = columns, rows = markdown.preview(c.text, columns) }
    end
    c.layout = layout
  end
  return layout.rows
end

local function cursor_row(c, lines)
  local low, high = 1, #lines
  while low < high do
    local mid = math.ceil((low + high) / 2)
    if lines[mid].offset <= c.cursor then low = mid else high = mid - 1 end
  end
  return low
end

-- Use the same grapheme boundaries as Rex's renderer. A cell may include
-- combining marks, emoji modifiers or a joined sequence of code points.
local function adjacent(text, pos, backwards)
  local fragment, clip
  if backwards then
    fragment = text:sub(utf8.offset(text, -16, pos + 1) or 1, pos)
    clip = rex.text.truncate_left
  else
    local after = utf8.offset(text, 17, pos + 1) or #text + 1
    fragment = text:sub(pos + 1, after - 1)
    clip = truncate
  end
  fragment = markdown.display(fragment)
  local glyph = clip(fragment, 1)
  if glyph ~= "" then return glyph end
  glyph = clip(fragment, 2)
  if glyph ~= "" then return glyph end
  -- Fallback for >2-column graphemes so cursor/delete can never stall.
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
  -- Treat CJK/Unicode punctuation and symbols as word boundaries.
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

local function drop_last_utf8(s)
  if not s or #s == 0 then return "" end
  local p = utf8.offset(s, -1)
  if not p then return "" end
  return s:sub(1, p - 1)
end

local function byte_offset_of_line(text, line_no)
  if not line_no or line_no <= 1 then return 0 end
  local count, pos = 1, 1
  while pos <= #text do
    local nl = text:find("\n", pos, true)
    if not nl then break end
    count = count + 1
    if count == line_no then return nl end
    pos = nl + 1
  end
  return #text
end

local function place(c, lines, i, column)
  local row = lines[i]
  local part = column <= 0 and "" or truncate(row.text, column)
  c.cursor = row.offset + #part
  if lines[i + 1] and c.cursor == lines[i + 1].offset then
    c.cursor = c.cursor - #adjacent(c.text, c.cursor, true)
  end
end

local function move(c, delta)
  local lines = rows(c)
  local i = cursor_row(c, lines)
  c.column = c.column or width(lines[i].text:sub(1, c.cursor - lines[i].offset))
  c.top_pinned = false
  place(c, lines, clamp(i + delta, 1, #lines), c.column)
end

local function handle_enter(self)
  local c = self.cache
  local pos = c.cursor
  local line_start = line_start_0(c.text, pos)
  local line_end = (c.text:find("\n", pos + 1, true) or #c.text + 1) - 1
  local at_line_end = pos == line_end
  local before = c.text:sub(line_start + 1, pos)
  -- Task item continuation
  local t_ind, t_bul, t_sp, t_rest = markdown.task_prefix(before)
  if t_bul and (at_line_end or markdown.task_prefix(c.text:sub(line_start + 1, line_end))) then
    local ctx = markdown.line_context(c.text, pos)
    if not ctx.in_fence then
      if t_rest == "" and at_line_end then
        change(self, line_start, pos, "", "other")
      else
        change(self, pos, pos, "\n" .. t_ind .. t_bul .. t_sp .. "[ ] ", "other")
      end
      return true
    end
  end
  -- Bullet item continuation
  local b_ind, b_bul, b_sp, b_rest = before:match("^(%s*)([-*+])(%s+)(.*)$")
  if b_bul then
    local ctx = markdown.line_context(c.text, pos)
    if not ctx.in_fence then
      if b_rest == "" and at_line_end then
        change(self, line_start, pos, "", "other")
      else
        change(self, pos, pos, "\n" .. b_ind .. b_bul .. b_sp, "other")
      end
      return true
    end
  end
  -- Ordered list continuation
  local o_ind, o_num, o_del, o_rest = before:match("^(%s*)(%d+)([.)]%s+)(.*)$")
  if o_num then
    local ctx = markdown.line_context(c.text, pos)
    if not ctx.in_fence then
      if o_rest == "" and at_line_end then
        change(self, line_start, pos, "", "other")
      else
        change(self, pos, pos, "\n" .. o_ind .. tostring(tonumber(o_num) + 1) .. o_del, "other")
      end
      return true
    end
  end
  return insert(self, "\n", "other")
end

local function edit_key(self, ev)
  local c, k = self.cache, ev.key
  local pos = c.cursor
  if k == "up" or k == "down" or k == "pageup" or k == "pagedown" then
    move(c, k == "up" and -1 or k == "down" and 1 or k == "pageup" and -c.height or c.height)
    return true
  end
  if k == "ctrl+z" then return do_undo(self) end
  if k == "ctrl+y" or k == "ctrl+shift+z" then return do_redo(self) end
  if k == "tab" or k == "backtab" or k == "shift+tab" then
    local ctx = markdown.line_context(c.text, pos)
    if ctx.in_fence or ctx.is_list then
      c.column = nil
      if k == "tab" then
        if ctx.in_fence then
          change(self, pos, pos, "  ", "other")
        else
          change(self, ctx.line_start, ctx.line_start, "  ", "other")
          c.cursor = pos + 2
        end
      else
        local lead = ctx.line:match("^\t") or ctx.line:match("^( ? ?)")
        if lead and #lead > 0 then
          change(self, ctx.line_start, ctx.line_start + #lead, "", "other")
          c.cursor = math.max(ctx.line_start, pos - #lead)
        end
      end
      return true
    elseif k == "tab" then
      show_list(c)
      return true
    end
    return true
  end
  c.column = nil
  c.top_pinned = false
  if k == "left" and (ev.alt or ev.ctrl) or k == "alt+left" or k == "ctrl+left" then
    c.cursor = word_prev(c.text, pos)
  elseif k == "right" and (ev.alt or ev.ctrl) or k == "alt+right" or k == "ctrl+right" then
    c.cursor = word_next(c.text, pos)
  elseif k == "ctrl+w" or k == "alt+backspace" or (k == "backspace" and ev.alt) then
    if pos > 0 then
      local prev = word_prev(c.text, pos)
      change(self, prev, pos, "", "other")
    end
  elseif k == "ctrl+u" then
    local line_start = line_start_0(c.text, pos)
    if pos > line_start then change(self, line_start, pos, "", "other") end
  elseif k == "ctrl+k" then
    local line_end = (c.text:find("\n", pos + 1, true) or #c.text + 1) - 1
    if line_end > pos then change(self, pos, line_end, "", "other") end
  elseif k == "left" or k == "backspace" then
    if pos > 0 then
      local prev = pos - #adjacent(c.text, pos, true)
      if k == "left" then c.cursor = prev else change(self, prev, pos, "") end
    end
  elseif k == "right" or k == "delete" then
    if pos < #c.text then
      local after = pos + #adjacent(c.text, pos)
      if k == "right" then c.cursor = after else change(self, pos, after, "") end
    end
  elseif k == "home" or k == "ctrl+a" then
    c.cursor = line_start_0(c.text, pos)
  elseif k == "end" or k == "ctrl+e" then
    c.cursor = (c.text:find("\n", pos + 1, true) or #c.text + 1) - 1
  elseif k == "ctrl+home" then c.cursor = 0
  elseif k == "ctrl+end" then c.cursor = #c.text
  elseif k == "enter" then return handle_enter(self)
  elseif ev.ctrl or ev.alt or ev.meta or ev.super or (k and k:match("^%a+%+")) then return false
  else return insert(self, ev.text) end
  return true
end

local function browse(c, delta)
  if c.mode == "list" then
    local vis = visible_notes(c)
    if #vis > 0 then
      local pos = 1
      for i, item in ipairs(vis) do
        if item.index == c.index then pos = i; break end
      end
      local target = vis[clamp(pos + delta, 1, #vis)]
      if target then select_note(c, target.index, "list") end
    end
  else
    c.scroll = clamp(c.scroll + delta, 1, #rows(c) - c.height + 1)
  end
end

local function toggle_task_line(self, line_no)
  local c = self.cache
  local cur = selected(c)
  if not cur then return false end
  local updated = markdown.toggle_task(c.text, line_no)
  if not updated then return false end
  push_undo(c, "task")
  c.mode, c.filter_mode = "preview", false
  c.text = updated
  c.dirty = updated ~= cur.text
  save(c)
  return true
end

local function toggle_visible_task(self)
  local c = self.cache
  if not selected(c) then return false end
  local lines = rows(c)
  for i = c.scroll, math.min(#lines, c.scroll + c.height - 1) do
    if lines[i].task_line then
      return toggle_task_line(self, lines[i].task_line)
    end
  end
  return false
end

local function handle_filter_key(self, ev)
  local c, k = self.cache, ev.key or ""
  local ch = ev.text or ""
  if k == "esc" then
    c.filter_mode = false
    c.filter_query = ""
    ensure_filtered_selection(c)
    return true
  elseif k == "enter" then
    ensure_filtered_selection(c)
    if selected(c) then c.filter_mode, c.mode, c.scroll = false, "preview", 1 end
    return true
  elseif k == "backspace" then
    if #(c.filter_query or "") > 0 then
      c.filter_query = drop_last_utf8(c.filter_query)
      ensure_filtered_selection(c)
    end
    return true
  elseif k == "ctrl+u" then
    c.filter_query = ""
    ensure_filtered_selection(c)
    return true
  elseif k == "ctrl+w" then
    local q = c.filter_query or ""
    if #q > 0 then
      c.filter_query = q:gsub("%S*%s*$", "")
      ensure_filtered_selection(c)
    end
    return true
  elseif k == "up" or k == "down" then
    local prev_mode = c.mode
    c.mode = "list"
    browse(c, k == "up" and -1 or 1)
    c.mode = prev_mode
    return true
  elseif ch ~= "" and not ev.ctrl and not ev.alt and not ev.meta and not ev.super and ch:byte(1) >= 0x20 and ch ~= "\x7f" then
    c.filter_query = (c.filter_query or "") .. ch
    ensure_filtered_selection(c)
    return true
  end
  return false
end

local function handle_key(self, ev)
  local c, k = self.cache, ev.key or ""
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

  if c.confirm_delete then
    c.confirm_delete = false
    if ch == "y" then remove(self) end
    return true
  end

  if c.filter_mode then
    return handle_filter_key(self, ev)
  end

  if k == "ctrl+s" then
    if c.dirty then save(c) else refresh(c) end
    return true
  elseif k == "ctrl+g" and c.error and c.dirty and selected(c) then
    if save(c, true) then refresh(c) end
    return true
  elseif k == "ctrl+n" or (c.mode ~= "edit" and ch == "n") then
    if save(c) then select_note(c, nil, "edit") end
    return true
  elseif k == "esc" then
    if c.mode == "edit" then
      leave_edit(c)
    elseif c.mode == "preview" then
      show_list(c)
    elseif (c.filter_query or "") ~= "" then
      c.filter_query = ""
      ensure_filtered_selection(c)
    end
    return true
  elseif c.mode == "edit" then
    return edit_key(self, ev)
  elseif ch == "?" then
    c.help = true
    return true
  elseif ch == "/" then
    show_list(c, true)
    return true
  elseif ch == "c" then
    c.scheme = c.scheme == "auto" and "dark" or c.scheme == "dark" and "light" or "auto"
    c.notice = "Theme: " .. c.scheme
    c.notice_is_undo = false
    return true
  elseif ch == "u" and c.deleted_backup then
    return undo_delete(c)
  elseif ch == "x" and c.mode == "preview" then
    return toggle_visible_task(self)
  elseif ch == "q" then
    if save(c) then self:close() end
    return true
  elseif ch == "r" then
    refresh(c)
    return true
  elseif ch == "d" then
    start_delete(c)
    return true
  elseif ch == "e" then
    start_edit(c)
    return true
  elseif k == "enter" then
    if c.mode == "preview" then
      start_edit(c)
    elseif selected(c) then
      c.mode, c.scroll = "preview", 1
    end
    return true
  elseif (k == "left" or ch == "h" or k == "backspace") and c.mode == "preview" then
    show_list(c)
    return true
  elseif (k == "right" or ch == "l") and c.mode == "list" and selected(c) then
    c.mode, c.scroll = "preview", 1
    return true
  elseif k == "up" or ch == "k" then browse(c, -1)
  elseif k == "down" or ch == "j" then browse(c, 1)
  elseif k == "pageup" then browse(c, -(c.mode == "list" and c.page or c.height))
  elseif k == "pagedown" then browse(c, c.mode == "list" and c.page or c.height)
  elseif k == "home" then browse(c, -math.huge)
  elseif k == "end" then browse(c, math.huge)
  else return false end
  return true
end

local function in_rect(rect, x)
  return rect and x >= rect[1] and x <= rect[2]
end

local function in_box(box, x, y)
  return box and y == box.y and x >= box[1] and x <= box[2]
end

local function run_footer_action(self, action)
  local c = self.cache
  if action == "open" then
    if selected(c) then c.filter_mode, c.mode, c.scroll = false, "preview", 1 end
  elseif action == "edit" then
    start_edit(c)
  elseif action == "delete" then
    start_delete(c)
  elseif action == "back" then
    show_list(c)
  elseif action == "done" then
    leave_edit(c)
  elseif action == "new" then
    if save(c) then select_note(c, nil, "edit") end
  elseif action == "search" then
    show_list(c, true)
  elseif action == "clear_filter" then
    c.filter_mode, c.filter_query = false, ""
    ensure_filtered_selection(c)
  elseif action == "undo_delete" then
    undo_delete(c)
  elseif action == "undo" then
    do_undo(self)
  elseif action == "save" or action == "retry" then
    save(c)
  elseif action == "reload" then
    refresh(c)
  elseif action == "save_copy" then
    if save(c, true) then refresh(c) end
  elseif action == "help" then
    c.help = true
  elseif action == "close" then
    if save(c) then self:close() end
  end
end

local function mouse(self, ev)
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

  -- Delete confirmation accepts direct mouse clicks on its footer buttons.
  if c.confirm_delete then
    if ev.kind == "press" and ev.button == "left" and y == c.last_height then
      if in_rect(hit.confirm_yes, x) then
        c.confirm_delete = false
        remove(self)
        return true
      elseif in_rect(hit.confirm_no, x) then
        c.confirm_delete = false
        return true
      end
    end
    return false
  end

  -- Header bar clicks
  if ev.kind == "press" and ev.button == "left" and y == 1 then
    if in_rect(hit.new_btn, x) then
      if save(c) then select_note(c, nil, "edit") end
      return true
    end
    if in_rect(hit.search_btn, x) then
      show_list(c, true)
      return true
    end
    if in_rect(hit.back_btn, x) then
      if c.mode == "edit" and not c.back_to_list then leave_edit(c) else show_list(c) end
      return true
    end
    if in_rect(hit.edit_btn, x) then
      start_edit(c)
      return true
    end
    if in_rect(hit.del_btn, x) then
      start_delete(c)
      return true
    end
    if in_rect(hit.done_btn, x) then
      leave_edit(c)
      return true
    end
    return false
  end

  -- Footer bar clicks
  if ev.kind == "press" and ev.button == "left" and y == c.last_height then
    for _, btn in ipairs(hit.footer_btns or {}) do
      if x >= btn.x1 and x <= btn.x2 then
        run_footer_action(self, btn.action)
        return true
      end
    end
    return false
  end

  -- Clickable undo banner right above footer (only when actually showing the delete-undo notice).
  if ev.kind == "press" and ev.button == "left" and hit.notice_y and y == hit.notice_y then
    if c.deleted_backup and not c.error and c.notice_is_undo then
      undo_delete(c)
      return true
    end
    return false
  end

  local body_top = 2
  local body_bot = body_top + (c.body_height or c.height or 1) - 1
  if y < body_top or y > body_bot then return false end
  local body_y = y - body_top + 1

  if ev.kind == "wheel" and ev.dy and ev.dy ~= 0 then
    local delta = ev.dy > 0 and 3 or -3
    if c.mode == "list" then
      -- Scroll list viewport without changing selection or dismissing active notices.
      local vis = visible_notes(c)
      c.first = clamp(c.first + delta, 1, #vis - c.page + 1)
      c.list_scroll_pinned = true
    elseif c.mode == "edit" then
      -- Scroll edit viewport without dragging the cursor away from the active edit point.
      local lines = rows(c)
      c.top = clamp(c.top + delta, 1, #lines - c.height + 1)
      c.top_pinned = true
    else
      c.last_click = nil
      c.scroll = clamp(c.scroll + delta, 1, #rows(c) - c.height + 1)
    end
    return true
  end

  if ev.kind == "press" and ev.button == "left" then
    if c.mode == "list" then
      if hit.filter_bar_y and body_y == hit.filter_bar_y then
        if in_rect(hit.filter_clear_btn, x) then
          c.filter_mode, c.filter_query = false, ""
          ensure_filtered_selection(c)
        else
          show_list(c, true)
        end
        return true
      end
      if in_box(hit.empty_new_btn, x, body_y) then
        if save(c) then select_note(c, nil, "edit") end
        return true
      end
      if in_box(hit.clear_filter_btn, x, body_y) then
        c.filter_mode, c.filter_query = false, ""
        ensure_filtered_selection(c)
        return true
      end
      if in_box(hit.row_edit, x, body_y) then
        start_edit(c)
        return true
      end
      if in_box(hit.row_del, x, body_y) then
        start_delete(c)
        return true
      end
      local list_y = body_y - (c.side_filter_h or 0)
      local stride = c.stride or 1
      if hit.list_rail_x and x == hit.list_rail_x then
        local vis = visible_notes(c)
        local rail_h = c.page * stride
        if list_y >= 1 and list_y <= rail_h and #vis > c.page then
          local first = 1 + math.floor((list_y - 1) * (#vis - c.page) / math.max(1, rail_h - 1) + 0.5)
          -- Keep the selection in the same slot when jumping through the list.
          if first ~= c.first then browse(c, first - c.first) end
          c.first = first
          c.list_scroll_pinned = false
          return true
        end
      end
      if list_y >= 1 and x >= (c.list_x0 or 1) and x <= ((c.list_x0 or 1) + (c.list_w or c.last_width or 1) - 1) then
        local position = math.floor((list_y - 1) / stride)
        local vis = visible_notes(c)
        local item = position < c.page and vis[c.first + position]
        if item and save(c) then
          local target_id = item.note.id
          for i, current in ipairs(c.notes) do
            if current.id == target_id then
              c.filter_mode = false
              select_note(c, i, "preview")
              break
            end
          end
        end
        return true
      end
      return false
    end

    if hit.doc_rail_x and x == hit.doc_rail_x then
      local lines = rows(c)
      if #lines > c.height then
        local rel = body_y - 1
        local max_off = math.max(0, #lines - c.height)
        local target = 1 + math.floor(rel * max_off / math.max(1, c.height - 1) + 0.5)
        if c.mode == "edit" then
          local idx = clamp(1 + math.floor(rel * (#lines - 1) / math.max(1, c.height - 1) + 0.5), 1, #lines)
          c.column = nil
          c.top_pinned = false
          place(c, lines, idx, 0)
        else
          c.last_click = nil
          c.scroll = clamp(target, 1, max_off + 1)
        end
        return true
      end
    end

    if c.mode == "edit" then
      local lines = rows(c)
      c.column = nil
      c.top_pinned = false
      place(c, lines, clamp(c.top + body_y - 1, 1, #lines), x - (c.left or 2))
      return true
    elseif selected(c) then
      c.filter_mode = false
      local meta = c.preview_row_map and c.preview_row_map[body_y]
      if meta and meta.task_line and meta.task_col then
        local tx = (c.left or 2) + meta.task_col - 1
        if x >= tx and x <= tx + 1 then
          toggle_task_line(self, meta.task_line)
          return true
        end
      end
      local now = now_sec()
      local lc = c.last_click
      if lc and (now - lc.t) <= DOUBLE_CLICK_SEC and lc.y == body_y and math.abs((lc.x or x) - x) <= 3 and lc.scroll == c.scroll then
        c.last_click = nil
        c.mode = "edit"
        c.top = c.scroll
        c.top_pinned = true
        if meta and meta.src_line then
          c.cursor = byte_offset_of_line(c.text, meta.src_line)
          c.column = nil
        end
      else
        c.last_click = { t = now, y = body_y, x = x, scroll = c.scroll }
        c.mode = "preview"
      end
      return true
    end
  end
  return false
end

-- Unified WCAG 2.1 + APCA-verified adaptive tokens (aligned with Rexue Diff).
local function pick(mode, dark_val, light_val)
  if mode == "dark" then return dark_val end
  if mode == "light" then return light_val end
  return { dark = dark_val, light = light_val }
end

local function make_style(spec)
  local ok, st = pcall(rex.tui.style, spec)
  if ok then return st end
  if spec.strikethrough then
    local fallback = {}
    for k, v in pairs(spec) do fallback[k] = v end
    fallback.strikethrough = nil
    fallback.dim = true
    return rex.tui.style(fallback)
  end
  return rex.tui.style{ fg = spec.fg, bg = spec.bg }
end

local function build_palette(mode)
  local S = make_style
  local function C(d, l) return pick(mode, d, l) end

  local paper = C("#141920", "#fafbfe")
  local panel = C("#19202a", "#edf1f7")
  local sub = C("#171d26", "#f3f6fa")
  local side = C("#12171d", "#f5f7fa")
  local code_bg = C("#19212c", "#f0f4f9")
  local cur_line_bg = C("#1a2433", "#edf3fc")
  local filter_bg = C("#19222e", "#eaeff7")
  local active = C("#23354c", "#d6e4f9")
  local chip_bg = C("#242e3b", "#e1e7f0")
  local edit_chip_bg = C("#23354c", "#d6e4f9")
  local err_bg = C("#31181c", "#fdeaea")
  local warn_bg = C("#2b2312", "#fff4c9")

  local ink = C("#e6edf5", "#1c222b")
  local muted = C("#98a7ba", "#4c5666")
  local subtle = C("#657489", "#8792a3")
  local blue = C("#82baff", "#0d4db8")
  local green = C("#6ad6ae", "#136c4e")
  local amber = C("#f0c05a", "#8a5500")
  local red = C("#ff9c96", "#a81f24")
  local border = C("#343f4f", "#c8d1de")
  local rail_track = C("#263140", "#d4dce8")
  local rail_thumb = C("#607491", "#8c9bb0")

  local syn = {
    code_plain = C("#e6edf5", "#1c222b"),
    code_keyword = C("#ffafa8", "#a8221e"),
    code_constant = C("#86dcf9", "#035b7d"),
    code_type = C("#f2ca7e", "#7f4c00"),
    code_func = C("#9dc4ff", "#0d47ab"),
    code_number = C("#dcbcff", "#552899"),
    code_string = C("#ade5a4", "#165e20"),
    code_comment = C("#9eb0c4", "#556072"),
  }

  local function doc_roles(bg)
    return {
      body = S{ fg = ink, bg = bg },
      dim = S{ fg = muted, bg = bg },
      rule = S{ fg = border, bg = bg },
      h1 = S{ fg = ink, bg = bg, bold = true },
      h2 = S{ fg = blue, bg = bg, bold = true },
      h3 = S{ fg = ink, bg = bg, bold = true },
      accent = S{ fg = blue, bg = bg },
      link = S{ fg = blue, bg = bg, underline = true },
      bold = S{ fg = ink, bg = bg, bold = true },
      italic = S{ fg = ink, bg = bg, italic = true },
      strike = S{ fg = muted, bg = bg, strikethrough = true },
      quote = S{ fg = muted, bg = bg, italic = true },
      inline_code = S{ fg = green, bg = code_bg },
      task_done_icon = S{ fg = green, bg = bg, bold = true },
      task_done_text = S{ fg = muted, bg = bg, strikethrough = true },
      code_border = S{ fg = subtle, bg = code_bg },
      code_lang = S{ fg = blue, bg = code_bg, bold = true },
      code_plain = S{ fg = syn.code_plain, bg = code_bg },
      code_keyword = S{ fg = syn.code_keyword, bg = code_bg },
      code_constant = S{ fg = syn.code_constant, bg = code_bg },
      code_type = S{ fg = syn.code_type, bg = code_bg },
      code_func = S{ fg = syn.code_func, bg = code_bg },
      code_number = S{ fg = syn.code_number, bg = code_bg },
      code_string = S{ fg = syn.code_string, bg = code_bg },
      code_comment = S{ fg = syn.code_comment, bg = code_bg, italic = true },
      src_mark = S{ fg = subtle, bg = bg },
      src_lang = S{ fg = blue, bg = bg, bold = true },
      src_rule = S{ fg = subtle, bg = bg },
      src_accent = S{ fg = blue, bg = bg, bold = true },
      src_code = S{ fg = green, bg = bg },
      src_code_plain = S{ fg = syn.code_plain, bg = bg },
      src_code_keyword = S{ fg = syn.code_keyword, bg = bg },
      src_code_constant = S{ fg = syn.code_constant, bg = bg },
      src_code_type = S{ fg = syn.code_type, bg = bg },
      src_code_func = S{ fg = syn.code_func, bg = bg },
      src_code_number = S{ fg = syn.code_number, bg = bg },
      src_code_string = S{ fg = syn.code_string, bg = bg },
      src_code_comment = S{ fg = syn.code_comment, bg = bg, italic = true },
    }
  end

  local normal_doc = doc_roles(paper)
  local active_doc = doc_roles(cur_line_bg)

  return {
    paper = S{ fg = ink, bg = paper },
    cur_line = S{ fg = ink, bg = cur_line_bg },
    code_bg = S{ fg = ink, bg = code_bg },
    doc = normal_doc,
    doc_cur = active_doc,
    cursor = S{ fg = paper, bg = blue, bold = true },
    bar = S{ fg = muted, bg = panel },
    title = S{ fg = ink, bg = panel, bold = true },
    hdr_accent = S{ fg = blue, bg = panel, bold = true },
    hdr_count = S{ fg = muted, bg = chip_bg },
    hdr_btn = S{ fg = muted, bg = chip_bg },
    hdr_btn_active = S{ fg = blue, bg = edit_chip_bg, bold = true },
    hdr_btn_new = S{ fg = blue, bg = edit_chip_bg, bold = true },
    hdr_btn_edit = S{ fg = blue, bg = edit_chip_bg, bold = true },
    hdr_btn_del = S{ fg = red, bg = err_bg, bold = true },
    hdr_btn_back = S{ fg = blue, bg = panel, bold = true },
    chip_edit = S{ fg = blue, bg = edit_chip_bg, bold = true },
    status_saved = S{ fg = muted, bg = panel },
    status_saving = S{ fg = blue, bg = panel },
    status_warn = S{ fg = amber, bg = panel, bold = true },
    status_err = S{ fg = red, bg = panel, bold = true },
    foot = S{ fg = muted, bg = sub },
    foot_key = S{ fg = ink, bg = chip_bg, bold = true },
    foot_del_key = S{ fg = red, bg = err_bg, bold = true },
    foot_meta = S{ fg = subtle, bg = sub },
    foot_err = S{ fg = red, bg = err_bg, bold = true },
    foot_err_key = S{ fg = ink, bg = red, bold = true },
    foot_warn = S{ fg = amber, bg = warn_bg, bold = true },
    foot_notice = S{ fg = blue, bg = sub },
    side = S{ fg = ink, bg = side },
    detail = S{ fg = muted, bg = side },
    time = S{ fg = subtle, bg = side },
    sel_act = S{ fg = ink, bg = active, bold = true },
    sel_act_detail = S{ fg = blue, bg = active },
    sel_act_bar = S{ fg = blue, bg = active, bold = true },
    sel_act_time = S{ fg = muted, bg = active },
    row_btn_edit = S{ fg = blue, bg = chip_bg, bold = true },
    row_btn_del = S{ fg = red, bg = err_bg, bold = true },
    filter = S{ fg = ink, bg = filter_bg },
    filter_prompt = S{ fg = blue, bg = filter_bg, bold = true },
    filter_dim = S{ fg = subtle, bg = filter_bg },
    filter_clear = S{ fg = muted, bg = filter_bg, bold = true },
    rail_track = S{ fg = rail_track, bg = paper },
    rail_thumb = S{ fg = rail_thumb, bg = paper },
    side_rail_track = S{ fg = rail_track, bg = side },
    side_rail_thumb = S{ fg = rail_thumb, bg = side },
    empty_title = S{ fg = ink, bg = paper, bold = true },
    empty_body = S{ fg = muted, bg = paper },
    empty_btn = S{ fg = blue, bg = edit_chip_bg, bold = true },
    help_bg = S{ fg = ink, bg = sub },
    help_key = S{ fg = blue, bg = sub, bold = true },
    help_title = S{ fg = ink, bg = edit_chip_bg, bold = true },
  }
end

local palettes = {
  auto = build_palette("auto"),
  dark = build_palette("dark"),
  light = build_palette("light"),
}

local function get_palette(c)
  return palettes[c.scheme] or palettes.auto
end

local function relative_time(mtime, now_ts)
  if type(mtime) ~= "number" or mtime <= 0 then return "" end
  local diff = (now_ts or os.time()) - math.floor(mtime)
  if diff < 0 then diff = 0 end
  if diff < 60 then return "now" end
  if diff < 3600 then return math.floor(diff / 60) .. "m" end
  if diff < 86400 then return math.floor(diff / 3600) .. "h" end
  if diff < 86400 * 7 then return math.floor(diff / 86400) .. "d" end
  return os.date("%b %d", math.floor(mtime))
end

local function draw_scrollbar(frame, x, y0, h, total, offset, track_st, thumb_st)
  if total <= h or h <= 0 then return end
  local thumb_h = math.max(1, math.floor(h * h / total + 0.5))
  local max_off = math.max(1, total - h)
  local thumb_y = math.floor((offset - 1) * (h - thumb_h) / max_off + 0.5)
  for i = 0, h - 1 do
    local is_thumb = i >= thumb_y and i < thumb_y + thumb_h
    frame:print(x, y0 + i, (is_thumb and thumb_st or track_st)(is_thumb and "┃" or "│"))
  end
end

local function save_status(c, p)
  if c.error then
    return c.dirty and "! Unsaved" or "! Error", "!", p.status_err
  elseif c.dirty then
    return "◌ Saving…", "◌", p.status_saving
  elseif selected(c) then
    return "✓ Saved", "✓", p.status_saved
  end
  return "", "", p.status_saved
end

local function header(c, frame, p, vis)
  frame:fill(p.bar)
  local hit, w = c.hit, frame.width
  local left_x = w >= 30 and 2 or 1
  local right_edge = w >= 30 and (w - 1) or w

  if c.mode == "list" then
    local count_str = (#vis == #c.notes) and tostring(#c.notes) or (#vis .. "/" .. #c.notes)
    local left_end = frame:print(left_x, 1, p.hdr_accent("Notes"), p.bar(" "), p.hdr_count(" " .. count_str .. " ")) - 1

    local new_lbl = w >= 46 and " + New " or " + "
    local new_w = width(new_lbl)
    local new_x = right_edge - new_w + 1
    if new_x > left_end + 1 then
      frame:print(new_x, 1, p.hdr_btn_new(new_lbl))
      hit.new_btn = { new_x, new_x + new_w - 1 }
    end

    local search_lbl = w >= 52 and " / Find " or " / "
    local search_w = width(search_lbl)
    local search_x = new_x - 1 - search_w
    if hit.new_btn and search_x > left_end + 1 then
      local active_filter = c.filter_mode or (c.filter_query or "") ~= ""
      frame:print(search_x, 1, (active_filter and p.hdr_btn_active or p.hdr_btn)(search_lbl))
      hit.search_btn = { search_x, search_x + search_w - 1 }
    end
    return
  end

  local doc_title
  if selected(c) then
    if c.dirty then
      if not c.dirty_summary_cache or c.dirty_summary_cache.text ~= c.text then
        local dt, dd = markdown.summary(c.text)
        c.dirty_summary_cache = { text = c.text, title = dt, detail = dd }
      end
      doc_title = c.dirty_summary_cache.title
    else
      doc_title = selected(c).title or markdown.summary(selected(c).text)
    end
  else
    doc_title = "New note"
  end

  local full_status, short_status, status_st = save_status(c, p)

  if c.mode == "preview" then
    -- Always keep Back, Edit, and Del visible and clickable at every width >= 18.
    local del_lbl = " Del "
    local edit_lbl = " Edit "
    local del_w, edit_w = width(del_lbl), width(edit_lbl)
    local del_x = right_edge - del_w + 1
    local edit_x = del_x - 1 - edit_w
    if del_x >= 1 then
      frame:print(del_x, 1, p.hdr_btn_del(del_lbl))
      hit.del_btn = { del_x, del_x + del_w - 1 }
    end
    if edit_x >= 1 then
      frame:print(edit_x, 1, p.hdr_btn_edit(edit_lbl))
      hit.edit_btn = { edit_x, edit_x + edit_w - 1 }
    end

    local back_lbl = w >= 50 and " ← Notes " or (w >= 38 and " ← Back " or " ← ")
    local back_w = width(back_lbl)
    if left_x + back_w - 1 < edit_x then
      frame:print(left_x, 1, p.hdr_btn_back(back_lbl))
      hit.back_btn = { left_x, left_x + back_w - 1 }
    end

    local mid_start = (hit.back_btn and (hit.back_btn[2] + 2)) or left_x
    local mid_end = (hit.edit_btn and (hit.edit_btn[1] - 2)) or right_edge
    local mid_space = mid_end - mid_start + 1

    local status_text = ""
    if full_status ~= "" and mid_space - width(full_status) - 2 >= 12 then
      status_text = full_status
    elseif short_status ~= "" and (mid_space >= 10 or (c.error and mid_space >= 4)) then
      status_text = short_status
    end
    local title_space = mid_space - (status_text ~= "" and (width(status_text) + 2) or 0)
    if title_space >= 1 then
      frame:print(mid_start, 1, p.title(fit(doc_title, title_space)))
    end
    if status_text ~= "" then
      local sx = mid_end - width(status_text) + 1
      frame:print(sx, 1, status_st(status_text))
    end
    return
  end

  -- Edit mode header: Back on left, optional status, Done/Preview on right.
  local done_lbl = w >= 50 and " Preview " or (w >= 26 and " Done " or " ✓ ")
  local done_w = width(done_lbl)
  local done_x = right_edge - done_w + 1
  if done_x >= 1 then
    frame:print(done_x, 1, p.chip_edit(done_lbl))
    hit.done_btn = { done_x, done_x + done_w - 1 }
  end

  local back_lbl
  c.back_to_list = false
  if w >= 54 then
    back_lbl = " ← Notes "
    c.back_to_list = true
  else
    back_lbl = " ← "
  end
  local back_w = width(back_lbl)
  if left_x + back_w - 1 < done_x then
    frame:print(left_x, 1, p.hdr_btn_back(back_lbl))
    hit.back_btn = { left_x, left_x + back_w - 1 }
  end

  local mid_start = (hit.back_btn and (hit.back_btn[2] + 2)) or left_x
  local mid_end = (hit.done_btn and (hit.done_btn[1] - 2)) or right_edge
  local mid_space = mid_end - mid_start + 1

  local status_text = ""
  if full_status ~= "" and mid_space - width(full_status) - 2 >= 12 then
    status_text = full_status
  elseif short_status ~= "" and (mid_space >= 10 or (c.error and mid_space >= 4)) then
    status_text = short_status
  end
  local title_space = mid_space - (status_text ~= "" and (width(status_text) + 2) or 0)
  if title_space >= 1 then
    frame:print(mid_start, 1, p.title(fit(doc_title, title_space)))
  end
  if status_text ~= "" then
    local sx = mid_end - width(status_text) + 1
    frame:print(sx, 1, status_st(status_text))
  end
end

local function footer(c, frame, p)
  local hit, w = c.hit, frame.width
  hit.footer_btns = {}

  if c.confirm_delete then
    frame:fill(p.foot_err)
    local right_edge = w >= 32 and (w - 1) or w
    local left_x = w >= 32 and 2 or 1
    local yes_lbl = w < 32 and " y Del " or " y Delete "
    local no_lbl = w < 32 and " Esc " or " Esc Cancel "
    local yes_w, no_w = width(yes_lbl), width(no_lbl)
    local no_x = right_edge - no_w + 1
    local yes_x = no_x - 1 - yes_w
    local prompt_space = yes_x - left_x - 1
    if prompt_space >= 7 then
      if prompt_space >= 12 then
        local title = fit(markdown.summary(c.text), prompt_space - 10)
        local msg = 'Delete "' .. title .. '"?'
        if width(msg) <= prompt_space then
          frame:print(left_x, 1, p.foot_err(msg))
        else
          frame:print(left_x, 1, p.foot_err(fit("Delete?", prompt_space)))
        end
      else
        frame:print(left_x, 1, p.foot_err(fit("Delete?", prompt_space)))
      end
    end
    if yes_x >= 1 then
      frame:print(yes_x, 1, p.foot_err_key(yes_lbl))
      hit.confirm_yes = { yes_x, yes_x + yes_w - 1 }
    end
    if no_x >= 1 then
      frame:print(no_x, 1, p.foot_key(no_lbl))
      hit.confirm_no = { no_x, no_x + no_w - 1 }
    end
    return
  end

  frame:fill(p.foot)
  local hints
  if c.help then
    hints = { { "↑↓", "Scroll", nil }, { "? / Esc", "Close", nil } }
  elseif c.error then
    if c.deleted_backup and not c.undo_delete_timer then
      hints = { { "u", "Retry restore", "undo_delete" } }
    else
      hints = c.dirty
        and { { w < 34 and "^S" or "Ctrl+S", "Retry", "retry" }, { w < 34 and "^G" or "Ctrl+G", "Save copy", "save_copy" } }
        or { { c.mode == "edit" and "Ctrl+S" or "r", "Reload", "reload" } }
      if not selected(c) then hints[2] = nil end
    end
  elseif c.filter_mode then
    if w < 36 then
      hints = { { "↵", "Open", "open" }, { "Esc", "Clear", "clear_filter" } }
    else
      hints = { { "type", "filter", nil }, { "↑↓", "select", nil }, { "↵", "Open", "open" }, { "Esc", "Clear", "clear_filter" } }
    end
  elseif c.mode == "edit" then
    if w < 34 then
      hints = { { "Esc", "Done", "done" }, { "^Z", "Undo", "undo" }, { "^S", "Save", "save" } }
    else
      hints = { { "Esc", "Preview", "done" }, { "^Z", "Undo", "undo" }, { "^S", "Save", "save" }, { "^N", "New", "new" } }
    end
  elseif c.mode == "list" then
    if #c.notes == 0 or not selected(c) then
      hints = { { "n", "New", "new" } }
      if (c.filter_query or "") ~= "" then hints[#hints + 1] = { "Esc", "Clear", "clear_filter" } end
      if c.deleted_backup then table.insert(hints, 1, { "u", "Undo", "undo_delete" }) end
      hints[#hints + 1] = { "?", "Help", "help" }
      hints[#hints + 1] = { "q", "Close", "close" }
    elseif w < 30 then
      hints = { { "↵", "", "open" }, { "e", "Edit", "edit" }, { "d", "Del", "delete" } }
    elseif w < 44 then
      hints = { { "↵", "Open", "open" }, { "e", "Edit", "edit" }, { "d", "Del", "delete" }, { "n", "New", "new" } }
      if c.deleted_backup then table.insert(hints, 1, { "u", "Undo", "undo_delete" }) end
    else
      hints = { { "↵", "Open", "open" }, { "e", "Edit", "edit" }, { "d", "Del", "delete" }, { "n", "New", "new" }, { "/", "Find", "search" }, { "?", "Help", "help" }, { "q", "Close", "close" } }
      if c.deleted_backup then table.insert(hints, 1, { "u", "Undo", "undo_delete" }) end
    end
  else
    -- Preview mode (Page 2)
    if w < 26 then
      hints = { { "Esc", "", "back" }, { "e", "Edit", "edit" }, { "d", "Del", "delete" } }
    elseif w < 38 then
      hints = { { "Esc", "←", "back" }, { "e", "Edit", "edit" }, { "d", "Del", "delete" } }
    elseif w < 52 then
      hints = { { "Esc", "Back", "back" }, { "e", "Edit", "edit" }, { "d", "Del", "delete" }, { "n", "New", "new" } }
      if c.deleted_backup then table.insert(hints, 1, { "u", "Undo", "undo_delete" }) end
    else
      hints = { { "Esc", "Back", "back" }, { "e", "Edit", "edit" }, { "d", "Del", "delete" }, { "n", "New", "new" }, { "/", "Find", "search" }, { "?", "Help", "help" }, { "q", "Close", "close" } }
      if c.deleted_backup then table.insert(hints, 1, { "u", "Undo", "undo_delete" }) end
    end
  end

  local meta = ""
  if not c.error and w >= 62 and (c.mode == "preview" or c.mode == "edit") and (selected(c) or c.text ~= "") then
    local st = doc_stats(c)
    local lines = rows(c)
    local total = #lines
    local top = c.mode == "edit" and c.top or c.scroll
    local pct = total > (c.height or 1)
      and (" · " .. clamp(math.floor((top + (c.height or 1) - 1) * 100 / total + 0.5), 0, 100) .. "%")
      or " · 100%"
    meta = st.words .. "w" .. pct
  end
  local meta_w = meta ~= "" and (width(meta) + 2) or 0
  local max_x = w - meta_w

  local x = w < 30 and 1 or 2
  local gap = w < 40 and 1 or 2
  for _, h in ipairs(hints) do
    local key_s = " " .. h[1] .. " "
    local label_s = (h[2] and h[2] ~= "") and (" " .. h[2]) or ""
    local cells = width(key_s) + width(label_s)
    if x + cells - 1 > max_x then break end
    local key_st = (h[3] == "delete") and p.foot_del_key or p.foot_key
    if label_s ~= "" then
      frame:print(x, 1, key_st(key_s), p.foot(label_s))
    else
      frame:print(x, 1, key_st(key_s))
    end
    if h[3] then
      hit.footer_btns[#hit.footer_btns + 1] = { x1 = x, x2 = x + cells - 1, action = h[3] }
    end
    x = x + cells + gap
  end

  if meta ~= "" and x <= w - width(meta) + 1 then
    frame:print(w - width(meta), 1, p.foot_meta(meta))
  end
end

local function draw_list(c, frame, p, vis)
  frame:fill(p.side)
  local hit, w = c.hit, frame.width
  local show_filter = c.filter_mode or (c.filter_query or "") ~= ""
  c.side_filter_h = show_filter and 1 or 0
  local work = frame
  if show_filter then
    local fbar
    fbar, work = frame:cut_top(1)
    fbar:fill(p.filter)
    hit.filter_bar_y = 1
    local q = c.filter_query or ""
    if q == "" then
      local hint_txt = c.filter_mode and "type to filter…" or "filter"
      fbar:print(1, 1, p.filter_prompt(" / "), p.filter_prompt(c.filter_mode and "▏" or ""), p.filter_dim(hint_txt))
    else
      local cnt = #vis .. "/" .. #c.notes
      local clr = " × "
      local clr_w = width(clr)
      local clr_x = fbar.width - clr_w + 1
      local cnt_x = clr_x - width(cnt) - 1
      local max_q = math.max(1, cnt_x - (c.filter_mode and 6 or 5))
      fbar:print(1, 1, p.filter_prompt(" / "), p.filter(fit(q, max_q)), p.filter_prompt(c.filter_mode and "▏" or ""))
      if cnt_x > 5 then fbar:print(cnt_x, 1, p.filter_dim(cnt)) end
      if clr_x >= 1 then
        fbar:print(clr_x, 1, p.filter_clear(clr))
        hit.filter_clear_btn = { clr_x, clr_x + clr_w - 1 }
      end
    end
  end

  local inline = w >= INLINE_LIST_WIDTH
  c.stride = (inline or work.height < 6) and 1 or 2
  c.page = math.max(1, math.floor(work.height / c.stride))

  -- Align with the header and keep the last cell free for the scrollbar.
  local x0 = w >= 30 and 2 or 1
  local inner_w = w >= 30 and (w - 2) or w
  local text_x, right = x0 + 2, x0 + inner_w
  local show_detail = inline or c.stride == 2
  -- Keep short titles near their excerpts even on an ultrawide display.
  local summary_x = inline and text_x + math.min(42, math.floor(inner_w * 0.4)) or text_x
  c.list_x0, c.list_w = x0, inner_w

  if #vis == 0 then
    local cy = math.max(1, math.floor(work.height / 2) - 1)
    if #c.notes == 0 then
      local title = "No notes yet"
      local tx = math.max(1, math.floor((work.width - width(title)) / 2) + 1)
      work:print(tx, cy, p.empty_title(fit(title, math.max(1, work.width - 2))))
      local btn_lbl = work.width < 20 and " + New " or " + New note "
      local btn_w = width(btn_lbl)
      local by = cy + 2
      if by <= work.height then
        local bx = math.max(1, math.floor((work.width - btn_w) / 2) + 1)
        work:print(bx, by, p.empty_btn(btn_lbl))
        hit.empty_new_btn = { bx, bx + btn_w - 1, y = c.side_filter_h + by }
      end
      local sub_hint = "Press n to write a note"
      if by + 2 <= work.height and work.width >= width(sub_hint) + 4 then
        local hx = math.max(1, math.floor((work.width - width(sub_hint)) / 2) + 1)
        work:print(hx, by + 2, p.empty_body(sub_hint))
      end
    else
      local title = "No matching notes"
      local tx = math.max(1, math.floor((work.width - width(title)) / 2) + 1)
      work:print(tx, cy, p.empty_title(fit(title, math.max(1, work.width - 2))))
      local btn_lbl = " Clear filter "
      local btn_w = width(btn_lbl)
      local by = cy + 2
      if by <= work.height then
        local bx = math.max(1, math.floor((work.width - btn_w) / 2) + 1)
        work:print(bx, by, p.empty_btn(btn_lbl))
        hit.clear_filter_btn = { bx, bx + btn_w - 1, y = c.side_filter_h + by }
      end
    end
    return
  end

  local vis_pos = nil
  for i, item in ipairs(vis) do
    if item.index == c.index then vis_pos = i; break end
  end
  if vis_pos and not c.list_scroll_pinned and (c.mode == "list" or c.filter_mode or c.visible_index ~= c.index or c.visible_page ~= c.page) then
    c.first = clamp(c.first, vis_pos - c.page + 1, vis_pos)
  end
  c.visible_index, c.visible_page = c.index, c.page
  c.first = clamp(c.first, 1, #vis - c.page + 1)

  local now_ts = os.time()
  for slot = 0, math.min(#vis - c.first, c.page - 1) do
    local item = vis[c.first + slot]
    local note, chosen = item.note, c.index == item.index
    local row = slot * c.stride + 1
    if not note.title then note.title, note.detail = markdown.summary(note.text) end
    local title, detail = note.title, note.detail
    if chosen and c.dirty then
      if not c.dirty_summary_cache or c.dirty_summary_cache.text ~= c.text then
        local dt, dd = markdown.summary(c.text)
        c.dirty_summary_cache = { text = c.text, title = dt, detail = dd }
      end
      title, detail = c.dirty_summary_cache.title, c.dirty_summary_cache.detail
    end
    local time_s = relative_time(note.updated, now_ts)
    local main = chosen and p.sel_act or p.side
    local secondary = chosen and p.sel_act_detail or p.detail
    local bar_st = chosen and p.sel_act_bar or p.side
    local time_st = chosen and p.sel_act_time or p.time

    if chosen then
      local blank = string.rep(" ", inner_w)
      for r = 0, c.stride - 1 do
        work:print(x0, row + r, main(blank))
      end
    end

    -- Reserve room for dates like "Dec 27" so the actions stay aligned.
    local time_w = inner_w >= 18 and width(time_s) or 0
    local title_end = right
    if time_w > 0 then
      work:print(right - time_w, row, time_st(time_s))
      title_end = right - time_w - 1
    end
    local detail_y = row + c.stride - 1
    local detail_end = inline and right - math.max(6, time_w) - 2 or right
    if chosen and w >= 30 and show_detail then
      local edit_lbl, del_lbl = " Edit ", " Del "
      local del_x = detail_end - width(del_lbl)
      local edit_x = del_x - 1 - width(edit_lbl)
      work:print(edit_x, detail_y, p.row_btn_edit(edit_lbl))
      work:print(del_x, detail_y, p.row_btn_del(del_lbl))
      local y = c.side_filter_h + detail_y
      hit.row_edit = { edit_x, del_x - 2, y = y, index = item.index }
      hit.row_del = { del_x, detail_end - 1, y = y, index = item.index }
      detail_end = edit_x - 2
    end
    if inline then
      -- A note with just a title can use the summary column too.
      title_end = detail_end
      if detail ~= "" then
        title_end = summary_x - 3
        work:print(summary_x - 2, row, time_st("│"))
      end
    end
    work:print(x0, row, bar_st(chosen and "▎ " or "  "), main(fit(title, title_end - text_x)))
    if show_detail and detail ~= "" then
      work:print(summary_x, detail_y, secondary(fit(detail, detail_end - summary_x)))
    end
  end

  if #vis > c.page and w >= 12 then
    hit.list_rail_x = w
    draw_scrollbar(work, w, 1, c.page * c.stride, #vis * c.stride, (c.first - 1) * c.stride + 1,
      p.side_rail_track, p.side_rail_thumb)
  end
end

local function draw_help(c, frame, p)
  frame:fill(p.help_bg)
  local hdr, rest = frame:cut_top(1)
  hdr:fill(p.help_title)
  hdr:print(2, 1, p.help_title(fit("Notes — Shortcuts", math.max(1, hdr.width - 2))))
  local narrow = rest.width < 40
  local items = narrow and {
    { "↵ / →", "Open preview" },
    { "Esc / ←", "Back to list" },
    { "e", "Edit note" },
    { "d → y", "Delete note" },
    { "u", "Undo delete" },
    { "n / ^N", "New note" },
    { "/", "Search notes" },
    { "x", "Toggle task" },
    { "^Z / ^Y", "Undo / Redo" },
    { "^S / ^G", "Save / Copy" },
    { "c", "Cycle theme" },
    { "r", "Refresh" },
    { "? / q", "Help / Close" },
  } or {
    { "Enter / Right", "Open note preview (Page 2)" },
    { "Esc / BS / Left", "Back to list, save & preview, or clear filter" },
    { "e", "Edit note (from list or preview)" },
    { "d → y / u", "Delete note (confirm) / undo recent delete" },
    { "n / Ctrl+N", "Create a new note" },
    { "/", "Live search notes" },
    { "x / Click ☐", "Toggle task checkbox in preview" },
    { "Tab / Shift+Tab", "Indent/outdent list/code, else return to list" },
    { "Ctrl+Z / Ctrl+Y", "Undo / Redo edits" },
    { "Ctrl+W / Alt+BS", "Delete previous word" },
    { "Ctrl+U / Ctrl+K", "Delete to line start / end" },
    { "Alt+← / Alt+→", "Move by word" },
    { "c", "Cycle theme: auto → dark → light" },
    { "r / Ctrl+S", "Refresh / save now (Ctrl+G saves copy on conflict)" },
    { "Double-click", "Jump from preview into editor" },
    { "? / Esc / q", "Toggle help / close" },
  }
  local avail = math.max(1, rest.height - 1)
  local max_scr = math.max(1, #items - avail + 1)
  local scr = clamp(c.help_scroll or 1, 1, max_scr)
  c.help_scroll = scr
  c.help_max_scroll = max_scr
  if max_scr > 1 and hdr.width >= 26 then
    local range_s = string.format(" %d-%d/%d ", scr, math.min(#items, scr + avail - 1), #items)
    hdr:print(hdr.width - width(range_s), 1, p.help_title(range_s))
  end
  local y = 2
  local x = narrow and 2 or 3
  local key_col = narrow and 10 or (rest.width >= 52 and 19 or 16)
  for idx = scr, #items do
    if y > rest.height then break end
    local it = items[idx]
    local k_text = rex.text.pad(fit(it[1], key_col - 1), key_col)
    local d_text = fit(it[2], math.max(1, rest.width - x - key_col - 1))
    rest:print(x, y, p.help_key(k_text), p.help_bg(d_text))
    y = y + 1
  end
end

local function draw_document(c, frame, p)
  local lines = rows(c)
  c.preview_row_map = {}

  if c.mode == "edit" then
    local caret = cursor_row(c, lines)
    if not c.top_pinned then
      c.top = clamp(c.top, caret - c.height + 1, caret)
    end
    c.top = clamp(c.top, 1, #lines - c.height + 1)
    local blank = string.rep(" ", math.max(1, c.columns))
    for i = c.top, math.min(#lines, c.top + c.height - 1) do
      local row, y = lines[i], i - c.top + 1
      local is_cur = i == caret
      if is_cur then
        frame:print(c.left, y, p.cur_line(blank))
      end
      local palette = is_cur and p.doc_cur or p.doc
      if row.spans and #row.spans > 0 then
        local x = c.left
        for _, sp in ipairs(row.spans) do
          local st = palette[sp.role] or palette.body
          x = frame:print(x, y, st(sp.text))
        end
      elseif row.text ~= "" then
        frame:print(c.left, y, palette.body(row.text))
      end
      if is_cur then
        local pos = c.cursor - row.offset
        local x = c.left + width(row.text:sub(1, pos))
        local ch = pos < #row.text and adjacent(row.text, pos) or " "
        frame:print(x, y, p.cursor(ch))
      end
    end
    if c.text == "" then
      local ph_x = c.columns >= 8 and (c.left + 2) or c.left
      frame:print(ph_x, 1, p.doc_cur.dim(fit("Start typing…", math.max(1, c.columns - (ph_x - c.left)))))
    end
    if c.doc_rail_x and #lines > c.height then
      draw_scrollbar(frame, c.doc_rail_x, 1, c.height, #lines, c.top, p.rail_track, p.rail_thumb)
    end
  elseif selected(c) then
    c.scroll = clamp(c.scroll, 1, #lines - c.height + 1)
    local card_blank = string.rep(" ", math.max(1, c.columns))
    for i = c.scroll, math.min(#lines, c.scroll + c.height - 1) do
      local row = lines[i]
      local y = i - c.scroll + 1
      c.preview_row_map[y] = row
      if row.fill == "code_bg" then
        frame:print(c.left, y, p.code_bg(card_blank))
      end
      local x = c.left
      for _, span in ipairs(row.spans or {}) do
        local st = p.doc[span.role] or p.doc.body
        x = frame:print(x, y, st(span.text))
      end
    end
    if c.doc_rail_x and #lines > c.height then
      draw_scrollbar(frame, c.doc_rail_x, 1, c.height, #lines, c.scroll, p.rail_track, p.rail_thumb)
    end
  end
end

local function draw(self, frame)
  local c, w, h = self.cache, frame.width, frame.height
  local p = get_palette(c)
  c.hit = {}
  c.last_width, c.last_height, c.wide = w, h, w >= 68
  -- Skip expensive visible_notes scan outside list mode.
  local vis = (c.mode == "list" or c.help) and visible_notes(c) or c.notes

  frame:fill(p.paper)
  if w < 5 or h < 3 then
    frame:print(1, 1, p.doc.dim("Notes"))
    return
  end

  local head, body = frame:cut_top(1)
  local foot
  body, foot = body:cut_bottom(1)
  header(c, head, p, vis)

  if (c.error or c.notice) and body.height > 1 then
    local bar
    body, bar = body:cut_bottom(1)
    c.hit.notice_y = h - 1
    local is_err = c.error ~= nil
    local bg = is_err and p.foot_err or p.foot_notice
    bar:fill(bg)
    local reason = markdown.display(tostring(c.error or c.notice)):gsub("^.-%.lua:%d+: ", "")
    bar:print(2, 1, bg(fit(reason, w - 3)))
  end

  c.body_height = body.height
  if c.help then
    draw_help(c, body, p)
  elseif c.mode == "list" then
    draw_list(c, body, p, vis)
  else
    -- Include the scrollbar in the right margin so overflow never changes wrapping.
    local pad = math.max(c.wide and 2 or 1, math.floor(w / 40))
    c.left, c.columns, c.height = pad + 1, w - 2 * pad, body.height
    c.doc_rail_x, c.hit.doc_rail_x = w, w
    draw_document(c, body, p)
  end
  footer(c, foot, p)
end

local function info(self)
  local c = self.cache
  local vis = visible_notes(c)
  return {
    mode = c.mode,
    count = #c.notes,
    selected_id = selected(c) and selected(c).id,
    dirty = c.dirty,
    error = c.error,
    notice = c.notice,
    confirm_delete = c.confirm_delete,
    cursor = c.cursor,
    wide = c.wide,
    narrow = (c.last_width or 0) < 44,
    last_width = c.last_width,
    last_height = c.last_height,
    filter_mode = c.filter_mode,
    filter_query = c.filter_query,
    matched_count = #vis,
    help = c.help,
    scheme = c.scheme,
    can_undo_delete = c.deleted_backup ~= nil,
  }
end

rex.block_type{
  name = "com.rexue.notes.view", title = "Notes", description = "Capture and read Markdown notes.",
  create = function(self)
    local c = self.cache
    c.store, c.notes, c.dirty = store.open(store.default_dir()), {}, false
    c.first, c.page, c.height, c.body_height = 1, 1, 1, 1
    c.stride, c.left, c.columns = 1, 2, 80
    c.notes_ver = 0
    c.filter_mode = false
    c.filter_query = ""
    c.help = false
    c.scheme = "auto"
    c.hit = {}
    select_note(c, nil, "list")
    refresh(c)
  end,
  close = function(self)
    local c = self.cache
    clear_deleted_backup(c)
    if save(c) then return end
    -- An external close cannot be cancelled. Keep the draft as a separate
    -- note if the original changed or disappeared before this last flush.
    if selected(c) and save(c, true) then
      rex.log("warn", "Rexue Notes saved a separate copy on close")
    else
      rex.log("warn", "Rexue Notes could not save on close: " .. tostring(c.error))
    end
  end,
  methods = {
    info = { description = "Report Notes selection and save status.", run = info },
    refresh = { description = "Save pending changes and reload Notes.", run = function(self)
      refresh(self.cache)
      self:redraw()
      return info(self)
    end },
  },
  key = handle_key,
  on = {
    mouse = mouse,
    paste = function(self, ev)
      local c = self.cache
      if c.mode == "edit" then return insert(self, ev.text, "paste") end
      if c.mode == "list" and c.filter_mode and type(ev.text) == "string" and ev.text ~= "" then
        local cleaned = ev.text:gsub("[\r\n\t]+", " "):gsub("[%z\1-\31\127]", ""):gsub("\194[\128-\159]", "")
        if cleaned ~= "" and utf8.len(cleaned) then
          c.filter_query = (c.filter_query or "") .. cleaned
          ensure_filtered_selection(c)
          return true
        end
      end
      return false
    end,
  },
  draw = draw,
}
