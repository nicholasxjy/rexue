-- Pure-Lua control-sequence sanitizer, per-CLI region-aware TUI stream adapters,
-- fail-closed hybrid JSONL enrichment, Unified Typed Stream Block IR & Digest engine,
-- and single-line smart path truncator for Rexue Agents.
local M = {}

M.MAX_MILESTONES = 6
M.MAX_BLOCKS = 24
M.MAX_STEPS = 8
M.MAX_SUMMARIES = 1
M.MAX_EDGE_KEYS = 64
M.DWELL_SEC = 1.0
M.L3_DOWNGRADE_FRAMES = 3
M.QUIET_SEC = 15
M.STALL_FROZEN_SEC = 30
M.STALL_SPINNER_SEC = 60
M.STALL_SUBPROC_SEC = 90
M.SILENT_BUCKET_SEC = 15
M.JSONL_MAX_BYTES = 65536

local ESC = string.char(27)
local BEL = string.char(7)

local DEFAULT_CFG = {
  grouping_mode = "global_fold", -- "global_fold" | "consec_fold" | "flat" (for milestones)
  merge_consec_reads = true,     -- Choice 3A: merge consecutive Read/Search blocks in digest.blocks
  milestone_cap = M.MAX_MILESTONES,
  block_cap = M.MAX_BLOCKS,
  max_summaries = M.MAX_SUMMARIES,
  dwell_sec = M.DWELL_SEC,
  l3_downgrade_frames = M.L3_DOWNGRADE_FRAMES,
  quiet_sec = M.QUIET_SEC,
  stall_frozen_sec = M.STALL_FROZEN_SEC,
  stall_spinner_sec = M.STALL_SPINNER_SEC,
  stall_subproc_sec = M.STALL_SUBPROC_SEC,
  silent_bucket_sec = M.SILENT_BUCKET_SEC,
  clear_on_new_turn = true,
}

local function merge_cfg(overrides)
  local c = {}
  for k, v in pairs(DEFAULT_CFG) do c[k] = v end
  if type(overrides) == "table" then
    for k, v in pairs(overrides) do c[k] = v end
  end
  return c
end

local SPINNER_PREFIXES = {
  "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏",
  "⣾", "⣽", "⣻", "⢿", "⡿", "⣟", "⣯", "⣷",
  "◴", "◷", "◶", "◵", "◐", "◓", "◑", "◒",
}
-- O(1) hash lookup for 3-byte UTF-8 spinner prefixes.
local SPINNER_SET = {}
for i = 1, #SPINNER_PREFIXES do SPINNER_SET[SPINNER_PREFIXES[i]] = true end

local BULLET_PREFIXES = {
  "⏺", "▸", "▾", "→", "┃", "•", "└", "⎿", "│", "·",
  "✓", "✗", "✕", "●", "✦",
}

-- Box-drawing / block-art UTF-8 literals (never place multi-byte UTF-8 inside Lua [...]).
local ART_LITERALS = {
  "─", "━", "│", "┃", "┌", "┐", "└", "┘", "├", "┤", "┬", "┴", "┼",
  "╭", "╮", "╰", "╯", "═", "║", "╔", "╗", "╚", "╝", "╠", "╣", "╦", "╩", "╬",
  "▀", "▁", "▂", "▃", "▄", "▅", "▆", "▇", "█", "▉", "▊", "▋", "▌", "▍", "▎", "▏",
  "▐", "░", "▒", "▓", "╹", "╻", "╺", "╸", "╾", "╿",
}

local RULE_DASH4 = string.rep("─", 4)
local RULE_DASH2 = string.rep("─", 2)
local RULE_HEAVY4 = string.rep("━", 4)
local RULE_HEAVY2 = string.rep("━", 2)
local RULE_DBL4 = string.rep("═", 4)
local RULE_DBL2 = string.rep("═", 2)

local CHROME_HINTS = {
  "esc cancel", "esc stop", "esc back", "esc to interrupt",
  "ctrl+c", "ctrl+d", "ctrl+p", "shift+tab", "tab to queue",
  "tab agent", "shift+enter", "? for shortcuts", "alt+m model",
  "enter continue", "context left", "bypass permissions",
}

local OPENCODE_VERBS = {
  "grep", "read", "edit", "write", "bash", "run", "glob", "search", "test", "patch",
}

local STEP_VERBS = {
  "^reading ", "^editing ", "^edited ", "^writing ", "^wrote ", "^updated ",
  "^creating ", "^created ", "^running ", "^ran ", "^inspecting ", "^searching ",
  "^bash%(", "^search%(", "^read%(", "^edit%(", "^write%(", "^grep%(", "^glob%(",
  "^read ", "^edit ", "^grep ", "^bash ", "^%$ ",
  "^skill ", "^write ", "^find ", "^ls ", "^patch ", "^patched ", "^subagent ",
}

local GENERIC_L1_MSGS = {
  running = true,
  working = true,
  finished = true,
  done = true,
  waiting = true,
  failed = true,
}

local VALID_STATES = {
  idle = true,
  working = true,
  done = true,
  blocked = true,
  error = true,
}

local VALID_KINDS = {
  permission = true,
  question = true,
  auth = true,
}

local BUILD_TEST_SUBPROCS = {
  cargo = true, rustc = true, pytest = true, python = true, python3 = true,
  npm = true, pnpm = true, yarn = true, bun = true, node = true, jest = true,
  vitest = true, go = true, make = true, cmake = true, ninja = true,
  gradle = true, mvn = true, bazel = true, xcodebuild = true, swift = true,
  docker = true, git = true, rg = true, fd = true,
}

local PRIORITY = {
  read = 1,
  command = 2,
  edit = 3,
  summary = 3,
  notify = 3,
  result = 4,
  error = 4,
}

local PHASE_RANK = {
  unknown = 0,
  idle = 0,
  thinking = 1,
  reading = 1,
  searching = 1,
  running = 2,
  editing = 3,
  testing = 3,
  waiting = 4,
  error = 4,
  done = 4,
}

local function text_width(s)
  if type(rex) == "table" and type(rex.text) == "table" and type(rex.text.width) == "function" then
    return rex.text.width(s)
  end
  return #s
end

-- UTF-8 codepoint-boundary-safe prefix slice (never splits multi-byte CJK/emoji).
local function utf8_safe_prefix(s, max_bytes)
  if type(s) ~= "string" or max_bytes <= 0 then return "" end
  if #s <= max_bytes then return s end
  local cut = max_bytes
  while cut > 0 do
    local b = s:byte(cut)
    if b >= 0x80 and b <= 0xBF then
      cut = cut - 1
    else
      break
    end
  end
  if cut == 0 then return "" end
  local lead = s:byte(cut)
  local seq_len
  if lead < 0x80 then
    seq_len = 1
  elseif lead >= 0xC2 and lead <= 0xDF then
    seq_len = 2
  elseif lead >= 0xE0 and lead <= 0xEF then
    seq_len = 3
  elseif lead >= 0xF0 and lead <= 0xF4 then
    seq_len = 4
  else
    return s:sub(1, cut - 1)
  end
  if cut + seq_len - 1 <= max_bytes then
    return s:sub(1, cut + seq_len - 1)
  end
  return s:sub(1, cut - 1)
end

