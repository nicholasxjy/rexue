-- Line-local syntax colors layered over the diff engine's word highlights.
local M = {}
local MAX_BYTES = 1024
local languages = {}

local function language(extensions, comment, keywords, types, constants)
  local lang = { comment = comment, words = {} }
  for role, list in pairs({ keyword = keywords, type = types, constant = constants }) do
    for word in list:gmatch("%S+") do lang.words[word] = role end
  end
  for ext in extensions:gmatch("%S+") do languages[ext] = lang end
  return lang
end

local rust = language("rs", "//",
  "as async await break const continue crate dyn else enum extern fn for if impl in let loop match mod move mut pub ref return self static struct super trait type unsafe use where while",
  "bool char f32 f64 i8 i16 i32 i64 i128 isize str u8 u16 u32 u64 u128 usize Self", "true false None")
language("lua", "--",
  "and break do else elseif end for function if in local not or repeat return then until while",
  "", "true false nil")
language("py pyi pyw", "#",
  "and as assert async await break case class continue def del elif else except finally for from global if import in is lambda match nonlocal not or pass raise return try while with yield",
  "bool bytes dict float int list set str tuple", "True False None")
local js = language("js jsx mjs cjs ts tsx mts cts", "//",
  "as async await break case catch class const continue default delete do else enum export extends finally for from function if implements import in instanceof interface let new of private protected public readonly return static super switch this throw try type typeof var while yield",
  "any bigint boolean never number object string symbol unknown void", "true false null undefined NaN Infinity")
local go = language("go", "//",
  "break case chan const continue default defer else fallthrough for func go goto if import interface map package range return select struct switch type var",
  "any bool byte error float32 float64 int int8 int16 int32 int64 rune string uint uint8 uint16 uint32 uint64 uintptr", "true false nil iota")
language("c h cc hh cpp hpp cxx hxx cs java m mm", "//",
  "abstract auto break case catch class const constexpr continue default delete do else enum explicit extern final for foreach goto if import inline interface namespace new override package private protected public return sizeof static struct switch template this throw try typedef typename union using var virtual volatile while",
  "bool boolean byte char double float int long short signed size_t string unsigned void", "true false null nil nullptr NULL")
language("json jsonl", nil, "", "", "true false null")

local function quote_end(text, i, quote)
  local pattern = "[\\" .. quote .. "]"
  while i < #text do
    i = text:find(pattern, i + 1)
    if not i then break end
    if text:sub(i, i) == quote then return i end
    i = i + 1 -- escaped byte
  end
  return #text
end

-- Two-generation compact run-length token cache: avoids full-wipe cliff on scroll.
-- Maps lang -> { [text] = runs } where each run is { start_byte, end_byte, role }.
local TOKEN_CACHE_MAX = 512
local token_cache = {}
local token_cache_prev = {}
local token_cache_count = 0

function M.clear_cache()
  token_cache = {}
  token_cache_prev = {}
  token_cache_count = 0
end

local function is_digit_b(b) return b >= 48 and b <= 57 end
local function is_upper_b(b) return b >= 65 and b <= 90 end
local function is_lower_b(b) return b >= 97 and b <= 122 end
local function is_alpha_b(b) return is_upper_b(b) or is_lower_b(b) end
local function is_alnum_u_b(b) return is_alpha_b(b) or is_digit_b(b) or b == 95 end
local function is_hex_u_b(b) return is_digit_b(b) or (b >= 65 and b <= 70) or (b >= 97 and b <= 102) or b == 95 end

