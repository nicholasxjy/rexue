-- Pure Lua 5.1 read-only Git diff engine for Rexue.
-- No rex.tui dependency; works inside Rex luablock and standalone Lua 5.1/LuaJIT.
-- Security invariants:
--   * Never interpolate paths, refs, or selections into shell commands.
--   * Always pass separate argv arrays to exec_fn (default rex.exec).
--   * Always disable external diff/textconv/color/pager.
--   * Strictly read-only Git commands only.

local M = {}

local TABSTOP_DEFAULT = 4
local MAX_WORD_DIFF_BYTES = 1000
local MAX_WORD_DIFF_CELLS = 16000
local MAX_LINES_PER_FILE = 10000
local MAX_UNTRACKED_BYTES = 512 * 1024
local MAX_UNTRACKED_STAT_COUNT_BYTES = 64 * 1024
local MAX_REF_FILE_BYTES = 512 * 1024
local MAX_STATUS_ENTRIES = 2000
local POLL_BATCH = 512
local MAX_CONTENT_SAMPLES = 32
local MAX_SAMPLE_BYTES = 16 * 1024
local MIN_TIME_LEFT_MS = 80
local BINARY_SNIFF_BYTES = 8000
local NO_EOF_TEXT = "⊘ No newline at end of file"

local DEFAULT_EXEC = nil
local DEFAULT_EXEC_START = nil
local DEFAULT_FS = nil
local DEFAULT_TIME_LEFT = nil

function M.configure(opts)
  opts = opts or {}
  if opts.exec ~= nil then DEFAULT_EXEC = opts.exec end
  if opts.exec_start ~= nil then DEFAULT_EXEC_START = opts.exec_start end
  if opts.fs ~= nil then DEFAULT_FS = opts.fs end
  if opts.time_left ~= nil then DEFAULT_TIME_LEFT = opts.time_left end
end

local function get_exec(opts)
  if opts and opts.exec then return opts.exec end
  if DEFAULT_EXEC then return DEFAULT_EXEC end
  if type(rex) == "table" and type(rex.exec) == "function" then
    return rex.exec
  end
  return nil
end

local function get_exec_start(opts)
  if opts and opts.exec_start then return opts.exec_start end
  if opts and opts.exec then return nil end
  if DEFAULT_EXEC_START then return DEFAULT_EXEC_START end
  if not DEFAULT_EXEC and type(rex) == "table" and type(rex.exec) == "table" and type(rex.exec.start) == "function" then
    return rex.exec.start
  end
  return nil
end

local function get_fs(opts)
  if opts and opts.fs then return opts.fs end
  if DEFAULT_FS then return DEFAULT_FS end
  if type(rex) == "table" and type(rex.fs) == "table" then
    return rex.fs
  end
  return nil
end

local function time_left_ms(opts)
  local fn = (opts and opts.time_left) or DEFAULT_TIME_LEFT
  if fn then
    local ok, val = pcall(fn)
    if ok and type(val) == "number" then return val end
    return nil
  end
  if type(rex) == "table" and type(rex.time_left) == "function" then
    local ok, val = pcall(rex.time_left)
    -- In Rex 1.1.0-preview.4, rex.time_left() returns seconds, not milliseconds.
    if ok and type(val) == "number" then return val * 1000 end
  end
  return nil
end

local function has_time_budget(opts, min_ms)
  local left = time_left_ms(opts)
  if left == nil then return true end
  return left >= (min_ms or MIN_TIME_LEFT_MS)
end