local function utf8_cap_bytes(s, max_bytes, suffix)
  if type(s) ~= "string" then return "" end
  if #s <= max_bytes then return s end
  suffix = suffix or ""
  local keep = math.max(0, max_bytes - #suffix)
  return utf8_safe_prefix(s, keep) .. suffix
end

local function text_truncate(s, max_w, suffix)
  if type(rex) == "table" and type(rex.text) == "table" and type(rex.text.truncate) == "function" then
    return rex.text.truncate(s, max_w, suffix or "…")
  end
  if #s <= max_w then return s end
  if max_w <= 1 then return "…" end
  return utf8_safe_prefix(s, max_w - 1) .. "…"
end

local function trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function one_line(s)
  if type(s) ~= "string" then return "" end
  local cleaned = s:gsub("[\r\n\t]+", " "):gsub("%s+", " ")
  return trim(cleaned)
end

local function basename(path)
  if type(path) ~= "string" or path == "" then return "" end
  local stripped = path:gsub("/+$", "")
  if stripped == "" then return "/" end
  return stripped:match("([^/]+)$") or stripped
end

local function norm_path(path)
  if type(path) ~= "string" then return "" end
  local p = path:gsub("/+$", "")
  return p == "" and "/" or p
end

-- Exact UTF-8 literal prefix stripper so multi-byte bytes are never split/corrupted.
local function strip_utf8_prefixes(s, list, repeat_strip)
  local out = s
  repeat
    local matched = false
    for i = 1, #list do
      local p = list[i]
      if out:sub(1, #p) == p then
        out = out:sub(#p + 1):gsub("^%s+", "")
        matched = true
        break
      end
    end
  until not repeat_strip or not matched
  return out
end

local function starts_with_any(s, list)
  for i = 1, #list do
    local p = list[i]
    if s:sub(1, #p) == p then return true end
  end
  return false
end

local function has_spinner_prefix(s)
  if type(s) ~= "string" or #s < 3 then return false end
  return SPINNER_SET[s:sub(1, 3)] == true
end

local function strip_spinner_prefixes(s)
  local out = s or ""
  while #out >= 3 and SPINNER_SET[out:sub(1, 3)] do
    out = out:sub(4):gsub("^%s+", "")
  end
  return out
end

local function strip_controls_keep_indent(s)
  if type(s) ~= "string" then return "" end
  if s:find(ESC, 1, true) then
    -- OSC: ESC ] ... BEL or ESC \
    s = s:gsub(ESC .. "%][^" .. BEL .. ESC .. "]*" .. BEL, "")
    s = s:gsub(ESC .. "%].-" .. ESC .. "\\", "")
    -- APC / DCS / PM / SOS: ESC _ / P / ^ / X ... ESC \ or BEL
    s = s:gsub(ESC .. "[_P^X].-" .. ESC .. "\\", "")
    s = s:gsub(ESC .. "[_P^X][^" .. BEL .. "]*" .. BEL, "")
    -- CSI: ESC [ ... final byte
    s = s:gsub(ESC .. "%[[0-?]*[ -/]*[@-~]", "")
    -- Remaining 2-byte escapes
    s = s:gsub(ESC .. "[@-Z\\-_]", "")
  end
  if s:find("[%c]") then
    s = s:gsub("[%c]", " ")
  end
  return (s:gsub("%s+$", ""))
end

function M.strip_controls(s)
  if type(s) ~= "string" then return "" end
  local out = strip_controls_keep_indent(s)
  out = out:gsub("%s+", " ")
  return trim(out)
end

function M.strip_spinner_and_timer(s)
  local out = strip_spinner_prefixes(s or "")
  out = out:gsub("%s*%(%s*%d+%.?%d*%s*[smh][^%)]*%)$", "")
  local low = out:lower()
  if not low:match("%s+in%s+%d+%.?%d*[smh]$")
    and not low:match("%s+for%s+%d+%.?%d*[smh]$")
    and not low:match("%s+took%s+%d+%.?%d*[smh]$")
    and not low:match("%s+after%s+%d+%.?%d*[smh]$") then
    out = out:gsub("%s+%d+%.?%d*[smh]$", "")
  end
  return (out:gsub("%s+$", ""))
end

local function split_lines(text)
  local out = {}
  for line in (text .. "\n"):gmatch("([^\r\n]*)\r?\n") do
    out[#out + 1] = line
  end
  return out
end

local function is_border_or_art_line(s)
  if s == "" then return true end
  if (s:sub(1, #RULE_DASH4) == RULE_DASH4 and s:sub(-#RULE_DASH2) == RULE_DASH2)
    or (s:sub(1, #RULE_HEAVY4) == RULE_HEAVY4 and s:sub(-#RULE_HEAVY2) == RULE_HEAVY2)
    or (s:sub(1, #RULE_DBL4) == RULE_DBL4 and s:sub(-#RULE_DBL2) == RULE_DBL2) then
    return true
  end
  -- O(1) fast-path: any ASCII alphanumeric or CJK syllable cannot be pure box art.
  if s:find("[%w]") or s:find("[\228-\233][\128-\191][\128-\191]") then
    return false
  end
  local rem = s
  for i = 1, #ART_LITERALS do
    if rem:find(ART_LITERALS[i], 1, true) then
      rem = rem:gsub(ART_LITERALS[i], "")
    end
  end
  rem = rem:gsub("[%-%=_~*·•|%s]+", "")
  return rem == ""
end

local function is_rule_line(s)
  local t = trim(s)
  if t == "" then return false end
  if t:sub(1, #RULE_DASH4) == RULE_DASH4
    or t:sub(1, #RULE_HEAVY4) == RULE_HEAVY4
    or t:sub(1, #RULE_DBL4) == RULE_DBL4 then
    return true
  end
  return is_border_or_art_line(t)
end

local function is_pure_spinner_line(s)
  local low = M.strip_spinner_and_timer(trim(s or "")):lower()
  low = low:gsub("%.+$", "")
  if low:sub(-#"…") == "…" then
    low = low:sub(1, -#("…") - 1)
  end
  low = trim(low)
  return low == "thinking" or low == "working" or low == "running"
    or low == "searching" or low == "generating" or low == "streaming"
    or low == "loading" or low == ""
end

local function is_generic_chrome(s)
  if has_spinner_prefix(s) then return false end
  local low = s:lower()
  if s == ">" or s == "❯" or s == "›" or s == "$" or s == "┃"
    or s == "│" or s:match("^>%s*$") or s:match("^❯%s*$") then
    return true
  end
  if low:find("type a message", 1, true)
    or low:find("ask codex to do", 1, true)
    or low:find("ask anything", 1, true) then
    return true
  end
  local banner = strip_utf8_prefixes(s, { "✓", "·", "•" }, true):lower():gsub("%s+$", "")
  if banner == "new session started" or banner == "new session started." then
    return true
  end
  for i = 1, #CHROME_HINTS do
    if low:find(CHROME_HINTS[i], 1, true) then
      if not low:find("allow", 1, true) and not low:find("trust", 1, true) and not low:find("[y/n]", 1, true) then
        return true
      end
    end
  end
  if (low:find("in:", 1, true) and low:find("out:", 1, true))
    or (low:find("context ", 1, true) and low:find("/200k", 1, true))
    or (low:find("mcp ", 1, true) and low:find("servers", 1, true))
    or (low:find("model:", 1, true) and low:find("cwd:", 1, true)) then
    return true
  end
  if (s:find("⊙", 1, true) and low:find("/mcps", 1, true))
    or low:match("grok%-%d+%.%d+")
    or low:match("^grok build%s+%d+")
    or (low:find("build auto", 1, true) and s:find("·", 1, true))
    or ((low:find("· xhigh", 1, true) or low:find("· high", 1, true) or low:find("· medium", 1, true) or low:find("· low", 1, true))
        and s:find("·", 1, true))
    or (s:find("✓", 1, true) and low:find("server", 1, true) and s:find("○", 1, true) and low:find("ui", 1, true))
    or ((s:find("󰉋", 1, true) or s:find("", 1, true)) and s:find("|", 1, true))
    or s:find("● Swarm(", 1, true)
    or s:find("● Agent(", 1, true) then
    return true
  end
  if s:sub(1, #"│") == "│" and s:sub(-#"│") == "│"
    and (low:find("~/", 1, true) or low:find("claude code", 1, true) or low:find("model:", 1, true)) then
    return true
  end
  return false
end

local function is_diff_or_build_noise(s)
  if s:match("^diff %-%-git ") or s:match("^@@ ") or s:match("^index [0-9a-f]+%.%.") then
    return true
  end
  if s:match("^%+%s+") or s:match("^%+[%w_]+") or s:match("^%-[%s%w_]*local ") or s:match("^%-[%s%w_]*const ") then
    return true
  end
  if s:match("^Compiling %S+ v%d+") or s:match("^Downloading ") then
    return true
  end
  return false
end

local function has_word_cue(low, words)
  for i = 1, #words do
    if low:find(words[i], 1, true) then return true end
  end
  return false
end

local function is_explicit_permission_phrase(low)
  return low:find("permission required", 1, true)
    or low:find("allow this", 1, true)
    or low:find("allow once", 1, true)
    or low:find("allow always", 1, true)
    or low:find("trust this folder", 1, true)
    or low:find("do you trust", 1, true)
    or low:find("do you want to allow", 1, true)
    or low:find("do you want to proceed", 1, true)
    or low:find("do you want to run", 1, true)
    or low:find("do you want to continue", 1, true)
    or low:find("approve?", 1, true)
    or low:find("needs permission", 1, true)
    or low:find("waiting for approval", 1, true)
end

local function is_auth_phrase(low)
  return low:find("authentication failed", 1, true)
    or low:find("unauthorized", 1, true)
    or low:find("sign in required", 1, true)
    or low:find("login required", 1, true)
    or low:find("api key missing", 1, true)
    or low:find("invalid api key", 1, true)
end

local function has_nonzero_failed(low)
  return low
    :gsub("%f[%d]0%s+failed%f[%W]", "")
    :gsub("failed%s*[:=]%s*0%f[%W]", "")
    :find("failed", 1, true) ~= nil
end

local function is_permission_prompt(low)
  return is_explicit_permission_phrase(low)
    or low:find("[y/n]", 1, true)
    or low:find("(y/n)", 1, true)
end

local function is_option_line(s)
  local t = strip_utf8_prefixes(trim(s), { "❯", "›", ">", "▸", "•" }, true)
  return t:match("^%d+[%.%)]%s+%S") ~= nil
    or t:match("^%[[yYnNaA]%]%s+%S") ~= nil
    or t:match("^%(%w%)%s+%S") ~= nil
end

local function has_permission_options(lines, i, last)
  for j = i + 1, math.min(i + 8, last) do
    local line = trim(lines[j])
    if line ~= "" then
      if not is_option_line(line) then return false end
      if is_explicit_permission_phrase(line:lower()) then return true end
    end
  end
  return false
end

local function is_prompt_input_echo(s, low)
  local has_prefix = (s:sub(1, 1) == ">" and not s:match("^>[=>]"))
    or starts_with_any(s, { "❯", "›", "▎" })
  if not has_prefix then return false end
  return not is_explicit_permission_phrase(low)
end

local function is_error_text(s)
  local low = s:lower()
  return low:find("error[", 1, true)
    or low:match("^error:") or low:match("^fatal:") or low:match("^panic:")
    or low:find("fail:", 1, true) or has_nonzero_failed(low)
    or low:find("assertionerror", 1, true) or low:find("traceback", 1, true)
    or is_auth_phrase(low)
end

local function is_result_text(s)
  local low = s:lower()
  if is_error_text(s) then return false end
  return low:find("passed", 1, true) ~= nil
    or low:match("all %d+ tests ok") ~= nil
    or low:find("test result:", 1, true) ~= nil
    or low:match("^done!") ~= nil
end

local function step_key(s)
  local clean = strip_utf8_prefixes(M.strip_spinner_and_timer(s), BULLET_PREFIXES, true)
  return clean:lower():gsub("%s+", " "):gsub("^[^%w\128-\255]+", ""):gsub("%s+$", "")
end

local function id_slug(s)
  return utf8_safe_prefix(step_key(s or ""), 40)
end

M.is_pure_spinner = is_pure_spinner_line
M.step_key = step_key
M.has_spinner_prefix = has_spinner_prefix
M.is_prompt_input_echo = function(s)
  local cleaned = M.strip_controls(s)
  if cleaned == "" then return false end
  return is_prompt_input_echo(cleaned, cleaned:lower())
end

function M.format_l1_message(title, msg)
  local t = one_line(title)
  local m = one_line(msg)
  if m == "" then return t, t ~= "" end
  local ml = m:lower()
  if t ~= "" and GENERIC_L1_MSGS[ml] and ml ~= t:lower() then
    return t .. ": " .. m, false
  end
  return m, false
end

function M.format_coarse_duration(sec)
  sec = math.max(0, math.floor(sec or 0))
  if sec < 60 then
    local q = math.floor(sec / M.SILENT_BUCKET_SEC) * M.SILENT_BUCKET_SEC
    if q < M.SILENT_BUCKET_SEC then q = M.SILENT_BUCKET_SEC end
    return tostring(q) .. "s+"
  elseif sec < 3600 then
    return tostring(math.floor(sec / 60)) .. "m+"
  else
    return tostring(math.floor(sec / 3600)) .. "h+"
  end
end

-- Centralized conservative L3 screen-tail classification (when L1 records are absent).
function M.classify_l3_viewport(raw_text)
  if type(raw_text) ~= "string" or raw_text == "" then
    return { state = "unknown", msg = "", source = "L3" }
  end
  local lines = {}
  for _, line in ipairs(split_lines(raw_text)) do
    local cleaned = M.strip_controls(line)
    if cleaned ~= "" then lines[#lines + 1] = cleaned end
  end
  local start_i = math.max(1, #lines - 14)
  local permission_options = false
  for i = #lines, start_i, -1 do
    local line = lines[i]
    local low = line:lower()
    if is_option_line(line) then
      if is_explicit_permission_phrase(low) then permission_options = true end
    elseif not is_prompt_input_echo(line, low) then
      if is_explicit_permission_phrase(low) or (permission_options and line:match("%?$")) then
        return { state = "blocked", kind = "permission", msg = line, source = "L3" }
      end
      if low:find("[y/n]", 1, true) or low:find("(y/n)", 1, true) then
        return { state = "blocked", kind = "question", msg = line, source = "L3" }
      end
      if is_auth_phrase(low) then
        return { state = "error", kind = "auth", msg = line, source = "L3" }
      end
      if low:find("rate limit", 1, true)
        or low:find("error[", 1, true)
        or low:match("^error:")
        or low:match("^fatal:")
        or low:match("^panic:")
        or low:find("test result: failed", 1, true) then
        return { state = "error", msg = line, source = "L3" }
      end
      if low:find("thinking...", 1, true)
        or low:find("working...", 1, true)
        or low:find("running...", 1, true)
        or low:find("generating...", 1, true)
        or low:find("streaming...", 1, true)
        or has_spinner_prefix(line) then
        return { state = "working", msg = line, source = "L3" }
      end
    end
  end
  if permission_options then
    return { state = "blocked", kind = "permission", msg = "Waiting for user input", source = "L3" }
  end
  return { state = "unknown", msg = "", source = "L3" }
end

-- ============================================================================
-- PER-CLI REGION SLICERS & TYPED STREAM BLOCK PARSERS (Source B)
-- ============================================================================

local function normalize_tool(raw_body)
  local body = trim(M.strip_spinner_and_timer(raw_body or ""))
  local low = body:lower()
  -- ToolName(target) syntax (Claude, OpenCode)
  local fn, arg = body:match("^([%a_]+)%((.-)%)%s*$")
  if fn then
    local fl = fn:lower()
    if fl == "bash" or fl == "shell" or fl == "run" or fl == "run_command" then return "Bash", trim(arg) end
    if fl == "read" or fl == "read_file" or fl == "view_file" then return "Read", trim(arg) end
    if fl == "edit" or fl == "patch" or fl == "edit_file" or fl == "multiedit" then return "Edit", trim(arg) end
    if fl == "write" or fl == "write_file" then return "Write", trim(arg) end
    if fl == "grep" or fl == "search" or fl == "glob" or fl == "grep_search" or fl == "find_by_name" then
      return "Search", trim(arg)
    end
    return fn, trim(arg)
  end
  if low:match("^%$%s+") then return "Bash", trim(body:sub(2)) end
  local verb, rest = body:match("^(%S+)%s+(.+)$")
  if verb then
    local vl = verb:lower()
    if vl == "reading" or vl == "read" or vl == "inspecting" then return "Read", trim(rest) end
    if vl == "editing" or vl == "edited" or vl == "edit" or vl == "patching" or vl == "patched" or vl == "patch" then
      return "Edit", trim(rest)
    end
    if vl == "writing" or vl == "wrote" or vl == "write" or vl == "creating" or vl == "created" or vl == "updated" then
      return "Write", trim(rest)
    end
    if vl == "searching" or vl == "search" or vl == "grep" or vl == "glob" or vl == "find" or vl == "ls" then
      return "Search", trim(rest)
    end
    if vl == "running" or vl == "ran" or vl == "bash" then
      local cmd = rest:gsub("^command:%s*", "")
      return "Bash", trim(cmd)
    end
    if vl == "skill" then return "Skill", trim(rest) end
    if vl == "subagent" then return "Subagent", trim(rest) end
  end
  return "Tool", body
end

local function is_test_command(name, target)
  if name ~= "Bash" and name ~= "Tool" then return false end
  local low = (target or ""):lower()
  return low:find("pytest", 1, true) ~= nil
    or low:find("cargo test", 1, true) ~= nil
    or low:find("npm test", 1, true) ~= nil
    or low:find("go test", 1, true) ~= nil
    or low:find("unittest", 1, true) ~= nil
    or low:find("tests/", 1, true) ~= nil
end

local function short_target_label(name, target)
  local t = trim(target or "")
  if t == "" then return "" end
  if name == "Search" then
    local q = t:match('%"([^%"]+)%"')
    if q then return '"' .. q .. '"' end
    return t
  end
  if name == "Read" or name == "Edit" or name == "Write" then
    local path = t:match("(%S+/[%w%._%-]+)") or t:match("([%w_%-]+%.[%w_%-]+)")
    if path then return basename(path) end
  end
  return t
end

local function is_exploration_tool(name)
  return name == "Read" or name == "Search"
end

local function format_exploration_target(items)
  local n = #items
  if n == 0 then return "" end
  if n == 1 then return items[1] end
  local shown = {}
  local start_i = math.max(1, n - 1)
  for i = start_i, n do shown[#shown + 1] = items[i] end
  local extra = n - #shown
  local out = table.concat(shown, ", ")
  if extra > 0 then out = out .. " (+" .. tostring(extra) .. ")" end
  return out
end

-- Per-CLI region slicers strip top header boxes and bottom input/status/Swarm footers.
local KNOWN_TUI_AGENTS = {
  claude = true,
  codex = true,
  agy = true,
  pi = true,
  opencode = true,
  grok = true,
}

local REGION_SLICERS = {}

REGION_SLICERS.claude = function(lines)
  local first, last = 1, #lines
  while first <= last and trim(lines[first]) == "" do first = first + 1 end
  if first <= last and trim(lines[first]):sub(1, #"╭") == "╭" then
    while first <= last do
      local t = trim(lines[first])
      first = first + 1
      if t:sub(1, #"╰") == "╰" then break end
    end
  end
  for i = last, math.max(first, last - 8), -1 do
    local t = trim(lines[i])
    if t == ">" or t == "❯" or t:match("^>%s*$") or t:match("^❯%s*$") then
      last = i - 1
      if last >= first and is_rule_line(lines[last]) then last = last - 1 end
      break
    elseif is_generic_chrome(t) or is_rule_line(t) or t == "" then
      last = i - 1
    else
      break
    end
  end
  return first, last
end

REGION_SLICERS.codex = function(lines)
  local first, last = 1, #lines
  for i = last, math.max(first, last - 6), -1 do
    local t = trim(lines[i])
    if t:lower():find("ask codex to do", 1, true) or t == "›" or is_generic_chrome(t) or is_rule_line(t) or t == "" then
      last = i - 1
    else
      break
    end
  end
  return first, last
end

-- Real Agy anatomy (#22): ─ rule -> > input -> ctx % -> ● Swarm(...) / ● Agent(...) -> ─ -> 2 status lines.
REGION_SLICERS.agy = function(lines)
  local first, last = 1, #lines
  local cut = nil
  for i = last, math.max(first, last - 16), -1 do
    local t = trim(lines[i])
    if t:find("ctx %d+%%") or t:sub(1, #"󰉋") == "󰉋" or t:find("Orchestrator", 1, true)
      or t:find("● Swarm(", 1, true) or t:find("● Agent(", 1, true) or is_generic_chrome(t) then
      cut = i - 1
    elseif (t == ">" or t:match("^>%s+Type a message") or t:match("^>%s*$")) and i >= #lines - 15 then
      cut = i - 1
      if cut >= first and is_rule_line(lines[cut]) then cut = cut - 1 end
      break
    elseif cut ~= nil and (is_rule_line(t) or t == "") then
      cut = i - 1
    elseif cut ~= nil then
      break
    end
  end
  if cut ~= nil then last = cut end
  return first, last
end

-- Real Pi anatomy (#22): ─ rule -> ❯ input -> ─ rule -> 2 status lines.
REGION_SLICERS.pi = function(lines)
  local first, last = 1, #lines
  for i = last, math.max(first, last - 8), -1 do
    local t = trim(lines[i])
    if t == "❯" or t:match("^❯%s*$") then
      last = i - 1
      if last >= first and is_rule_line(lines[last]) then last = last - 1 end
      break
    elseif is_generic_chrome(t) or is_rule_line(t) or t == "" then
      last = i - 1
    else
      break
    end
  end
  return first, last
end

REGION_SLICERS.opencode = function(lines)
  local first, last = 1, #lines
  for i = last, math.max(first, last - 7), -1 do
    local t = trim(lines[i])
    if is_generic_chrome(t) or is_rule_line(t) or t == "" then
      last = i - 1
    else
      break
    end
  end
  return first, last
end

REGION_SLICERS.grok = function(lines)
  local first, last = 1, #lines
  for i = last, math.max(first, last - 5), -1 do
    local t = trim(lines[i])
    if is_generic_chrome(t) or is_rule_line(t) or t == "" then
      last = i - 1
    else
      break
    end
  end
  return first, last
end

local function is_plain_prose_candidate(t, raw)
  if t == "" or #t < 2 then return false end
  -- Skip bare punctuation/numbers or prompt-like echoes
  if not t:find("[%a]") and not t:find("[\228-\233][\128-\191][\128-\191]") then
    return false
  end
  -- Skip short command-output gibberish like "ok" / "true" / raw hex hashes unless CJK
  if not t:find("[\228-\233][\128-\191][\128-\191]") then
    if #t < 12 and not t:find("%s") then return false end
    if t:match("^[%w_%-%./:=]+$") then return false end
  end
  return true
end

-- Parse raw active viewport text through the dedicated per-CLI region slicer + grammar
-- into clean, normalized Typed Stream Blocks.
function M.parse_tui(agent, raw_text, now_sec)
  if type(raw_text) ~= "string" or raw_text == "" then return {} end
  local raw_lines = split_lines(raw_text)
  local lines = {}
  for i = 1, #raw_lines do
    lines[i] = strip_controls_keep_indent(raw_lines[i])
  end

  local slicer = REGION_SLICERS[agent] or REGION_SLICERS.grok
  local first, last = slicer(lines)
  if first > last then return {} end

  local blocks = {}
  local pending_para = {}
  local last_tool = nil
  local active_thinking = nil

  local function flush_para()
    if #pending_para == 0 then return end
    local text = utf8_cap_bytes(table.concat(pending_para, " "), 512, "...")
    local copied_lines = {}
    for k = 1, math.min(#pending_para, 8) do copied_lines[k] = pending_para[k] end
    blocks[#blocks + 1] = {
      id = "reply:" .. id_slug(text),
      type = "assistant_reply",
      text = text,
      lines = copied_lines,
      streaming = false,
      ts = now_sec,
      source = "tui",
    }
    pending_para = {}
  end

  local i = first
  while i <= last do
    local raw = lines[i]
    local t = trim(raw)
    local low = t:lower()

    if t == "" or is_rule_line(t) then
      flush_para()
      i = i + 1

    -- Pure spinner -> live thinking block (checked BEFORE chrome so "⠋ Working (2s • esc to interrupt)" works!)
    elseif has_spinner_prefix(t) and is_pure_spinner_line(t) then
      flush_para()
      active_thinking = {
        id = "thinking:live",
        type = "thinking",
        text = "Thinking",
        active = true,
        phase = "thinking",
        ts = now_sec,
        source = "tui",
      }
      i = i + 1

    elseif is_generic_chrome(t) or is_diff_or_build_noise(t) then
      i = i + 1

    -- User prompt echoes (▎ in Pi, > / ❯ / › when not an explicit permission prompt or option)
    elseif is_prompt_input_echo(t, low) and not is_option_line(t) then
      flush_para()
      last_tool = nil
      i = i + 1

    -- Multi-option Prompt Card (permission / question)
    elseif is_explicit_permission_phrase(low) and is_option_line(t) then
      -- A clipped menu option cannot serve as the permission question.
      i = i + 1
    elseif is_permission_prompt(low) or (t:match("%?$") and has_permission_options(lines, i, last)) then
      flush_para()
      last_tool = nil
      local opts = {}
      local j = i + 1
      while j <= last and #opts < 4 do
        local nt = trim(lines[j])
        if nt ~= "" and is_option_line(nt) then
          opts[#opts + 1] = strip_utf8_prefixes(nt, { "❯", "›", ">" }, true)
          j = j + 1
        elseif nt == "" then
          j = j + 1
        else
          break
        end
      end
      local kind = ((low:find("[y/n]", 1, true) or low:find("(y/n)", 1, true)) and not is_explicit_permission_phrase(low))
        and "question" or "permission"
      local q = strip_utf8_prefixes(t, { "›", "❯", ">", "!" }, true)
      blocks[#blocks + 1] = {
        id = "prompt:" .. id_slug(q),
        type = "prompt_card",
        kind = kind,
        question = q,
        options = opts,
        handoff = "respond",
        ts = now_sec,
        source = "tui",
      }
      i = j

    -- Pi expanded ┃-railed tool card (real live anatomy from #22!)
    elseif agent == "pi" and t:sub(1, #"┃") == "┃" then
      flush_para()
      local first_body = trim(t:sub(#"┃" + 1))
      local status = "ok"
      if first_body:sub(1, #"✗") == "✗" or first_body:sub(1, #"✕") == "✕" then
        status = "fail"
        first_body = trim(first_body:sub(4))
      elseif first_body:sub(1, #"✓") == "✓" then
        status = "ok"
        first_body = trim(first_body:sub(4))
      elseif first_body:sub(1, #"●") == "●" then
        status = "running"
        first_body = trim(first_body:sub(4))
      end
      local tname, target = normalize_tool(first_body)
      local outputs = {}
      local j = i + 1
      while j <= last do
        local nt = trim(lines[j])
        if nt:sub(1, #"┃") == "┃" then
          local ob = trim(nt:sub(#"┃" + 1))
          if ob ~= "" then
            if ob:sub(1, 2) == "$ " and (target == "" or tname == "Tool") then
              tname, target = "Bash", trim(ob:sub(3))
            elseif #outputs < 3 then
              outputs[#outputs + 1] = ob
            end
          end
          j = j + 1
        else
          break
        end
      end
      local res_line = outputs[1]
      local detail_line = (#outputs > 1) and table.concat(outputs, " · ") or res_line
      if res_line and is_error_text(res_line) then status = "fail" end
      local tc = {
        id = "tool:" .. tname .. ":" .. id_slug(target),
        type = "tool_call",
        name = tname,
        target = target,
        status = status,
        result = res_line,
        detail = detail_line,
        count = 1,
        ts = now_sec,
        source = "tui",
      }
      blocks[#blocks + 1] = tc
      if status == "fail" then
        local etitle = res_line or (tname .. ": " .. target)
        blocks[#blocks + 1] = {
          id = "err:" .. id_slug(etitle),
          type = "error_block",
          kind = is_auth_phrase(etitle:lower()) and "auth" or "error",
          title = etitle,
          detail = (detail_line ~= etitle) and detail_line or nil,
          tool_id = tc.id,
          handoff = "inspect",
          ts = now_sec,
          source = "tui",
        }
      end
      last_tool = tc
      i = j

    -- Pi collapsed │ ●/✓/✗ tool line or → tool line
    elseif agent == "pi" and (t:sub(1, #"│") == "│" or t:sub(1, #"→") == "→") then
      flush_para()
      local body = trim(strip_utf8_prefixes(t, { "│", "→" }, true))
      local status = "ok"
      if body:sub(1, #"✗") == "✗" or body:sub(1, #"✕") == "✕" then
        status = "fail"; body = trim(body:sub(4))
      elseif body:sub(1, #"✓") == "✓" then
        status = "ok"; body = trim(body:sub(4))
      elseif body:sub(1, #"●") == "●" then
        status = "running"; body = trim(body:sub(4))
      end
      local tname, target = normalize_tool(body)
      local tc = {
        id = "tool:" .. tname .. ":" .. id_slug(target),
        type = "tool_call",
        name = tname,
        target = target,
        status = status,
        result = nil,
        count = 1,
        ts = now_sec,
        source = "tui",
      }
      blocks[#blocks + 1] = tc
      if status == "fail" then
        blocks[#blocks + 1] = {
          id = "err:" .. id_slug(body),
          type = "error_block",
          kind = "error",
          title = body,
          tool_id = tc.id,
          handoff = "inspect",
          ts = now_sec,
          source = "tui",
        }
      end
      last_tool = tc
      i = i + 1

    -- Claude tool call (⏺) & paired result (⎿); non-tool prose routes to assistant_reply
    elseif agent == "claude" and t:sub(1, #"⏺") == "⏺" then
      local body = trim(t:sub(#"⏺" + 1))
      local tname, target = normalize_tool(body)
      if tname ~= "Tool" then
        flush_para()
        local tc = {
          id = "tool:" .. tname .. ":" .. id_slug(target),
          type = "tool_call",
          name = tname,
          target = target,
          status = "ok",
          result = nil,
          count = 1,
          ts = now_sec,
          source = "tui",
        }
        blocks[#blocks + 1] = tc
        last_tool = tc
      elseif body ~= "" and is_error_text(body) then
        flush_para()
        last_tool = nil
        blocks[#blocks + 1] = {
          id = "err:" .. id_slug(body),
          type = "error_block",
          kind = is_auth_phrase(body:lower()) and "auth" or "error",
          title = body,
          handoff = "inspect",
          ts = now_sec,
          source = "tui",
        }
      elseif body ~= "" and is_plain_prose_candidate(body, raw) then
        flush_para()
        last_tool = nil
        pending_para[#pending_para + 1] = body
      end
      i = i + 1
    elseif agent == "claude" and t:sub(1, #"⎿") == "⎿" then
      local res = trim(t:sub(#"⎿" + 1))
      if last_tool then
        last_tool.result = last_tool.result or res
        last_tool.detail = last_tool.detail and (last_tool.detail .. " · " .. res) or res
        if is_error_text(res) then
          last_tool.status = "fail"
          blocks[#blocks + 1] = {
            id = "err:" .. id_slug(res),
            type = "error_block",
            kind = is_auth_phrase(res:lower()) and "auth" or "error",
            title = res,
            tool_id = last_tool.id,
            handoff = "inspect",
            ts = now_sec,
            source = "tui",
          }
        else
          last_tool.status = "ok"
        end
      end
      i = i + 1

    -- Codex tool call (•) & paired result (└); non-tool prose routes to assistant_reply
    elseif agent == "codex" and t:sub(1, #"• ") == "• " then
      local body = trim(t:sub(#"• " + 1))
      local tname, target = normalize_tool(body)
      if tname ~= "Tool" then
        flush_para()
        local tc = {
          id = "tool:" .. tname .. ":" .. id_slug(target),
          type = "tool_call",
          name = tname,
          target = target,
          status = "ok",
          result = nil,
          count = 1,
          ts = now_sec,
          source = "tui",
        }
        blocks[#blocks + 1] = tc
        last_tool = tc
      elseif body ~= "" and is_error_text(body) then
        flush_para()
        last_tool = nil
        blocks[#blocks + 1] = {
          id = "err:" .. id_slug(body),
          type = "error_block",
          kind = is_auth_phrase(body:lower()) and "auth" or "error",
          title = body,
          handoff = "inspect",
          ts = now_sec,
          source = "tui",
        }
      elseif body ~= "" and is_plain_prose_candidate(body, raw) then
        flush_para()
        last_tool = nil
        pending_para[#pending_para + 1] = body
      end
      i = i + 1
    elseif agent == "codex" and t:sub(1, #"└ ") == "└ " then
      local res = trim(t:sub(#"└ " + 1))
      if last_tool then
        last_tool.result = last_tool.result or res
        last_tool.detail = last_tool.detail and (last_tool.detail .. " · " .. res) or res
        if is_error_text(res) then
          last_tool.status = "fail"
          blocks[#blocks + 1] = {
            id = "err:" .. id_slug(res),
            type = "error_block",
            kind = is_auth_phrase(res:lower()) and "auth" or "error",
            title = res,
            tool_id = last_tool.id,
            handoff = "inspect",
            ts = now_sec,
            source = "tui",
          }
        else
          last_tool.status = "ok"
        end
      end
      i = i + 1

    -- Agy quoted │ suppression & tool call (▸ / ▾)
    elseif agent == "agy" and t:sub(1, #"│") == "│" then
      i = i + 1
    elseif agent == "agy" and (t:sub(1, #"▸") == "▸" or t:sub(1, #"▾") == "▾") then
      flush_para()
      local body = trim(strip_utf8_prefixes(t, { "▸", "▾" }, true))
      local tname, target = normalize_tool(body)
      local tc = {
        id = "tool:" .. tname .. ":" .. id_slug(target),
        type = "tool_call",
        name = tname,
        target = target,
        status = "ok",
        result = nil,
        count = 1,
        ts = now_sec,
        source = "tui",
      }
      blocks[#blocks + 1] = tc
      last_tool = tc
      i = i + 1

    -- OpenCode tool call (┃ Verb ...)
    elseif agent == "opencode" and t:sub(1, #"┃") == "┃" then
      flush_para()
      local body = trim(t:sub(#"┃" + 1))
      local tname, target = normalize_tool(body)
      if tname ~= "Tool" or has_word_cue(body:lower(), OPENCODE_VERBS) then
        local tc = {
          id = "tool:" .. tname .. ":" .. id_slug(target),
          type = "tool_call",
          name = tname,
          target = target,
          status = "ok",
          result = nil,
          count = 1,
          ts = now_sec,
          source = "tui",
        }
        blocks[#blocks + 1] = tc
        last_tool = tc
      end
      i = i + 1

    -- Grok command ($ ...)
    elseif agent == "grok" and t:sub(1, 2) == "$ " then
      flush_para()
      local tname, target = normalize_tool(t)
      local tc = {
        id = "tool:" .. tname .. ":" .. id_slug(target),
        type = "tool_call",
        name = tname,
        target = target,
        status = "ok",
        result = nil,
        count = 1,
        ts = now_sec,
        source = "tui",
      }
      blocks[#blocks + 1] = tc
      last_tool = tc
      i = i + 1

    -- Standalone error line (pairs with last_tool if immediate & emits error_block)
    elseif is_error_text(t) then
      flush_para()
      local paired_tool_id = nil
      if last_tool and not last_tool.result then
        last_tool.result = t
        last_tool.detail = t
        last_tool.status = "fail"
        paired_tool_id = last_tool.id
      end
      blocks[#blocks + 1] = {
        id = "err:" .. id_slug(t),
        type = "error_block",
        kind = is_auth_phrase(low) and "auth" or "error",
        title = t,
        tool_id = paired_tool_id,
        handoff = "inspect",
        ts = now_sec,
        source = "tui",
      }
      i = i + 1

    -- Concise test/result line pairing with preceding tool_call
    elseif last_tool and not last_tool.result and is_result_text(t) then
      last_tool.result = t
      last_tool.detail = t
      last_tool.status = "ok"
      last_tool = nil
      i = i + 1

    -- Generic fallback verb-prefixed tool line (ONLY for unknown/generic agents;
    -- the 6 known CLIs use explicit structural markers so plain EN prose like "Updated the parser..." stays assistant_reply!)
    elseif not KNOWN_TUI_AGENTS[agent] and (function()
        local bl = strip_utf8_prefixes(M.strip_spinner_and_timer(t), BULLET_PREFIXES, true):lower()
        for k = 1, #STEP_VERBS do
          if bl:match(STEP_VERBS[k]) then return true end
        end
        return false
      end)() then
      flush_para()
      local body = strip_utf8_prefixes(M.strip_spinner_and_timer(t), BULLET_PREFIXES, true)
      local tname, target = normalize_tool(body)
      local tc = {
        id = "tool:" .. tname .. ":" .. id_slug(target),
        type = "tool_call",
        name = tname,
        target = target,
        status = "ok",
        result = nil,
        count = 1,
        ts = now_sec,
        source = "tui",
      }
      blocks[#blocks + 1] = tc
      last_tool = tc
      i = i + 1

    -- Assistant prose line (both English & CJK!)
    elseif is_plain_prose_candidate(t, raw) then
      last_tool = nil
      pending_para[#pending_para + 1] = t
      i = i + 1
    else
      i = i + 1
    end
  end

  flush_para()
  if active_thinking then
    blocks[#blocks + 1] = active_thinking
  end
  return blocks
end

-- ============================================================================
-- LEGACY / MILESTONE CLASSIFIER (preserves all existing milestone semantics)
-- ============================================================================

local function classify_semantic(s, agent)
  local low = s:lower()
  local unboxed = strip_utf8_prefixes(M.strip_spinner_and_timer(s), { "│" }, true)
  local body = strip_utf8_prefixes(M.strip_spinner_and_timer(s), BULLET_PREFIXES, true)
  local body_low = body:lower()

  local matches_verb = false
  for i = 1, #STEP_VERBS do
    if body_low:match(STEP_VERBS[i]) then
      matches_verb = true
      break
    end
  end

  local function infer_step_cat_phase(bl)
    if bl:match("^editing ") or bl:match("^edited ") or bl:match("^edit ") or bl:match("^edit%(")
      or bl:match("^writing ") or bl:match("^wrote ") or bl:match("^write ") or bl:match("^write%(")
      or bl:match("^updated ") or bl:match("^updating ") or bl:match("^created ") or bl:match("^creating ")
      or bl:match("^patch ") or bl:match("^patched ") or bl:match("^patching ") then
      return "edit", "editing"
    end
    if bl:match("^reading ") or bl:match("^read ") or bl:match("^read%(")
      or bl:match("^inspecting ") or bl:match("^ls ") or bl:match("^find ") or bl:match("^glob%(") then
      return "read", "reading"
    end
    if bl:match("^searching ") or bl:match("^search%(") or bl:match("^grep ") or bl:match("^grep%(") then
      return "read", "searching"
    end
    if bl:find("pytest", 1, true) or bl:find("cargo test", 1, true) or bl:find("npm test", 1, true)
      or bl:find("go test", 1, true) or bl:find("unittest", 1, true) or bl:find("tests/", 1, true) then
      return "command", "testing"
    end
    if bl:match("^running ") or bl:match("^ran ") or bl:match("^bash") or bl:match("^%$ ")
      or bl:match("^skill ") or bl:match("^subagent ") then
      return "command", "running"
    end
    return "command", "running"
  end

  if (agent == "pi" or matches_verb) and starts_with_any(unboxed, { "✗ ", "✕ " }) then
    return "error", "error", "error", body
  end

  if low:find("error[", 1, true) or low:match("^error:") or low:match("^fatal:") or low:match("^panic:")
    or low:find("fail:", 1, true) or has_nonzero_failed(low)
    or low:find("assertionerror", 1, true) or low:find("traceback", 1, true) then
    return "error", "error", "error", body
  end

  if is_permission_prompt(low) and not is_option_line(s) then
    return "prompt", "prompt", "waiting", body
  end

  if low:find("passed", 1, true) or low:match("all %d+ tests ok")
    or low:find("test result:", 1, true) or low:match("^done!")
    or low:match("%d+ more actions") then
    return "result", "result", "running", body
  end

  if agent == "pi" or matches_verb then
    if starts_with_any(unboxed, { "✓ " }) then
      local cat = infer_step_cat_phase(body_low)
      if cat == "edit" then return "result", "edit", "editing", body end
      return "result", "result", "running", body
    end
    if starts_with_any(unboxed, { "● " }) then
      local cat, phase = infer_step_cat_phase(body_low)
      return "step", cat, phase, body
    end
  end

  if matches_verb then
    local cat, phase = infer_step_cat_phase(body_low)
    return "step", cat, phase, body
  end

  if agent == "claude" and starts_with_any(s, { "⏺", "⎿" }) then
    local cat, phase = infer_step_cat_phase(body_low)
    return "step", cat, phase, body
  elseif agent == "agy" and starts_with_any(s, { "▸", "▾" }) then
    local cat, phase = infer_step_cat_phase(body_low)
    return "step", cat, phase, body
  elseif agent == "pi" and starts_with_any(s, { "→" }) then
    local cat, phase = infer_step_cat_phase(body_low)
    return "step", cat, phase, body
  elseif agent == "codex" and starts_with_any(s, { "• ", "└ " }) then
    local cat, phase = infer_step_cat_phase(body_low)
    return "step", cat, phase, body
  elseif agent == "opencode" and starts_with_any(s, { "┃" }) and has_word_cue(body_low, OPENCODE_VERBS) then
    local cat, phase = infer_step_cat_phase(body_low)
    return "step", cat, phase, body
  end

  if s:find("[\228-\233][\128-\191][\128-\191]")
    and text_width(body) >= 8
    and not starts_with_any(s, { ">", "│" }) then
    return "summary", "summary", "running", body
  end

  return nil, nil, nil, body
end

local function extract_target(text, category)
  local body = text
  if category == "read" then
    local bl = body:lower()
    local q = body:match('%"([^%"]+)%"')
    if q and (bl:match("^grep") or bl:match("^search")) then
      return '"' .. q .. '"', true
    end
    local path = body:match("(%S+/[%w%._%-]+)") or body:match("([%w_%-]+%.[%w_%-]+)")
    if path then return basename(path), false end
    local rest = body:gsub("^%S+%s+", "")
    return (rest ~= "" and rest or body), (bl:match("^grep") ~= nil or bl:match("^search") ~= nil)
  elseif category == "edit" then
    local path = body:match("(%S+/[%w%._%-]+)") or body:match("([%w_%-]+%.[%w_%-]+)")
    if path then return basename(path), false end
  end
  return nil, false
end

local function format_read_group(items, count, has_search)
  if count <= 1 then
    return items[1] and ((has_search and "Searched " or "Read ") .. items[1]) or "Read 1 file"
  end
  local shown = {}
  local n = #items
  local start_i = math.max(1, n - 1)
  for i = start_i, n do shown[#shown + 1] = items[i] end
  local extra = count - #shown
  local list_str = table.concat(shown, ", ")
  if extra > 0 then list_str = list_str .. ", +" .. tostring(extra) end
  if has_search then
    return string.format("Inspected %d items (%s)", count, list_str)
  end
  return string.format("Read %d files (%s)", count, list_str)
end

local function digit_boundary_conflict(shorter, longer)
  return shorter:match("%d$") ~= nil and longer:sub(#shorter + 1, #shorter + 1):match("%d") ~= nil
end

local function evict_milestones(list, cap, mode)
  while #list > cap do
    if mode == "flat" then
      table.remove(list, 1)
    else
      local min_p = 99
      local drop_i = 1
      for i = 1, #list do
        local p = list[i].priority or 2
        if p < min_p then
          min_p = p
          drop_i = i
        end
      end
      table.remove(list, drop_i)
    end
  end
end

local function block_dedup_key(b)
  if b.type == "tool_call" then
    return "tc:" .. (b.name or "") .. ":" .. (b.target or "")
  elseif b.type == "assistant_reply" then
    return "rep:" .. step_key(b.text or "")
  elseif b.type == "prompt_card" then
    return "prm:" .. step_key(b.question or "")
  elseif b.type == "error_block" then
    return "err:" .. step_key(b.title or "")
  elseif b.type == "thinking" then
    return "thk"
  end
  return b.id or ""
end

local function block_content_sig(b)
  if b.type == "tool_call" then
    return table.concat({
      tostring(b.status or ""),
      tostring(b.result or ""),
      tostring(b.detail or ""),
      tostring(b.count or 1),
    }, "\31")
  elseif b.type == "prompt_card" then
    return tostring(b.kind or "") .. "\31" .. table.concat(b.options or {}, "\30")
  elseif b.type == "error_block" then
    return tostring(b.kind or "") .. "\31" .. tostring(b.detail or "")
  elseif b.type == "assistant_reply" then
    return tostring(b.text or "") .. (b.streaming and "\311" or "\310")
  end
  return "1"
end

local function record_evicted_block(st, blk)
  if not blk then return end
  local ev = st.evicted_summary
  if blk.type == "thinking_phase" then
    ev.thinking = ev.thinking + 1
  elseif blk.type == "tool_call" then
    local n = blk.count or 1
    ev.tools_total = ev.tools_total + n
    if blk.status == "fail" then
      ev.tools_fail = ev.tools_fail + n
    elseif blk.status == "running" then
      ev.tools_running = ev.tools_running + n
    else
      ev.tools_ok = ev.tools_ok + n
    end
  end
  if blk.call_id and st.jsonl_cursor then
    st.jsonl_cursor.pending_tools[blk.call_id] = nil
  end
end

local function evict_stream_blocks(st)
  local blocks = st.stream_blocks
  local cap = st.cfg.block_cap or M.MAX_BLOCKS
  while #blocks > cap do
    local drop_i = nil
    local limit = #blocks - 1
    -- Priority 1: evict oldest thinking_phase or settled ok tool_call before replies/errors/prompts/fail/running.
    for i = 1, limit do
      local b = blocks[i]
      if b.type == "thinking_phase" then
        drop_i = i
        break
      elseif b.type == "tool_call" and b.status == "ok" and (not b.call_id or b.jsonl_settled) then
        drop_i = i
        break
      end
    end
    -- Priority 2: any ok tool_call.
    if not drop_i then
      for i = 1, limit do
        local b = blocks[i]
        if b.type == "tool_call" and b.status == "ok" then
          drop_i = i
          break
        end
      end
    end
    local evicted = table.remove(blocks, drop_i or 1)
    record_evicted_block(st, evicted)
  end
end

local function record_thinking_phase(st, source, now_sec)
  local blocks = st.stream_blocks
  local n = #blocks
  if n > 0 and blocks[n].type == "thinking_phase" then
    if blocks[n].source ~= source and not blocks[n].paired then
      blocks[n].paired = true
    end
    st.thinking_open = true
    return false
  end
  -- In hybrid Claude mode, pair an incoming JSONL thinking block with an already-open
  -- unpaired TUI thinking phase from the same burst instead of double-counting.
  if source == "jsonl" and st.thinking_open then
    for i = n, math.max(1, n - 4), -1 do
      local b = blocks[i]
      if b.type == "thinking_phase" and b.source == "tui" and not b.paired then
        b.paired = true
        return false
      elseif b.type == "assistant_reply" or b.type == "error_block" or b.type == "prompt_card" then
        break
      end
    end
  end
  st.thinking_seq = (st.thinking_seq or 0) + 1
  blocks[#blocks + 1] = {
    id = "think:" .. tostring(st.thinking_seq),
    _key = "thk:" .. tostring(st.thinking_seq),
    type = "thinking_phase",
    source = source or "tui",
    paired = false,
    ts = now_sec,
  }
  evict_stream_blocks(st)
  st.thinking_open = true
  return true
end

local function update_stream_block_in_place(cur, blk, now_sec)
  local changed = false
  if blk.type == "tool_call" then
    -- A verified result owns the status. A matching viewport may add more output.
    if cur.jsonl_settled and (blk.status ~= cur.status or (cur.result and blk.result ~= cur.result)) then
      return false
    end
    if blk.status and blk.status ~= cur.status then
      -- Never downgrade a settled ok/fail block back to running on late JSONL tool_use arrival.
      local downgrade = (blk.status == "running" and (cur.status == "ok" or cur.status == "fail"))
      if not downgrade then
        cur.status = blk.status
        changed = true
      end
    end
    local new_result = blk.result and blk.result ~= cur.result
    if new_result then cur.result = blk.result; changed = true end
    if blk.detail and blk.detail ~= cur.detail and (new_result or blk.detail ~= cur.result or not cur.detail) then
      cur.detail = blk.detail
      changed = true
    end
  elseif blk.type == "prompt_card" then
    if blk.options and #blk.options >= #(cur.options or {}) and block_content_sig(blk) ~= block_content_sig(cur) then
      cur.options = blk.options
      changed = true
    end
  elseif blk.type == "error_block" then
    if blk.detail and blk.detail ~= cur.detail then cur.detail = blk.detail; changed = true end
    if blk.tool_id and not cur.tool_id then cur.tool_id = blk.tool_id; changed = true end
  elseif blk.type == "assistant_reply" then
    if blk.text and blk.text ~= cur.text then
      cur.text = blk.text
      cur.lines = blk.lines
      cur._key = block_dedup_key(blk)
      cur.streaming = (blk.streaming == true)
      changed = true
    elseif cur.streaming ~= (blk.streaming == true) then
      cur.streaming = (blk.streaming == true)
      changed = true
    end
  end
  if changed and now_sec then cur.ts = now_sec end
  return changed
end

local function unpaired_counterpart(blocks, blk)
  local key = block_dedup_key(blk)
  for i = 1, #blocks do
    local cur = blocks[i]
    if cur._key == key and cur.source ~= blk.source and not cur.paired then return cur, i end
  end
end

local function last_visible_stream_block(blocks)
  for i = #blocks, 1, -1 do
    if blocks[i].type ~= "thinking_phase" then
      return blocks[i], i
    end
  end
  return nil, nil
end

local function reply_merge_relation(k_cur, k_new)
  if #k_cur >= 6 and #k_new > #k_cur and k_new:sub(1, #k_cur) == k_cur
    and not digit_boundary_conflict(k_cur, k_new) then
    return "grow"
  end
  if #k_new >= 6 and #k_cur > #k_new and k_cur:sub(1, #k_new) == k_new
    and not digit_boundary_conflict(k_new, k_cur) then
    return "shrink"
  end
  if #k_cur >= 10 and #k_new > #k_cur and k_new:sub(-#k_cur) == k_cur then
    return "grow"
  end
  if #k_new >= 10 and #k_cur > #k_new and k_cur:sub(-#k_new) == k_new then
    return "shrink"
  end
  return nil
end

local function append_stream_block(st, blk, now_sec, opts)
  if not blk or blk.type == "thinking" then return false, nil end
  opts = opts or {}
  local blocks = st.stream_blocks
  local n = #blocks
  local bkey = block_dedup_key(blk)

  -- Cross-source dedup: preserve authoritative L1 message against identical screen echoes.
  if blk.source == "tui" and blk.type == "assistant_reply" and st.l1_msg ~= ""
    and step_key(blk.text or "") == step_key(st.l1_msg) then
    return false, nil
  end

  -- Pair cross-source occurrences in transcript order. A retry may have the
  -- same command and result, but it cannot reuse an already paired block.
  if blk.call_id then
    for i = 1, n do
      local cur = blocks[i]
      if cur.call_id == blk.call_id then return false, cur end
    end
  end
  if blk.type == "tool_call" or blk.type == "error_block" then
    local cur = unpaired_counterpart(blocks, blk)
    if cur then
      cur.paired = true
      if blk.call_id then
        local old_id = cur.id
        cur.call_id = blk.call_id
        cur.id = blk.id
        if old_id and old_id ~= blk.id then
          for i = 1, n do
            if blocks[i].type == "error_block" and blocks[i].tool_id == old_id then
              blocks[i].tool_id = blk.id
            end
          end
        end
        return true, cur
      end
      return update_stream_block_in_place(cur, blk, now_sec), cur
    end
  else
    for i = n, math.max(1, n - 8), -1 do
      local cur = blocks[i]
      if cur._key == bkey and (not opts.is_new_invocation or cur.source == "jsonl") then
        return update_stream_block_in_place(cur, blk, now_sec), cur
      end
    end
  end

  -- Streaming prefix/suffix merge for growing assistant_reply across frames
  -- (skip any trailing internal thinking_phase so a persistent bottom spinner never splits a streaming reply).
  if blk.type == "assistant_reply" and n > 0 then
    local cur = last_visible_stream_block(blocks)
    if cur and cur.type == "assistant_reply" then
      local rel = reply_merge_relation(step_key(cur.text or ""), step_key(blk.text or ""))
      if rel == "grow" then
        cur.text = blk.text
        cur.lines = blk.lines
        cur._key = bkey
        cur.streaming = (blk.streaming == true)
        cur.ts = now_sec
        return true, cur, true
      elseif rel == "shrink" then
        return false, cur, true
      end
    end
  end

  if blk.type == "assistant_reply" then
    st.totals.replies = st.totals.replies + 1
  else
    -- Any non-reply block settles any previously streaming reply.
    for i = n, 1, -1 do
      if blocks[i].type == "assistant_reply" and blocks[i].streaming then
        blocks[i].streaming = false
      end
    end
  end

  local out_id = blk.id
  if out_id and blk.type == "tool_call" and not blk.call_id then
    st.tool_seq = (st.tool_seq or 0) + 1
    for i = 1, n do
      if blocks[i].id == out_id then
        out_id = out_id .. "#" .. tostring(st.tool_seq)
        break
      end
    end
  end

  local copy = {
    id = out_id,
    call_id = blk.call_id,
    _key = bkey,
    type = blk.type,
    name = blk.name,
    target = blk.target,
    status = blk.status,
    result = blk.result,
    detail = blk.detail,
    count = blk.count or 1,
    items = blk.items,
    text = blk.text,
    lines = blk.lines,
    streaming = blk.streaming == true,
    kind = blk.kind,
    question = blk.question,
    options = blk.options,
    title = blk.title,
    tool_id = blk.tool_id,
    exit_code = blk.exit_code,
    handoff = blk.handoff,
    ts = blk.ts or now_sec,
    source = blk.source or "tui",
  }
  if copy.type == "tool_call" and is_exploration_tool(copy.name) and not copy.items then
    local lbl = short_target_label(copy.name, copy.target)
    if lbl ~= "" then
      copy.items = { lbl }
    end
  end
  table.insert(blocks, opts.before or (#blocks + 1), copy)
  evict_stream_blocks(st)
  return true, copy
end

local function compute_state_fp(st)
  local ev = st.evicted_summary
  local parts = {
    tostring(st.l1_state or ""),
    tostring(st.l1_kind or ""),
    tostring(st.l1_msg or ""),
    tostring(st.l3_state or ""),
    tostring(st.l3_kind or ""),
    tostring(st.l3_norm_msg or ""),
    tostring(st.current_phase or ""),
    tostring(st.current_action or ""),
    st.progress and (tostring(st.progress.pct or "") .. ":" .. tostring(st.progress.state or "")) or "",
    tostring(st.progress_error or ""),
    tostring(st.subproc or ""),
    st.exited and ("exit:" .. tostring(st.exit_code or "")) or "",
    ev and string.format("ev:%d:%d:%d:%d:%d", ev.thinking, ev.tools_total, ev.tools_ok, ev.tools_fail, ev.tools_running) or "",
  }
  for i = 1, #st.milestones do
    local m = st.milestones[i]
    parts[#parts + 1] = m.category .. ":" .. m.status .. ":" .. m.text
  end
  for i = 1, #st.stream_blocks do
    local b = st.stream_blocks[i]
    parts[#parts + 1] = b.type .. ":" .. tostring(b.name or b.kind or "") .. ":" .. tostring(b.status or "")
      .. ":" .. tostring(b.target or b.text or b.question or b.title or "") .. ":" .. block_content_sig(b)
  end
  return table.concat(parts, "\31")
end

local function mark_activity(st, now_sec)
  st.last_activity_at = now_sec
end

local function reset_turn_data(st)
  if st.jsonl_cursor then st.jsonl_cursor.pending_tools = {} end
  st.milestones = {}
  st.stream_blocks = {}
  st.totals = { reads = 0, edits = 0, commands = 0, results = 0, errors = 0, replies = 0 }
  st.thinking_open = false
  st.thinking_seq = 0
  st.evicted_summary = { thinking = 0, tools_total = 0, tools_ok = 0, tools_fail = 0, tools_running = 0 }
  st.current_action = ""
  st.current_phase = "unknown"
  st.current_source = nil
  st.current_since = nil
  st.pending_action = nil
  st.pending_phase = nil
  st.pending_source = nil
  st.pending_since = nil
  st.pending_summary = nil
  st.pending_reply = nil
  st.progress = nil
  st.progress_error = nil
  st.latest_prompt_text = nil
  st.latest_prompt_ts = nil
  st.latest_prompt_card = nil
  st.latest_error_text = nil
  st.latest_error_ts = nil
  st.notify_attention = nil
  -- Preserve prev_frame_slots keys/kinds (with entry=nil) and prev_tui_slots (with block=nil) so
  -- scrollback lines still on screen from the prior turn are NOT re-ingested as new blocks.
  if st.prev_frame_slots then
    for _, list in pairs(st.prev_frame_slots) do
      for i = 1, #list do
        list[i].entry = nil
      end
    end
  end
  if st.prev_tui_slots then
    for _, list in pairs(st.prev_tui_slots) do
      for i = 1, #list do
        list[i].block = nil
      end
    end
  end
end

-- Clear session transcript state when a bound session repoints (A -> B) or becomes invalid.
local function clear_session_transcript(st)
  reset_turn_data(st)
  st.jsonl_cursor = nil
  st.bound_session_id = nil
  st.stream_source = st.sampled and "tui" or nil
  st.l3_state = "unknown"
  st.l3_kind = nil
  st.l3_msg = ""
  st.l3_norm_msg = ""
  st.l3_miss_streak = 0
  st.spinner_alive = false
  st.edge_counts = {}
  st.edge_size = 0
end

-- Full pane-identity reset when the same terminal block changes agent CLI or PID.
local function reset_pane_identity(st)
  clear_session_transcript(st)
  st.last_raw = nil
  st.last_non_spinner_raw = nil
  st.prev_frame_slots = nil
  st.prev_tui_slots = nil
  st.l1_state = nil
  st.l1_kind = nil
  st.l1_msg = ""
  st.l1_title = ""
  st.l1_from_title = false
  st.l1_sig = nil
  st.last_l1_sig = nil
  st.l1_updated_at = nil
  st.subproc = nil
  st.exited = false
  st.exit_code = nil
  st.exit_error = nil
  st.sampled = false
  st.first_sample_at = nil
  st.last_sample_at = nil
  st.last_activity_at = nil
  st.last_output_at = nil
  st.last_bell_at = nil
  st.state_since = nil
  st.last_seen_state = nil
  st.fp = ""
end

local function upsert_milestone(st, text, category, status, source, now_sec)
  local clean = M.strip_controls(text)
  if clean == "" then return false, nil end
  local key = step_key(clean)
  if key == "" then return false, nil end

  local mode = st.cfg.grouping_mode
  local n = #st.milestones

  if source == "text" and n > 0 then
    for i = n, math.max(1, n - 3), -1 do
      local cur = st.milestones[i]
      if cur.source ~= "text" and cur.key == key then
        return false, cur
      end
    end
  end

  if mode ~= "flat" and category == "read" then
    local target, is_search = extract_target(clean, "read")
    target = target or clean
    local grp = nil
    if mode == "consec_fold" then
      if n > 0 and st.milestones[n].category == "read" then grp = st.milestones[n] end
    elseif mode == "global_fold" then
      for i = n, 1, -1 do
        if st.milestones[i].category == "read" then grp = st.milestones[i]; break end
      end
    end
    if grp then
      local already = false
      for _, it in ipairs(grp.seen or grp.items or {}) do
        if it == target then already = true; break end
      end
      if not already then
        st.totals.reads = st.totals.reads + 1
        grp.count = (grp.count or 1) + 1
        grp.has_search = grp.has_search or is_search
        grp.items = grp.items or {}
        grp.seen = grp.seen or {}
        if #grp.seen < 64 then grp.seen[#grp.seen + 1] = target end
        grp.items[#grp.items + 1] = target
        while #grp.items > 4 do table.remove(grp.items, 1) end
        grp.text = format_read_group(grp.items, grp.count, grp.has_search)
        grp.ts = now_sec
        grp.frame_num = st.frame_num
        return true, grp
      end
      return false, grp
    else
      st.totals.reads = st.totals.reads + 1
      local entry = {
        id = "read:" .. tostring(st.frame_num) .. ":" .. target,
        key = key,
        category = "read",
        status = "info",
        text = clean,
        count = 1,
        has_search = is_search,
        items = { target },
        seen = { target },
        priority = PRIORITY.read,
        source = source,
        ts = now_sec,
        frame_num = st.frame_num,
      }
      st.milestones[#st.milestones + 1] = entry
      evict_milestones(st.milestones, st.cfg.milestone_cap, mode)
      return true, entry
    end
  end

  if mode ~= "flat" and category == "edit" then
    local target = extract_target(clean, "edit")
    if target then
      for i = n, 1, -1 do
        local cur = st.milestones[i]
        if cur.category == "edit" and cur.target == target then
          st.totals.edits = st.totals.edits + 1
          cur.count = (cur.count or 1) + 1
          cur.text = string.format("Edited %s (×%d)", target, cur.count)
          cur.status = status
          cur.ts = now_sec
          cur.frame_num = st.frame_num
          table.remove(st.milestones, i)
          st.milestones[#st.milestones + 1] = cur
          return true, cur
        end
      end
    end
  end

  if category == "summary" and n > 0 then
    for i = n, math.max(1, n - 1), -1 do
      local cur = st.milestones[i]
      if cur.source == "text" and cur.category == "summary" and cur.frame_num ~= st.frame_num then
        if #cur.key >= 6 and #key > #cur.key and key:sub(1, #cur.key) == cur.key
          and not digit_boundary_conflict(cur.key, key) then
          cur.key = key; cur.text = clean; cur.ts = now_sec; cur.frame_num = st.frame_num
          return true, cur
        end
        if #key >= 6 and #cur.key > #key and cur.key:sub(1, #key) == key
          and not digit_boundary_conflict(key, cur.key) then
          return false, cur
        end
        if #cur.key >= 10 and #key > #cur.key and key:sub(-#cur.key) == cur.key then
          cur.key = key; cur.text = clean; cur.ts = now_sec; cur.frame_num = st.frame_num
          return true, cur
        end
        if #key >= 10 and #cur.key > #key and cur.key:sub(-#key) == key then
          return false, cur
        end
      end
    end
    local scount = 0
    for i = 1, #st.milestones do
      if st.milestones[i].category == "summary" then scount = scount + 1 end
    end
    while scount >= st.cfg.max_summaries do
      local removed = false
      for i = 1, #st.milestones do
        if st.milestones[i].category == "summary" then
          table.remove(st.milestones, i)
          scount = scount - 1
          removed = true
          break
        end
      end
      if not removed then break end
    end
  end

  if source ~= "text" and n > 0 and st.milestones[n].key == key then
    local cur = st.milestones[n]
    if cur.text ~= clean or cur.status ~= status or cur.category ~= category then
      cur.text = clean; cur.status = status; cur.category = category; cur.ts = now_sec
      return true, cur
    end
    return false, cur
  end

  if category == "read" then st.totals.reads = st.totals.reads + 1
  elseif category == "edit" then st.totals.edits = st.totals.edits + 1
  elseif category == "command" then st.totals.commands = st.totals.commands + 1
  elseif category == "result" then st.totals.results = st.totals.results + 1
  elseif category == "error" then st.totals.errors = st.totals.errors + 1
  end

  local target = (category == "edit") and extract_target(clean, "edit") or nil
  local display_text = (mode ~= "flat" and category == "edit" and target) and ("Edited " .. target) or clean
  local entry = {
    id = category .. ":" .. key,
    key = key,
    target = target,
    category = category,
    status = status,
    text = display_text,
    count = 1,
    priority = PRIORITY[category] or 2,
    source = source,
    ts = now_sec,
    frame_num = st.frame_num,
  }
  st.milestones[#st.milestones + 1] = entry
  evict_milestones(st.milestones, st.cfg.milestone_cap, mode)
  return true, entry
end

local function update_current_action(st, action, phase, source, now_sec, urgent)
  local clean = M.strip_controls(action or "")
  if clean == "" then return false end
  if clean == st.current_action and phase == st.current_phase then
    st.pending_action = nil; st.pending_phase = nil; st.pending_source = nil; st.pending_since = nil
    return false
  end
  local dwell = st.cfg.dwell_sec or 0
  local escalating = (PHASE_RANK[phase or "unknown"] or 0) > (PHASE_RANK[st.current_phase or "unknown"] or 0)
  if urgent or escalating or dwell <= 0 or st.current_action == "" then
    st.current_action = clean
    st.current_phase = phase or st.current_phase
    st.current_source = source
    st.current_since = now_sec
    st.pending_action = nil; st.pending_phase = nil; st.pending_source = nil; st.pending_since = nil
    return true
  end
  if st.current_since and (now_sec - st.current_since) >= dwell then
    st.current_action = clean
    st.current_phase = phase or st.current_phase
    st.current_source = source
    st.current_since = now_sec
    st.pending_action = nil; st.pending_phase = nil; st.pending_source = nil; st.pending_since = nil
    return true
  end
  st.pending_action = clean
  st.pending_phase = phase
  st.pending_source = source
  st.pending_since = st.pending_since or now_sec
  return false
end

-- Flush any pending streaming reply immediately before a later independent block so
-- chronological order is never inverted under dwell smoothing.
local function flush_pending_reply_now(st, following)
  if not st.pending_reply then return false end
  local pr = st.pending_reply
  st.pending_reply = nil
  local opts = { is_new_invocation = true }
  if following and following.type == "tool_call" then
    -- JSONL may already contain this call but omit the preceding visible reply.
    local _, index = unpaired_counterpart(st.stream_blocks, following)
    opts.before = index
  end
  local c, blk = append_stream_block(st, pr.block, pr.ts, opts)
  if pr.slot then pr.slot.block = blk end
  return c
end

local function flush_pending(st, now_sec)
  local flushed = false
  local dwell = st.cfg.dwell_sec or 0
  if st.pending_action and st.current_since and (now_sec - st.current_since) >= dwell then
    st.current_action = st.pending_action
    st.current_phase = st.pending_phase or st.current_phase
    st.current_source = st.pending_source or st.current_source
    st.current_since = now_sec
    st.pending_action = nil; st.pending_phase = nil; st.pending_source = nil; st.pending_since = nil
    flushed = true
  end
  if st.pending_summary and (now_sec - st.pending_summary.ts) >= dwell then
    upsert_milestone(st, st.pending_summary.text, "summary", "info", "text", st.pending_summary.ts)
    st.pending_summary = nil
    flushed = true
  end
  if st.pending_reply and ((now_sec - st.pending_reply.ts) >= dwell
    or (st.pending_reply.first_ts and (now_sec - st.pending_reply.first_ts) >= dwell)) then
    if (now_sec - st.pending_reply.ts) < dwell then
      st.pending_reply.block.streaming = true
    else
      st.pending_reply.block.streaming = false
    end
    if flush_pending_reply_now(st) then flushed = true end
  elseif not st.pending_reply and #st.stream_blocks > 0 then
    local last_b = last_visible_stream_block(st.stream_blocks)
    if last_b and last_b.type == "assistant_reply" and last_b.streaming and last_b.ts and (now_sec - last_b.ts) >= dwell then
      last_b.streaming = false
      flushed = true
    end
  end
  return flushed
end

function M.new_state(cfg_overrides)
  local cfg = merge_cfg(cfg_overrides)
  return {
    cfg = cfg,
    identity_agent = nil,
    identity_pid = nil,
    milestones = {},
    stream_blocks = {},
    totals = { reads = 0, edits = 0, commands = 0, results = 0, errors = 0, replies = 0 },
    thinking_open = false,
    thinking_seq = 0,
    evicted_summary = { thinking = 0, tools_total = 0, tools_ok = 0, tools_fail = 0, tools_running = 0 },
    current_action = "",
    current_phase = "unknown",
    current_source = nil,
    current_since = nil,
    pending_action = nil,
    pending_phase = nil,
    pending_source = nil,
    pending_since = nil,
    pending_summary = nil,
    pending_reply = nil,
    progress = nil,
    progress_error = nil,
    l1_state = nil,
    l1_kind = nil,
    l1_msg = "",
    l1_title = "",
    l1_from_title = false,
    l1_sig = nil,
    last_l1_sig = nil,
    l1_updated_at = nil,
    notify_attention = nil,
    l3_state = "unknown",
    l3_kind = nil,
    l3_msg = "",
    l3_norm_msg = "",
    l3_miss_streak = 0,
    subproc = nil,
    exited = false,
    exit_code = nil,
    exit_error = nil,
    frame_num = 0,
    last_raw = nil,
    last_non_spinner_raw = nil,
    prev_frame_slots = nil,
    prev_tui_slots = nil,
    edge_counts = {},
    edge_size = 0,
    sampled = false,
    first_sample_at = nil,
    selected_at = nil,
    last_sample_at = nil,
    last_activity_at = nil,
    last_output_at = nil,
    last_bell_at = nil,
    state_since = nil,
    last_seen_state = nil,
    spinner_alive = false,
    latest_prompt_text = nil,
    latest_prompt_ts = nil,
    latest_prompt_card = nil,
    latest_error_text = nil,
    latest_error_ts = nil,
    -- Hybrid JSONL enrichment cursor (strictly selected-pane, fail-closed)
    jsonl_cursor = nil,
    stream_source = nil,
    bound_session_id = nil,
    fp = "",
  }
end

function M.on_select(st, now_sec)
  if not st then return end
  st.selected_at = now_sec or os.time()
end

-- Synchronize pane process identity (agent CLI + PID). Resets all transcript/stream/cursor
-- state cleanly when the same terminal block switches CLI (e.g. claude -> codex) or respawns
-- with a new PID, while preserving all history on normal selection switches with same identity.
function M.sync_identity(st, item)
  if not st or type(item) ~= "table" then return false end
  local agent = (type(item.agent) == "string" and item.agent ~= "") and item.agent or nil
  local pid = item.pid
  local agent_changed = (agent ~= nil and st.identity_agent ~= nil and st.identity_agent ~= agent)
  local pid_changed = (pid ~= nil and st.identity_pid ~= nil and st.identity_pid ~= pid)
  if agent_changed or pid_changed then
    reset_pane_identity(st)
    st.identity_agent = agent
    st.identity_pid = pid
    return true
  end
  -- Roster refreshes can revoke a local binding before the next selected sample.
  local cur = st.jsonl_cursor
  if cur and (agent ~= "claude" or item.is_remote or pid ~= cur.pid
    or not item.cwd or item.cwd == "" or norm_path(item.cwd) ~= cur.cwd) then
    clear_session_transcript(st)
    st.fp = compute_state_fp(st)
    return true
  end
  if st.identity_agent == nil and agent ~= nil then st.identity_agent = agent end
  if st.identity_pid == nil and pid ~= nil then st.identity_pid = pid end
  return false
end

function M.reset_identity(st, agent, pid)
  if not st then return end
  reset_pane_identity(st)
  st.identity_agent = (type(agent) == "string" and agent ~= "") and agent or nil
  st.identity_pid = pid
end

-- Signal Adapter 1: L1 OSC 7501 program_status
function M.ingest_l1(st, rec, now_sec)
  if not st or type(rec) ~= "table" or not VALID_STATES[rec.state] then return false end
  now_sec = now_sec or os.time()
  local state = rec.state
  local kind = (state == "blocked" and VALID_KINDS[rec.kind]) and rec.kind or nil
  local msg, from_title = M.format_l1_message(rec.title, rec.msg)
  msg = M.strip_controls(msg)
  local sig = table.concat({
    state, tostring(kind or ""), tostring(rec.updated_at or ""),
    from_title and "T" or "M", msg, tostring(rec.progress or ""),
  }, "\31")
  local changed = (sig ~= st.l1_sig)

  local prev_l1 = st.l1_state
  if state == "working" and prev_l1 and (prev_l1 == "idle" or prev_l1 == "done") then
    if st.cfg.clear_on_new_turn then
      reset_turn_data(st)
    else
      st.latest_prompt_text = nil; st.latest_prompt_card = nil
      st.latest_error_text = nil; st.notify_attention = nil
      st.progress = nil; st.progress_error = nil
    end
  elseif state == "working" and prev_l1 and prev_l1 ~= "working" then
    st.latest_prompt_text = nil; st.latest_prompt_card = nil
    st.latest_error_text = nil; st.notify_attention = nil
    st.progress = nil; st.progress_error = nil
  end
  if state == "idle" or state == "done" then
    st.latest_prompt_text = nil; st.latest_prompt_card = nil
    st.notify_attention = nil
    st.progress = nil; st.progress_error = nil
    st.thinking_open = false
    st.spinner_alive = false
  elseif state == "blocked" or state == "error" then
    st.thinking_open = false
  end

  st.l1_state = state
  st.l1_kind = kind
  st.l1_msg = msg
  st.l1_title = one_line(rec.title or "")
  st.l1_from_title = from_title
  st.l1_updated_at = rec.updated_at_sec or now_sec

  if type(rec.progress) == "number" and rec.progress >= 0 and rec.progress <= 100 then
    st.progress = { pct = math.floor(rec.progress), state = "normal" }
  end

  if changed then
    st.l1_sig = sig
    st.last_l1_sig = sig
    mark_activity(st, now_sec)
    local is_generic = GENERIC_L1_MSGS[msg:lower()] == true
    if msg ~= "" and not from_title and not is_generic then
      if state == "error" then
        upsert_milestone(st, msg, "error", "fail", "L1", now_sec)
      elseif state == "done" then
        upsert_milestone(st, msg, "result", "ok", "L1", now_sec)
      elseif state == "working" then
        update_current_action(st, msg, "running", "L1", now_sec, false)
      end
    end
    st.fp = compute_state_fp(st)
  end
  return changed
end

-- Signal Adapter 2: OSC 9;4 terminal.progress_report
function M.ingest_progress(st, payload, now_sec)
  if not st or type(payload) ~= "table" then return false end
  now_sec = now_sec or os.time()
  local pstate = payload.state or "normal"
  if pstate == "remove" then
    local had = (st.progress ~= nil or st.progress_error ~= nil)
    st.progress = nil; st.progress_error = nil
    if had then st.fp = compute_state_fp(st) end
    return had
  end
  if pstate == "indeterminate" and payload.progress == nil then
    local prev = st.progress
    local changed = (not prev) or (prev.state ~= "indeterminate") or (prev.pct ~= nil)
    st.progress = { pct = nil, state = "indeterminate" }
    st.progress_error = nil
    if changed then mark_activity(st, now_sec); st.fp = compute_state_fp(st) end
    return changed
  end
  local pct = tonumber(payload.progress)
  if pct and pct >= 0 and pct <= 100 then
    pct = math.floor(pct)
    local prev = st.progress
    local changed = (not prev) or (prev.pct ~= pct) or (prev.state ~= pstate)
    st.progress = { pct = pct, state = pstate }
    if pstate == "error" then
      st.progress_error = "Progress error at " .. tostring(pct) .. "%"
    else
      st.progress_error = nil
    end
    if changed then mark_activity(st, now_sec); st.fp = compute_state_fp(st) end
    return changed
  end
  return false
end

-- Signal Adapter 3: terminal.desktop_notification
function M.ingest_notification(st, title, body, now_sec)
  if not st then return false end
  now_sec = now_sec or os.time()
  local t = M.strip_controls(title or "")
  local b = M.strip_controls(body or "")
  local text = (t ~= "" and b ~= "") and (t .. ": " .. b) or (b ~= "" and b or t)
  if text == "" then return false end
  mark_activity(st, now_sec)
  local low = text:lower()
  if is_permission_prompt(low) then
    st.notify_attention = { level = "action", kind = "permission", reason = text, source = "notify", since = now_sec }
  elseif is_auth_phrase(low) then
    st.notify_attention = { level = "error", kind = "auth", reason = text, source = "notify", since = now_sec }
  elseif low:find("error", 1, true) or has_nonzero_failed(low) then
    upsert_milestone(st, text, "error", "fail", "notify", now_sec)
  else
    upsert_milestone(st, text, "result", "ok", "notify", now_sec)
  end
  st.fp = compute_state_fp(st)
  return true
end

-- Signal Adapter 4: push events (bell, pwd_changed, process_changed, child_exited)
function M.ingest_event(st, ev_name, payload, now_sec)
  if not st then return false end
  now_sec = now_sec or os.time()
  payload = type(payload) == "table" and payload or {}
  if ev_name == "terminal.bell" then
    st.last_bell_at = now_sec
    return true
  elseif ev_name == "terminal.pwd_changed" then
    mark_activity(st, now_sec)
    return true
  elseif ev_name == "terminal.process_changed" then
    if payload.subproc == nil then return false end
    local sub = (payload.subproc ~= "") and payload.subproc or nil
    if sub ~= st.subproc then
      st.subproc = sub
      mark_activity(st, now_sec)
      st.fp = compute_state_fp(st)
      return true
    end
    return false
  elseif ev_name == "terminal.child_exited" then
    if payload.exit_code == nil and payload.error == nil then return false end
    local code = payload.exit_code
    st.exited = true
    st.exit_code = code
    st.exit_error = payload.error and M.strip_controls(payload.error) or nil
    mark_activity(st, now_sec)
    if code and code ~= 0 then
      local msg = st.exit_error or ("Exited with code " .. tostring(code))
      upsert_milestone(st, msg, "error", "fail", "exit", now_sec)
    end
    st.fp = compute_state_fp(st)
    return true
  end
  return false
end

-- Compatibility wrapper for direct anchor pushes.
function M.push_anchor(st, text, kind, source, now_sec)
  if not st then return false end
  now_sec = now_sec or os.time()
  local clean = M.strip_controls(text or "")
  if clean == "" then return false end
  if source == "progress" then
    local pct = tonumber(clean:match("(%d+)%%"))
    local pstate = clean:lower():find("error", 1, true) and "error" or "normal"
    return M.ingest_progress(st, { progress = pct, state = pstate }, now_sec)
  elseif source == "notify" then
    return M.ingest_notification(st, "", clean, now_sec)
  end
  local cat = (kind == "error") and "error"
    or (kind == "result" and "result"
    or (kind == "summary" and "summary" or "command"))
  local status = (kind == "error") and "fail"
    or (kind == "result" and "ok" or "info")
  local changed = upsert_milestone(st, clean, cat, status, source or "L1", now_sec)
  if changed then
    mark_activity(st, now_sec)
    st.fp = compute_state_fp(st)
  end
  return changed
end

-- ============================================================================
-- SIGNAL ADAPTER 5: HYBRID FAIL-CLOSED LOCAL JSONL ENRICHMENT (Selected Pane Only)
-- Strictly verifies PID + CWD in ~/.claude/sessions/<pid>.json; never guesses by cwd/mtime!
-- ============================================================================

local function default_json_decode(raw)
  if type(rex) == "table" and type(rex.json) == "table" and type(rex.json.decode) == "function" then
    return rex.json.decode(raw)
  end
  return nil
end

local function extract_claude_tool_target(name, input)
  if type(input) ~= "table" then return "" end
  local cand = input.command or input.file_path or input.path or input.pattern or input.query or input.url or ""
  return utf8_safe_prefix(M.strip_controls(tostring(cand)), 160)
end

local function extract_claude_tool_result(content)
  if type(content) == "string" then
    local first = content:match("([^\r\n]+)") or content
    return utf8_safe_prefix(M.strip_controls(first), 160)
  elseif type(content) == "table" then
    for i = 1, #content do
      local blk = content[i]
      if type(blk) == "table" and type(blk.text) == "string" and blk.text ~= "" then
        local first = blk.text:match("([^\r\n]+)") or blk.text
        return utf8_safe_prefix(M.strip_controls(first), 160)
      end
    end
  end
  return nil
end

-- O(N) reverse byte scan for last LF ('\n', byte 10) — immune to quadratic Lua pattern backtracking.
local function find_last_newline(s)
  for i = #s, 1, -1 do
    if s:byte(i) == 10 then return i end
  end
  return nil
end

local function read_claude_session_meta(home_dir, pid, cwd, json_decode)
  if not home_dir or home_dir == "" or type(cwd) ~= "string" or cwd:sub(1, 1) ~= "/"
    or not tostring(pid):match("^[1-9]%d*$") then return nil end
  local spath = home_dir .. "/.claude/sessions/" .. tostring(pid) .. ".json"
  local f = io.open(spath, "r")
  if not f then return nil end -- STRICT FAIL-CLOSED
  local raw = f:read(4096)
  f:close()
  if not raw or raw == "" then return nil end
  local ok, meta = pcall(json_decode, raw)
  if not ok or type(meta) ~= "table" then return nil end
  -- Guard against PID mismatch or OS PID reuse across different repos!
  if tonumber(meta.pid) ~= tonumber(pid) then return nil end
  if type(meta.cwd) ~= "string" or meta.cwd == "" or norm_path(meta.cwd) ~= norm_path(cwd) then return nil end
  local sid = meta.sessionId
  if type(sid) ~= "string" or sid == "" or sid:find("[/%c]") then return nil end
  local enc = norm_path(meta.cwd):gsub("[/_%.]", "-")
  local jpath = home_dir .. "/.claude/projects/" .. enc .. "/" .. sid .. ".jsonl"
  return {
    pid = pid,
    cwd = norm_path(cwd),
    session_id = sid,
    path = jpath,
  }
end

local function read_range(f, start, length)
  if length == 0 then return "" end
  if not f:seek("set", start) then return nil end
  local data = f:read(length)
  if data and #data == length then return data end
  return nil
end

-- Check the old file boundaries before trusting a growing file as an append.
-- Rex exposes size and mtime, but no inode. Keep the verification cost bounded.
local function transcript_boundary(f, size)
  if size <= 512 then return read_range(f, 0, size) end
  local head = read_range(f, 0, 256)
  local tail = read_range(f, size - 256, 256)
  if head and tail then return head .. tail end
  return nil
end

-- last_seen_size advances even on partial writes. Only fetch the previously
-- scanned prefix once, when its terminating newline finally arrives.
local function read_completed_lines(f, cur, size, max_bytes)
  local start = math.max(cur.last_seen_size, size - max_bytes)
  local chunk = read_range(f, start, size - start)
  if not chunk then return nil end
  local last = find_last_newline(chunk)
  if not last then return "" end
  local complete = chunk:sub(1, last)
  if start > cur.offset then
    local first = complete:find("\n", 1, true)
    if start + first - cur.offset <= max_bytes then
      local prefix = read_range(f, cur.offset, start - cur.offset)
      if not prefix then return nil end
      complete = prefix .. complete
    elseif read_range(f, start - 1, 1) ~= "\n" then
      -- A capped tail may begin inside a record. Never decode a suffix as JSON.
      complete = complete:sub(first + 1)
    end
  end
  cur.offset = start + last
  return complete
end

function M.ingest_local_stream(st, item, now_sec, opts)
  if not st or type(item) ~= "table" then return false end
  opts = type(opts) == "table" and opts or {}
  local changed = M.sync_identity(st, item)
  local function invalidate()
    if not st.jsonl_cursor then return changed end
    clear_session_transcript(st)
    st.fp = compute_state_fp(st)
    return true
  end
  if opts.is_remote or item.is_remote or item.agent ~= "claude" then return invalidate() end

  now_sec = now_sec or os.time()
  local fs = type(rex) == "table" and rex.fs or nil
  local home_dir = opts.home_dir or (fs and fs.home_dir and fs.home_dir())
  local json_decode = opts.json_decode or default_json_decode
  local max_bytes = opts.max_bytes or M.JSONL_MAX_BYTES
  local meta = read_claude_session_meta(home_dir, item.pid, item.cwd, json_decode)
  if not meta then return invalidate() end

  local mtime
  if fs and fs.stat then
    local ok, stat = pcall(fs.stat, meta.path)
    if not ok or not stat or stat.kind ~= "file" then return invalidate() end
    mtime = stat.mtime
  end
  local f = io.open(meta.path, "r")
  if not f then return invalidate() end
  local size = f:seek("end")
  if not size then f:close(); return invalidate() end
  local cur = st.jsonl_cursor
  local replaced = cur and (cur.session_id ~= meta.session_id or cur.path ~= meta.path or size < cur.last_seen_size)
  if cur and not replaced then
    if size == cur.last_seen_size and mtime and cur.mtime == mtime then
      f:close()
      return changed
    end
    local boundary = transcript_boundary(f, cur.last_seen_size)
    if not boundary then f:close(); return invalidate() end
    replaced = boundary ~= cur.boundary or (size == cur.last_seen_size and mtime ~= cur.mtime)
  end
  if not cur or replaced then
    if replaced then
      clear_session_transcript(st)
      changed = true
    end
    cur = meta
    cur.offset = 0
    cur.last_seen_size = 0
    cur.pending_tools = {}
  end
  local complete = read_completed_lines(f, cur, size, max_bytes)
  local boundary = transcript_boundary(f, size)
  f:close()
  if not complete or not boundary then return invalidate() end
  cur.last_seen_size = size
  cur.mtime = mtime
  cur.boundary = boundary
  st.jsonl_cursor = cur
  st.stream_source = "hybrid_jsonl"
  st.bound_session_id = cur.session_id

  for ln in complete:gmatch("([^\n]+)") do
    local ok, obj = pcall(json_decode, ln)
    if ok and type(obj) == "table" and (obj.sessionId == nil or obj.sessionId == cur.session_id) then
      local otype = obj.type
      local msg = obj.message
      local content = (type(msg) == "table") and msg.content or nil
      if otype == "assistant" and type(content) == "table" then
        for i = 1, #content do
          local blk = content[i]
          if type(blk) == "table" then
            if blk.type == "thinking" or blk.type == "redacted_thinking" then
              if record_thinking_phase(st, "jsonl", now_sec) then changed = true end
            elseif blk.type == "tool_use" and type(blk.id) == "string" and blk.id ~= "" then
              if flush_pending_reply_now(st) then changed = true end
              local raw_name = tostring(blk.name or "Tool")
              local tname = normalize_tool(raw_name .. "(x)")
              local target = extract_claude_tool_target(tname, blk.input)
              local tb = {
                id = "jsonl:" .. blk.id,
                call_id = blk.id,
                type = "tool_call",
                name = tname,
                target = target,
                status = "running",
                result = nil,
                count = 1,
                ts = now_sec,
                source = "jsonl",
              }
              local c, target_blk = append_stream_block(st, tb, now_sec)
              if c then changed = true end
              -- Always bind pending_tools[id] to the exact returned target_blk (never stream_blocks[#])!
              if target_blk and not target_blk.jsonl_settled then
                cur.pending_tools[blk.id] = target_blk
              end
            elseif blk.type == "text" and type(blk.text) == "string" then
              if flush_pending_reply_now(st) then changed = true end
              local clean = utf8_cap_bytes(M.strip_controls(blk.text), 512, "...")
              if clean ~= "" then
                local rb = {
                  id = "reply:" .. id_slug(clean),
                  type = "assistant_reply",
                  text = clean,
                  lines = { clean },
                  streaming = false,
                  ts = now_sec,
                  source = "jsonl",
                }
                local c = append_stream_block(st, rb, now_sec)
                if c then
                  st.thinking_open = false
                  changed = true
                end
              end
            end
          end
        end
      elseif otype == "user" and type(content) == "table" then
        for i = 1, #content do
          local blk = content[i]
          if type(blk) == "table" and blk.type == "tool_result" and blk.tool_use_id then
            local tc = cur.pending_tools[blk.tool_use_id]
            local res = extract_claude_tool_result(blk.content)
            local is_err = (blk.is_error == true)
            if tc then
              tc.jsonl_settled = true
              tc.status = is_err and "fail" or "ok"
              if res and (res ~= tc.result or not tc.detail) then tc.result = res; tc.detail = res end
              cur.pending_tools[blk.tool_use_id] = nil
              st.thinking_open = false
              changed = true
            end
            if tc and is_err then
              if flush_pending_reply_now(st) then changed = true end
              local etitle = (res and res ~= "") and res
                or (tc.name .. " failed" .. ((tc.target and tc.target ~= "") and (": " .. tc.target) or ""))
              local eb = {
                id = "err:" .. id_slug(etitle),
                type = "error_block",
                kind = is_auth_phrase(etitle:lower()) and "auth" or "error",
                title = etitle,
                tool_id = tc.id,
                handoff = "inspect",
                ts = now_sec,
                source = "jsonl",
              }
              local c = append_stream_block(st, eb, now_sec, { is_new_invocation = true })
              if c then changed = true end
            end
          end
        end
      end
    end
  end

  if changed then
    mark_activity(st, now_sec)
    st.fp = compute_state_fp(st)
  end
  return changed
end

-- ============================================================================
-- SIGNAL ADAPTER 6: RAW VIEWPORT TEXT CAPTURE (Selected Pane Only, 0.5s)
-- ============================================================================

local function entry_in_milestones(st, target)
  if not target then return false end
  for i = 1, #st.milestones do
    if st.milestones[i] == target then return true end
  end
  return false
end

function M.ingest_frame(st, agent, raw_text, now_sec)
  if not st or type(raw_text) ~= "string" then return false end
  now_sec = now_sec or os.time()
  if not st.sampled then
    st.sampled = true
    st.first_sample_at = now_sec
    st.last_activity_at = st.last_activity_at or now_sec
    st.last_output_at = now_sec
  end
  st.last_sample_at = now_sec
  if not st.stream_source then st.stream_source = "tui" end

  if raw_text == st.last_raw then
    local flushed = flush_pending(st, now_sec)
    if flushed then st.fp = compute_state_fp(st) end
    return flushed
  end
  st.last_raw = raw_text
  st.frame_num = st.frame_num + 1

  local raw_lines = split_lines(raw_text)
  local cleaned = {}
  local non_spinner_lines = {}
  local has_spinner = false
  for i = 1, #raw_lines do
    local s = M.strip_controls(raw_lines[i])
    if s ~= "" then
      cleaned[#cleaned + 1] = s
      if has_spinner_prefix(s) or is_pure_spinner_line(s) then
        has_spinner = true
      else
        non_spinner_lines[#non_spinner_lines + 1] = s
      end
    end
  end
  if #cleaned > 0 then
    st.spinner_alive = has_spinner
  end

  local non_spinner_sig = table.concat(non_spinner_lines, "\n")
  local content_changed = (non_spinner_sig ~= "" and non_spinner_sig ~= st.last_non_spinner_raw)
  if content_changed then
    st.last_non_spinner_raw = non_spinner_sig
    st.last_output_at = now_sec
  end

  -- Reconcile per-CLI Typed Stream Blocks ONLY when non-spinner viewport content changed!
  -- Uses occurrence-indexed tail-aligned slot binding (like prev_frame_slots) so:
  --  (a) cross-frame result/detail additions update the exact bound block in place (#5),
  --  (b) repeated same-name/same-target calls stay distinct in chronological order (#6),
  --  (c) pending_reply flushes BEFORE any later independent block so order never inverts (#8).
  local block_changed = false
  if content_changed then
    local parsed_blocks = M.parse_tui(agent, raw_text, now_sec)
    if #parsed_blocks > 0 then
      local cur_totals = {}
      for bi = 1, #parsed_blocks do
        local b = parsed_blocks[bi]
        if b.type ~= "thinking" then
          local bk = block_dedup_key(b)
          cur_totals[bk] = (cur_totals[bk] or 0) + 1
        end
      end

      local prev_slots = st.prev_tui_slots
      local cur_slots = {}
      local seen_bk = {}
      local saw_prompt = nil
      local prev_pos = 0
      local prev_indices = {}
      local last_tool_raw_id, last_tool_actual_id = nil, nil

      for bi = 1, #parsed_blocks do
        local b = parsed_blocks[bi]
        if b.type ~= "thinking" then
          local raw_bid = b.id
          if b.type == "error_block" and b.tool_id and b.tool_id == last_tool_raw_id and last_tool_actual_id then
            b.tool_id = last_tool_actual_id
          end
          local bk = block_dedup_key(b)
          local sig = block_content_sig(b)
          local idx = (seen_bk[bk] or 0) + 1
          seen_bk[bk] = idx

          if b.type == "prompt_card" then
            saw_prompt = b
            st.latest_prompt_card = b
            st.latest_prompt_text = b.question
            st.latest_prompt_ts = now_sec
          end

          local prev_list = prev_slots and prev_slots[bk]
          local drop = (prev_list and #prev_list > cur_totals[bk]) and (#prev_list - cur_totals[bk]) or 0
          -- A visible intervening block can prove an older occurrence scrolled off
          -- even when the total number of equal commands has stayed constant.
          local prev_idx = (prev_indices[bk] or drop) + 1
          while prev_list and prev_list[prev_idx] and prev_list[prev_idx].pos <= prev_pos do
            prev_idx = prev_idx + 1
          end
          prev_indices[bk] = prev_idx
          local prev_slot = prev_list and prev_list[prev_idx]
          if prev_slot then prev_pos = prev_slot.pos end
          local slot_entry = { pos = bi, sig = sig, block = prev_slot and prev_slot.block or nil }

          if prev_slot ~= nil then
            if st.pending_reply and st.pending_reply.slot == prev_slot then st.pending_reply.slot = slot_entry end
            if prev_slot.sig ~= sig then
              if prev_slot.block ~= nil then
                local was_running = (prev_slot.block.type == "tool_call" and prev_slot.block.status == "running")
                local had_result = (prev_slot.block.type == "tool_call" and prev_slot.block.result ~= nil)
                if update_stream_block_in_place(prev_slot.block, b, now_sec) then
                  if prev_slot.block.type == "tool_call"
                    and ((was_running and prev_slot.block.status ~= "running")
                      or (not had_result and prev_slot.block.result ~= nil)
                      or prev_slot.block.status == "fail") then
                    st.thinking_open = false
                  end
                  block_changed = true
                  mark_activity(st, now_sec)
                end
              else
                if flush_pending_reply_now(st, b) then block_changed = true end
                local c, blk, merged = append_stream_block(st, b, now_sec, { is_new_invocation = true })
                slot_entry.block = blk
                if c then
                  if not merged and (b.type == "assistant_reply" or b.type == "error_block" or b.type == "prompt_card"
                    or (b.type == "tool_call" and (b.result ~= nil or b.status == "fail"))) then
                    st.thinking_open = false
                  end
                  block_changed = true
                  mark_activity(st, now_sec)
                end
              end
            end
          else
            -- Brand-new block occurrence in this frame!
            if b.type == "assistant_reply" and (st.cfg.dwell_sec or 0) > 0 then
              local pr = st.pending_reply
              local nk = step_key(b.text or "")
              local dwell = st.cfg.dwell_sec or 0
              if pr and #pr.key >= 4 and (nk:sub(1, #pr.key) == pr.key or nk:sub(-#pr.key) == pr.key)
                and not digit_boundary_conflict(pr.key, nk) then
                pr.block = b; pr.key = nk; pr.ts = now_sec; pr.slot = slot_entry
                if pr.first_ts and (now_sec - pr.first_ts) >= dwell then
                  pr.block.streaming = true
                  if flush_pending_reply_now(st) then block_changed = true end
                end
              elseif pr and #nk >= 4 and (pr.key:sub(1, #nk) == nk or pr.key:sub(-#nk) == nk)
                and not digit_boundary_conflict(nk, pr.key) then
                -- Ignore reverse truncation
                pr.slot = slot_entry
              else
                local tail_vis = (not pr) and last_visible_stream_block(st.stream_blocks) or nil
                local tail_rel = (tail_vis and tail_vis.type == "assistant_reply")
                  and reply_merge_relation(step_key(tail_vis.text or ""), nk) or nil
                if tail_rel == "shrink" then
                  slot_entry.block = tail_vis
                else
                  if flush_pending_reply_now(st) then block_changed = true end
                  st.pending_reply = { block = b, key = nk, ts = now_sec, first_ts = now_sec, slot = slot_entry }
                  -- Only close thinking on a genuinely new reply (not a continuation of an already-flushed streaming reply).
                  if tail_rel ~= "grow" then
                    st.thinking_open = false
                  end
                end
              end
            else
              -- Flush any pending reply BEFORE appending a later independent block!
              if flush_pending_reply_now(st, b) then block_changed = true end
              local c, blk, merged = append_stream_block(st, b, now_sec, { is_new_invocation = true })
              slot_entry.block = blk
              if c then
                if not merged and (b.type == "assistant_reply" or b.type == "error_block" or b.type == "prompt_card"
                  or (b.type == "tool_call" and (b.result ~= nil or b.status == "fail"))) then
                  st.thinking_open = false
                end
                block_changed = true
                mark_activity(st, now_sec)
              end
            end
          end

          if b.type == "tool_call" then
            last_tool_raw_id = raw_bid
            last_tool_actual_id = (slot_entry.block and slot_entry.block.id) or raw_bid
          end

          local slist = cur_slots[bk]
          if not slist then slist = {}; cur_slots[bk] = slist end
          slist[idx] = slot_entry
        end
      end
      if not saw_prompt then
        st.latest_prompt_card = nil
      end
      st.prev_tui_slots = cur_slots
    end
  end

  -- Track monotonic thinking phases outside content_changed so spinner-only frames still register,
  -- while 0.5s ticks, transient blank frames, and persistent bottom-spinner read batches never inflate.
  if #cleaned > 0 and has_spinner and not st.thinking_open then
    if record_thinking_phase(st, "tui", now_sec) then
      block_changed = true
    end
  end

  local flushed = flush_pending(st, now_sec)

  local l3 = M.classify_l3_viewport(raw_text)
  local l3_norm_msg = (l3.state == "working" and is_pure_spinner_line(l3.msg)) and "" or (l3.msg or "")
  local l3_changed = false
  if l3.state == "blocked" or l3.state == "error" or l3.state == "working" then
    if st.l3_state ~= l3.state or st.l3_kind ~= l3.kind or st.l3_norm_msg ~= l3_norm_msg then
      l3_changed = true
    end
    st.l3_state = l3.state
    st.l3_kind = l3.kind
    st.l3_msg = l3.msg
    st.l3_norm_msg = l3_norm_msg
    st.l3_miss_streak = 0
  else
    if st.l3_state == "working" then
      st.l3_miss_streak = st.l3_miss_streak + 1
      if st.l3_miss_streak >= (st.cfg.l3_downgrade_frames or 1) then
        st.l3_state = "unknown"
        st.l3_kind = nil
        st.l3_msg = ""
        st.l3_norm_msg = ""
        l3_changed = true
      end
    else
      if st.l3_state ~= l3.state or st.l3_kind ~= l3.kind or st.l3_norm_msg ~= l3_norm_msg then
        l3_changed = true
      end
      st.l3_state = l3.state
      st.l3_kind = l3.kind
      st.l3_msg = l3.msg
      st.l3_norm_msg = l3_norm_msg
    end
  end

  local n = #cleaned
  for i = 1, n do
    if i <= 3 or i >= n - 2 then
      local line = cleaned[i]
      local prev = st.edge_counts[line]
      if prev then
        st.edge_counts[line] = prev + 1
      else
        if st.edge_size >= M.MAX_EDGE_KEYS then
          st.edge_counts = {}
          st.edge_size = 0
        end
        st.edge_counts[line] = 1
        st.edge_size = st.edge_size + 1
      end
    end
  end

  local candidates = {}
  local cur_totals = {}
  for i = 1, n do
    local s = cleaned[i]
    local low = s:lower()
    local suppress = is_border_or_art_line(s)
      or is_pure_spinner_line(s)
      or is_generic_chrome(s)
      or is_prompt_input_echo(s, low)
      or is_diff_or_build_noise(s)
    if not suppress then
      local kind, cat, phase, body = classify_semantic(s, agent)
      if kind then
        local key = step_key(body)
        if body ~= "" and key ~= "" then
          candidates[#candidates + 1] = { key = key, text = body, kind = kind, category = cat, phase = phase }
          cur_totals[key] = (cur_totals[key] or 0) + 1
        end
      end
    end
  end

  if #candidates == 0 then
    if has_spinner and st.current_action == "" then
      st.current_phase = "thinking"
    end
    local any = flushed or l3_changed or block_changed
    if any then st.fp = compute_state_fp(st) end
    return any
  end

  local changed = flushed or l3_changed or block_changed
  local seen_in_frame = {}
  local prev_slots = st.prev_frame_slots
  local cur_slots = {}
  local newest_action_cand = nil

  for i = 1, #candidates do
    local c = candidates[i]
    local idx = (seen_in_frame[c.key] or 0) + 1
    seen_in_frame[c.key] = idx
    local prev_list = prev_slots and prev_slots[c.key]
    local drop = (prev_list and #prev_list > cur_totals[c.key]) and (#prev_list - cur_totals[c.key]) or 0
    local prev_slot = prev_list and prev_list[idx + drop]
    local bound_entry

    local function commit_candidate(cand)
      mark_activity(st, now_sec)
      if cand.kind == "prompt" then
        st.latest_prompt_text = cand.text
        st.latest_prompt_ts = now_sec
        return true, nil
      end
      if cand.kind == "error" then
        st.latest_error_text = cand.text
        st.latest_error_ts = now_sec
      end
      if cand.kind == "summary" and (st.cfg.dwell_sec or 0) > 0 then
        local ps = st.pending_summary
        if ps and (#ps.key >= 4 and (cand.key:sub(1, #ps.key) == ps.key or cand.key:sub(-#ps.key) == ps.key)) then
          ps.text = cand.text; ps.key = cand.key; ps.ts = now_sec
          return false, nil
        elseif ps and (#cand.key >= 4 and (ps.key:sub(1, #cand.key) == cand.key or ps.key:sub(-#cand.key) == cand.key)) then
          return false, nil
        elseif ps then
          upsert_milestone(st, ps.text, "summary", "info", "text", ps.ts)
        end
        st.pending_summary = { text = cand.text, key = cand.key, ts = now_sec }
        return false, nil
      end
      local status = (cand.kind == "error") and "fail"
        or (cand.kind == "result" and "ok" or "info")
      return upsert_milestone(st, cand.text, cand.category, status, "text", now_sec)
    end

    if prev_slot == nil then
      local c_changed, entry = commit_candidate(c)
      if c_changed then changed = true end
      bound_entry = entry
      if c.kind == "step" then newest_action_cand = c end
    elseif prev_slot.kind ~= c.kind then
      mark_activity(st, now_sec)
      local can_update = entry_in_milestones(st, prev_slot.entry)
        and prev_slot.entry.source == "text"
        and (prev_slot.entry.count or 1) == 1
      if can_update then
        local e = prev_slot.entry
        e.category = c.category
        e.status = (c.kind == "error") and "fail" or (c.kind == "result" and "ok" or "info")
        e.priority = PRIORITY[c.category] or e.priority
        e.text = c.text
        e.ts = now_sec
        e.frame_num = st.frame_num
        changed = true
        bound_entry = e
      else
        local c_changed, entry = commit_candidate(c)
        if c_changed then changed = true end
        bound_entry = entry
      end
    else
      bound_entry = prev_slot.entry
    end

    local slot_list = cur_slots[c.key]
    if not slot_list then slot_list = {}; cur_slots[c.key] = slot_list end
    slot_list[idx] = { kind = c.kind, entry = bound_entry }
  end
  st.prev_frame_slots = cur_slots

  if newest_action_cand then
    if update_current_action(st, newest_action_cand.text, newest_action_cand.phase, "text", now_sec, false) then
      changed = true
    end
  end

  if changed then st.fp = compute_state_fp(st) end
  return changed
end

-- ============================================================================
-- UNIFIED CANONICAL AGENT DIGEST + TYPED STREAM BLOCK IR BUILDER
-- ============================================================================

function M.build_digest(st, item, now_sec)
  item = type(item) == "table" and item or {}
  now_sec = now_sec or os.time()

  if st then flush_pending(st, now_sec) end

  local source = item.source or (st and st.l1_state and "L1" or "L3")
  local state = item.state or (st and (source == "L1" and st.l1_state or st.l3_state)) or "unknown"
  local kind = item.kind or (st and (source == "L1" and st.l1_kind or st.l3_kind))
  local exited
  if item.exited ~= nil then
    exited = (item.exited == true)
  else
    exited = (st ~= nil and st.exited == true)
  end
  local exit_code = exited and (item.exit_code ~= nil and item.exit_code or (st and st.exit_code)) or nil
  local pane_alive = (item.pane_alive ~= false)
  local subproc
  if item.subproc ~= nil then
    subproc = (item.subproc ~= "") and item.subproc or nil
  else
    subproc = (st and st.subproc ~= "") and st.subproc or nil
  end
  local raw_item_msg = item.msg
  if raw_item_msg == nil and st then
    raw_item_msg = (source == "L1") and st.l1_msg or st.l3_msg
  end
  local item_msg = M.strip_controls(raw_item_msg or "")

  if exited and (exit_code == nil or exit_code ~= 0) then
    state = "error"
  end

  if st then
    if st.last_seen_state ~= state then
      st.last_seen_state = state
      st.state_since = now_sec
    end
    if state == "done" or state == "idle" then
      if st.pending_summary then
        upsert_milestone(st, st.pending_summary.text, "summary", "info", "text", st.pending_summary.ts)
        st.pending_summary = nil
      end
      if st.pending_reply then
        st.pending_reply.block.streaming = false
        flush_pending_reply_now(st)
      end
      for i = 1, #st.stream_blocks do
        if st.stream_blocks[i].type == "assistant_reply" and st.stream_blocks[i].streaming then
          st.stream_blocks[i].streaming = false
        end
      end
    end
  end

  -- Freshness & silent-stall calculation (strictly gated on sampled == true and selection anchor).
  local silent_sec = 0
  local output_silent_sec = 0
  local silent_label = ""
  local fresh_status = "idle"
  local is_stalled = false
  local sampled = (st ~= nil and st.sampled == true)
  local spinner_alive = (st ~= nil and st.spinner_alive == true)

  if state == "working" then
    if not sampled then
      fresh_status = "unobserved"
    else
      local anchor = st.last_activity_at or st.first_sample_at or now_sec
      if st.first_sample_at and anchor < st.first_sample_at then anchor = st.first_sample_at end
      if st.selected_at and anchor < st.selected_at then anchor = st.selected_at end
      silent_sec = math.max(0, math.floor(now_sec - anchor))

      local out_anchor = st.last_output_at or st.first_sample_at or now_sec
      if st.first_sample_at and out_anchor < st.first_sample_at then out_anchor = st.first_sample_at end
      if st.selected_at and out_anchor < st.selected_at then out_anchor = st.selected_at end
      output_silent_sec = math.max(0, math.floor(now_sec - out_anchor))

      local has_build_subproc = subproc and BUILD_TEST_SUBPROCS[subproc:lower()] == true
      local threshold
      if has_build_subproc then
        threshold = st.cfg.stall_subproc_sec
      elseif spinner_alive then
        threshold = st.cfg.stall_spinner_sec
      else
        threshold = st.cfg.stall_frozen_sec
      end

      if silent_sec >= threshold then
        fresh_status = "stalled"
        is_stalled = true
        silent_label = M.format_coarse_duration(silent_sec)
      elseif silent_sec >= st.cfg.quiet_sec then
        fresh_status = "quiet"
        silent_label = M.format_coarse_duration(silent_sec)
      else
        fresh_status = "live"
      end
    end
  end

  -- Attention (Q3 — highest priority, never clipped; carries structured card!)
  local attention = {
    level = "none",
    kind = nil,
    reason = "",
    source = nil,
    since = nil,
    handoff = nil,
    card = nil,
  }

  local state_since = st and st.state_since or item.updated_at_sec
  if exited and (exit_code == nil or exit_code ~= 0) then
    local reason = (item_msg ~= "" and item_msg)
      or (st and st.exit_error)
      or ("Exited with code " .. tostring(exit_code or "?"))
    local handoff = pane_alive and "inspect" or "dismiss"
    attention.level = "error"
    attention.kind = "exited"
    attention.reason = reason
    attention.source = "exit"
    attention.since = state_since
    attention.handoff = handoff
    attention.card = {
      id = "err:" .. id_slug(reason),
      type = "error_block",
      kind = "exited",
      title = reason,
      exit_code = exit_code,
      handoff = handoff,
      ts = state_since,
      source = "exit",
    }
  elseif state == "blocked" then
    local akind = kind or "permission"
    local pcard = st and st.latest_prompt_card
    local reason
    if source == "L1" and item_msg ~= "" then
      reason = item_msg
    elseif pcard and pcard.question ~= "" then
      reason = pcard.question
    else
      reason = item_msg
    end
    if reason == "" and source ~= "L1" and st then reason = st.latest_prompt_text or "" end
    if reason == "" then reason = "Waiting for user input" end
    local opts = (pcard and pcard.options and #pcard.options > 0) and pcard.options or {}
    local cid = (pcard and pcard.id) or ("prompt:" .. id_slug(reason))
    attention.level = "action"
    attention.kind = akind
    attention.reason = reason
    attention.source = source
    attention.since = item.updated_at_sec or state_since
    attention.handoff = "respond"
    attention.card = {
      id = cid,
      type = "prompt_card",
      kind = akind,
      question = reason,
      options = opts,
      handoff = "respond",
      ts = attention.since,
      source = source,
    }
  elseif state == "error" then
    local akind = kind or "error"
    local reason = item_msg
    if reason == "" and st then reason = st.latest_error_text or "" end
    if reason == "" then reason = "Agent encountered an error" end
    local handoff = pane_alive and "inspect" or "dismiss"
    attention.level = "error"
    attention.kind = akind
    attention.reason = reason
    attention.source = source
    attention.since = item.updated_at_sec or state_since
    attention.handoff = handoff
    attention.card = {
      id = "err:" .. id_slug(reason),
      type = "error_block",
      kind = akind,
      title = reason,
      handoff = handoff,
      ts = attention.since,
      source = source,
    }
  elseif st and st.progress_error and state == "working" then
    attention.level = "error"
    attention.kind = "error"
    attention.reason = st.progress_error
    attention.source = "progress"
    attention.since = st.last_activity_at
    attention.handoff = "inspect"
    attention.card = {
      id = "err:" .. id_slug(st.progress_error),
      type = "error_block",
      kind = "error",
      title = st.progress_error,
      handoff = "inspect",
      ts = st.last_activity_at,
      source = "progress",
    }
  elseif st and source ~= "L1" and st.notify_attention and state ~= "done" and state ~= "idle" then
    local na = st.notify_attention
    local handoff = na.level == "action" and "respond" or "inspect"
    attention = {
      level = na.level,
      kind = na.kind,
      reason = na.reason,
      source = "notify",
      since = na.since,
      handoff = handoff,
      card = na.level == "action" and {
        id = "prompt:" .. id_slug(na.reason),
        type = "prompt_card",
        kind = na.kind,
        question = na.reason,
        options = {},
        handoff = "respond",
        ts = na.since,
        source = "notify",
      } or {
        id = "err:" .. id_slug(na.reason),
        type = "error_block",
        kind = na.kind,
        title = na.reason,
        handoff = "inspect",
        ts = na.since,
        source = "notify",
      },
    }
  elseif is_stalled then
    local why = spinner_alive and "No progress (spinner only)"
      or (subproc and ("No output from " .. subproc) or "No output")
    attention.level = "warn"
    attention.kind = "silent_stall"
    attention.reason = string.format("%s for %s", why, silent_label)
    attention.source = "stall"
    attention.since = st and st.last_activity_at or nil
    attention.handoff = "check"
  end

  -- Current Activity (Q1)
  local cur_action = ""
  local cur_phase = state
  local raw_ms = (st and st.milestones) or {}
  if state == "working" then
    if st and st.current_action ~= "" then
      cur_action = st.current_action
      cur_phase = (st.current_phase and st.current_phase ~= "unknown") and st.current_phase or "running"
    elseif item_msg ~= "" and not is_pure_spinner_line(item_msg) then
      cur_action = item_msg
      cur_phase = "running"
    elseif subproc then
      cur_action = "Running " .. subproc
      cur_phase = BUILD_TEST_SUBPROCS[subproc:lower()] and "testing" or "running"
    elseif spinner_alive then
      cur_action = "Thinking"
      cur_phase = "thinking"
    else
      cur_action = "Working"
      cur_phase = "running"
    end
  elseif state == "blocked" then
    cur_phase = "waiting"
    cur_action = attention.reason
  elseif state == "error" then
    cur_phase = "error"
    cur_action = attention.reason
  elseif state == "done" then
    cur_phase = "done"
    if item_msg ~= "" and not GENERIC_L1_MSGS[item_msg:lower()] then
      cur_action = item_msg
    elseif #raw_ms > 0 then
      cur_action = raw_ms[#raw_ms].text
    else
      cur_action = "Turn completed"
    end
  elseif state == "idle" then
    cur_phase = "idle"
    if item_msg ~= "" and not GENERIC_L1_MSGS[item_msg:lower()] then
      cur_action = item_msg
    else
      cur_action = "Ready — waiting for prompt"
    end
  else
    cur_phase = "unknown"
    if st and st.current_action ~= "" then
      cur_action = st.current_action
    elseif item_msg ~= "" and not is_pure_spinner_line(item_msg) then
      cur_action = item_msg
    else
      cur_action = "Observing pane"
    end
  end

  local progress_copy = nil
  if st and st.progress then
    progress_copy = { pct = st.progress.pct, state = st.progress.state }
  end

  -- Build chronological Typed Stream Blocks (filtered for L1 authority, plus live thinking without per-sec timer!)
  -- Simultaneously aggregate exact turn-level summary counts BEFORE merge_consec_reads folds display copies.
  local blocks = {}
  local raw_blocks = (st and st.stream_blocks) or {}
  local last_running_tc_idx = nil
  local turn_settled = (state == "done" or state == "idle")
  local ev = (st and st.evicted_summary) or nil
  local sum_thinking = (ev and ev.thinking) or 0
  local sum_tools_ok = (ev and ev.tools_ok) or 0
  local sum_tools_fail = (ev and ev.tools_fail) or 0
  local sum_tools_running = (ev and ev.tools_running) or 0
  if turn_settled and sum_tools_running > 0 then
    sum_tools_ok = sum_tools_ok + sum_tools_running
    sum_tools_running = 0
  end
  local active_tool_label = nil
  local sum_replies, sum_errors, sum_prompts = 0, 0, 0

  for i = 1, #raw_blocks do
    local b = raw_blocks[i]
    if b.type == "thinking_phase" then
      sum_thinking = sum_thinking + 1
    else
      -- Under L1 idle/done authority, never surface stale TUI prompt_cards.
      local suppress_stale = (source == "L1" and (state == "idle" or state == "done") and b.type == "prompt_card")
      if not suppress_stale then
        if b.type == "tool_call" then
          local n = b.count or 1
          if b.status == "fail" then
            sum_tools_fail = sum_tools_fail + n
          elseif b.status == "running" and not turn_settled then
            sum_tools_running = sum_tools_running + n
            active_tool_label = (b.target and b.target ~= "") and ((b.name or "Tool") .. " " .. b.target) or (b.name or "Tool")
          else
            sum_tools_ok = sum_tools_ok + n
          end
        elseif b.type == "assistant_reply" then
          sum_replies = sum_replies + 1
        elseif b.type == "error_block" then
          sum_errors = sum_errors + 1
        elseif b.type == "prompt_card" then
          sum_prompts = sum_prompts + 1
        end

        local copy_items
        if b.items then
          copy_items = {}
          for j = 1, #b.items do copy_items[j] = b.items[j] end
        end
        local copy_lines
        if b.lines then
          copy_lines = {}
          for j = 1, #b.lines do copy_lines[j] = b.lines[j] end
        end
        local copy_opts
        if b.options then
          copy_opts = {}
          for j = 1, #b.options do copy_opts[j] = b.options[j] end
        end
        local out_b = {
          id = b.id,
          type = b.type,
          name = b.name,
          target = b.target,
          status = b.status,
          result = b.result,
          detail = b.detail,
          count = b.count,
          items = copy_items,
          text = b.text,
          lines = copy_lines,
          streaming = b.streaming,
          kind = b.kind,
          question = b.question,
          options = copy_opts,
          title = b.title,
          tool_id = b.tool_id,
          exit_code = b.exit_code,
          handoff = b.handoff,
          ts = b.ts,
          source = b.source,
        }
        -- Fold only display copies. Every invocation retains its own identity
        -- and result slot so a late failure can split an exploration group.
        local prev = blocks[#blocks]
        if st and st.cfg.merge_consec_reads and b.type == "tool_call" and is_exploration_tool(b.name)
          and b.status == "ok" and prev and prev.name == b.name and prev.status == "ok"
          and prev.items and copy_items then
          prev.items[#prev.items + 1] = copy_items[1]
          prev.count = #prev.items
          prev.target = format_exploration_target(prev.items)
          prev.result = tostring(prev.count) .. (b.name == "Search" and " queries" or " files")
          prev.detail = table.concat(prev.items, ", ")
          prev.ts = b.ts
        else
          blocks[#blocks + 1] = out_b
          if out_b.type == "tool_call" and out_b.status == "running" then
            last_running_tc_idx = #blocks
          end
        end
      end
    end
  end
  local sum_tools_total = sum_tools_ok + sum_tools_fail + sum_tools_running
  local sum_thinking_active = (state == "working" and spinner_alive and not is_stalled)
  if sum_thinking_active and sum_thinking < 1 then
    sum_thinking = 1
  end
  local summary = {
    thinking = {
      count = sum_thinking,
      active = sum_thinking_active,
    },
    tools = {
      total = sum_tools_total,
      ok = sum_tools_ok,
      fail = sum_tools_fail,
      running = sum_tools_running,
      active_label = active_tool_label,
    },
    replies = sum_replies,
    errors = sum_errors,
    prompts = sum_prompts,
  }
  -- Attach structured progress to the active running tool_call if present.
  if progress_copy and last_running_tc_idx then
    blocks[last_running_tc_idx].progress = progress_copy
  end
  -- Append active thinking block when working with spinner alive (NO per-second elapsed timer!).
  if state == "working" and spinner_alive then
    blocks[#blocks + 1] = {
      id = "thinking:live",
      type = "thinking",
      text = (cur_action ~= "" and cur_action ~= "Thinking") and cur_action or "Thinking",
      active = true,
      phase = cur_phase,
      ts = st and st.last_activity_at or state_since,
      source = "tui",
    }
  end

  -- Canonical newest-first milestones (backward-compatible projection, omitting Hero duplicate).
  local hero_dedup_key = ""
  if state == "done" or state == "error" or state == "blocked" then
    local hero_text = (attention.level ~= "none" and attention.reason ~= "") and attention.reason or cur_action
    hero_dedup_key = step_key(hero_text)
  end
  local milestones = {}
  for i = #raw_ms, 1, -1 do
    local m = raw_ms[i]
    local is_dup_hero = (hero_dedup_key ~= "" and (m.count or 1) == 1 and step_key(m.text) == hero_dedup_key)
    if not is_dup_hero then
      local copy_items
      if m.items then
        copy_items = {}
        for j = 1, #m.items do copy_items[j] = m.items[j] end
      end
      milestones[#milestones + 1] = {
        id = m.id,
        category = m.category,
        status = m.status,
        text = m.text,
        count = m.count or 1,
        items = copy_items,
        priority = m.priority or 2,
        source = m.source,
        ts = m.ts,
      }
    end
  end

  local stream_source = (st and st.stream_source) or (sampled and "tui" or source)

  -- Canonical Fingerprint: driven strictly by coarsened silent_label & block content (zero 1s churn!).
  local fp_parts = {
    state,
    exited and "1" or "0",
    tostring(exit_code or ""),
    pane_alive and "1" or "0",
    attention.level,
    tostring(attention.kind or ""),
    attention.reason,
    tostring(attention.handoff or ""),
    attention.card and (attention.card.id .. ":" .. tostring(#(attention.card.options or {}))) or "",
    cur_phase,
    cur_action,
    progress_copy and (tostring(progress_copy.pct or "") .. ":" .. tostring(progress_copy.state or "")) or "",
    fresh_status,
    silent_label,
    tostring(subproc or ""),
    item.unread and "1" or "0",
    stream_source,
    st and st.bound_session_id or "",
    string.format("sum:%d:%d:%d:%d:%d:%d:%s:%d:%d:%d",
      summary.thinking.count, summary.thinking.active and 1 or 0,
      summary.tools.total, summary.tools.ok, summary.tools.fail, summary.tools.running,
      tostring(summary.tools.active_label or ""),
      summary.replies, summary.errors, summary.prompts),
  }
  for i = 1, #blocks do
    local b = blocks[i]
    fp_parts[#fp_parts + 1] = b.id .. ":" .. b.type .. ":" .. tostring(b.name or b.kind or "")
      .. ":" .. tostring(b.status or "")
      .. ":" .. tostring(b.count or 1)
      .. ":" .. tostring(b.target or b.text or b.question or b.title or "")
      .. ":" .. block_content_sig(b)
  end
  for i = 1, #milestones do
    local m = milestones[i]
    fp_parts[#fp_parts + 1] = "m:" .. m.category .. ":" .. m.status .. ":" .. m.text
  end
  local fp = table.concat(fp_parts, "\31")

  local totals = st and st.totals or { reads = 0, edits = 0, commands = 0, results = 0, errors = 0, replies = 0 }
  return {
    attention = attention,
    current = {
      state = state,
      exited = exited,
      exit_code = exit_code,
      phase = cur_phase,
      action = cur_action,
      detail = subproc,
      progress = progress_copy,
      source = (st and st.current_source) or source,
      since = (st and st.current_since) or state_since,
    },
    blocks = blocks,
    summary = summary,
    milestones = milestones,
    totals = {
      reads = totals.reads or 0,
      edits = totals.edits or 0,
      commands = totals.commands or 0,
      results = totals.results or 0,
      errors = totals.errors or 0,
      replies = totals.replies or 0,
    },
    freshness = {
      state_since = state_since,
      last_activity_at = st and st.last_activity_at or nil,
      last_output_at = st and st.last_output_at or nil,
      last_sample_at = st and st.last_sample_at or nil,
      last_bell_at = st and st.last_bell_at or nil,
      silent_sec = silent_sec,
      output_silent_sec = output_silent_sec,
      silent_label = silent_label,
      status = fresh_status,
      spinner_alive = spinner_alive,
      subproc = subproc,
      sampled = sampled,
    },
    meta = {
      agent = item.agent or "",
      source = source,
      stream_source = stream_source,
      bound_session_id = st and st.bound_session_id or nil,
      cwd = item.cwd or "",
      pid = item.pid,
      unread = item.unread == true,
      pane_alive = pane_alive,
      fp = fp,
    },
  }
end

function M.fingerprint(st, item, now_sec)
  if item ~= nil then
    return M.build_digest(st, item, now_sec).meta.fp
  end
  return (st and st.fp) or ""
end

-- Chronological clean milestone/step text projection for snapshot.items[*].steps compatibility.
function M.steps_list(st, item, now_sec)
  if not st then return {} end
  if now_sec then flush_pending(st, now_sec) end
  local out = {}
  for i = 1, #st.milestones do
    out[#out + 1] = st.milestones[i].text
  end
  if item and st.pending_summary and (item.state == "done" or item.state == "idle") then
    out[#out + 1] = st.pending_summary.text
  end
  return out
end

local function shorten_path_token(tok, target_w)
  local prefix = ""
  local rest = tok
  if rest:sub(1, 2) == "~/" then
    prefix = "~"
    rest = rest:sub(3)
  elseif rest:sub(1, 1) == "/" then
    prefix = ""
    rest = rest:sub(2)
  else
    return tok
  end
  local parts = {}
  for seg in rest:gmatch("[^/]+") do
    parts[#parts + 1] = seg
  end
  if #parts < 3 then return tok end
  local root = (prefix == "~") and "~/" or ("/" .. parts[1] .. "/")
  local base = parts[#parts]
  local parent = parts[#parts - 1]
  local cand1 = root .. "…/" .. parent .. "/" .. base
  if text_width(cand1) <= target_w then return cand1 end
  local cand2 = root .. "…/" .. base
  if text_width(cand2) < text_width(tok) then return cand2 end
  return cand1
end

function M.shorten_path_in_text(text, max_w, home_dir)
  local out = M.strip_controls(text)
  if type(home_dir) == "string" and home_dir ~= "" then
    local h = home_dir:gsub("/+$", "")
    if h ~= "" then
      local esc_h = h:gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1")
      out = out:gsub(esc_h .. "/", "~/")
      if out == h then out = "~" end
    end
  end
  if not max_w or max_w <= 0 then return "" end
  if text_width(out) <= max_w then return out end
  local budget = math.max(12, max_w - 8)
  out = out:gsub("(~/%S+)", function(tok) return shorten_path_token(tok, budget) end)
  if text_width(out) > max_w then
    out = out:gsub("(/[^%s:;,]+)", function(tok) return shorten_path_token(tok, budget) end)
  end
  if text_width(out) <= max_w then return out end
  return text_truncate(out, max_w, "…")
end

return M
