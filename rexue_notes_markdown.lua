-- Preserve byte offsets when wrapping editable source. rex.text.wrap discards
-- whitespace, including the spaces between words and code indentation.
local M = {}
local truncate = rex.text.truncate
local text_width = rex.text.width

local CODE_MAX_BYTES = 1024
local INLINE_MAX_BYTES = 2048

function M.display(s)
  -- Imported notes can include C1 controls. Keep their two-byte source offsets.
  if not s:find("[%c\194]") then return s end
  return (s:gsub("%c", " "):gsub("\194[\128-\159]", "\194\160"))
end

local function wrap(line, columns, emit)
  columns = math.max(1, columns)
  local start = 1
  repeat
    -- Grow the sample only if it all fits. A byte limit alone can split a
    -- grapheme made of combining marks or several joined emoji.
    local size, part = columns * 4 + 32
    repeat
      local limit = start + size
      local last = limit > #line and #line or utf8.offset(line, 0, limit) - 1
      part = truncate(line:sub(start, last), columns)
      size = size * 2
    until last == #line or #part < last - start + 1
    if #part == 0 and start <= #line then
      part = line:sub(start, (utf8.offset(line, 2, start) or #line + 1) - 1)
    end
    if start + #part <= #line and part:sub(-1) ~= " " then
      local cut = part:match("^.* ()")
      if cut and cut > #part / 2 then part = truncate(part, text_width(part:sub(1, cut - 1))) end
    end
    emit(start, part)
    start = start + #part
  until start > #line
end

-- Self-contained line tokenizer so Notes stays standalone-installable.
local languages = {}

local function language(extensions, comment, keywords, types, constants)
  local lang = { comment = comment, words = {} }
  for role, list in pairs({ code_keyword = keywords, code_type = types, code_constant = constants }) do
    for word in list:gmatch("%S+") do lang.words[word] = role end
  end
  for ext in extensions:gmatch("%S+") do languages[ext] = lang end
  return lang
end

local rust = language("rs rust", "//",
  "as async await break const continue crate dyn else enum extern fn for if impl in let loop match mod move mut pub ref return self static struct super trait type unsafe use where while",
  "bool char f32 f64 i8 i16 i32 i64 i128 isize str u8 u16 u32 u64 u128 usize Self", "true false None")
language("lua", "--",
  "and break do else elseif end for function if in local not or repeat return then until while",
  "", "true false nil")
language("py pyi pyw python", "#",
  "and as assert async await break case class continue def del elif else except finally for from global if import in is lambda match nonlocal not or pass raise return try while with yield",
  "bool bytes dict float int list set str tuple", "True False None")
local js = language("js jsx mjs cjs javascript ts tsx mts cts typescript", "//",
  "as async await break case catch class const continue default delete do else enum export extends finally for from function if implements import in instanceof interface let new of private protected public readonly return static super switch this throw try type typeof var while yield",
  "any bigint boolean never number object string symbol unknown void", "true false null undefined NaN Infinity")
local go = language("go golang", "//",
  "break case chan const continue default defer else fallthrough for func go goto if import interface map package range return select struct switch type var",
  "any bool byte error float32 float64 int int8 int16 int32 int64 rune string uint uint8 uint16 uint32 uint64 uintptr", "true false nil iota")
language("c h cc hh cpp hpp cxx hxx cs java swift", "//",
  "abstract auto break case catch class const constexpr continue default delete do else enum explicit extern final for foreach func guard goto if import inline interface let namespace new override package private protected public return sizeof static struct switch template this throw try typedef typename union using var virtual volatile while",
  "bool boolean byte char double float int long short signed size_t string unsigned void String Int Float Double Bool", "true false null nil nullptr NULL")
language("sh bash zsh shell fish nu nushell", "#",
  "case do done elif else esac fi for function if in local readonly return select then until while export source mut def let use module",
  "", "true false")
language("json jsonl", nil, "", "", "true false null")
language("toml yaml yml ini", "#", "", "", "true false yes no null on off")
local sql = language("sql", "--",
  "SELECT FROM WHERE INSERT INTO VALUES UPDATE SET DELETE CREATE TABLE DROP ALTER INDEX JOIN LEFT RIGHT INNER OUTER ON GROUP BY ORDER ASC DESC LIMIT OFFSET HAVING AS AND OR NOT IN IS NULL DISTINCT UNION ALL CASE WHEN THEN ELSE END",
  "INT INTEGER BIGINT TEXT VARCHAR BOOLEAN DATE TIMESTAMP FLOAT DOUBLE DECIMAL", "TRUE FALSE NULL")

local function quote_end(text, i, quote)
  local pattern = "[\\" .. quote .. "]"
  while i < #text do
    i = text:find(pattern, i + 1)
    if not i then break end
    if text:sub(i, i) == quote then return i end
    i = i + 1
  end
  return #text
end

local function append_span(spans, text, role)
  if text == "" then return end
  local prev = spans[#spans]
  if prev and prev.role == role then
    if prev._buf then
      prev._buf[#prev._buf + 1] = text
    else
      prev._buf = { prev.text, text }
    end
  else
    spans[#spans + 1] = { text = text, role = role }
  end
end

local function finalize_spans(spans)
  for i = 1, #spans do
    local sp = spans[i]
    if sp._buf then
      sp.text = table.concat(sp._buf)
      sp._buf = nil
    end
  end
  return spans
end

local function fence_language(info)
  local key = info:match("^([%w_+-]+)")
  return key and languages[key:lower()]
end

local function tokenize_code(line, lang, prefix, add)
  local base_role = prefix .. "code_plain"
  if #line > CODE_MAX_BYTES or not lang then
    add(line, base_role)
    return
  end
  local i, len = 1, #line
  while i <= len do
    local c, pair = line:sub(i, i), line:sub(i, i + 1)
    local role, last = nil, i
    if lang.comment and (c == lang.comment or pair == lang.comment) then
      role, last = "code_comment", len
    elseif lang.comment == "//" and pair == "/*" then
      local _, close = line:find("*/", i + 2, true)
      role, last = "code_comment", close or len
    elseif c == "'" and lang == rust and line:match("^'[%a_]", i) and line:sub(i + 2, i + 2) ~= "'" then
      last = line:match("^'[%w_]+()", i) - 1
    elseif c == '"' or c == "'" or (c == "`" and (lang == js or lang == go)) then
      role, last = "code_string", quote_end(line, i, c)
    elseif c:match("%d") then
      role = "code_number"
      last = line:match("^0[xX][%x_]+()", i) or line:match("^0[bB][01_]+()", i)
      if not last then
        last = line:match("^[%d_]+()", i)
        last = line:match("^%.[%d_]+()", last) or last
        last = line:match("^[eE][+-]?%d+()", last) or last
      end
      last = last - 1
    elseif c:match("[%a_]") then
      local word = line:match("^[%w_]+", i)
      last = i + #word - 1
      role = lang.words[word] or (lang == sql and lang.words[word:upper()])
      if not role then
        if line:match("^%s*%(", last + 1) or (lang == rust and line:sub(last + 1, last + 1) == "!") then
          role = "code_func"
        elseif word:match("^%u[%u%d_]+$") and #word > 1 then
          role = "code_constant"
        elseif c:match("%u") then
          role = "code_type"
        end
      end
    else
      last = (line:find("[%w_\"'`/#%-]", i + 1) or (len + 1)) - 1
    end
    add(line:sub(i, last), role and (prefix .. role) or base_role)
    i = last + 1
  end
end

-- Pair parentheses once. Trying %b() at every unfinished link can rescan
-- the remainder of a long pasted line for each opening delimiter.
local function link_ends(line)
  local stack, ends = {}, {}
  for pos, ch in line:gmatch("()([()])") do
    if ch == "(" then stack[#stack + 1] = pos
    elseif #stack > 0 then ends[table.remove(stack)] = pos end
  end
  return ends
end

local function is_hrule(line)
  local first = line:find("%S")
  if not first or #line - first < 2 then return false end
  local ch = line:sub(first, first)
  if ch ~= "-" and ch ~= "*" and ch ~= "_" then return false end
  local count = 0
  for i = first, #line do
    local c = line:sub(i, i)
    if c == ch then count = count + 1
    elseif c ~= " " and c ~= "\t" then return false end
  end
  return count >= 3
end

local function fence_match(line)
  local indent, mark, info = line:match("^(%s*)(```+)%s*(.*)$")
  if not mark then indent, mark, info = line:match("^(%s*)(~~~+)%s*(.*)$") end
  if mark then return indent, mark, info end
  return nil
end

-- Slice byte-aligned spans into wrapped chunks.
local function wrap_spans(text, spans, columns, emit)
  local span_idx = 1
  wrap(text, columns, function(start, part)
    local row_spans, pos = {}, start
    local stop = start + #part - 1
    while pos <= stop and spans[span_idx] do
      local sp = spans[span_idx]
      local last = math.min(sp.last, stop)
      append_span(row_spans, part:sub(pos - start + 1, last - start + 1), sp.role)
      pos = last + 1
      if last == sp.last then span_idx = span_idx + 1 end
    end
    emit(start, part, finalize_spans(row_spans))
  end)
end

-- Parse inline markup. `keep_marks = true` keeps raw delimiters literal for the editor.
local function inline(line, base, add, keep_marks)
  if #line > INLINE_MAX_BYTES then
    add(line, base)
    return
  end
  local from, ends = 1, nil
  while from <= #line do
    local pos = line:find("[`*_%[~]", from)
    if not pos then add(line:sub(from), base); break end
    if pos > from then add(line:sub(from, pos - 1), base) end
    local ch = line:sub(pos, pos)
    if ch == "[" then
      local _, open, label = line:find("^%[([^%[%]]+)%]%(", pos)
      if open and not ends then ends = link_ends(line) end
      local last = open and ends[open]
      if last then
        if keep_marks then
          add("[", "src_mark")
          add(label, "link")
          add("](", "src_mark")
          add(line:sub(open + 1, last - 1), "dim")
          add(")", "src_mark")
        else
          add(label, "link")
          add(" " .. line:sub(open, last), "dim")
        end
        from = last + 1
      else
        add(ch, base)
        from = pos + 1
      end
    elseif ch == "~" then
      if line:sub(pos + 1, pos + 1) == "~" then
        local first = pos + 2
        local close = line:find("~~", first, true)
        if close and close > first and not line:sub(first, first):match("%s") and not line:sub(close - 1, close - 1):match("%s") then
          if keep_marks then add("~~", "src_mark") end
          add(line:sub(first, close - 1), "strike")
          if keep_marks then add("~~", "src_mark") end
          from = close + 2
        else
          add("~~", base)
          from = first
        end
      else
        add(ch, base)
        from = pos + 1
      end
    else
      local double = ch ~= "`" and line:sub(pos + 1, pos + 1) == ch
      local mark = double and ch .. ch or ch
      local first = pos + #mark
      local close = line:find(mark, first, true)
      local prev_word = ch == "_" and pos > 1 and line:sub(pos - 1, pos - 1):match("%w")
      local next_word = ch == "_" and close and close + #mark <= #line and line:sub(close + #mark, close + #mark):match("%w")
      if close and close > first and (ch == "`" or
         (not line:sub(first, first):match("%s") and not line:sub(close - 1, close - 1):match("%s")
          and not prev_word and not next_word)) then
        local content = line:sub(first, close - 1)
        if ch == "`" then
          if keep_marks then
            add("`", "src_mark")
            add(content, "src_code")
            add("`", "src_mark")
          else
            add(" " .. content .. " ", "inline_code")
          end
        else
          if keep_marks then add(mark, "src_mark") end
          add(content, double and "bold" or "italic")
          if keep_marks then add(mark, "src_mark") end
        end
        from = close + #mark
      else
        add(mark, base)
        from = first
      end
    end
  end
end

-- A checkbox must end the line or be followed by whitespace. In particular,
-- a list item starting with the link [x](url) must never become a checkbox.
function M.task_prefix(line)
  local indent, bullet, gap, marker, spacing, rest = line:match("^([ \t]*)([-*+])([ \t]+)%[([ \txX])%](%s*)(.*)$")
  if not marker or (spacing == "" and rest ~= "") then return nil end
  return indent, bullet, gap, rest, marker, spacing
end

local function source_line_spans(line, fence, lang, add)
  local indent, mark, info = fence_match(line)
  if fence then
    if mark and mark:sub(1, #fence) == fence and info:match("^%s*$") then
      add(line, "src_mark")
      return nil, nil
    end
    tokenize_code(line, lang, "src_", add)
    return fence, lang
  elseif mark then
    local lead = indent .. mark
    add(lead, "src_mark")
    local rest = line:sub(#lead + 1)
    if rest ~= "" then add(rest, "src_lang") end
    return mark, fence_language(info)
  end

  if is_hrule(line) then
    add(line, "src_rule")
    return nil, nil
  end

  local h_ind, h_mark, h_sp, h_text = line:match("^(%s*)(#+)(%s+)(.+)$")
  if h_mark and #h_mark <= 6 then
    add(h_ind .. h_mark .. h_sp, "src_mark")
    local role = #h_mark == 1 and "h1" or (#h_mark == 2 and "h2" or "h3")
    inline(h_text, role, add, true)
    return nil, nil
  end

  local q_ind, q_mark, q_rest = line:match("^(%s*)(>%s?)(.*)$")
  if q_mark then
    add(q_ind .. q_mark, "src_accent")
    if q_rest ~= "" then inline(q_rest, "quote", add, true) end
    return nil, nil
  end

  local t_ind, t_bul, t_sp1, t_rest, t_mark, t_sp2 = M.task_prefix(line)
  if t_mark then
    local done = t_mark ~= " "
    add(t_ind .. t_bul .. t_sp1, "src_accent")
    add("[" .. t_mark .. "]", done and "task_done_icon" or "src_accent")
    add(t_sp2, "body")
    if t_rest ~= "" then inline(t_rest, done and "task_done_text" or "body", add, true) end
    return nil, nil
  end

  local l_ind, l_bul, l_sp, l_rest = line:match("^(%s*)([-*+])(%s+)(.*)$")
  if not l_bul then l_ind, l_bul, l_sp, l_rest = line:match("^(%s*)(%d+[.)])(%s+)(.*)$") end
  if l_bul then
    add(l_ind .. l_bul .. l_sp, "src_accent")
    if l_rest ~= "" then inline(l_rest, "body", add, true) end
    return nil, nil
  end

  inline(line, "body", add, true)
  return nil, nil
end

local function split_lines_raw(text)
  local lines = {}
  local pos, len = 1, #text
  while true do
    local nl = text:find("\n", pos, true)
    if not nl then
      lines[#lines + 1] = text:sub(pos)
      break
    end
    lines[#lines + 1] = text:sub(pos, nl - 1)
    pos = nl + 1
  end
  return lines
end

function M.line_words(line)
  local words = 0
  local in_ascii = false
  local i, bytes = 1, #line
  while i <= bytes do
    local b = line:byte(i)
    if b < 128 then
      if (b >= 48 and b <= 57) or (b >= 65 and b <= 90) or (b >= 97 and b <= 122) or b == 95 then
        if not in_ascii then
          words = words + 1
          in_ascii = true
        end
      else
        in_ascii = false
      end
      i = i + 1
    else
      in_ascii = false
      local cp = utf8.codepoint(line, i)
      local ni = utf8.offset(line, 2, i) or (bytes + 1)
      if cp and ((cp >= 0x4E00 and cp <= 0x9FFF) or (cp >= 0x3400 and cp <= 0x4DBF)
        or (cp >= 0x3040 and cp <= 0x30FF) or (cp >= 0xAC00 and cp <= 0xD7AF)) then
        words = words + 1
      end
      i = ni
    end
  end
  return words
end

local function layout_source_line(line, offset, columns, fence, lang)
  local display = M.display(line)
  local spans, length = {}, 0
  local next_fence, next_lang = source_line_spans(display, fence, lang, function(s, role)
    if s == "" then return end
    length = length + #s
    spans[#spans + 1] = { last = length, role = role }
  end)
  local lrows = {}
  if display == "" then
    lrows[1] = { rel_offset = 0, text = "", spans = {} }
  else
    wrap_spans(display, spans, columns, function(start, part, row_spans)
      lrows[#lrows + 1] = { rel_offset = start - 1, text = part, spans = row_spans }
    end)
  end
  return {
    raw = line,
    fence_in = fence,
    lang_in = lang,
    fence_out = next_fence,
    lang_out = next_lang,
    rows = lrows,
    words = M.line_words(line),
  }
end

function M.source_incremental(prev, text, columns)
  local raw_lines = split_lines_raw(text)
  local n = #raw_lines
  local entries = {}
  local reuse = prev and prev.columns == columns and prev.entries
  local prefix = 0
  if reuse then
    local pn = #reuse
    local limit = math.min(n, pn)
    while prefix < limit and reuse[prefix + 1].raw == raw_lines[prefix + 1] do
      prefix = prefix + 1
      entries[prefix] = reuse[prefix]
    end
  end
  local suffix = 0
  if reuse and prefix < n then
    local pn = #reuse
    while suffix < (n - prefix) and suffix < (pn - prefix)
      and reuse[pn - suffix].raw == raw_lines[n - suffix] do
      suffix = suffix + 1
    end
  end
  local suffix_start = n - suffix + 1
  local fence = (prefix > 0) and entries[prefix].fence_out or nil
  local lang = (prefix > 0) and entries[prefix].lang_out or nil
  local prev_offset = reuse and (#reuse - n) or 0

  for i = prefix + 1, n do
    if reuse and i >= suffix_start then
      local old_e = reuse[i + prev_offset]
      if old_e and old_e.fence_in == fence and old_e.lang_in == lang then
        entries[i] = old_e
        fence, lang = old_e.fence_out, old_e.lang_out
      else
        local e = layout_source_line(raw_lines[i], 0, columns, fence, lang)
        entries[i] = e
        fence, lang = e.fence_out, e.lang_out
      end
    else
      local e = layout_source_line(raw_lines[i], 0, columns, fence, lang)
      entries[i] = e
      fence, lang = e.fence_out, e.lang_out
    end
  end

  local rows, offset, words = {}, 0, 0
  for i = 1, n do
    local e = entries[i]
    words = words + e.words
    for _, lr in ipairs(e.rows) do
      rows[#rows + 1] = { offset = offset + lr.rel_offset, text = lr.text, spans = lr.spans }
    end
    offset = offset + #e.raw + 1
  end
  return rows, { columns = columns, entries = entries, words = words, lines = (text == "" and 0 or n) }
end

function M.source(text, columns)
  local rows, offset, fence, lang = {}, 0, nil, nil
  local pos = 1
  while true do
    local nl = text:find("\n", pos, true)
    local line = nl and text:sub(pos, nl - 1) or text:sub(pos)
    local display = M.display(line)
    local spans, length = {}, 0
    fence, lang = source_line_spans(display, fence, lang, function(s, role)
      if s == "" then return end
      length = length + #s
      spans[#spans + 1] = { last = length, role = role }
    end)
    if display == "" then
      rows[#rows + 1] = { offset = offset, text = "", spans = {} }
    else
      wrap_spans(display, spans, columns, function(start, part, row_spans)
        rows[#rows + 1] = { offset = offset + start - 1, text = part, spans = row_spans }
      end)
    end
    offset = offset + #line + 1
    if not nl then break end
    pos = nl + 1
  end
  return rows
end

-- Check whether byte position `pos` (0-based) sits inside a fenced code block or a list item.
function M.line_context(text, pos)
  local line_start = 1
  local scan = pos
  while scan > 0 do
    if text:byte(scan) == 10 then
      line_start = scan + 1
      break
    end
    scan = scan - 1
  end
  local line_end = (text:find("\n", pos + 1, true) or #text + 1) - 1
  local line = text:sub(line_start, line_end)
  local fence = nil
  local scan_pos = 1
  while scan_pos < line_start do
    local nl = text:find("\n", scan_pos, true) or (#text + 1)
    local prev = text:sub(scan_pos, nl - 1)
    local _, mark, info = fence_match(prev)
    if fence then
      if mark and mark:sub(1, #fence) == fence and info:match("^%s*$") then fence = nil end
    elseif mark then
      fence = mark
    end
    scan_pos = nl + 1
  end
  local _, cur_mark, cur_info = fence_match(line)
  local is_fence_delim = cur_mark ~= nil and (not fence or (cur_mark:sub(1, #fence) == fence and cur_info:match("^%s*$")))
  local is_list = false
  if not fence and not is_fence_delim then
    is_list = line:match("^%s*[-*+]%s+") ~= nil or line:match("^%s*%d+[.)]%s+") ~= nil
  end
  return {
    in_fence = fence ~= nil,
    is_fence_delim = is_fence_delim,
    is_list = is_list,
    line_start = line_start - 1,
    line_end = line_end,
    line = line,
  }
end

local function make_rule(columns, ch)
  return string.rep(ch or "─", math.max(1, columns))
end

local function emit_prefixed(rows, columns, first_prefix, cont_prefix, spans_source, opts)
  opts = opts or {}
  local first_w = 0
  for _, p in ipairs(first_prefix) do first_w = first_w + text_width(p.text) end
  local chunks, spans, length = {}, {}, 0
  local function add(s, role)
    if s == "" then return end
    chunks[#chunks + 1] = s
    length = length + #s
    spans[#spans + 1] = { last = length, role = role }
  end
  -- If even one wide glyph cannot fit, wrap the prefix with the body.
  if columns - first_w < 2 then
    for _, p in ipairs(first_prefix) do add(p.text, p.role) end
    first_prefix, cont_prefix, first_w = {}, {}, 0
  end
  local inner_w = columns - first_w
  spans_source(add)
  local full = table.concat(chunks)
  local row_count = 0
  if full == "" then
    local row_spans = {}
    for _, p in ipairs(first_prefix) do append_span(row_spans, p.text, p.role) end
    rows[#rows + 1] = {
      spans = row_spans, fill = opts.fill,
      src_line = opts.src_line, task_line = opts.task_line, task_col = opts.task_col,
    }
    return
  end
  wrap_spans(full, spans, inner_w, function(_, _, body_spans)
    row_count = row_count + 1
    local prefix = row_count == 1 and first_prefix or cont_prefix
    local row_spans = {}
    for _, p in ipairs(prefix) do append_span(row_spans, p.text, p.role) end
    for _, sp in ipairs(body_spans) do append_span(row_spans, sp.text, sp.role) end
    rows[#rows + 1] = {
      spans = finalize_spans(row_spans), fill = opts.fill,
      src_line = opts.src_line,
      task_line = row_count == 1 and opts.task_line or nil,
      task_col = row_count == 1 and opts.task_col or nil,
    }
  end)
end

function M.preview(text, columns)
  columns = math.max(2, columns)
  local rows, fence, lang, line_no = {}, nil, nil, 0
  for raw_line in (text .. "\n"):gmatch("([^\n]*)\n") do
    line_no = line_no + 1
    local line = M.display(raw_line)
    local _, mark, info = fence_match(line)
    if fence then
      if mark and mark:sub(1, #fence) == fence and info:match("^%s*$") then
        rows[#rows + 1] = {
          spans = { { text = "╰" .. make_rule(columns - 1, "─"), role = "code_border" } },
          fill = "code_bg", src_line = line_no,
        }
        fence, lang = nil, nil
      else
        local pref = { { text = "│ ", role = "code_border" } }
        emit_prefixed(rows, columns, pref, pref, function(add)
          tokenize_code(line, lang, "", add)
        end, { fill = "code_bg", src_line = line_no })
      end
    elseif mark then
      fence, lang = mark, fence_language(info)
      local trimmed_info = (info ~= "" and columns > 4) and truncate(info:match("^(.*%S)"), columns - 4) or ""
      local top_spans
      if trimmed_info ~= "" and columns > 4 then
        local label = " " .. trimmed_info .. " "
        local left = "╭─"
        local used = text_width(left) + text_width(label)
        local rem = math.max(0, columns - used)
        top_spans = {
          { text = left, role = "code_border" },
          { text = label, role = "code_lang" },
        }
        if rem > 0 then top_spans[#top_spans + 1] = { text = make_rule(rem, "─"), role = "code_border" } end
      else
        top_spans = { { text = "╭" .. make_rule(columns - 1, "─"), role = "code_border" } }
      end
      rows[#rows + 1] = { spans = top_spans, fill = "code_bg", src_line = line_no }
    elseif is_hrule(line) then
      rows[#rows + 1] = { spans = { { text = make_rule(columns, "─"), role = "rule" } }, src_line = line_no }
    else
      local h_mark, h_text = line:match("^%s*(#+)%s+(.+)$")
      if h_mark and #h_mark <= 6 then
        if #h_mark == 1 then
          emit_prefixed(rows, columns, {}, {}, function(add)
            inline(h_text, "h1", add, false)
          end, { src_line = line_no })
          rows[#rows + 1] = { spans = { { text = make_rule(columns, "─"), role = "rule" } }, src_line = line_no }
        elseif #h_mark == 2 then
          emit_prefixed(rows, columns, {}, {}, function(add)
            inline(h_text, "h2", add, false)
          end, { src_line = line_no })
        else
          local pfx = { { text = h_mark .. " ", role = "dim" } }
          local pad = { { text = string.rep(" ", #h_mark + 1), role = "dim" } }
          emit_prefixed(rows, columns, pfx, pad, function(add)
            inline(h_text, "h3", add, false)
          end, { src_line = line_no })
        end
      elseif line:match("^%s*>") then
        local body = line:gsub("^%s*> ?", "")
        local pfx = { { text = "▎ ", role = "accent" } }
        emit_prefixed(rows, columns, pfx, pfx, function(add)
          inline(body, "quote", add, false)
        end, { src_line = line_no })
      else
        local t_ind, _, _, t_item, t_mark = M.task_prefix(raw_line)
        if t_mark then
          t_ind = line:sub(1, math.min(#t_ind, math.max(0, columns - 4)))
          t_item = line:sub(#line - #t_item + 1)
          local done = t_mark == "x" or t_mark == "X"
          local glyph = done and "☑ " or "☐ "
          local pfx = {
            { text = t_ind, role = "body" },
            { text = glyph, role = done and "task_done_icon" or "accent" },
          }
          local pad = { { text = string.rep(" ", text_width(t_ind) + 2), role = "body" } }
          emit_prefixed(rows, columns, pfx, pad, function(add)
            inline(t_item, done and "task_done_text" or "body", add, false)
          end, { src_line = line_no, task_line = line_no, task_col = text_width(t_ind) + 1 })
        else
          local l_ind, l_bul, l_item = line:match("^(%s*)([-*+])%s+(.+)$")
          if not l_item then l_ind, l_bul, l_item = line:match("^(%s*)(%d+[.)])%s+(.+)$") end
          if l_item then
            local marker = (#l_bul == 1 and "•" or l_bul) .. " "
            l_ind = l_ind:sub(1, math.max(0, columns - text_width(marker) - 2))
            local pfx = { { text = l_ind .. marker, role = "accent" } }
            local pad = { { text = string.rep(" ", text_width(l_ind .. marker)), role = "body" } }
            emit_prefixed(rows, columns, pfx, pad, function(add)
              inline(l_item, "body", add, false)
            end, { src_line = line_no })
          else
            emit_prefixed(rows, columns, {}, {}, function(add)
              inline(line, "body", add, false)
            end, { src_line = line_no })
          end
        end
      end
    end
  end
  if fence then
    rows[#rows + 1] = {
      spans = { { text = "╰" .. make_rule(columns - 1, "─"), role = "code_border" } },
      fill = "code_bg", src_line = line_no,
    }
  end
  return rows
end

local function summary_line(line, fence)
  local _, mark, info = fence_match(line)
  if fence then
    if mark and mark:sub(1, #fence) == fence and info:match("^%s*$") then return nil, nil end
    return line:gsub("^%s*", ""), fence
  elseif mark then
    return nil, mark
  end
  if is_hrule(line) then return nil, nil end
  local _, h_text = line:match("^%s*(#+)%s+(.+)$")
  if h_text then line = h_text end
  line = line:gsub("^%s*>%s?", "")
  local _, _, _, t_item, t_mark = M.task_prefix(line)
  local prefix = ""
  if t_mark then
    prefix = t_mark ~= " " and "☑ " or "☐ "
    line = t_item
  else
    local l_bul, l_item = line:match("^%s*([-*+])%s+(.+)$")
    if not l_item then l_bul, l_item = line:match("^%s*(%d+[.)])%s+(.+)$") end
    if l_item then
      prefix = (#l_bul == 1 and "• " or l_bul .. " ")
      line = l_item
    end
  end
  local out = {}
  inline(line, "body", function(s) out[#out + 1] = s end, false)
  local joined = table.concat(out):gsub("^%s+", ""):gsub("%s+$", "")
  if prefix ~= "" then joined = prefix .. joined end
  return joined ~= "" and joined or nil, nil
end

function M.summary(text)
  local lines, fence = {}, nil
  for raw in text:gmatch("[^\n]+") do
    if raw:find("%S") then
      local sample = raw:sub(1, (utf8.offset(raw, 241) or #raw + 1) - 1)
      local piece
      piece, fence = summary_line(M.display(sample), fence)
      if piece and piece:find("%S") then
        lines[#lines + 1] = piece
        if #lines == 2 then break end
      end
    end
  end
  return lines[1] or "Empty note", lines[2] or ""
end

function M.stats(text)
  if not text or text == "" then return { words = 0, lines = 0 } end
  local lines = 1
  local words = 0
  local in_ascii = false
  local i, bytes = 1, #text
  while i <= bytes do
    local b = text:byte(i)
    if b < 128 then
      if b == 10 then lines = lines + 1 end
      if (b >= 48 and b <= 57) or (b >= 65 and b <= 90) or (b >= 97 and b <= 122) or b == 95 then
        if not in_ascii then
          words = words + 1
          in_ascii = true
        end
      else
        in_ascii = false
      end
      i = i + 1
    else
      in_ascii = false
      local cp = utf8.codepoint(text, i)
      local ni = utf8.offset(text, 2, i) or (bytes + 1)
      if cp and ((cp >= 0x4E00 and cp <= 0x9FFF) or (cp >= 0x3400 and cp <= 0x4DBF)
        or (cp >= 0x3040 and cp <= 0x30FF) or (cp >= 0xAC00 and cp <= 0xD7AF)) then
        words = words + 1
      end
      i = ni
    end
  end
  return { words = words, lines = lines }
end

function M.toggle_task(text, line_no)
  if not text or not line_no or line_no < 1 then return nil end
  local parts, idx, changed = {}, 0, false
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    idx = idx + 1
    if idx == line_no then
      local indent, bullet, gap, rest, mark, spacing = M.task_prefix(line)
      if mark then
        local next_mark = (mark == "x" or mark == "X") and " " or "x"
        line = indent .. bullet .. gap .. "[" .. next_mark .. "]" .. spacing .. rest
        changed = true
      end
    end
    parts[#parts + 1] = line
  end
  if not changed then return nil end
  return table.concat(parts, "\n")
end

return M
