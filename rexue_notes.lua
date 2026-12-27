-- Native Notes block. The editor owns a raw Markdown buffer. The list and
-- preview are projections of that buffer and never become the saved text.
local dir = rex.fs.script_dir()
local store = dofile(dir .. "/rexue_notes_store.lua")
local markdown = dofile(dir .. "/rexue_notes_markdown.lua")
local width, truncate = rex.text.width, rex.text.truncate

local MAX_MEASURE = 82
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
  c.last_click = nil
  reset_history(c)
end

local function visible_notes(c)
  local q = (c.filter_query or ""):lower()
  if q == "" then
    local out = {}
    for i, note in ipairs(c.notes) do
      out[i] = { note = note, index = i }
    end
    return out
  end
  local out = {}
  for i, note in ipairs(c.notes) do
    local text = (c.index == i and c.dirty) and c.text or note.text
    if text:lower():find(q, 1, true) then
      out[#out + 1] = { note = note, index = i }
    end
  end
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
  return true
end

local function refresh(c)
  -- list() also updates the store's conflict baseline. Never advance it past
  -- an unsaved local edit, including when the palette reopens this block.
  if not save(c) then return end
  local notes, err = c.store:list()
  if not notes then c.error = err; return end
  local old = selected(c)
  c.notes, c.error, c.confirm_delete = notes, nil, false
  if old then
    for i, note in ipairs(notes) do
      if note.id == old.id then
        -- The store has accepted this version as its new conflict baseline.
        -- Undo and redo from the old version would now overwrite it silently.
        if note.text ~= old.text then
          reset_history(c)
          c.column, c.last_click = nil, nil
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

local function remove(self)
  local c = self.cache
  local cur = selected(c)
  if not cur then return end
  local backup_text = cur.text
  local backup_title = markdown.summary(backup_text)
  local ok, err = c.store:delete(cur.id)
  if not ok then c.error = err; return end
  table.remove(c.notes, c.index)
  c.error = nil
  ensure_filtered_selection(c, c.index)
  clear_deleted_backup(c)
  c.deleted_backup = { text = backup_text, title = backup_title }
  c.notice = 'Deleted "' .. fit(backup_title, 32) .. '"  ·  u undo'
  c.undo_delete_timer = self:after(DELETE_UNDO_SEC, function()
    c.undo_delete_timer = nil
    c.deleted_backup = nil
    if c.notice and c.notice:sub(1, 8) == "Deleted " then c.notice = nil end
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
    return true
  end
  clear_deleted_backup(c)
  table.insert(c.notes, 1, record)
  c.error = nil
  select_note(c, 1, "preview")
  c.notice = "Restored note"
  return true
end

local function now_sec()
  if type(rex) == "table" and type(rex.time) == "table" and type(rex.time.monotonic) == "function" then
    return rex.time.monotonic()
  end
  return os.time()
end

local function push_undo(c, kind)
  local now = now_sec()
  local coalesce = kind and (kind == "insert" or kind == "delete")
    and c.last_edit_kind == kind and (now - (c.last_edit_time or 0)) < UNDO_COALESCE_SEC
  if not coalesce then
    c.undo_stack = c.undo_stack or {}
    c.undo_stack[#c.undo_stack + 1] = { text = c.text, cursor = c.cursor }
    if #c.undo_stack > UNDO_LIMIT then table.remove(c.undo_stack, 1) end
  end
  c.redo_stack = {}
  c.last_edit_time = now
  c.last_edit_kind = kind
end

local function apply_text(self, c, text, cursor)
  c.text, c.cursor, c.column = text, clamp(cursor, 0, #text), nil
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
    c.cursor, c.column = first + #insert_text, nil
    return
  end
  if not kind then
    if #insert_text == 1 and first == last and insert_text ~= "\n" then kind = "insert"
    elseif #insert_text == 0 and last - first <= 4 then kind = "delete"
    else kind = "other" end
  end
  push_undo(c, kind)
  -- A Rex submit sends Enter immediately after its paste.
  if insert_text ~= "\n" or c.notice ~= rejected_input then c.notice = nil end
  apply_text(self, c, text, first + #insert_text)
end

local function insert(self, text, kind)
  local c = self.cache
  if not text or text == "" then return false end
  text = text:gsub("\r\n", "\n"):gsub("\r", "\n")
  if not utf8.len(text) or text:find("[%z\1-\8\11-\31\127]") or text:find("\194[\128-\159]") then
    c.notice = rejected_input
    return true
  end
  change(self, c.cursor, c.cursor, text, kind)
  return true
end

local function doc_stats(c)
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
    local render = edit and markdown.source or markdown.preview
    layout = { edit = edit, text = c.text, columns = columns, rows = render(c.text, columns) }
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
  return glyph ~= "" and glyph or clip(fragment, 2)
end

local function is_word_char(cp)
  if cp >= 0x4E00 and cp <= 0x9FFF then return true end
  if cp >= 0x3400 and cp <= 0x4DBF then return true end
  if cp >= 0x3040 and cp <= 0x30FF then return true end
  if cp >= 0xAC00 and cp <= 0xD7AF then return true end
  if cp < 128 then
    local ch = string.char(cp)
    return ch:match("[%w_]") ~= nil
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
  place(c, lines, clamp(i + delta, 1, #lines), c.column)
end

local function handle_enter(self)
  local c = self.cache
  local pos = c.cursor
  local line_start = c.text:sub(1, pos):match("^.*()\n") or 0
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

local function show_list(c, filtering)
  -- Filter changes can replace the selected buffer immediately.
  if not save(c) then return end
  c.show_sidebar, c.mode, c.filter_mode = true, "list", filtering == true
  ensure_filtered_selection(c)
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
        local lead = ctx.line:match("^( ? ?)")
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
    local line_start = c.text:sub(1, pos):match("^.*()\n") or 0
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
    c.cursor = c.text:sub(1, pos):match("^.*()\n") or 0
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

local function toggle_sidebar(c)
  if c.wide then
    c.show_sidebar = not c.show_sidebar
    if not c.show_sidebar and c.mode == "list" then
      c.mode = selected(c) and "preview" or "edit"
    end
  else
    if c.mode == "list" then
      c.mode = selected(c) and "preview" or "edit"
    else
      show_list(c)
    end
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
  elseif k == "up" or k == "down" then
    local prev_mode = c.mode
    c.mode = "list"
    browse(c, k == "up" and -1 or 1)
    c.mode = prev_mode
    return true
  elseif ch ~= "" and not ev.ctrl and not ev.alt and not ev.meta and ch:byte(1) >= 0x20 and ch ~= "\x7f" then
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
      return true
    end
    return false
  end

  if c.confirm_delete then
    c.confirm_delete = false
    if k == "y" then remove(self) end
    return true
  end

  if c.filter_mode then
    return handle_filter_key(self, ev)
  end

  if k == "ctrl+b" then
    toggle_sidebar(c)
    return true
  elseif k == "ctrl+s" then
    if c.dirty then save(c) else refresh(c) end
    return true
  elseif k == "ctrl+g" and c.error and c.dirty and selected(c) then
    if save(c, true) then refresh(c) end
    return true
  elseif k == "ctrl+n" or (c.mode ~= "edit" and ch == "n") then
    if save(c) then select_note(c, nil, "edit") end
    return true
  elseif k == "esc" then
    if c.mode == "edit" and (selected(c) or c.dirty) then
      if save(c) then c.mode, c.scroll = "preview", 1 end
    elseif c.mode ~= "edit" and (c.filter_query or "") ~= "" then
      c.filter_query = ""
      if c.mode == "list" then ensure_filtered_selection(c) end
    else
      show_list(c)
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
  elseif ch == "b" then
    toggle_sidebar(c)
    return true
  elseif ch == "c" then
    c.scheme = c.scheme == "auto" and "dark" or c.scheme == "dark" and "light" or "auto"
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
  elseif ch == "d" and selected(c) then
    if save(c) then c.confirm_delete = true end
    return true
  elseif ch == "e" or (k == "enter" and c.mode == "preview") then
    c.mode = "edit"
    return true
  elseif k == "tab" then
    if c.mode == "list" then
      c.mode = selected(c) and "preview" or "edit"
    else
      show_list(c)
    end
    return true
  elseif k == "enter" then
    c.mode = selected(c) and "preview" or "edit"
    return true
  elseif (k == "left" or ch == "h") and c.mode == "preview" and c.wide and c.show_sidebar then
    show_list(c)
    return true
  elseif (k == "right" or ch == "l") and c.mode == "list" and selected(c) then
    c.mode = "preview"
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

local function mouse(self, ev)
  local c = self.cache
  if not ev or not ev.x or not ev.y then return false end
  local x, y = tonumber(ev.x), tonumber(ev.y)
  if not x or not y then return false end

  if c.help then
    if ev.kind == "press" and ev.button == "left" then c.help = false; return true end
    return false
  end
  if c.confirm_delete then return false end

  local hit = c.hit or {}

  -- Header bar clicks
  if ev.kind == "press" and ev.button == "left" and y == 1 then
    if hit.new_btn and x >= hit.new_btn[1] and x <= hit.new_btn[2] then
      if save(c) then select_note(c, nil, "edit") end
      return true
    end
    if hit.search_btn and x >= hit.search_btn[1] and x <= hit.search_btn[2] then
      show_list(c, true)
      return true
    end
    if hit.back_btn and x >= hit.back_btn[1] and x <= hit.back_btn[2] then
      show_list(c)
      return true
    end
    if hit.mode_chip and x >= hit.mode_chip[1] and x <= hit.mode_chip[2] then
      if c.mode == "edit" and (selected(c) or c.dirty) then
        if save(c) then c.mode, c.scroll = "preview", 1 end
      elseif selected(c) then
        c.filter_mode, c.mode = false, "edit"
      end
      return true
    end
    return false
  end

  local body_top = 2
  local body_bot = body_top + (c.body_height or c.height or 1) - 1
  if y < body_top or y > body_bot then return false end
  local body_y = y - body_top + 1

  local in_side = c.sidebar > 0 and x <= c.sidebar

  if ev.kind == "wheel" and ev.dy and ev.dy ~= 0 then
    local delta = ev.dy > 0 and 3 or -3
    if in_side then
      local vis = visible_notes(c)
      c.first = clamp(c.first + delta, 1, #vis - c.page + 1)
      if c.mode == "list" then browse(c, delta) end
    elseif c.mode == "edit" then
      move(c, delta)
    else
      c.scroll = clamp(c.scroll + delta, 1, #rows(c) - c.height + 1)
    end
    return true
  end

  if ev.kind == "press" and ev.button == "left" then
    if in_side then
      if hit.filter_bar_y and body_y == hit.filter_bar_y then
        show_list(c, true)
        return true
      end
      local list_y = body_y - (c.side_top_pad or 0) - (c.side_filter_h or 0)
      if list_y >= 1 then
        local position = math.floor((list_y - 1) / c.stride)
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

    -- Document scrollbar click
    if hit.doc_rail_x and x == hit.doc_rail_x then
      local lines = rows(c)
      local doc_y = body_y - (c.top_pad or 0)
      if doc_y >= 1 and doc_y <= c.height and #lines > c.height then
        local rel = clamp(doc_y - 1, 0, c.height - 1)
        local target = math.floor(rel * (#lines - c.height + 1) / math.max(1, c.height - 1)) + 1
        if c.mode == "edit" then
          local idx = clamp(math.floor(rel * #lines / math.max(1, c.height)) + 1, 1, #lines)
          place(c, lines, idx, 0)
        else
          c.scroll = clamp(target, 1, #lines - c.height + 1)
        end
        return true
      end
    end

    local doc_y = body_y - (c.top_pad or 0)
    if c.mode == "edit" then
      local lines = rows(c)
      if doc_y >= 1 then
        c.column = nil
        place(c, lines, clamp(c.top + doc_y - 1, 1, #lines), x - c.left)
      end
      return true
    elseif selected(c) then
      c.filter_mode = false
      local meta = c.preview_row_map and c.preview_row_map[doc_y]
      if meta and meta.task_line and meta.task_col then
        local tx = c.left + meta.task_col - 1
        if x >= tx and x <= tx + 2 then
          toggle_task_line(self, meta.task_line)
          return true
        end
      end
      local now = now_sec()
      local lc = c.last_click
      if lc and (now - lc.t) <= DOUBLE_CLICK_SEC and lc.y == doc_y then
        c.last_click = nil
        c.mode = "edit"
        if meta and meta.src_line then
          c.cursor = byte_offset_of_line(c.text, meta.src_line)
          c.column = nil
        end
      else
        c.last_click = { t = now, y = doc_y }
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
  local passive = C("#1c2430", "#e6ecf4")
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
    hdr_btn = S{ fg = muted, bg = panel },
    hdr_btn_active = S{ fg = blue, bg = panel, bold = true },
    chip_preview = S{ fg = ink, bg = chip_bg, bold = true },
    chip_edit = S{ fg = blue, bg = edit_chip_bg, bold = true },
    status_saved = S{ fg = muted, bg = panel },
    status_saving = S{ fg = blue, bg = panel },
    status_warn = S{ fg = amber, bg = panel, bold = true },
    status_err = S{ fg = red, bg = panel, bold = true },
    foot = S{ fg = muted, bg = sub },
    foot_key = S{ fg = ink, bg = chip_bg, bold = true },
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
    sel_pas = S{ fg = ink, bg = passive, bold = true },
    sel_pas_detail = S{ fg = muted, bg = passive },
    sel_pas_bar = S{ fg = subtle, bg = passive },
    sel_pas_time = S{ fg = subtle, bg = passive },
    filter = S{ fg = ink, bg = filter_bg },
    filter_prompt = S{ fg = blue, bg = filter_bg, bold = true },
    filter_dim = S{ fg = subtle, bg = filter_bg },
    border = S{ fg = border, bg = side },
    border_active = S{ fg = blue, bg = side },
    rail_track = S{ fg = rail_track, bg = paper },
    rail_thumb = S{ fg = rail_thumb, bg = paper },
    side_rail_track = S{ fg = rail_track, bg = side },
    side_rail_thumb = S{ fg = rail_thumb, bg = side },
    empty_title = S{ fg = ink, bg = paper, bold = true },
    empty_body = S{ fg = muted, bg = paper },
    empty_key = S{ fg = blue, bg = chip_bg, bold = true },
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

local function relative_time(mtime)
  if type(mtime) ~= "number" or mtime <= 0 then return "" end
  local diff = os.time() - math.floor(mtime)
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

local function header(c, frame, p, vis)
  frame:fill(p.bar)
  local hit = c.hit
  if c.sidebar > 0 then
    local title_st = (c.mode == "list" or c.filter_mode) and p.hdr_accent or p.title
    local count_str = (#vis == #c.notes) and tostring(#c.notes) or (#vis .. "/" .. #c.notes)
    local x = frame:print(2, 1, title_st("Notes"), p.bar(" "), p.hdr_count(" " .. count_str .. " "))
    if c.wide and c.sidebar >= 18 then
      local nx = c.sidebar - 2
      frame:print(nx, 1, p.hdr_btn(" + "))
      hit.new_btn = { nx, nx + 2 }
      local sx = nx - 3
      if sx > x + 1 then
        frame:print(sx, 1, (c.filter_mode or (c.filter_query or "") ~= "") and p.hdr_btn_active(" / ") or p.hdr_btn(" / "))
        hit.search_btn = { sx, sx + 2 }
      end
    end
    if not c.wide then
      if frame.width >= 16 then
        local nx = frame.width - 2
        frame:print(nx, 1, p.hdr_btn(" + "))
        hit.new_btn = { nx, nx + 2 }
        local sx = nx - 3
        frame:print(sx, 1, (c.filter_mode or (c.filter_query or "") ~= "") and p.hdr_btn_active(" / ") or p.hdr_btn(" / "))
        hit.search_btn = { sx, sx + 2 }
      end
      return
    end
  end

  local chip_label = c.mode == "edit" and " EDITING " or " PREVIEW "
  local chip_st = c.mode == "edit" and p.chip_edit or p.chip_preview
  local chip_w = width(chip_label)

  local status_text, status_st = "", p.status_saved
  if c.error then
    status_text = c.dirty and "! Unsaved" or "! Error"
    status_st = p.status_err
  elseif c.dirty then
    status_text = "◌ Saving…"
    status_st = p.status_saving
  elseif selected(c) then
    status_text = "✓ Saved"
    status_st = p.status_saved
  end

  local right_w = chip_w + (status_text ~= "" and (width(status_text) + 2) or 0) + 1
  local doc_x = c.wide and c.sidebar > 0 and (c.sidebar + 3) or 2
  local space = frame.width - doc_x - right_w
  if space < 6 then
    status_text = ""
    right_w = chip_w + 1
    space = frame.width - doc_x - right_w
  end
  if space < 6 and chip_w > 0 then
    chip_label = c.mode == "edit" and " EDIT " or " READ "
    chip_w = width(chip_label)
    right_w = chip_w + 1
    space = frame.width - doc_x - right_w
  end

  local doc_title
  if selected(c) then
    local t = c.dirty and markdown.summary(c.text) or (selected(c).title or markdown.summary(selected(c).text))
    doc_title = t
  else
    doc_title = "New note"
  end

  if not c.wide and space >= 12 then
    local back = "← Notes"
    frame:print(2, 1, p.hdr_accent(back), p.bar("  "))
    hit.back_btn = { 2, 2 + width(back) - 1 }
    local rem = space - width(back) - 2
    if rem >= 3 then
      frame:print(2 + width(back) + 2, 1, p.title(fit(doc_title, rem)))
    end
  elseif space >= 1 then
    frame:print(doc_x, 1, p.title(fit(doc_title, space)))
  end

  local rx = frame.width - chip_w
  if rx >= 1 then
    frame:print(rx, 1, chip_st(chip_label))
    hit.mode_chip = { rx, rx + chip_w - 1 }
  end
  if status_text ~= "" then
    local sx = rx - width(status_text) - 2
    if sx > doc_x then
      frame:print(sx, 1, status_st(status_text))
    end
  end
end

local function footer(c, frame, p)
  if c.confirm_delete then
    frame:fill(p.foot_err)
    if frame.width < 26 then
      frame:print(1, 1, p.foot_err(" Delete? y / Esc "))
      return
    end
    local title = fit(markdown.summary(c.text), math.max(8, frame.width - 34))
    frame:print(2, 1, p.foot_err('Delete "' .. title .. '"?  '),
      p.foot_err_key(" y "), p.foot_err(" delete  "),
      p.foot_key(" Esc "), p.foot_err(" cancel"))
    return
  end

  frame:fill(p.foot)
  local hints
  if c.error then
    if c.deleted_backup and not c.undo_delete_timer then
      hints = { { "u", "retry restore" } }
    else
      hints = c.dirty and { { "Ctrl+S", "retry" }, { "Ctrl+G", "save copy" } }
        or { { c.mode == "edit" and "Ctrl+S" or "r", "reload" } }
      if c.dirty and frame.width < 34 then hints = { { "^S", "retry" }, { "^G", "copy" } } end
      if not selected(c) then hints[2] = nil end
    end
  elseif c.filter_mode then
    hints = { { "type", "filter" }, { "↑↓", "select" }, { "↵", "open" }, { "Esc", "clear" } }
  elseif c.mode == "edit" then
    hints = { { "Esc", "preview" }, { "Tab", "notes" }, { "^N", "new" }, { "^Z", "undo" }, { "^S", "save" } }
    if frame.width < 48 then hints = { { "Esc", "read" }, { "^Z", "undo" }, { "^S", "save" } } end
  elseif c.mode == "list" then
    hints = { { "n", "new" }, { "/", "search" }, { "↵", "read" }, { "e", "edit" }, { "d", "del" }, { "?", "help" }, { "q", "close" } }
    if c.deleted_backup then table.insert(hints, 1, { "u", "undo" }) end
    if frame.width < 52 then hints = { { "n", "new" }, { "/", "find" }, { "↵", "read" }, { "d", "del" }, { "q", "close" } } end
  else
    hints = { { "e", "edit" }, { "/", "search" }, { "b", "sidebar" }, { "n", "new" }, { "?", "help" }, { "q", "close" } }
    if c.deleted_backup then table.insert(hints, 1, { "u", "undo" }) end
    if frame.width < 52 then hints = { { "e", "edit" }, { "Esc", "list" }, { "n", "new" }, { "q", "close" } } end
  end

  local meta = ""
  if not c.error and frame.width >= 56 and (selected(c) or c.text ~= "") then
    local st = doc_stats(c)
    local pct = ""
    if c.mode == "preview" or c.mode == "edit" then
      local lines = rows(c)
      local total = #lines
      local top = c.mode == "edit" and c.top or c.scroll
      if total > (c.height or 1) then
        local p_val = clamp(math.floor((top + (c.height or 1) - 1) * 100 / total + 0.5), 0, 100)
        pct = " · " .. p_val .. "%"
      else
        pct = " · 100%"
      end
    end
    meta = st.words .. "w" .. pct
  end
  local meta_w = meta ~= "" and (width(meta) + 2) or 0
  local max_x = frame.width - meta_w

  local x = 2
  for _, h in ipairs(hints) do
    local key_s = " " .. h[1] .. " "
    local cells = width(key_s) + 1 + width(h[2])
    if x + cells - 1 > max_x then break end
    frame:print(x, 1, p.foot_key(key_s), p.foot(" " .. h[2]))
    x = x + cells + (frame.width < 48 and 1 or 2)
  end

  if meta ~= "" and x <= frame.width - width(meta) then
    frame:print(frame.width - width(meta), 1, p.foot_meta(meta))
  end
end

local function draw_list(c, frame, p, vis)
  frame:fill(p.side)
  local show_filter = c.filter_mode or (c.filter_query or "") ~= ""
  c.side_filter_h = show_filter and 1 or 0
  local work = frame
  if show_filter then
    local fbar
    fbar, work = frame:cut_top(1)
    fbar:fill(p.filter)
    c.hit.filter_bar_y = 1
    local q = c.filter_query or ""
    if q == "" then
      fbar:print(1, 1, p.filter_prompt(" / "), p.filter_dim(c.filter_mode and "type to filter…" or "filter"))
    else
      local cnt = #vis .. "/" .. #c.notes
      local max_q = math.max(1, fbar.width - width(cnt) - 5)
      fbar:print(1, 1, p.filter_prompt(" / "), p.filter(fit(q, max_q)))
      fbar:print(fbar.width - width(cnt), 1, p.filter_dim(cnt))
    end
  end

  c.side_top_pad = (not show_filter and work.height >= 10) and 1 or 0
  if c.side_top_pad > 0 then
    local _
    _, work = work:cut_top(c.side_top_pad)
  end

  c.stride = work.height >= 15 and 3 or (work.height >= 6 and 2 or 1)
  c.page = math.max(1, math.floor(work.height / c.stride))

  local vis_pos = nil
  for i, item in ipairs(vis) do
    if item.index == c.index then vis_pos = i; break end
  end
  if vis_pos and (c.mode == "list" or c.filter_mode or c.visible_index ~= c.index or c.visible_page ~= c.page) then
    c.first = clamp(c.first, vis_pos - c.page + 1, vis_pos)
  end
  c.visible_index, c.visible_page = c.index, c.page
  c.first = clamp(c.first, 1, #vis - c.page + 1)

  local has_rail = #vis > c.page and work.width >= 10
  local list_w = work.width - (has_rail and 1 or 0)

  if #vis == 0 then
    local msg = #c.notes == 0 and "No saved notes" or "No matching notes"
    work:print(2, 1, p.detail(fit(msg, math.max(1, list_w - 2))))
    return
  end

  local is_focused = c.mode == "list" or c.filter_mode
  for slot = 0, math.min(#vis - c.first, c.page - 1) do
    local item = vis[c.first + slot]
    local note, chosen = item.note, c.index == item.index
    local row = slot * c.stride + 1
    if not note.title then note.title, note.detail = markdown.summary(note.text) end
    local title, detail = note.title, note.detail
    if chosen and c.dirty then title, detail = markdown.summary(c.text) end
    local time_s = relative_time(note.updated)
    local main = chosen and (is_focused and p.sel_act or p.sel_pas) or p.side
    local secondary = chosen and (is_focused and p.sel_act_detail or p.sel_pas_detail) or p.detail
    local bar_st = chosen and (is_focused and p.sel_act_bar or p.sel_pas_bar) or p.side
    local time_st = chosen and (is_focused and p.sel_act_time or p.sel_pas_time) or p.time

    if chosen then
      local blank = string.rep(" ", list_w)
      local fill_rows = c.stride >= 2 and 2 or 1
      for r = 0, fill_rows - 1 do
        work:print(1, row + r, main(blank))
      end
    end

    local time_w = (list_w >= 18 and time_s ~= "") and (width(time_s) + 1) or 0
    local title_w = math.max(1, list_w - 3 - time_w)
    work:print(1, row, bar_st(chosen and (is_focused and "▎ " or "│ ") or "  "), main(fit(title, title_w)))
    if time_w > 0 then
      work:print(list_w - width(time_s), row, time_st(time_s))
    end
    if c.stride >= 2 then
      work:print(3, row + 1, secondary(fit(detail, math.max(1, list_w - 3))))
    end
  end

  if has_rail then
    draw_scrollbar(work, work.width, 1, c.page * c.stride, #vis, c.first, p.side_rail_track, p.side_rail_thumb)
  end
end

local function draw_empty(c, frame, p)
  local title = #c.notes == 0 and "No notes yet" or "Select a note"
  local hint_line = "Press  n  to write a new note"
  local cy = math.max(1, math.floor(frame.height / 2))
  local avail = math.max(4, frame.width - c.left)
  local tx = c.left + math.max(0, math.floor((avail - width(title)) / 2))
  frame:print(tx, cy, p.empty_title(fit(title, avail)))
  if cy + 2 <= frame.height and avail >= 18 then
    local lx = c.left + math.max(0, math.floor((avail - width(hint_line)) / 2))
    frame:print(lx, cy + 2, p.empty_body("Press "), p.empty_key(" n "), p.empty_body(" to write a new note"))
  end
end

local function draw_help(frame, p)
  frame:fill(p.help_bg)
  local hdr, rest = frame:cut_top(1)
  hdr:fill(p.help_title)
  hdr:print(2, 1, p.help_title("Rexue Notes — Keyboard Shortcuts"))
  local items = {
    { "n / Ctrl+N", "Create a new note" },
    { "e / Enter", "Edit current note (from preview)" },
    { "Esc", "Save & preview, clear filter, or return to list" },
    { "Tab", "Indent in list/code, else switch to notes list" },
    { "Shift+Tab", "Outdent list item" },
    { "Ctrl+Z / Ctrl+Y", "Undo / Redo edits" },
    { "Ctrl+W / Alt+BS", "Delete previous word" },
    { "Ctrl+U / Ctrl+K", "Delete to line start / end" },
    { "Alt+← / Alt+→", "Move by word" },
    { "/", "Live search notes in sidebar" },
    { "b / Ctrl+B", "Toggle sidebar (focus mode)" },
    { "x / Click ☐", "Toggle task checkbox in preview" },
    { "d → y / u", "Delete note (confirm) / undo recent delete" },
    { "h / l / ← / →", "Focus sidebar / preview" },
    { "c", "Cycle theme: auto → dark → light" },
    { "r / Ctrl+S", "Refresh / save now (Ctrl+G saves copy on conflict)" },
    { "Double-click", "Jump from preview into editor" },
    { "? / Esc / q", "Toggle help / close" },
  }
  local y = 2
  local key_col = rest.width >= 50 and 19 or 16
  for _, it in ipairs(items) do
    if y > rest.height then break end
    rest:print(3, y, p.help_key(rex.text.pad(it[1], key_col)), p.help_bg(fit(it[2], math.max(1, rest.width - key_col - 4))))
    y = y + 1
  end
end

local function draw_document(c, frame, p)
  local lines = rows(c)
  c.preview_row_map = {}

  if c.mode == "edit" then
    local caret = cursor_row(c, lines)
    c.top = clamp(c.top, caret - c.height + 1, caret)
    c.top = clamp(c.top, 1, #lines - c.height + 1)
    local blank = string.rep(" ", math.max(1, c.columns))
    for i = c.top, math.min(#lines, c.top + c.height - 1) do
      local row, y = lines[i], c.top_pad + (i - c.top + 1)
      local is_cur = i == caret
      if is_cur then
        frame:print(c.left, y, p.cur_line(blank))
      end
      local palette = is_cur and p.doc_cur or p.doc
      if row.spans and #row.spans > 0 then
        local x = c.left
        for _, sp in ipairs(row.spans) do
          local st = palette[sp.role] or palette.body
          frame:print(x, y, st(sp.text))
          x = x + width(sp.text)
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
      frame:print(c.left + 2, c.top_pad + 1, p.doc_cur.dim("Start typing…"))
    end
    if c.doc_rail_x and #lines > c.height then
      draw_scrollbar(frame, c.doc_rail_x, c.top_pad + 1, c.height, #lines, c.top, p.rail_track, p.rail_thumb)
    end
  elseif selected(c) then
    c.scroll = clamp(c.scroll, 1, #lines - c.height + 1)
    local card_blank = string.rep(" ", math.max(1, c.columns))
    for i = c.scroll, math.min(#lines, c.scroll + c.height - 1) do
      local row = lines[i]
      local doc_y = i - c.scroll + 1
      local y = c.top_pad + doc_y
      c.preview_row_map[doc_y] = row
      if row.fill == "code_bg" then
        frame:print(c.left, y, p.code_bg(card_blank))
      end
      local x = c.left
      for _, span in ipairs(row.spans or {}) do
        local st = p.doc[span.role] or p.doc.body
        frame:print(x, y, st(span.text))
        x = x + width(span.text)
      end
    end
    if c.doc_rail_x and #lines > c.height then
      draw_scrollbar(frame, c.doc_rail_x, c.top_pad + 1, c.height, #lines, c.scroll, p.rail_track, p.rail_thumb)
    end
  else
    draw_empty(c, frame, p)
  end
end

local function draw(self, frame)
  local c, w, h = self.cache, frame.width, frame.height
  local p = get_palette(c)
  c.hit = {}
  c.last_width, c.last_height, c.wide = w, h, w >= 68
  local vis = visible_notes(c)

  local force_sidebar = c.mode == "list" or c.filter_mode
  local show_side = c.wide and (c.show_sidebar or force_sidebar) or (not c.wide and force_sidebar)
  c.sidebar = show_side and (c.wide and math.min(34, math.floor(w / 3)) or w) or 0

  frame:fill(p.paper)
  if w < 5 or h < 3 then
    frame:print(1, 1, p.doc.dim("Notes"))
    return
  end

  local head, body = frame:cut_top(1)
  local foot
  body, foot = body:cut_bottom(1)
  header(c, head, p, vis)
  footer(c, foot, p)

  if (c.error or c.notice) and body.height > 1 then
    local bar
    body, bar = body:cut_bottom(1)
    local is_err = c.error ~= nil
    local bg = is_err and p.foot_err or p.foot_notice
    bar:fill(bg)
    local reason = markdown.display(tostring(c.error or c.notice)):gsub("^.-%.lua:%d+: ", "")
    bar:print(2, 1, bg(fit(reason, w - 3)))
  end

  c.body_height = body.height
  if c.help then
    draw_help(body, p)
    return
  end

  if c.sidebar > 0 then
    local list = body:cut_left(c.sidebar)
    draw_list(c, list, p, vis)
    if not c.wide then return end
    local edge = (c.mode == "list" or c.filter_mode) and p.border_active or p.border
    for y = 1, body.height do body:print(c.sidebar + 1, y, edge("│")) end
  end

  local doc_start = c.wide and c.sidebar > 0 and (c.sidebar + 1) or 0
  local doc_area_w = w - doc_start
  local pad_l = doc_area_w >= 28 and 3 or 2
  local pad_r = doc_area_w >= 28 and 2 or 1
  local rail_w = doc_area_w >= 16 and 1 or 0
  local avail = math.max(2, doc_area_w - pad_l - pad_r - rail_w)
  local measure = math.min(avail, MAX_MEASURE)
  local extra = math.max(0, avail - measure)
  local center_pad = math.floor(extra / 2)

  c.left = doc_start + 1 + pad_l + center_pad
  c.columns = measure
  c.doc_rail_x = rail_w > 0 and w or nil
  c.hit.doc_rail_x = c.doc_rail_x
  c.top_pad = body.height >= 8 and 1 or 0
  c.height = math.max(1, body.height - c.top_pad)

  draw_document(c, body, p)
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
    last_width = c.last_width,
    last_height = c.last_height,
    show_sidebar = c.show_sidebar,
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
    c.show_sidebar = true
    c.filter_mode = false
    c.filter_query = ""
    c.help = false
    c.scheme = "auto"
    c.hit = {}
    select_note(c, nil, "edit")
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
      if self.cache.mode == "edit" then return insert(self, ev.text, "paste") end
      return false
    end,
  },
  draw = draw,
}
