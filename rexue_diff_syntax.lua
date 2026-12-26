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

-- Byte offsets keep a token's role intact across word boundaries and clipping.
local function token_roles(text, lang)
  local roles, i = {}, 1
  while i <= #text do
    local c, pair = text:sub(i, i), text:sub(i, i + 1)
    local role, last = nil, i
    if c == lang.comment or pair == lang.comment then
      role, last = "comment", #text
    elseif lang.comment == "//" and pair == "/*" then
      local _, close = text:find("*/", i + 2, true)
      role, last = "comment", close or #text
    elseif c == "'" and lang == rust and text:match("^'[%a_]", i) and text:sub(i + 2, i + 2) ~= "'" then
      -- Skip the whole Rust lifetime so 'static isn't parsed as a keyword.
      last = text:match("^'[%w_]+()", i) - 1
    elseif c == '"' or c == "'" or (c == "`" and (lang == js or lang == go)) then
      role, last = "string", quote_end(text, i, c)
    elseif c:match("%d") then
      role = "number"
      last = text:match("^0[xX][%x_]+()", i) or text:match("^0[bB][01_]+()", i)
      if not last then
        last = text:match("^[%d_]+()", i)
        last = text:match("^%.[%d_]+()", last) or last
        last = text:match("^[eE][+-]?%d+()", last) or last
      end
      last = last - 1
    elseif c:match("[%a_]") then
      local word = text:match("^[%w_]+", i)
      last = i + #word - 1
      role = lang.words[word]
      if not role then
        if text:match("^%s*%(", last + 1) or (lang == rust and text:sub(last + 1, last + 1) == "!") then
          role = "func"
        elseif word:match("^%u[%u%d_]+$") then
          role = "constant"
        elseif c:match("%u") then
          role = "type"
        end
      end
    else
      last = (text:find("[%w_\"'`/#%-]", i + 1) or (#text + 1)) - 1
    end
    if role then
      for j = i, last do roles[j] = role end
    end
    i = last + 1
  end
  return roles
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

function M.paint(path, text, spans, start_col, max_cols, git_mod, style_fn)
  if not max_cols or max_cols <= 0 then return {}, 0 end
  local metrics = rex and rex.text or {}
  local width = metrics.width
  text = text or ""
  start_col = math.max(0, start_col or 0)
  if text:find("\t", 1, true) then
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
  local roles, offset = nil, 0
  if lang and #sliced > 0 then
    roles = token_roles(text, lang)
    if start_col > 0 or sliced[1].text:byte(1) ~= text:byte(1) then
      -- The suffix accounts for skipped zero-width characters at the left
      -- edge and the space used in place of a clipped wide glyph.
      local tail = git_mod.slice_cols(text, start_col, 2 * #text, width)
      offset = #text - #tail
    end
  end

  local out = {}
  for _, sp in ipairs(sliced) do
    local first, role = 1, roles and roles[offset + 1]
    if roles then
      for j = 2, #sp.text do
        local next_role = roles[offset + j]
        if next_role ~= role then
          out[#out + 1] = style_fn(role or "plain", sp.hl)(sp.text:sub(first, j - 1))
          first, role = j, next_role
        end
      end
    end
    out[#out + 1] = style_fn(role or "plain", sp.hl)(sp.text:sub(first))
    offset = offset + #sp.text
  end
  return out, used
end

return M