-- Build a safe Git argv array. Never uses a shell.
-- Always disables pager, pathspec globs/magic, quotepath escaping.
local function git_run_args(repo, subargs)
  -- Background status checks must not take the index lock or write stat data.
  local args = { "git", "--no-pager", "--no-optional-locks", "--literal-pathspecs", "-c", "core.quotepath=false", "-C", repo }
  for i = 1, #subargs do
    args[#args + 1] = subargs[i]
  end
  return args
end

local function run_git(repo, subargs, opts)
  local exec_fn = get_exec(opts)
  if not exec_fn then
    return nil, "No exec function available"
  end
  local args = git_run_args(repo, subargs)
  local res, err = exec_fn(args, { timeout = (opts and opts.timeout) or 15 })
  if not res then
    return nil, err or "Failed to execute git"
  end
  return res
end

local function run_git_batch(repo, cmds, opts)
  local exec_start = get_exec_start(opts)
  local timeout = (opts and opts.timeout) or 15
  if exec_start and #cmds > 1 then
    local jobs = {}
    for i = 1, #cmds do
      local job, err = exec_start(git_run_args(repo, cmds[i]), { timeout = timeout })
      if not job then
        -- Wait already-launched jobs before returning error so none leak.
        for j = 1, i - 1 do pcall(function() jobs[j]:wait() end) end
        return nil, err or "Failed to execute git"
      end
      jobs[i] = job
    end
    local results = {}
    for i = 1, #jobs do
      local res, err = jobs[i]:wait()
      if not res then return nil, err or "Failed to wait for git" end
      results[i] = res
    end
    return results
  end
  local results = {}
  for i = 1, #cmds do
    local res, err = run_git(repo, cmds[i], opts)
    if not res then return nil, err end
    results[i] = res
  end
  return results
end

--------------------------------------------------------------------------------
-- UTF-8, display width, tab expansion, and column slicing helpers
--------------------------------------------------------------------------------

-- Decode a single UTF-8 sequence starting at byte index i.
-- Returns (codepoint, next_index). Clamps safely on invalid bytes.
local function utf8_next(s, i)
  local len = #s
  local b1 = s:byte(i)
  if not b1 then return nil, len + 1 end
  if b1 < 0x80 then
    return b1, i + 1
  elseif b1 >= 0xC2 and b1 <= 0xDF and i + 1 <= len then
    local b2 = s:byte(i + 1)
    if b2 >= 0x80 and b2 <= 0xBF then
      return (b1 - 0xC0) * 64 + (b2 - 0x80), i + 2
    end
  elseif b1 >= 0xE0 and b1 <= 0xEF and i + 2 <= len then
    local b2, b3 = s:byte(i + 1), s:byte(i + 2)
    if b2 >= 0x80 and b2 <= 0xBF and b3 >= 0x80 and b3 <= 0xBF then
      return (b1 - 0xE0) * 4096 + (b2 - 0x80) * 64 + (b3 - 0x80), i + 3
    end
  elseif b1 >= 0xF0 and b1 <= 0xF4 and i + 3 <= len then
    local b2, b3, b4 = s:byte(i + 1), s:byte(i + 2), s:byte(i + 3)
    if b2 >= 0x80 and b2 <= 0xBF and b3 >= 0x80 and b3 <= 0xBF and b4 >= 0x80 and b4 <= 0xBF then
      return (b1 - 0xF0) * 262144 + (b2 - 0x80) * 4096 + (b3 - 0x80) * 64 + (b4 - 0x80), i + 4
    end
  end
  return 0xFFFD, i + 1
end

local function is_zero_width(cp)
  return cp < 0x20
    or (cp >= 0x7F and cp <= 0x9F)
    or (cp >= 0x0300 and cp <= 0x036F)
    or (cp >= 0x1AB0 and cp <= 0x1AFF)
    or (cp >= 0x1DC0 and cp <= 0x1DFF)
    or (cp >= 0x200B and cp <= 0x200F)
    or (cp >= 0x202A and cp <= 0x202E)
    or (cp >= 0x2060 and cp <= 0x206F)
    or (cp >= 0x20D0 and cp <= 0x20FF)
    or (cp >= 0xFE00 and cp <= 0xFE0F)
    or (cp >= 0xFE20 and cp <= 0xFE2F)
    or cp == 0xFEFF
end

local function is_wide_cp(cp)
  if cp < 0x1100 then return false end
  return (cp >= 0x1100 and cp <= 0x115F)
    or cp == 0x2329 or cp == 0x232A
    or (cp >= 0x2E80 and cp <= 0x303E)
    or (cp >= 0x3040 and cp <= 0x3247)
    or (cp >= 0x3250 and cp <= 0x4DBF)
    or (cp >= 0x4E00 and cp <= 0xA4CF)
    or (cp >= 0xA960 and cp <= 0xA97C)
    or (cp >= 0xAC00 and cp <= 0xD7A3)
    or (cp >= 0xF900 and cp <= 0xFAFF)
    or (cp >= 0xFE10 and cp <= 0xFE19)
    or (cp >= 0xFE30 and cp <= 0xFE6F)
    or (cp >= 0xFF00 and cp <= 0xFF60)
    or (cp >= 0xFFE0 and cp <= 0xFFE6)
    or (cp >= 0x1F300 and cp <= 0x1F64F)
    or (cp >= 0x1F680 and cp <= 0x1F6FF)
    or (cp >= 0x1F900 and cp <= 0x1FAFF)
    or (cp >= 0x20000 and cp <= 0x2FFFD)
    or (cp >= 0x30000 and cp <= 0x3FFFD)
end

local function cp_width(cp)
  if is_zero_width(cp) then return 0 end
  if is_wide_cp(cp) then return 2 end
  return 1
end

local function char_width(ch, cp, width_fn)
  if cp < 0x80 then
    if cp < 0x20 or cp == 0x7F then return 0 end
    return 1
  end
  if width_fn then
    local w = width_fn(ch)
    if type(w) == "number" then return w end
  end
  return cp_width(cp)
end

-- Strip trailing CR and sanitize any stray CR bytes to avoid terminal glitches.
local function sanitize_line(s)
  if not s or s == "" then return "" end
  if s:sub(-1) == "\r" then s = s:sub(1, -2) end
  if s:find("\r", 1, true) then s = s:gsub("\r", "") end
  return s
end

-- Expand ASCII tabs to spaces using visual display columns.
-- Necessary because rex.text.width treats '\t' as width 0.
function M.expand_tabs(str, tabstop, width_fn)
  if not str or str == "" then return "" end
  if not str:find("\t", 1, true) then return str end
  tabstop = tabstop or TABSTOP_DEFAULT
  if tabstop < 1 then tabstop = TABSTOP_DEFAULT end
  local out = {}
  local col = 0
  local i = 1
  local len = #str
  while i <= len do
    local b = str:byte(i)
    if b == 9 then -- '\t'
      local pad = tabstop - (col % tabstop)
      out[#out + 1] = string.rep(" ", pad)
      col = col + pad
      i = i + 1
    elseif b < 0x80 then
      -- Batch consecutive printable ASCII bytes without tabs
      local j = i + 1
      while j <= len do
        local bj = str:byte(j)
        if bj == 9 or bj >= 0x80 then break end
        j = j + 1
      end
      local run = str:sub(i, j - 1)
      out[#out + 1] = run
      for k = i, j - 1 do
        local bk = str:byte(k)
        if bk >= 0x20 and bk ~= 0x7F then col = col + 1 end
      end
      i = j
    else
      local cp, ni = utf8_next(str, i)
      local ch = str:sub(i, ni - 1)
      out[#out + 1] = ch
      col = col + char_width(ch, cp, width_fn)
      i = ni
    end
  end
  return table.concat(out)
end

-- Compute display width of a string (expanding tabs first).
function M.display_width(str, width_fn, tabstop)
  if not str or str == "" then return 0 end
  local s = str:find("\t", 1, true) and M.expand_tabs(str, tabstop, width_fn) or str
  if width_fn then
    return width_fn(s)
  end
  local col = 0
  local i = 1
  local len = #s
  while i <= len do
    local b = s:byte(i)
    if b < 0x80 then
      if b >= 0x20 and b ~= 0x7F then col = col + 1 end
      i = i + 1
    else
      local cp, ni = utf8_next(s, i)
      col = col + cp_width(cp)
      i = ni
    end
  end
  return col
end

-- Slice a string by visual column window [start_col, start_col + max_cols).
-- Handles CJK double-width glyphs cleanly at both edges and expands tabs first.
-- Returns (sliced_str, used_cols).
function M.slice_cols(str, start_col, max_cols, width_fn, truncate_fn)
  if not str or str == "" or not max_cols or max_cols <= 0 then
    return "", 0
  end
  start_col = start_col or 0
  if start_col < 0 then start_col = 0 end
  local s = str:find("\t", 1, true) and M.expand_tabs(str, TABSTOP_DEFAULT, width_fn) or str

  if start_col == 0 and truncate_fn and width_fn then
    local total = width_fn(s)
    if total <= max_cols then return s, total end
    local sliced = truncate_fn(s, max_cols)
    return sliced, width_fn(sliced)
  end

  local out = {}
  local col = 0
  local used = 0
  local end_col = start_col + max_cols
  local i = 1
  local len = #s
  while i <= len do
    local cp, ni = utf8_next(s, i)
    local ch = s:sub(i, ni - 1)
    local w = char_width(ch, cp, width_fn)
    local next_col = col + w
    if w == 0 then
      if col > start_col and col <= end_col then
        out[#out + 1] = ch
      end
    elseif next_col <= start_col then
      -- Completely before window.
    elseif col < start_col and next_col > start_col then
      -- Double-width char straddles the left boundary: replace visible half with space.
      local vis = next_col - start_col
      if vis > max_cols then vis = max_cols end
      out[#out + 1] = string.rep(" ", vis)
      used = used + vis
    elseif next_col <= end_col then
      out[#out + 1] = ch
      used = used + w
    else
      -- Does not fit at right boundary.
      break
    end
    col = next_col
    if col >= end_col then break end
    i = ni
  end
  return table.concat(out), used
end

-- Horizontally slice an array of styled spans ({ text = ..., hl = bool })
-- across visual column window [start_col, start_col + max_cols).
-- Returns (sliced_spans, used_cols).
function M.slice_spans(spans, start_col, max_cols, width_fn)
  if not spans or #spans == 0 or not max_cols or max_cols <= 0 then
    return {}, 0
  end
  start_col = start_col or 0
  if start_col < 0 then start_col = 0 end
  local end_col = start_col + max_cols
  local col = 0
  local used = 0
  local out = {}
  local cur_hl = nil
  local buf = {}

  local function flush_buf()
    if #buf == 0 then return end
    out[#out + 1] = { text = table.concat(buf), hl = cur_hl }
    buf = {}
  end

  local function push(text, hl)
    if text == "" then return end
    if cur_hl ~= hl then
      flush_buf()
      cur_hl = hl
    end
    buf[#buf + 1] = text
  end

  for si = 1, #spans do
    if col >= end_col then break end
    local sp = spans[si]
    local text = sp.text or ""
    local hl = sp.hl and true or false
    local i = 1
    local len = #text
    local run_start = nil
    while i <= len do
      local b = text:byte(i)
      if b < 0x80 then
        local w = (b < 0x20 or b == 0x7F) and 0 or 1
        local next_col = col + w
        if w == 0 then
          if col > start_col and col <= end_col then
            if not run_start then run_start = i end
          elseif run_start then
            push(text:sub(run_start, i - 1), hl)
            run_start = nil
          end
        elseif next_col > start_col and next_col <= end_col then
          if not run_start then run_start = i end
          used = used + 1
        elseif run_start then
          push(text:sub(run_start, i - 1), hl)
          run_start = nil
        end
        col = next_col
        i = i + 1
      else
        if run_start then
          push(text:sub(run_start, i - 1), hl)
          run_start = nil
        end
        local cp, ni = utf8_next(text, i)
        local ch = text:sub(i, ni - 1)
        local w = char_width(ch, cp, width_fn)
        local next_col = col + w
        if w == 0 then
          if col > start_col and col <= end_col then
            push(ch, hl)
          end
        elseif next_col <= start_col then
          -- skip
        elseif col < start_col and next_col > start_col then
          local vis = next_col - start_col
          if vis > max_cols then vis = max_cols end
          push(string.rep(" ", vis), hl)
          used = used + vis
        elseif next_col <= end_col then
          push(ch, hl)
          used = used + w
        else
          col = end_col
          break
        end
        col = next_col
        i = ni
      end
      if col >= end_col then break end
    end
    if run_start then
      push(text:sub(run_start, i - 1), hl)
    end
  end
  flush_buf()

  return out, used
end

--------------------------------------------------------------------------------
-- Tokenizer & LCS word-level intra-line diff
--------------------------------------------------------------------------------

local function is_ident_byte(b)
  return (b >= 48 and b <= 57)   -- 0-9
    or (b >= 65 and b <= 90)     -- A-Z
    or (b >= 97 and b <= 122)    -- a-z
    or b == 95                   -- _
end

local function is_space_byte(b)
  return b == 32 or b == 9
end

local function tokenize(s)
  local toks = {}
  local i = 1
  local len = #s
  while i <= len do
    local b = s:byte(i)
    if b < 128 then
      if is_ident_byte(b) then
        local j = i + 1
        while j <= len and s:byte(j) < 128 and is_ident_byte(s:byte(j)) do
          j = j + 1
        end
        toks[#toks + 1] = s:sub(i, j - 1)
        i = j
      elseif is_space_byte(b) then
        local j = i + 1
        while j <= len and is_space_byte(s:byte(j)) do
          j = j + 1
        end
        toks[#toks + 1] = s:sub(i, j - 1)
        i = j
      else
        toks[#toks + 1] = s:sub(i, i)
        i = i + 1
      end
    else
      local _, ni = utf8_next(s, i)
      toks[#toks + 1] = s:sub(i, ni - 1)
      i = ni
    end
  end
  return toks
end

local function append_span(list, text, hl)
  if text == "" then return end
  local prev = list[#list]
  if prev and prev.hl == hl then
    if prev._buf then
      prev._buf[#prev._buf + 1] = text
    else
      prev._buf = { prev.text, text }
    end
  else
    list[#list + 1] = { text = text, hl = hl }
  end
end

local function finalize_spans(list)
  for i = 1, #list do
    local sp = list[i]
    if sp._buf then
      sp.text = table.concat(sp._buf)
      sp._buf = nil
    end
  end
  return list
end

local function concat_range(toks, lo, hi)
  if lo > hi then return "" end
  return table.concat(toks, "", lo, hi)
end

-- Compute intra-line word-diff spans for a pair of tab-expanded lines.
-- Returns (old_spans, new_spans, fallback_used) or (nil, nil, true) if skipped.
function M.compute_word_diff(old_line, new_line, opts)
  old_line = old_line or ""
  new_line = new_line or ""
  local max_bytes = (opts and opts.max_word_diff_bytes) or MAX_WORD_DIFF_BYTES
  local max_cells = (opts and opts.max_word_diff_cells) or MAX_WORD_DIFF_CELLS

  if old_line == new_line then
    return { { text = old_line, hl = false } }, { { text = new_line, hl = false } }, false
  end
  if #old_line > max_bytes or #new_line > max_bytes then
    return nil, nil, true
  end

  local a = tokenize(old_line)
  local b = tokenize(new_line)
  local na, nb = #a, #b

  -- Common prefix trim
  local p = 0
  local min_n = na < nb and na or nb
  while p < min_n and a[p + 1] == b[p + 1] do
    p = p + 1
  end

  -- Common suffix trim
  local s = 0
  local rem_a, rem_b = na - p, nb - p
  local min_rem = rem_a < rem_b and rem_a or rem_b
  while s < min_rem and a[na - s] == b[nb - s] do
    s = s + 1
  end

  local a_lo, a_hi = p + 1, na - s
  local b_lo, b_hi = p + 1, nb - s
  local ma, mb = a_hi - a_lo + 1, b_hi - b_lo + 1

  local prefix = concat_range(a, 1, p)
  local suffix = concat_range(a, na - s + 1, na)

  if ma <= 0 or mb <= 0 then
    local os, ns = {}, {}
    append_span(os, prefix, false)
    append_span(os, concat_range(a, a_lo, a_hi), true)
    append_span(os, suffix, false)
    append_span(ns, prefix, false)
    append_span(ns, concat_range(b, b_lo, b_hi), true)
    append_span(ns, suffix, false)
    return finalize_spans(os), finalize_spans(ns), false
  end

  -- Guard DP matrix size (prevent watchdog breach on pathological lines)
  if ma * mb > max_cells then
    local os, ns = {}, {}
    append_span(os, prefix, false)
    append_span(os, concat_range(a, a_lo, a_hi), true)
    append_span(os, suffix, false)
    append_span(ns, prefix, false)
    append_span(ns, concat_range(b, b_lo, b_hi), true)
    append_span(ns, suffix, false)
    return finalize_spans(os), finalize_spans(ns), true
  end

  -- Flat 1D DP table for LCS length
  local stride = mb + 1
  local dp = {}
  for j = 0, mb do dp[j] = 0 end
  for i = 1, ma do
    local row = i * stride
    local prev_row = (i - 1) * stride
    dp[row] = 0
    local ai = a[a_lo + i - 1]
    for j = 1, mb do
      if ai == b[b_lo + j - 1] then
        dp[row + j] = dp[prev_row + j - 1] + 1
      else
        local up = dp[prev_row + j]
        local left = dp[row + j - 1]
        dp[row + j] = up >= left and up or left
      end
    end
  end

  -- Backtrack matched flags for middle slices
  local a_eq, b_eq = {}, {}
  local i, j = ma, mb
  while i > 0 and j > 0 do
    if a[a_lo + i - 1] == b[b_lo + j - 1] then
      a_eq[i] = true
      b_eq[j] = true
      i = i - 1
      j = j - 1
    elseif dp[(i - 1) * stride + j] >= dp[i * stride + j - 1] then
      i = i - 1
    else
      j = j - 1
    end
  end

  local os, ns = {}, {}
  append_span(os, prefix, false)
  for k = 1, ma do
    append_span(os, a[a_lo + k - 1], not a_eq[k])
  end
  append_span(os, suffix, false)

  append_span(ns, prefix, false)
  for k = 1, mb do
    append_span(ns, b[b_lo + k - 1], not b_eq[k])
  end
  append_span(ns, suffix, false)

  return finalize_spans(os), finalize_spans(ns), false
end

--------------------------------------------------------------------------------
-- NUL-delimited Git parsing helpers
--------------------------------------------------------------------------------

local function split_nul(raw)
  local parts = {}
  if not raw or raw == "" then return parts end
  local pos = 1
  local len = #raw
  while pos <= len do
    local z = raw:find("%z", pos)
    if not z then
      parts[#parts + 1] = raw:sub(pos)
      break
    end
    parts[#parts + 1] = raw:sub(pos, z - 1)
    pos = z + 1
  end
  return parts
end

local function split_lines(text)
  local lines = {}
  if not text or text == "" then return lines end
  local pos = 1
  local len = #text
  while pos <= len do
    local nl = text:find("\n", pos, true)
    if not nl then
      lines[#lines + 1] = sanitize_line(text:sub(pos))
      break
    end
    lines[#lines + 1] = sanitize_line(text:sub(pos, nl - 1))
    pos = nl + 1
  end
  return lines
end

-- Parse `git diff --numstat -z` output.
-- Returns map: path -> { add = N|nil, del = N|nil, binary = bool }.
local function parse_numstat_z(raw)
  local map = {}
  local tokens = split_nul(raw)
  local i = 1
  while i <= #tokens do
    local tok = tokens[i]
    if tok ~= "" then
      local add_s, del_s, path = tok:match("^([^\t]+)\t([^\t]+)\t(.*)$")
      if add_s then
        local binary = (add_s == "-" or del_s == "-")
        local add_n = binary and nil or tonumber(add_s)
        local del_n = binary and nil or tonumber(del_s)
        if path == "" and i + 2 <= #tokens then
          -- Rename/copy record: "<add>\t<del>\t\0<orig>\0<new>\0"
          local new_path = tokens[i + 2]
          map[new_path] = { add = add_n, del = del_n, binary = binary }
          i = i + 3
        else
          map[path] = { add = add_n, del = del_n, binary = binary }
          i = i + 1
        end
      else
        i = i + 1
      end
    else
      i = i + 1
    end
  end
  return map
end

-- Parse `git diff --raw -z --find-renames` output.
local function parse_raw_z(raw)
  local entries = {}
  local tokens = split_nul(raw)
  local i = 1
  while i <= #tokens do
    local rec = tokens[i]
    if rec:sub(1, 1) == ":" then
      local m_old, m_new, _, _, st_code = rec:match("^:(%S+) (%S+) (%S+) (%S+) (%S+)$")
      if m_old and st_code then
        local letter = st_code:sub(1, 1)
        if (letter == "R" or letter == "C") and i + 2 <= #tokens then
          entries[#entries + 1] = {
            status = letter,
            m_old = m_old,
            m_new = m_new,
            orig_path = tokens[i + 1],
            path = tokens[i + 2],
          }
          i = i + 3
        elseif i + 1 <= #tokens then
          entries[#entries + 1] = {
            status = letter,
            m_old = m_old,
            m_new = m_new,
            orig_path = nil,
            path = tokens[i + 1],
          }
          i = i + 2
        else
          i = i + 1
        end
      else
        i = i + 1
      end
    else
      i = i + 1
    end
  end
  return entries
end

-- Parse `git status --porcelain=v2 --branch -z --untracked-files=all --find-renames --ignore-submodules=dirty`
local function parse_status_v2_z(raw)
  local info = {
    branch = nil,
    head = nil,
    unborn = false,
    records = {},
  }
  local tokens = split_nul(raw)
  local i = 1
  while i <= #tokens do
    local tok = tokens[i]
    if tok:sub(1, 2) == "# " then
      local key, val = tok:match("^# (%S+) (.*)$")
      if key == "branch.oid" then
        if val == "(initial)" then
          info.unborn = true
          info.head = nil
        else
          info.head = val
        end
      elseif key == "branch.head" then
        info.branch = val
      end
      i = i + 1
    elseif tok:sub(1, 2) == "1 " then
      local xy, sub, mH, mI, mW, _, _, path = tok:match("^1 (%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (.*)$")
      if xy and path then
        info.records[#info.records + 1] = {
          kind = "1",
          x = xy:sub(1, 1),
          y = xy:sub(2, 2),
          sub = sub,
          mH = mH, mI = mI, mW = mW,
          path = path,
        }
      end
      i = i + 1
    elseif tok:sub(1, 2) == "2 " then
      local xy, sub, mH, mI, mW, _, _, _, path = tok:match("^2 (%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (.*)$")
      local orig_path = tokens[i + 1]
      if xy and path then
        info.records[#info.records + 1] = {
          kind = "2",
          x = xy:sub(1, 1),
          y = xy:sub(2, 2),
          sub = sub,
          mH = mH, mI = mI, mW = mW,
          path = path,
          orig_path = orig_path,
        }
      end
      i = i + 2
    elseif tok:sub(1, 2) == "u " then
      local xy, sub, m1, m2, m3, mW, _, _, _, path = tok:match("^u (%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (.*)$")
      if xy and path then
        info.records[#info.records + 1] = {
          kind = "u",
          x = xy:sub(1, 1),
          y = xy:sub(2, 2),
          sub = sub,
          m1 = m1, m2 = m2, m3 = m3, mW = mW,
          path = path,
        }
      end
      i = i + 1
    elseif tok:sub(1, 2) == "? " then
      info.records[#info.records + 1] = {
        kind = "?",
        path = tok:sub(3),
      }
      i = i + 1
    else
      i = i + 1
    end
  end
  return info
end

local function format_mode_change(m_old, m_new)
  if m_old and m_new and m_old ~= m_new and m_old ~= "000000" and m_new ~= "000000" then
    return m_old .. " → " .. m_new
  end
  return nil
end

local function is_submodule_mode(sub, m1, m2)
  if sub and sub:sub(1, 1) == "S" then return true end
  return m1 == "160000" or m2 == "160000"
end

local function is_symlink_mode(m1, m2, m3)
  return m1 == "120000" or m2 == "120000" or m3 == "120000"
end

local function join_path(a, b)
  if a:sub(-1) == "/" then return a .. b end
  return a .. "/" .. b
end

local function normalize_rel_path(rel_path)
  if not rel_path or rel_path == "" or rel_path:sub(1, 1) == "/" then return nil end
  local segs = {}
  for seg in rel_path:gmatch("[^/]+") do
    if seg == ".." then return nil end
    if seg ~= "." and seg ~= "" then
      segs[#segs + 1] = seg
    end
  end
  if #segs == 0 then return nil end
  return table.concat(segs, "/")
end

-- Check whether basename exists in parent directory without trusting .kind.
-- (On Rex 1.1.0-preview.4, fs.list().kind does not reliably report "symlink".)
local function entry_exists_in_parent(parent, base, fs, dir_cache)
  if type(fs.list) ~= "function" then return false end
  local dir_map = dir_cache and dir_cache.dirs[parent] or nil
  if not dir_map then
    local entries = fs.list(parent)
    if not entries then return false end
    dir_map = {}
    for ei = 1, #entries do
      dir_map[entries[ei].name] = true
    end
    if dir_cache then dir_cache.dirs[parent] = dir_map end
  end
  return dir_map[base] == true
end

-- Inspect a working-tree path WITHOUT following symlinks (external, in-repo, broken, or parent).
-- Returns (kind, broken, stat_or_nil, link_target_or_nil).
-- Optional dir_cache ({ dirs = {}, repo_real = ... }) caches repo realpath and parent listings
-- for broken symlinks during load_repo scans while ALWAYS calling fs.realpath(full) on every path.
local function inspect_path_safety(repo, rel_path, fs, dir_cache)
  local norm_rel = normalize_rel_path(rel_path)
  if not norm_rel then
    return "symlink", false, nil, nil
  end
  local full = join_path(repo, norm_rel)

  local function symlink_info(is_broken)
    local target = nil
    if type(fs.readlink) == "function" then
      local ok, t = pcall(fs.readlink, full)
      if ok and type(t) == "string" then target = t end
    end
    local broken = is_broken
    if broken == nil then
      if type(fs.realpath) == "function" then
        broken = (fs.realpath(full) == nil)
      elseif type(fs.stat) == "function" then
        broken = (fs.stat(full) == nil)
      else
        broken = false
      end
    end
    return "symlink", broken, nil, target
  end

  -- 1. Check fs.lstat when available (DI / newer runtimes).
  if type(fs.lstat) == "function" then
    local lst = fs.lstat(full)
    if not lst then return "missing", false, nil, nil end
    if lst.link == true or lst.kind == "link" or lst.kind == "symlink" then return symlink_info(nil) end
    if lst.kind and lst.kind ~= "file" then return lst.kind, false, lst, nil end
  end

  -- 2. Primary non-following check: compare fs.realpath(full) strictly against join(repo_real, norm_rel).
  -- Catches external symlinks, in-repo symlinks, intermediate dir symlinks, and broken/looping symlinks
  -- even when fs.list().kind does not report "symlink".
  if type(fs.realpath) == "function" then
    local repo_real
    if dir_cache then
      if dir_cache.repo_real == nil then
        dir_cache.repo_real = fs.realpath(repo) or false
      end
      repo_real = dir_cache.repo_real or nil
    else
      repo_real = fs.realpath(repo)
    end
    if not repo_real then
      -- Fail closed: do not stat or read if repo realpath cannot be verified.
      return "missing", false, nil, nil
    end
    local expected_real = join_path(repo_real, norm_rel)
    local full_real = fs.realpath(full)
    if not full_real then
      local parent_rel, base = norm_rel:match("^(.+)/([^/]+)$")
      local parent_dir = parent_rel and join_path(repo, parent_rel) or repo
      base = base or norm_rel
      if entry_exists_in_parent(parent_dir, base, fs, dir_cache) then
        return symlink_info(true)
      end
      return "missing", false, nil, nil
    end
    if full_real ~= expected_real then
      return symlink_info(false)
    end
  end

  -- 3. Verified non-symlink real file path: safe to stat.
  if type(fs.stat) ~= "function" then
    return "missing", false, nil, nil
  end
  local st = fs.stat(full)
  if not st then return "missing", false, nil, nil end
  if st.link == true or st.kind == "link" or st.kind == "symlink" then return symlink_info(nil) end
  if st.kind and st.kind ~= "file" then return st.kind, false, st, nil end
  return "file", false, st, nil
end

local function conflict_stage_for_xy(xy)
  if xy == "DD" then return "both_deleted" end
  if xy == "DU" or xy == "UA" then return "theirs" end
  return "ours"
end

local function conflict_labels(stage)
  if stage == "theirs" then
    return "Theirs (Merge)", "Working Tree (Conflict)"
  elseif stage == "both_deleted" then
    return "Ours (Deleted)", "Theirs (Deleted)"
  end
  return "Ours (HEAD)", "Working Tree (Conflict)"
end

local function conflict_empty_notice(xy)
  if xy == "DD" then return "Both sides deleted this file (merge conflict)" end
  if xy == "DU" then return "Deleted by us, modified by them (merge conflict)" end
  if xy == "UD" then return "Modified by us, deleted by them (merge conflict)" end
  if xy == "AU" then return "Added by us (merge conflict)" end
  if xy == "UA" then return "Added by them (merge conflict)" end
  return "Unmerged conflict (" .. tostring(xy or "U") .. ")"
end

local function side_labels(section, status, unborn)
  local empty_head = unborn and "Empty · Before Root Commit" or "HEAD · File Doesn't Exist"
  if section == "conflicts" then
    return "Ours (HEAD)", "Working Tree (Conflict)"
  elseif section == "untracked" then
    return "Empty · Untracked", "Working Tree"
  elseif section == "staged" then
    local left = (status == "A") and empty_head or (unborn and "Empty · Before Root Commit" or "HEAD")
    local right = (status == "D") and "Staging Area · Deleted" or "Staging Area"
    return left, right
  elseif section == "changes" then
    local left = (status == "A") and "Staging Area · File Doesn't Exist" or "Staging Area"
    local right = (status == "D") and "Working Tree · Deleted" or "Working Tree"
    return left, right
  else -- "all" (combined)
    local left = (status == "A") and empty_head or (unborn and "Empty · Before Root Commit" or "HEAD")
    local right = (status == "D") and "Working Tree · Deleted" or "Working Tree"
    return left, right
  end
end

local function empty_tree_hash(repo, opts)
  local res, err = run_git(repo, { "hash-object", "-t", "tree", "/dev/null" }, opts)
  if not res then return nil, err end
  if not res.ok then
    return nil, (res.stderr and res.stderr ~= "") and res.stderr or "Failed to resolve empty tree hash"
  end
  local h = res.stdout:match("^%s*(%x+)%s*$")
  if not h then return nil, "Unexpected empty tree hash output" end
  return h
end

local function count_untracked_stats(repo, rel_path, fs, dir_cache)
  if not fs or type(fs.read) ~= "function" then
    return nil, nil, false, false
  end
  local kind, _, st = inspect_path_safety(repo, rel_path, fs, dir_cache)
  if kind ~= "file" or not st then return nil, nil, false, false end
  local full = join_path(repo, rel_path)
  if type(st.size) == "number" and st.size > MAX_UNTRACKED_BYTES then
    return nil, nil, false, true
  end
  if type(st.size) == "number" and st.size > MAX_UNTRACKED_STAT_COUNT_BYTES then
    return nil, nil, false, false
  end
  local data = fs.read(full)
  if not data then return nil, nil, false, false end
  if #data > MAX_UNTRACKED_BYTES then
    return nil, nil, false, true
  end
  if data:sub(1, BINARY_SNIFF_BYTES):find("\0", 1, true) then
    return nil, nil, true, false
  end
  if data == "" then return 0, 0, false, false end
  local count = 0
  local pos = 1
  while true do
    local nl = data:find("\n", pos, true)
    if not nl then
      if pos <= #data then count = count + 1 end
      break
    end
    count = count + 1
    pos = nl + 1
  end
  return count, 0, false, false
end

local function sum_group(entries)
  local add_t, del_t = 0, 0
  for i = 1, #entries do
    local e = entries[i]
    if e.add then add_t = add_t + e.add end
    if e.del then del_t = del_t + e.del end
  end
  return add_t, del_t
end

local function sort_entries(entries)
  table.sort(entries, function(a, b)
    local al, bl = a.path:lower(), b.path:lower()
    if al == bl then return a.path < b.path end
    return al < bl
  end)
end

-- Porcelain includes HEAD and index object IDs, but not worktree contents.
-- Sample before loading patches so a save during a load is visible next tick.
-- Keep the numeric mtime (tostring loses sub-second precision in Lua 5.1).
local function sample_file(repo, path, fs, dir_cache, sample_text)
  local kind, broken, st, target = inspect_path_safety(repo, path, fs, dir_cache)
  local stamp = { kind = kind, broken = broken, target = target,
    mtime = st and st.mtime, size = st and st.size }
  -- Catch timestamp-preserving writes too, within a fixed read budget.
  if sample_text and kind == "file" and fs.read and stamp.size and stamp.size <= MAX_SAMPLE_BYTES then
    stamp.text = fs.read(join_path(repo, path))
  end
  return stamp
end

local function worktree_snapshot(repo, records, fs, dir_cache, prev, active_path)
  local files, changed = {}, {}
  -- Rotate through large change lists, always checking the visible preview.
  local first = prev and prev.scan_start or 1
  local count = 0
  for _, rec in ipairs(records) do
    if rec.kind == "?" or rec.kind == "u" or rec.y ~= "." then
      if count >= MAX_STATUS_ENTRIES then break end
      count = count + 1
      local path = rec.path
      local old = prev and prev.worktree[path]
      if old and path ~= active_path and (count < first or count >= first + POLL_BATCH) then
        files[path] = old
      else
        local stamp = sample_file(repo, path, fs, dir_cache, count <= MAX_CONTENT_SAMPLES)
        files[path] = stamp
        if old and (old.kind ~= stamp.kind or old.broken ~= stamp.broken or old.target ~= stamp.target
            or old.mtime ~= stamp.mtime or old.size ~= stamp.size or old.text ~= stamp.text) then
          changed[path] = true
        end
      end
    end
  end
  local next_start = prev and first + POLL_BATCH <= count and first + POLL_BATCH or 1
  return files, changed, next_start
end

-- Load repository status, branch metadata, groups, and entries.
-- Pass the previous result to skip unchanged polls. When only worktree
-- contents changed, the third return value identifies stale file previews.
-- scope: "grouped" (default) or "combined".
function M.load_repo(repo, scope, opts)
  scope = (scope == "combined") and "combined" or "grouped"
  if not repo or repo == "" then
    return nil, "Repository path is required"
  end

  local st_res, st_err = run_git(repo, {
    "status", "--porcelain=v2", "--branch", "-z",
    "--untracked-files=all", "--find-renames", "--ignore-submodules=dirty",
  }, opts)
  if not st_res then return nil, st_err end
  if not st_res.ok then
    return nil, (st_res.stderr and st_res.stderr ~= "") and st_res.stderr or "Git status failed"
  end

  local fs = get_fs(opts)
  local dir_cache = { dirs = {}, repo_real = nil }
  local prev = opts and opts.previous
  local same_status = prev and prev.worktree and prev.repo == repo and prev.scope == scope
    and prev.status_raw == st_res.stdout
  local status = same_status and prev.status or parse_status_v2_z(st_res.stdout)
  local worktree, changed, scan_start
  if fs and fs.stat then
    worktree, changed, scan_start = worktree_snapshot(repo, status.records, fs, dir_cache,
      same_status and prev, opts and opts.active_path)
    if same_status and not next(changed) then
      prev.scan_start = scan_start
      return prev
    end
  end
  local truncated = false
  local count_total = 0

  local function can_take()
    if count_total >= MAX_STATUS_ENTRIES then
      truncated = true
      return false
    end
    count_total = count_total + 1
    return true
  end

  local groups = {}
  local all_entries = {}
  local empty_tree = nil

  if scope == "grouped" then
    local need_staged, need_unstaged, need_ours, need_theirs = false, false, false, false
    for i = 1, #status.records do
      local rec = status.records[i]
      if rec.kind == "u" then
        local stage = conflict_stage_for_xy(rec.x .. rec.y)
        if stage == "ours" then need_ours = true
        elseif stage == "theirs" then need_theirs = true end
      elseif rec.kind == "1" or rec.kind == "2" then
        if rec.x ~= "." then need_staged = true end
        if rec.y ~= "." then need_unstaged = true end
      end
    end

    local cmds, labels, slots = {}, {}, {}
    local function queue(slot, label, argv)
      cmds[#cmds + 1] = argv
      labels[#labels + 1] = label
      slots[#slots + 1] = slot
    end
    if need_staged then
      queue("staged", "Git staged numstat failed", {
        "diff", "--cached", "--no-ext-diff", "--no-textconv", "--no-color",
        "--find-renames", "--ignore-submodules=dirty", "--numstat", "-z", "--",
      })
    end
    if need_unstaged then
      queue("unstaged", "Git unstaged numstat failed", {
        "diff", "--no-ext-diff", "--no-textconv", "--no-color",
        "--find-renames", "--ignore-submodules=dirty", "--numstat", "-z", "--",
      })
    end
    if need_ours then
      queue("ours", "Git conflict --ours numstat failed", {
        "diff", "--ours", "--no-ext-diff", "--no-textconv", "--no-color",
        "--ignore-submodules=dirty", "--numstat", "-z", "--",
      })
    end
    if need_theirs then
      queue("theirs", "Git conflict --theirs numstat failed", {
        "diff", "--theirs", "--no-ext-diff", "--no-textconv", "--no-color",
        "--ignore-submodules=dirty", "--numstat", "-z", "--",
      })
    end

    local staged_ns, unstaged_ns, ours_ns, theirs_ns = {}, {}, {}, {}
    if #cmds > 0 then
      local results, berr = run_git_batch(repo, cmds, opts)
      if not results then return nil, berr end
      for i = 1, #results do
        local r = results[i]
        if not r.ok then
          return nil, (r.stderr and r.stderr ~= "") and r.stderr or labels[i]
        end
        local parsed = parse_numstat_z(r.stdout)
        local slot = slots[i]
        if slot == "staged" then staged_ns = parsed
        elseif slot == "unstaged" then unstaged_ns = parsed
        elseif slot == "ours" then ours_ns = parsed
        elseif slot == "theirs" then theirs_ns = parsed end
      end
    end

    local conflicts, staged, changes, untracked = {}, {}, {}, {}

    for i = 1, #status.records do
      local rec = status.records[i]
      if rec.kind == "u" then
        if can_take() then
          local xy = rec.x .. rec.y
          local stage = conflict_stage_for_xy(xy)
          local ns = (stage == "ours") and ours_ns[rec.path]
            or (stage == "theirs") and theirs_ns[rec.path]
            or nil
          local left, right = conflict_labels(stage)
          conflicts[#conflicts + 1] = {
            key = "conflicts:" .. rec.path,
            path = rec.path,
            orig_path = nil,
            status = "U",
            section = "conflicts",
            is_conflict = true,
            conflict_xy = xy,
            conflict_stage = stage,
            left_label = left,
            right_label = right,
            add = ns and ns.add or nil,
            del = ns and ns.del or nil,
            binary = ns and ns.binary or false,
            mode_change = nil,
            submodule = is_submodule_mode(rec.sub, rec.mW, rec.m2),
            is_symlink = is_symlink_mode(rec.mW, rec.m2, rec.m3),
            too_large = false,
            unborn = status.unborn,
          }
        end
      elseif rec.kind == "?" then
        if can_take() then
          local add_n, del_n, is_bin, is_large = count_untracked_stats(repo, rec.path, fs, dir_cache)
          local left, right = side_labels("untracked", "??", status.unborn)
          untracked[#untracked + 1] = {
            key = "untracked:" .. rec.path,
            path = rec.path,
            orig_path = nil,
            status = "??",
            section = "untracked",
            left_label = left,
            right_label = right,
            add = add_n,
            del = del_n,
            binary = is_bin,
            mode_change = nil,
            submodule = false,
            too_large = is_large,
            unborn = status.unborn,
          }
        end
      elseif rec.kind == "1" or rec.kind == "2" then
        if rec.x ~= "." then
          if can_take() then
            local st_code = rec.x
            if st_code == "T" then st_code = "M" end
            local ns = staged_ns[rec.path]
            local left, right = side_labels("staged", st_code, status.unborn)
            local mode_change = format_mode_change(rec.mH, rec.mI)
            staged[#staged + 1] = {
              key = "staged:" .. rec.path,
              path = rec.path,
              orig_path = (rec.kind == "2") and rec.orig_path or nil,
              status = st_code,
              section = "staged",
              left_label = left,
              right_label = right,
              add = ns and ns.add or nil,
              del = ns and ns.del or nil,
              binary = ns and ns.binary or false,
              mode_change = mode_change,
              submodule = is_submodule_mode(rec.sub, rec.mH, rec.mI),
              is_symlink = is_symlink_mode(rec.mH, rec.mI, rec.mW),
              too_large = false,
              unborn = status.unborn,
            }
          end
        end
        if rec.y ~= "." then
          if can_take() then
            local st_code = rec.y
            if st_code == "T" then st_code = "M" end
            local ns = unstaged_ns[rec.path]
            local left, right = side_labels("changes", st_code, status.unborn)
            local mode_change = format_mode_change(rec.mI, rec.mW)
            changes[#changes + 1] = {
              key = "changes:" .. rec.path,
              path = rec.path,
              orig_path = nil,
              status = st_code,
              section = "changes",
              left_label = left,
              right_label = right,
              add = ns and ns.add or nil,
              del = ns and ns.del or nil,
              binary = ns and ns.binary or false,
              mode_change = mode_change,
              submodule = is_submodule_mode(rec.sub, rec.mI, rec.mW),
              is_symlink = is_symlink_mode(rec.mH, rec.mI, rec.mW),
              too_large = false,
              unborn = status.unborn,
            }
          end
        end
      end
    end

    local defs = {
      { id = "conflicts", title = "Conflicts", entries = conflicts },
      { id = "staged", title = "Staged Changes", entries = staged },
      { id = "changes", title = "Changes", entries = changes },
      { id = "untracked", title = "Untracked Files", entries = untracked },
    }
    for i = 1, #defs do
      local d = defs[i]
      if #d.entries > 0 then
        sort_entries(d.entries)
        local add_t, del_t = sum_group(d.entries)
        groups[#groups + 1] = {
          id = d.id,
          title = d.title,
          add = add_t,
          del = del_t,
          entries = d.entries,
        }
        for j = 1, #d.entries do
          all_entries[#all_entries + 1] = d.entries[j]
        end
      end
    end
  else
    -- Combined mode: HEAD (or empty tree if unborn) vs Working Tree, plus conflicts & untracked.
    local base_ref = "HEAD"
    if status.unborn then
      local et, et_err = empty_tree_hash(repo, opts)
      if not et then return nil, et_err end
      empty_tree = et
      base_ref = empty_tree
    end

    local need_ours, need_theirs, need_tracked = false, false, false
    for i = 1, #status.records do
      local rec = status.records[i]
      if rec.kind == "u" then
        local stage = conflict_stage_for_xy(rec.x .. rec.y)
        if stage == "ours" then need_ours = true
        elseif stage == "theirs" then need_theirs = true end
      elseif rec.kind == "1" or rec.kind == "2" then
        need_tracked = true
      end
    end

    local cmds, labels, slots = {}, {}, {}
    local function queue(slot, label, argv)
      cmds[#cmds + 1] = argv
      labels[#labels + 1] = label
      slots[#slots + 1] = slot
    end
    if need_tracked then
      -- Combine --raw and --numstat in a single git diff pass.
      queue("combined", "Git diff --raw --numstat failed", {
        "diff", "--no-ext-diff", "--no-textconv", "--no-color",
        "--find-renames", "--ignore-submodules=dirty", "--raw", "--numstat", "-z", base_ref, "--",
      })
    end
    if need_ours then
      queue("ours", "Git conflict --ours numstat failed", {
        "diff", "--ours", "--no-ext-diff", "--no-textconv", "--no-color",
        "--ignore-submodules=dirty", "--numstat", "-z", "--",
      })
    end
    if need_theirs then
      queue("theirs", "Git conflict --theirs numstat failed", {
        "diff", "--theirs", "--no-ext-diff", "--no-textconv", "--no-color",
        "--ignore-submodules=dirty", "--numstat", "-z", "--",
      })
    end

    local raw_items, ns_map, ours_ns, theirs_ns = {}, {}, {}, {}
    if #cmds > 0 then
      local results, berr = run_git_batch(repo, cmds, opts)
      if not results then return nil, berr end
      for i = 1, #results do
        local r = results[i]
        if not r.ok then
          return nil, (r.stderr and r.stderr ~= "") and r.stderr or labels[i]
        end
        local slot = slots[i]
        if slot == "combined" then
          -- In --raw --numstat -z, raw records start with ':' and precede numstat records.
          local out = r.stdout or ""
          local pos, len = 1, #out
          local ns_start = nil
          while pos <= len do
            if out:byte(pos) == 58 then -- ':'
              local z1 = out:find("\0", pos, true)
              if not z1 then break end
              local hdr = out:sub(pos, z1 - 1)
              local st_code = hdr:match("^:%S+ %S+ %S+ %S+ (%S+)$")
              local letter = st_code and st_code:sub(1, 1)
              local z2 = out:find("\0", z1 + 1, true)
              if not z2 then break end
              if letter == "R" or letter == "C" then
                local z3 = out:find("\0", z2 + 1, true)
                if not z3 then break end
                pos = z3 + 1
              else
                pos = z2 + 1
              end
            else
              ns_start = pos
              break
            end
          end
          if ns_start then
            raw_items = parse_raw_z(out:sub(1, ns_start - 1))
            ns_map = parse_numstat_z(out:sub(ns_start))
          else
            raw_items = parse_raw_z(out)
          end
        elseif slot == "ours" then
          ours_ns = parse_numstat_z(r.stdout)
        elseif slot == "theirs" then
          theirs_ns = parse_numstat_z(r.stdout)
        end
      end
    end

    local conflict_paths = {}
    local combined = {}

    -- Conflicts first
    for i = 1, #status.records do
      local rec = status.records[i]
      if rec.kind == "u" then
        conflict_paths[rec.path] = true
        if can_take() then
          local xy = rec.x .. rec.y
          local stage = conflict_stage_for_xy(xy)
          local ns = (stage == "ours") and ours_ns[rec.path]
            or (stage == "theirs") and theirs_ns[rec.path]
            or nil
          local left, right = conflict_labels(stage)
          combined[#combined + 1] = {
            key = "all:U:" .. rec.path,
            path = rec.path,
            orig_path = nil,
            status = "U",
            section = "all",
            is_conflict = true,
            conflict_xy = xy,
            conflict_stage = stage,
            left_label = left,
            right_label = right,
            add = ns and ns.add or nil,
            del = ns and ns.del or nil,
            binary = ns and ns.binary or false,
            mode_change = nil,
            submodule = is_submodule_mode(rec.sub, rec.mW, rec.m2),
            is_symlink = is_symlink_mode(rec.mW, rec.m2, rec.m3),
            too_large = false,
            unborn = status.unborn,
            base_ref = base_ref,
          }
        end
      end
    end

    -- Tracked diffs vs base_ref
    for i = 1, #raw_items do
      local item = raw_items[i]
      if not conflict_paths[item.path] and can_take() then
        local st_code = item.status
        if st_code == "T" then st_code = "M" end
        local ns = ns_map[item.path]
        local left, right = side_labels("all", st_code, status.unborn)
        local mode_change = format_mode_change(item.m_old, item.m_new)
        combined[#combined + 1] = {
          key = "all:" .. item.path,
          path = item.path,
          orig_path = item.orig_path,
          status = st_code,
          section = "all",
          left_label = left,
          right_label = right,
          add = ns and ns.add or nil,
          del = ns and ns.del or nil,
          binary = ns and ns.binary or false,
          mode_change = mode_change,
          submodule = is_submodule_mode(nil, item.m_old, item.m_new),
          is_symlink = is_symlink_mode(item.m_old, item.m_new),
          too_large = false,
          unborn = status.unborn,
          base_ref = base_ref,
        }
      end
    end

    -- Untracked files
    for i = 1, #status.records do
      local rec = status.records[i]
      if rec.kind == "?" and can_take() then
        local add_n, del_n, is_bin, is_large = count_untracked_stats(repo, rec.path, fs, dir_cache)
        local left, right = side_labels("untracked", "??", status.unborn)
        combined[#combined + 1] = {
          key = "all:??:" .. rec.path,
          path = rec.path,
          orig_path = nil,
          status = "??",
          section = "all",
          is_untracked = true,
          left_label = left,
          right_label = right,
          add = add_n,
          del = del_n,
          binary = is_bin,
          mode_change = nil,
          submodule = false,
          too_large = is_large,
          unborn = status.unborn,
          base_ref = base_ref,
        }
      end
    end

    if #combined > 0 then
      sort_entries(combined)
      local add_t, del_t = sum_group(combined)
      groups[#groups + 1] = {
        id = "all",
        title = "Uncommitted Changes",
        add = add_t,
        del = del_t,
        entries = combined,
      }
      for i = 1, #combined do
        all_entries[#all_entries + 1] = combined[i]
      end
    end
  end

  return {
    repo = repo,
    branch = status.branch,
    head = status.head,
    unborn = status.unborn,
    scope = scope,
    truncated = truncated,
    empty_tree = empty_tree,
    status_raw = st_res.stdout,
    status = status,
    worktree = worktree,
    scan_start = scan_start,
    groups = groups,
    entries = all_entries,
  }, nil, same_status and changed or nil
end

--------------------------------------------------------------------------------
-- Left file list tree / flat row builder
--------------------------------------------------------------------------------

local function split_dir_name(path)
  local dir, name = path:match("^(.+)/([^/]+)$")
  if not dir then return nil, path end
  return dir, name
end

local function make_dir_node(name, full_path)
  return { name = name, path = full_path, dirs = {}, dir_list = {}, files = {} }
end

-- Compact single-child directory chains (like Winc compactFolders).
local function compact_dir_node(node)
  for i = 1, #node.dir_list do
    local child = node.dir_list[i]
    compact_dir_node(child)
    while #child.files == 0 and #child.dir_list == 1 do
      local grand = child.dir_list[1]
      child.name = child.name .. "/" .. grand.name
      child.path = grand.path
      child.dirs = grand.dirs
      child.dir_list = grand.dir_list
      child.files = grand.files
    end
  end
end

local function sort_dir_node(node)
  table.sort(node.dir_list, function(a, b)
    local al, bl = a.name:lower(), b.name:lower()
    if al == bl then return a.name < b.name end
    return al < bl
  end)
  for i = 1, #node.dir_list do
    sort_dir_node(node.dir_list[i])
  end
  table.sort(node.files, function(a, b)
    local al, bl = a.name:lower(), b.name:lower()
    if al == bl then return a.name < b.name end
    return al < bl
  end)
end

-- Build display rows for the left changed-file pane.
-- collapsed_groups: optional table mapping group_id or dir_key ("dir:<gid>:<path>") -> true.
-- flat_mode: boolean; when true omits directory rows and shows full relative paths.
function M.build_tree_rows(groups, collapsed_groups, flat_mode)
  local rows = {}
  collapsed_groups = collapsed_groups or {}
  if not groups then return rows end

  for gi = 1, #groups do
    local g = groups[gi]
    local g_collapsed = collapsed_groups[g.id] == true or collapsed_groups["group:" .. g.id] == true
    rows[#rows + 1] = {
      kind = "group",
      key = "group:" .. g.id,
      group_id = g.id,
      depth = 0,
      label = g.title,
      count = #g.entries,
      add = g.add,
      del = g.del,
      collapsed = g_collapsed,
    }

    if not g_collapsed then
      if flat_mode then
        for ei = 1, #g.entries do
          local e = g.entries[ei]
          local label = e.path
          if e.orig_path and e.orig_path ~= e.path then
            label = e.orig_path .. " → " .. e.path
          end
          rows[#rows + 1] = {
            kind = "file",
            key = e.key,
            group_id = g.id,
            depth = 1,
            label = label,
            badge = e.status,
            add = e.add,
            del = e.del,
            binary = e.binary,
            mode_change = e.mode_change,
            submodule = e.submodule,
            too_large = e.too_large,
            entry = e,
          }
        end
      else
        local root = make_dir_node("", "")
        for ei = 1, #g.entries do
          local e = g.entries[ei]
          local dir, name = split_dir_name(e.path)
          local cur = root
          if dir then
            local acc = ""
            for seg in dir:gmatch("[^/]+") do
              acc = (acc == "") and seg or (acc .. "/" .. seg)
              local child = cur.dirs[seg]
              if not child then
                child = make_dir_node(seg, acc)
                cur.dirs[seg] = child
                cur.dir_list[#cur.dir_list + 1] = child
              end
              cur = child
            end
          end
          cur.files[#cur.files + 1] = { name = name, entry = e }
        end

        compact_dir_node(root)
        sort_dir_node(root)

        local function emit(node, depth)
          for i = 1, #node.dir_list do
            local d = node.dir_list[i]
            local dkey = "dir:" .. g.id .. ":" .. d.path
            local d_collapsed = collapsed_groups[dkey] == true
            rows[#rows + 1] = {
              kind = "dir",
              key = dkey,
              group_id = g.id,
              depth = depth,
              label = d.name .. "/",
              collapsed = d_collapsed,
            }
            if not d_collapsed then
              emit(d, depth + 1)
            end
          end
          for i = 1, #node.files do
            local f = node.files[i]
            local e = f.entry
            local label = f.name
            if e.orig_path and e.orig_path ~= e.path then
              local _, orig_name = split_dir_name(e.orig_path)
              label = orig_name .. " → " .. f.name
            end
            rows[#rows + 1] = {
              kind = "file",
              key = e.key,
              group_id = g.id,
              depth = depth,
              label = label,
              badge = e.status,
              add = e.add,
              del = e.del,
              binary = e.binary,
              mode_change = e.mode_change,
              submodule = e.submodule,
              too_large = e.too_large,
              entry = e,
            }
          end
        end

        emit(root, 1)
      end
    end
  end

  return rows
end

--------------------------------------------------------------------------------
-- Unified diff parser, fold builder, and reference-line loader
--------------------------------------------------------------------------------

local function make_fold_item(old_start, old_end, new_start, new_end, count, ref_lines, ref_side, want_expand)
  local fid = tostring(old_start) .. ":" .. tostring(old_end) .. ":" .. tostring(new_start) .. ":" .. tostring(new_end)
  local label = (count == 1) and "⋯ 1 unchanged line ⋯" or ("⋯ " .. tostring(count) .. " unchanged lines ⋯")
  local item = {
    kind = "fold",
    fold_id = fid,
    old_start = old_start,
    old_end = old_end,
    new_start = new_start,
    new_end = new_end,
    count = count,
    text = label,
    expanded_lines = nil,
  }
  -- Materialize expanded_lines lazily unless explicitly requested (e.g. preserved on refresh).
  if want_expand and ref_lines then
    local base_start = (ref_side == "old") and old_start or new_start
    local expanded = {}
    for offset = 0, count - 1 do
      local txt = ref_lines[base_start + offset]
      if txt ~= nil then
        local exp = M.expand_tabs(txt, TABSTOP_DEFAULT)
        expanded[#expanded + 1] = {
          kind = "ctx",
          fold_id = fid,
          old_ln = old_start + offset,
          new_ln = new_start + offset,
          old_text = exp,
          new_text = exp,
        }
      end
    end
    if #expanded == count then
      item.expanded_lines = expanded
    end
  end
  return item
end

local function load_reference_lines(repo, entry, opts)
  if entry.binary or entry.submodule or entry.too_large or entry.is_symlink then return nil end
  local fs = get_fs(opts)
  local is_wt = (entry.section == "changes" or entry.section == "all"
    or entry.section == "untracked" or entry.section == "conflicts" or entry.is_untracked)

  -- Prefer reading the working tree file directly for speed (no extra subprocess).
  -- Always verify the path is a regular file inside the repo without following symlinks.
  if is_wt and entry.status ~= "D" and fs and type(fs.read) == "function" then
    local kind, _, st = inspect_path_safety(repo, entry.path, fs)
    if kind == "file" and st and (type(st.size) ~= "number" or st.size <= MAX_REF_FILE_BYTES) then
      local full = join_path(repo, entry.path)
      local data = fs.read(full)
      if data and #data <= MAX_REF_FILE_BYTES and not data:sub(1, BINARY_SNIFF_BYTES):find("\0", 1, true) then
        return split_lines(data), "new"
      end
    end
    return nil
  end

  -- Staged or deleted: fetch blob via `git show` only when requested or within time budget.
  if not opts or opts.skip_ref_git then return nil end
  if not has_time_budget(opts, 250) then return nil end

  local spec
  if entry.section == "staged" then
    if entry.status == "D" then
      spec = "HEAD:" .. (entry.orig_path or entry.path)
    else
      spec = ":" .. entry.path
    end
  elseif entry.status == "D" then
    local base = entry.base_ref or (entry.section == "changes" and ":" or "HEAD:")
    if base:sub(-1) == ":" then
      spec = base .. (entry.orig_path or entry.path)
    else
      spec = base .. ":" .. (entry.orig_path or entry.path)
    end
  end
  if not spec then return nil end

  local res = run_git(repo, { "show", spec }, opts)
  if not res or not res.ok then return nil end
  local data = res.stdout or ""
  if #data > MAX_REF_FILE_BYTES or data:sub(1, BINARY_SNIFF_BYTES):find("\0", 1, true) then
    return nil
  end
  local side = (entry.status == "D") and "old" or "new"
  return split_lines(data), side
end

-- Check whether a parsed diff's changes are solely CR/LF line-ending differences.
local function is_eol_only_diff(raw_pairs)
  if #raw_pairs == 0 then return false end
  for i = 1, #raw_pairs do
    local p = raw_pairs[i]
    if p.kind ~= "change" then return false end
    local o = p.raw_old:gsub("\r$", "")
    local n = p.raw_new:gsub("\r$", "")
    if o ~= n or p.raw_old == p.raw_new then
      return false
    end
  end
  return true
end

local function parse_hunk_header(line)
  -- Standard: @@ -10,5 +12,7 @@ optional context
  local os, oc, ns, nc, hdr = line:match("^@@ %-(%d+),?(%d*) %+(%d+),?(%d*) @@ ?(.*)$")
  if os then
    return {
      combined = false,
      old_start = tonumber(os),
      old_count = (oc == "" and 1 or tonumber(oc)),
      new_start = tonumber(ns),
      new_count = (nc == "" and 1 or tonumber(nc)),
      header = hdr or "",
    }
  end
  -- Combined merge conflict header: @@@ -10,5 -12,7 +14,9 @@@ optional context
  local o1, o1c, _, _, ns2, nc2, hdr2 = line:match("^@@@ %-(%d+),?(%d*) %-(%d+),?(%d*) %+(%d+),?(%d*) @@@ ?(.*)$")
  if o1 then
    return {
      combined = true,
      old_start = tonumber(o1),
      old_count = (o1c == "" and 1 or tonumber(o1c)),
      new_start = tonumber(ns2),
      new_count = (nc2 == "" and 1 or tonumber(nc2)),
      header = hdr2 or "",
    }
  end
  return nil
end

-- When a replacement includes extra lines, pair similar lines in order so
-- an inserted comment doesn't take the word highlights of the code below it.
local function line_similarity(a, b)
  if #a > MAX_WORD_DIFF_BYTES or #b > MAX_WORD_DIFF_BYTES then return 0 end
  a, b = a:match("^%s*(.*)"), b:match("^%s*(.*)")
  if a == b then return 1 end
  local n, prefix, suffix = math.min(#a, #b), 0, 0
  while prefix < n and a:byte(prefix + 1) == b:byte(prefix + 1) do
    prefix = prefix + 1
  end
  while suffix < n - prefix and a:byte(#a - suffix) == b:byte(#b - suffix) do
    suffix = suffix + 1
  end
  return (prefix + suffix) / math.max(#a, #b)
end

local function align_shorter(short, long, opts)
  local extra = #long - #short
  if #short == 0 or #short * (extra + 1) > 512 or not has_time_budget(opts) then
    return short
  end
  -- For each short line, the number of preceding gaps can only increase.
  -- Keep the earliest pairing on ties, including when no text is shared.
  local scores, choices = {}, {}
  for i = 1, #short do
    local best, offset = -1, 0
    choices[i] = {}
    for j = 0, extra do
      local score = (scores[j] or 0) + line_similarity(short[i].raw_text, long[i+j].raw_text)
      if score > best then best, offset = score, j end
      scores[j], choices[i][j] = best, offset
    end
  end
  local aligned, offset = {}, extra
  for i = #short, 1, -1 do
    offset = choices[i][offset]
    aligned[i + offset] = short[i]
  end
  return aligned
end

-- Emit a contiguous del/add block paired for SBS alignment + cached word-diff spans.
local function flush_change_block(out, dels, adds, raw_pairs, stats, word_opts, line_cap, state)
  local nd, na = #dels, #adds
  local old, new = dels, adds
  if nd < na then old = align_shorter(dels, adds, word_opts)
  elseif na < nd then new = align_shorter(adds, dels, word_opts) end

  for i = 1, math.max(nd, na) do
    if #out >= line_cap then
      state.truncated = true
      return
    end
    local d, a = old[i], new[i]
    if d and a then
      local old_exp = M.expand_tabs(d.raw_text, TABSTOP_DEFAULT)
      local new_exp = M.expand_tabs(a.raw_text, TABSTOP_DEFAULT)
      local old_sp, new_sp = nil, nil
      if has_time_budget(word_opts) then
        old_sp, new_sp = M.compute_word_diff(old_exp, new_exp, word_opts)
      end
      stats.del = stats.del + 1
      stats.add = stats.add + 1
      raw_pairs[#raw_pairs + 1] = { kind = "change", raw_old = d.raw_raw, raw_new = a.raw_raw }
      out[#out + 1] = {
        kind = "change",
        old_ln = d.ln,
        new_ln = a.ln,
        old_text = old_exp,
        new_text = new_exp,
        old_spans = old_sp,
        new_spans = new_sp,
      }
    elseif d then
      stats.del = stats.del + 1
      raw_pairs[#raw_pairs + 1] = { kind = "del", raw_old = d.raw_raw }
      out[#out + 1] = {
        kind = "del",
        old_ln = d.ln,
        new_ln = nil,
        old_text = M.expand_tabs(d.raw_text, TABSTOP_DEFAULT),
        new_text = nil,
      }
    else
      stats.add = stats.add + 1
      raw_pairs[#raw_pairs + 1] = { kind = "add", raw_new = a.raw_raw }
      out[#out + 1] = {
        kind = "add",
        old_ln = nil,
        new_ln = a.ln,
        old_text = nil,
        new_text = M.expand_tabs(a.raw_text, TABSTOP_DEFAULT),
      }
    end
  end

  local old_no_eof = (nd > 0 and dels[nd].no_eof_nl == true)
  local new_no_eof = (na > 0 and adds[na].no_eof_nl == true)
  if old_no_eof or new_no_eof then
    out[#out + 1] = {
      kind = "meta",
      old_ln = nil,
      new_ln = nil,
      old_text = old_no_eof and NO_EOF_TEXT or nil,
      new_text = new_no_eof and NO_EOF_TEXT or nil,
    }
  end
end

local function make_untracked_diff(repo, entry, opts)
  local fs = get_fs(opts)
  local left_label = entry.left_label or "Empty · Untracked"
  local right_label = entry.right_label or "Working Tree"
  local result = {
    entry = entry,
    left_label = left_label,
    right_label = right_label,
    notice = nil,
    binary = false,
    empty = false,
    truncated = false,
    lines = {},
    hunks = {},
    stats = { add = 0, del = 0 },
    ref_lines = nil,
    ref_side = nil,
  }

  if not fs or type(fs.read) ~= "function" then
    result.notice = "Filesystem API unavailable to preview untracked file"
    result.lines[1] = { kind = "notice", text = result.notice }
    return result
  end

  local kind, broken, st, link_target = inspect_path_safety(repo, entry.path, fs)
  if kind == "missing" then
    result.notice = "File is no longer available (changed during refresh)"
    result.lines[1] = { kind = "notice", text = result.notice }
    return result
  end
  if kind == "symlink" then
    local base_msg = broken and "Broken untracked symlink — target does not exist"
      or "Untracked symlink — content not followed"
    if link_target and link_target ~= "" then
      base_msg = base_msg .. " (→ " .. sanitize_line(link_target) .. ")"
    end
    result.is_symlink = true
    result.notice = base_msg
    result.lines[1] = { kind = "notice", text = result.notice }
    return result
  end
  if kind ~= "file" or not st then
    result.notice = "Untracked " .. tostring(kind) .. " — no text diff shown"
    result.lines[1] = { kind = "notice", text = result.notice }
    return result
  end
  if type(st.size) == "number" and st.size > MAX_UNTRACKED_BYTES then
    result.too_large = true
    result.notice = "Untracked file exceeds 512 KiB preview limit"
    result.lines[1] = { kind = "notice", text = result.notice }
    return result
  end

  local full = join_path(repo, entry.path)
  local data = fs.read(full)
  if not data then
    result.notice = "File could not be read (changed during refresh)"
    result.lines[1] = { kind = "notice", text = result.notice }
    return result
  end
  if #data > MAX_UNTRACKED_BYTES then
    result.too_large = true
    result.notice = "Untracked file exceeds 512 KiB preview limit"
    result.lines[1] = { kind = "notice", text = result.notice }
    return result
  end
  if data:sub(1, BINARY_SNIFF_BYTES):find("\0", 1, true) then
    result.binary = true
    result.notice = '"' .. entry.path .. '" is a binary file; no diff is shown'
    result.lines[1] = { kind = "notice", text = result.notice }
    return result
  end
  if data == "" then
    result.empty = true
    result.notice = "Empty File"
    result.lines[1] = { kind = "notice", text = result.notice }
    return result
  end

  local file_lines = split_lines(data)
  local line_cap = (opts and opts.max_lines) or MAX_LINES_PER_FILE
  result.hunks[1] = { start_line = 1, header = "Untracked file" }
  for i = 1, #file_lines do
    if #result.lines >= line_cap then
      result.truncated = true
      result.lines[#result.lines + 1] = {
        kind = "notice",
        text = "Diff truncated at " .. tostring(line_cap) .. " lines",
      }
      break
    end
    local expanded = M.expand_tabs(file_lines[i], TABSTOP_DEFAULT)
    result.stats.add = result.stats.add + 1
    result.lines[#result.lines + 1] = {
      kind = "add",
      old_ln = nil,
      new_ln = i,
      old_text = nil,
      new_text = expanded,
    }
  end
  return result
end

-- Build the diff command argv for a tracked entry.
local function build_diff_subargs(entry, context_lines)
  local ctx_arg = "--unified=" .. tostring(context_lines)
  local args = {
    "diff", "--no-ext-diff", "--no-textconv", "--no-color",
    "--src-prefix=a/", "--dst-prefix=b/",
    "--find-renames", "--indent-heuristic",
    ctx_arg, "--inter-hunk-context=0",
  }
  if entry.is_conflict then
    if entry.conflict_stage == "theirs" then
      args[#args + 1] = "--theirs"
    else
      args[#args + 1] = "--ours"
    end
  elseif entry.section == "staged" then
    args[#args + 1] = "--cached"
  elseif entry.section == "all" and entry.base_ref then
    args[#args + 1] = entry.base_ref
  end
  args[#args + 1] = "--"
  if entry.orig_path and entry.orig_path ~= entry.path then
    args[#args + 1] = entry.orig_path
  end
  args[#args + 1] = entry.path
  return args
end

-- Load and parse a single entry's diff with cached word-diff spans and folds.
function M.load_file_diff(repo, entry, opts)
  opts = opts or {}
  if not repo or not entry then
    return {
      entry = entry,
      left_label = "",
      right_label = "",
      notice = "No file selected",
      binary = false,
      empty = true,
      truncated = false,
      lines = { { kind = "notice", text = "No file selected" } },
      hunks = {},
      stats = { add = 0, del = 0 },
    }
  end

  if entry.section == "untracked" or entry.is_untracked or entry.status == "??" then
    return make_untracked_diff(repo, entry, opts)
  end

  local left_label = entry.left_label or "Old"
  local right_label = entry.right_label or "New"
  local context_lines = 2
  if opts.context_lines == "full" then
    context_lines = 1000000
  elseif type(opts.context_lines) == "number" and opts.context_lines >= 0 then
    context_lines = math.floor(opts.context_lines)
  end

  local result = {
    entry = entry,
    left_label = left_label,
    right_label = right_label,
    notice = nil,
    binary = entry.binary or false,
    empty = false,
    truncated = false,
    lines = {},
    hunks = {},
    stats = { add = 0, del = 0 },
    ref_lines = nil,
    ref_side = nil,
  }

  if entry.is_conflict and entry.conflict_stage == "both_deleted" then
    local msg = conflict_empty_notice(entry.conflict_xy)
    return {
      entry = entry,
      left_label = left_label,
      right_label = right_label,
      notice = msg,
      binary = false,
      empty = false,
      truncated = false,
      lines = { { kind = "notice", text = msg } },
      hunks = {},
      stats = { add = 0, del = 0 },
      ref_lines = nil,
      ref_side = nil,
    }
  end

  local subargs = build_diff_subargs(entry, context_lines)
  local res, err = run_git(repo, subargs, opts)
  if not res then
    local msg = err or "Git diff failed"
    result.error = msg
    result.notice = msg
    result.empty = false
    result.lines[1] = { kind = "notice", text = msg }
    return result
  end
  if not res.ok then
    local msg = (res.stderr and res.stderr ~= "") and sanitize_line(res.stderr:match("^[^\r\n]+") or res.stderr)
      or "Git diff failed"
    result.error = msg
    result.notice = msg
    result.empty = false
    result.lines[1] = { kind = "notice", text = msg }
    return result
  end

  local stdout = res.stdout or ""
  local raw_lines = {}
  if stdout ~= "" then
    local pos = 1
    local len = #stdout
    while pos <= len do
      local nl = stdout:find("\n", pos, true)
      if not nl then
        raw_lines[#raw_lines + 1] = stdout:sub(pos)
        break
      end
      raw_lines[#raw_lines + 1] = stdout:sub(pos, nl - 1)
      pos = nl + 1
    end
  end

  -- Handle submodule notice early while preserving mode/hash summary if any.
  local saw_binary = entry.binary or false
  local mode_notice = entry.mode_change and ("Mode changed: " .. entry.mode_change) or nil
  local saw_hunk = false
  local is_combined_hunk = false

  -- Load reference lines for exact trailing fold count and fast in-memory fold expansion.
  local ref_lines, ref_side = nil, nil
  if context_lines < 1000000 and not saw_binary and not entry.submodule and not entry.is_symlink then
    ref_lines, ref_side = load_reference_lines(repo, entry, opts)
    result.ref_lines = ref_lines
    result.ref_side = ref_side
  end

  local line_cap = opts.max_lines or MAX_LINES_PER_FILE
  local out = result.lines
  local state = { truncated = false }
  local raw_pairs = {}
  local last_old, last_new = 0, 0
  local cur_old, cur_new = 0, 0
  local in_hunk = false
  local pending_dels, pending_adds = {}, {}
  local last_side = nil

  local function flush_pending()
    if #pending_dels > 0 or #pending_adds > 0 then
      flush_change_block(out, pending_dels, pending_adds, raw_pairs, result.stats, opts, line_cap, state)
      pending_dels, pending_adds = {}, {}
    end
  end

  for i = 1, #raw_lines do
    if state.truncated or #out >= line_cap then
      state.truncated = true
      break
    end
    local raw = raw_lines[i]
    local line = sanitize_line(raw)

    if not in_hunk then
      if line:sub(1, 3) == "@@ " or line:sub(1, 4) == "@@@ " then
        local h = parse_hunk_header(line)
        if h then
          saw_hunk = true
          is_combined_hunk = h.combined
          -- Compute unchanged gap before this hunk.
          local first_old, first_new
          if h.old_count == 0 then
            first_old = h.old_start + 1
            first_new = h.new_start
          elseif h.new_count == 0 then
            first_old = h.old_start
            first_new = h.new_start + 1
          else
            first_old = h.old_start
            first_new = h.new_start
          end
          local gap = first_old - last_old - 1
          if gap > 0 and context_lines < 1000000 then
            out[#out + 1] = make_fold_item(
              last_old + 1, first_old - 1,
              last_new + 1, first_new - 1,
              gap,
              ref_lines,
              ref_side
            )
          end
          in_hunk = true
          last_side = nil
          cur_old = first_old
          cur_new = first_new
          result.hunks[#result.hunks + 1] = {
            start_line = #out + 1,
            old_start = h.old_start,
            new_start = h.new_start,
            header = h.header,
          }
        end
      elseif line:sub(1, 13) == "Binary files " or line:sub(1, 16) == "GIT binary patch" then
        saw_binary = true
      elseif line:sub(1, 9) == "old mode " then
        local om = line:sub(10)
        local nxt = raw_lines[i + 1] and sanitize_line(raw_lines[i + 1]) or ""
        if nxt:sub(1, 9) == "new mode " then
          mode_notice = "Mode changed: " .. om .. " → " .. nxt:sub(10)
        end
      end
    else
      if line:sub(1, 3) == "@@ " or line:sub(1, 4) == "@@@ " then
        flush_pending()
        last_old = cur_old - 1
        last_new = cur_new - 1
        local h = parse_hunk_header(line)
        if h then
          is_combined_hunk = h.combined
          local first_old, first_new
          if h.old_count == 0 then
            first_old = h.old_start + 1
            first_new = h.new_start
          elseif h.new_count == 0 then
            first_old = h.old_start
            first_new = h.new_start + 1
          else
            first_old = h.old_start
            first_new = h.new_start
          end
          local gap = first_old - last_old - 1
          if gap > 0 and context_lines < 1000000 then
            out[#out + 1] = make_fold_item(
              last_old + 1, first_old - 1,
              last_new + 1, first_new - 1,
              gap,
              ref_lines,
              ref_side
            )
          end
          cur_old = first_old
          cur_new = first_new
          last_side = nil
          result.hunks[#result.hunks + 1] = {
            start_line = #out + 1,
            old_start = h.old_start,
            new_start = h.new_start,
            header = h.header,
          }
        end
      elseif line:sub(1, 5) == "diff " then
        flush_pending()
        in_hunk = false
        last_side = nil
      elseif is_combined_hunk then
        local pfx = line:sub(1, 2)
        local body = line:sub(3)
        local body_raw = raw:sub(3)
        if pfx == "  " then
          flush_pending()
          local exp = M.expand_tabs(body, TABSTOP_DEFAULT)
          out[#out + 1] = { kind = "ctx", old_ln = cur_old, new_ln = cur_new, old_text = exp, new_text = exp }
          cur_old = cur_old + 1
          cur_new = cur_new + 1
          last_side = "ctx"
        elseif pfx:find("-", 1, true) and not pfx:find("+", 1, true) then
          pending_dels[#pending_dels + 1] = { ln = cur_old, raw_text = body, raw_raw = body_raw }
          cur_old = cur_old + 1
          last_side = "del"
        elseif pfx:find("+", 1, true) then
          pending_adds[#pending_adds + 1] = { ln = cur_new, raw_text = body, raw_raw = body_raw }
          cur_new = cur_new + 1
          last_side = "add"
        elseif line:sub(1, 1) == "\\" then
          if last_side == "del" and #pending_dels > 0 then
            pending_dels[#pending_dels].no_eof_nl = true
          elseif last_side == "add" and #pending_adds > 0 then
            pending_adds[#pending_adds].no_eof_nl = true
          elseif last_side == "ctx" then
            out[#out + 1] = { kind = "meta", old_ln = nil, new_ln = nil, old_text = NO_EOF_TEXT, new_text = NO_EOF_TEXT }
          end
        end
      else
        local ch = line:sub(1, 1)
        local body = line:sub(2)
        local body_raw = raw:sub(2)
        if ch == " " then
          flush_pending()
          local exp = M.expand_tabs(body, TABSTOP_DEFAULT)
          out[#out + 1] = { kind = "ctx", old_ln = cur_old, new_ln = cur_new, old_text = exp, new_text = exp }
          cur_old = cur_old + 1
          cur_new = cur_new + 1
          last_side = "ctx"
        elseif ch == "-" then
          pending_dels[#pending_dels + 1] = { ln = cur_old, raw_text = body, raw_raw = body_raw }
          cur_old = cur_old + 1
          last_side = "del"
        elseif ch == "+" then
          pending_adds[#pending_adds + 1] = { ln = cur_new, raw_text = body, raw_raw = body_raw }
          cur_new = cur_new + 1
          last_side = "add"
        elseif ch == "\\" then
          if last_side == "del" and #pending_dels > 0 then
            pending_dels[#pending_dels].no_eof_nl = true
          elseif last_side == "add" and #pending_adds > 0 then
            pending_adds[#pending_adds].no_eof_nl = true
          elseif last_side == "ctx" then
            out[#out + 1] = { kind = "meta", old_ln = nil, new_ln = nil, old_text = NO_EOF_TEXT, new_text = NO_EOF_TEXT }
          end
        end
      end
    end
  end

  flush_pending()
  if in_hunk then
    last_old = cur_old - 1
    last_new = cur_new - 1
  end

  -- Add trailing fold if we know the reference side's total line count.
  if saw_hunk and not state.truncated and context_lines < 1000000 and ref_lines then
    local total = #ref_lines
    local last_ref = (ref_side == "old") and last_old or last_new
    local gap = total - last_ref
    if gap > 0 then
      out[#out + 1] = make_fold_item(
        last_old + 1, last_old + gap,
        last_new + 1, last_new + gap,
        gap,
        ref_lines,
        ref_side
      )
    end
  end

  -- Prepend mode notice when present alongside hunks, or emit special notices.
  if entry.submodule then
    result.notice = "Submodule change (read-only)"
    table.insert(out, 1, { kind = "notice", text = result.notice })
    for hi = 1, #result.hunks do
      result.hunks[hi].start_line = result.hunks[hi].start_line + 1
    end
  elseif saw_binary then
    result.binary = true
    result.notice = '"' .. entry.path .. '" is a binary file; no diff is shown'
    if mode_notice then
      result.notice = result.notice .. " · " .. mode_notice
    end
    result.lines = { { kind = "notice", text = result.notice } }
  elseif not saw_hunk then
    if mode_notice then
      result.notice = mode_notice
      result.lines = { { kind = "notice", text = mode_notice } }
    elseif entry.is_conflict then
      result.empty = false
      result.notice = conflict_empty_notice(entry.conflict_xy)
      result.lines = { { kind = "notice", text = result.notice } }
    else
      result.empty = true
      result.notice = "Both sides are identical"
      result.lines = { { kind = "notice", text = result.notice } }
    end
  else
    if mode_notice then
      result.notice = mode_notice
      table.insert(out, 1, { kind = "notice", text = mode_notice })
      for hi = 1, #result.hunks do
        result.hunks[hi].start_line = result.hunks[hi].start_line + 1
      end
    elseif is_eol_only_diff(raw_pairs) then
      result.notice = "Only line endings changed (CRLF ↔ LF)"
      table.insert(out, 1, { kind = "notice", text = result.notice })
      for hi = 1, #result.hunks do
        result.hunks[hi].start_line = result.hunks[hi].start_line + 1
      end
    end
  end

  if state.truncated then
    result.truncated = true
    result.lines[#result.lines + 1] = {
      kind = "notice",
      text = "Diff truncated at " .. tostring(line_cap) .. " lines",
    }
  end

  return result
end

-- Populate expanded_lines for a single fold item inside diff_data.
-- Uses cached ref_lines when available; otherwise fetches safely from Git/fs.
function M.expand_fold(repo, diff_data, fold_id, opts)
  if not diff_data or not diff_data.lines or not fold_id then return false end
  local target = nil
  for i = 1, #diff_data.lines do
    local item = diff_data.lines[i]
    if item.kind == "fold" and item.fold_id == fold_id then
      target = item
      break
    end
  end
  if not target then return false end
  if target.expanded_lines then return true end

  local ref_lines = diff_data.ref_lines
  local ref_side = diff_data.ref_side
  if not ref_lines and repo and diff_data.entry then
    ref_lines, ref_side = load_reference_lines(repo, diff_data.entry, opts)
    diff_data.ref_lines = ref_lines
    diff_data.ref_side = ref_side
  end
  if not ref_lines then return false end

  local expanded = {}
  local base_start = (ref_side == "old") and target.old_start or target.new_start
  for offset = 0, target.count - 1 do
    local txt = ref_lines[base_start + offset]
    if txt ~= nil then
      local exp = M.expand_tabs(txt, TABSTOP_DEFAULT)
      expanded[#expanded + 1] = {
        kind = "ctx",
        fold_id = target.fold_id,
        old_ln = target.old_start + offset,
        new_ln = target.new_start + offset,
        old_text = exp,
        new_text = exp,
      }
    end
  end
  if #expanded == target.count then
    target.expanded_lines = expanded
    return true
  end
  return false
end

-- Populate expanded_lines for all folds in diff_data in a single O(L) pass.
function M.expand_all_folds(repo, diff_data, opts)
  if not diff_data or not diff_data.lines then return 0 end
  local need_any = false
  for i = 1, #diff_data.lines do
    local item = diff_data.lines[i]
    if item.kind == "fold" and not item.expanded_lines then
      need_any = true
      break
    end
  end
  if not need_any then return 0 end

  local ref_lines = diff_data.ref_lines
  local ref_side = diff_data.ref_side
  if not ref_lines and repo and diff_data.entry then
    ref_lines, ref_side = load_reference_lines(repo, diff_data.entry, opts)
    diff_data.ref_lines = ref_lines
    diff_data.ref_side = ref_side
  end
  if not ref_lines then return 0 end

  local expanded_count = 0
  for i = 1, #diff_data.lines do
    local target = diff_data.lines[i]
    if target.kind == "fold" and not target.expanded_lines then
      local expanded = {}
      local base_start = (ref_side == "old") and target.old_start or target.new_start
      for offset = 0, target.count - 1 do
        local txt = ref_lines[base_start + offset]
        if txt ~= nil then
          local exp = M.expand_tabs(txt, TABSTOP_DEFAULT)
          expanded[#expanded + 1] = {
            kind = "ctx",
            fold_id = target.fold_id,
            old_ln = target.old_start + offset,
            new_ln = target.new_start + offset,
            old_text = exp,
            new_text = exp,
          }
        end
      end
      if #expanded == target.count then
        target.expanded_lines = expanded
        expanded_count = expanded_count + 1
      end
    end
  end
  return expanded_count
end

--------------------------------------------------------------------------------
-- Virtualized view row builder (Side-by-side & Unified)
--------------------------------------------------------------------------------

-- Build a flat virtualized array of display rows for the right diff pane.
-- layout_mode: "sbs" (default) or "unified".
-- expanded_folds: optional table { [fold_id] = true } or { all = true }.
-- Returns (rows, hunk_starts) where hunk_starts is an array of 1-based row indices.
function M.build_view_rows(diff_data, layout_mode, expanded_folds)
  local rows = {}
  local hunk_starts = {}
  if not diff_data or not diff_data.lines then
    return rows, hunk_starts
  end

  local mode = (layout_mode == "unified") and "unified" or "sbs"
  local lines = diff_data.lines
  local exp = expanded_folds or {}
  local expand_all = exp.all == true

  -- Map line index -> hunk start marker
  local hunk_line_set = {}
  if diff_data.hunks then
    for i = 1, #diff_data.hunks do
      hunk_line_set[diff_data.hunks[i].start_line] = true
    end
  end

  if mode == "sbs" then
    for i = 1, #lines do
      local item = lines[i]
      if hunk_line_set[i] then
        hunk_starts[#hunk_starts + 1] = #rows + 1
      end
      if item.kind == "fold" and (expand_all or exp[item.fold_id]) and item.expanded_lines then
        for j = 1, #item.expanded_lines do
          rows[#rows + 1] = item.expanded_lines[j]
        end
      else
        rows[#rows + 1] = item
      end
    end
  else
    -- Unified mode stacks old (-/change) lines before new (+/change) lines inside each hunk run.
    local i = 1
    local n = #lines
    while i <= n do
      local item = lines[i]
      local k = item.kind
      if k == "change" or k == "del" or k == "add" then
        if hunk_line_set[i] then
          hunk_starts[#hunk_starts + 1] = #rows + 1
        end
        local dels, adds = {}, {}
        while i <= n do
          local cur = lines[i]
          local ck = cur.kind
          if ck ~= "change" and ck ~= "del" and ck ~= "add" then break end
          if i > 1 and hunk_line_set[i] and (#dels > 0 or #adds > 0) then
            -- Flush previous hunk run before starting a new hunk.
            for j = 1, #dels do rows[#rows + 1] = dels[j] end
            for j = 1, #adds do rows[#rows + 1] = adds[j] end
            dels, adds = {}, {}
            hunk_starts[#hunk_starts + 1] = #rows + 1
          end
          if ck == "change" or ck == "del" then
            dels[#dels + 1] = {
              kind = "del",
              old_ln = cur.old_ln,
              new_ln = nil,
              text = cur.old_text,
              spans = cur.old_spans,
              is_change = (ck == "change"),
            }
          end
          if ck == "change" or ck == "add" then
            adds[#adds + 1] = {
              kind = "add",
              old_ln = nil,
              new_ln = cur.new_ln,
              text = cur.new_text,
              spans = cur.new_spans,
              is_change = (ck == "change"),
            }
          end
          i = i + 1
        end
        for j = 1, #dels do rows[#rows + 1] = dels[j] end
        if i <= n and lines[i].kind == "meta" then
          local m = lines[i]
          i = i + 1
          if m.old_text and not m.new_text then
            rows[#rows + 1] = { kind = "meta", side = "del", old_ln = nil, new_ln = nil, text = m.old_text }
            for j = 1, #adds do rows[#rows + 1] = adds[j] end
          elseif m.new_text and not m.old_text then
            for j = 1, #adds do rows[#rows + 1] = adds[j] end
            rows[#rows + 1] = { kind = "meta", side = "add", old_ln = nil, new_ln = nil, text = m.new_text }
          elseif m.old_text and m.new_text then
            for j = 1, #adds do rows[#rows + 1] = adds[j] end
            rows[#rows + 1] = { kind = "meta", side = "ctx", old_ln = nil, new_ln = nil, text = m.new_text }
          else
            for j = 1, #adds do rows[#rows + 1] = adds[j] end
          end
        else
          for j = 1, #adds do rows[#rows + 1] = adds[j] end
        end
      else
        if hunk_line_set[i] then
          hunk_starts[#hunk_starts + 1] = #rows + 1
        end
        if k == "fold" and (expand_all or exp[item.fold_id]) and item.expanded_lines then
          for j = 1, #item.expanded_lines do
            local ex = item.expanded_lines[j]
            rows[#rows + 1] = {
              kind = "ctx",
              fold_id = ex.fold_id,
              old_ln = ex.old_ln,
              new_ln = ex.new_ln,
              text = ex.new_text,
            }
          end
        elseif k == "ctx" then
          rows[#rows + 1] = {
            kind = "ctx",
            fold_id = item.fold_id,
            old_ln = item.old_ln,
            new_ln = item.new_ln,
            text = item.new_text or item.old_text,
          }
        elseif k == "meta" then
          local side = (item.old_text and item.new_text) and "ctx" or (item.old_text and "del" or "add")
          rows[#rows + 1] = {
            kind = "meta",
            side = side,
            old_ln = nil,
            new_ln = nil,
            text = item.new_text or item.old_text,
          }
        else
          rows[#rows + 1] = item
        end
        i = i + 1
      end
    end
  end

  return rows, hunk_starts
end

M.constants = {
  TABSTOP = TABSTOP_DEFAULT,
  MAX_WORD_DIFF_BYTES = MAX_WORD_DIFF_BYTES,
  MAX_WORD_DIFF_CELLS = MAX_WORD_DIFF_CELLS,
  MAX_LINES_PER_FILE = MAX_LINES_PER_FILE,
  MAX_UNTRACKED_BYTES = MAX_UNTRACKED_BYTES,
  MAX_REF_FILE_BYTES = MAX_REF_FILE_BYTES,
  MAX_STATUS_ENTRIES = MAX_STATUS_ENTRIES,
}

-- Expose git_argv helper for reuse / testing.
M.git_argv = git_argv

return M