-- Byte offsets keep a token's role intact across word boundaries and clipping.
local function token_runs(text, lang)
  local by_lang = token_cache[lang]
  if by_lang then
    local hit = by_lang[text]
    if hit then return hit end
  end
  local prev_by_lang = token_cache_prev[lang]
  if prev_by_lang then
    local hit = prev_by_lang[text]
    if hit then
      if not by_lang then by_lang = {}; token_cache[lang] = by_lang end
      by_lang[text] = hit
      token_cache_count = token_cache_count + 1
      return hit
    end
  end
  if not by_lang then
    by_lang = {}
    token_cache[lang] = by_lang
  end

  local runs, n = {}, 0
  local i = 1
  local len = #text
  local lc = lang.comment
  local lc1 = lc and lc:byte(1) or -1
  local lc2 = (lc and #lc == 2) and lc:byte(2) or -1
  local is_slash_comment = (lc == "//")
  local is_rust = (lang == rust)
  local has_backtick = (lang == js or lang == go)
  while i <= len do
    local b = text:byte(i)
    local b2 = text:byte(i + 1) or -1
    local role, last = nil, i
    if (lc2 == -1 and b == lc1) or (lc2 ~= -1 and b == lc1 and b2 == lc2) then
      role, last = "comment", len
    elseif is_slash_comment and b == 47 and b2 == 42 then -- /*
      local _, close = text:find("*/", i + 2, true)
      role, last = "comment", close or len
    elseif b == 39 and is_rust and (is_alpha_b(b2) or b2 == 95) and (text:byte(i + 2) or -1) ~= 39 then
      -- Skip the whole Rust lifetime so 'static isn't parsed as a keyword.
      local j = i + 2
      while j <= len and is_alnum_u_b(text:byte(j)) do j = j + 1 end
      last = j - 1
    elseif b == 34 or b == 39 or (b == 96 and has_backtick) then -- " ' `
      role, last = "string", quote_end(text, i, string.char(b))
    elseif is_digit_b(b) then
      role = "number"
      local j = i
      if b == 48 and (b2 == 120 or b2 == 88) then -- 0x / 0X
        j = i + 2
        while j <= len and is_hex_u_b(text:byte(j)) do j = j + 1 end
      elseif b == 48 and (b2 == 98 or b2 == 66) then -- 0b / 0B
        j = i + 2
        while j <= len do
          local jb = text:byte(j)
          if jb == 48 or jb == 49 or jb == 95 then j = j + 1 else break end
        end
      else
        while j <= len do
          local jb = text:byte(j)
          if is_digit_b(jb) or jb == 95 then j = j + 1 else break end
        end
        if j <= len and text:byte(j) == 46 and is_digit_b(text:byte(j + 1) or -1) then
          j = j + 2
          while j <= len do
            local jb = text:byte(j)
            if is_digit_b(jb) or jb == 95 then j = j + 1 else break end
          end
        end
        local eb = text:byte(j) or -1
        if eb == 101 or eb == 69 then
          local s = j + 1
          local sb = text:byte(s) or -1
          if sb == 43 or sb == 45 then s = s + 1 end
          if is_digit_b(text:byte(s) or -1) then
            j = s + 1
            while j <= len and is_digit_b(text:byte(j)) do j = j + 1 end
          end
        end
      end
      last = j - 1
    elseif is_alpha_b(b) or b == 95 then
      local j = i + 1
      while j <= len and is_alnum_u_b(text:byte(j)) do j = j + 1 end
      last = j - 1
      local word = text:sub(i, last)
      role = lang.words[word]
      if not role then
        local k = last + 1
        while k <= len do
          local kb = text:byte(k)
          if kb == 32 or kb == 9 then k = k + 1 else break end
        end
        local next_b = text:byte(k) or -1
        if next_b == 40 or (is_rust and (text:byte(last + 1) or -1) == 33) then
          role = "func"
        elseif is_upper_b(b) then
          local all_upper = (#word >= 2)
          if all_upper then
            for wi = 2, #word do
              local wb = word:byte(wi)
              if not (is_upper_b(wb) or is_digit_b(wb) or wb == 95) then
                all_upper = false
                break
              end
            end
          end
          role = all_upper and "constant" or "type"
        end
      end
    else
      last = (text:find("[%w_\"'`/#%-]", i + 1) or (len + 1)) - 1
    end
    if role then
      -- Merge adjacent runs with the same role
      local prev = runs[n]
      if prev and prev[3] == role and prev[2] + 1 == i then
        prev[2] = last
      else
        n = n + 1
        runs[n] = { i, last, role }
      end
    end
    i = last + 1
  end

  if token_cache_count >= TOKEN_CACHE_MAX then
    token_cache_prev = token_cache
    token_cache = { [lang] = { [text] = runs } }
    token_cache_count = 1
  else
    by_lang[text] = runs
    token_cache_count = token_cache_count + 1
  end
  return runs
end

-- Single-pass byte offset finder matching slice_cols left-edge semantics exactly.
local function utf8_next_byte(s, i, len)
  local b1 = s:byte(i)
  if not b1 then return len + 1, 0 end
  if b1 < 0x80 then
    return i + 1, (b1 < 0x20 or b1 == 0x7F) and 0 or 1
  elseif b1 >= 0xC2 and b1 <= 0xDF and i + 1 <= len then
    return i + 2, -1
  elseif b1 >= 0xE0 and b1 <= 0xEF and i + 2 <= len then
    return i + 3, -1
  elseif b1 >= 0xF0 and b1 <= 0xF4 and i + 3 <= len then
    return i + 4, -1
  end
  return i + 1, -1
end

local function skipped_byte_offset(text, start_col, width_fn, git_mod)
  if start_col <= 0 then
    -- Handle leading zero-width/control bytes stripped by slice_spans at start_col == 0.
    local i, len = 1, #text
    while i <= len do
      local ni, w = utf8_next_byte(text, i, len)
      if w == -1 then
        local ch = text:sub(i, ni - 1)
        w = width_fn and width_fn(ch) or git_mod.display_width(ch)
      end
      if w > 0 then return i - 1 end
      i = ni
    end
    return len
  end
  local col = 0
  local i = 1
  local len = #text
  while i <= len do
    local ni, w = utf8_next_byte(text, i, len)
    if w == -1 then
      local ch = text:sub(i, ni - 1)
      w = width_fn and width_fn(ch) or git_mod.display_width(ch)
    end
    local next_col = col + w
    if w == 0 then
      if col > start_col then return i - 1 end
    elseif next_col <= start_col then
      -- completely skipped
    elseif col < start_col and next_col > start_col then
      -- wide glyph straddles left edge: slice_cols emits (next_col - start_col) space bytes
      -- before continuing at byte ni, so align offset accordingly.
      return (ni - 1) - (next_col - start_col)
    else
      return i - 1
    end
    col = next_col
    i = ni
  end
  return len
end

-- Git normally passes already-expanded spans. For raw spans carry the tab
-- stop across word boundaries without changing the caller's data.
local function expand_spans(spans, git_mod, width)
  local expanded, col = {}, 0
  for i, sp in ipairs(spans) do
    local pad = col % git_mod.constants.TABSTOP
    local text = git_mod.expand_tabs(string.rep(" ", pad) .. sp.text, nil, width):sub(pad + 1)
    expanded[i] = { text = text, hl = sp.hl }
    col = col + git_mod.display_width(text, width)
  end
  return expanded
end

function M.paint(path, text, spans, start_col, max_cols, git_mod, style_fn, preexpanded)
  if not max_cols or max_cols <= 0 then return {}, 0 end
  local metrics = rex and rex.text or {}
  local width = metrics.width
  text = text or ""
  start_col = math.max(0, start_col or 0)
  if not preexpanded and text:find("\t", 1, true) then
    text = git_mod.expand_tabs(text, nil, width)
    if spans then spans = expand_spans(spans, git_mod, width) end
  end

  local sliced, used
  if spans and #spans > 0 then
    sliced, used = git_mod.slice_spans(spans, start_col, max_cols, width)
  else
    local visible
    visible, used = git_mod.slice_cols(text, start_col, max_cols, width, metrics.truncate)
    if visible == "" then return {}, 0 end
    sliced = { { text = visible, hl = false } }
  end

  local ext = #text <= MAX_BYTES and path and path:match("%.(%w+)$")
  local lang = ext and languages[ext:lower()]
  local runs, offset, run_idx = nil, 0, 1
  if lang and #sliced > 0 then
    runs = token_runs(text, lang)
    if #runs > 0 then
      if start_col > 0 or sliced[1].text:byte(1) ~= text:byte(1) then
        offset = skipped_byte_offset(text, start_col, width, git_mod)
      else
        offset = 0
      end
      -- Advance run_idx to first run ending after offset
      while run_idx <= #runs and runs[run_idx][2] <= offset do
        run_idx = run_idx + 1
      end
    end
  end

  local out, out_n = {}, 0
  local total_runs = runs and #runs or 0
  for _, sp in ipairs(sliced) do
    local s = sp.text
    local slen = #s
    if total_runs == 0 or run_idx > total_runs then
      out_n = out_n + 1
      out[out_n] = style_fn("plain", sp.hl)(s)
    else
      local sp_start = offset + 1
      local sp_end = offset + slen
      local pos = 1
      while run_idx <= total_runs do
        local r = runs[run_idx]
        local rs, re, role = r[1], r[2], r[3]
        if rs > sp_end then break end
        if re >= sp_start then
          local ov_s = rs > sp_start and (rs - offset) or 1
          local ov_e = re < sp_end and (re - offset) or slen
          if ov_s > pos then
            out_n = out_n + 1
            out[out_n] = style_fn("plain", sp.hl)(s:sub(pos, ov_s - 1))
          end
          out_n = out_n + 1
          out[out_n] = style_fn(role, sp.hl)(s:sub(ov_s, ov_e))
          pos = ov_e + 1
          if re >= sp_end then break end
        end
        run_idx = run_idx + 1
      end
      if pos <= slen then
        out_n = out_n + 1
        out[out_n] = style_fn("plain", sp.hl)(s:sub(pos))
      end
    end
    offset = offset + slen
  end
  return out, used
end

return M
