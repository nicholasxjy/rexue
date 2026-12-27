-- Pure-Lua control-sequence sanitizer, TUI denoiser, high-signal step extractor,
-- bounded ring buffer, and single-line smart path truncator for Rexue Agents.
local M = {}

M.MAX_STEPS = 8
M.MAX_EDGE_KEYS = 64

local ESC = string.char(27)
local BEL = string.char(7)

local SPINNER_PREFIXES = {
  "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏",
  "⣾", "⣽", "⣻", "⢿", "⡿", "⣟", "⣯", "⣷",
  "◴", "◷", "◶", "◵", "◐", "◓", "◑", "◒",
}

local BULLET_PREFIXES = {
  "⏺", "▸", "▾", "→", "┃", "•", "└", "⎿", "│", "·",
}

-- Box-drawing / block-art UTF-8 literals (never place multi-byte UTF-8 inside Lua [...]).
local ART_LITERALS = {
  "─", "━", "│", "┃", "┌", "┐", "└", "┘", "├", "┤", "┬", "┴", "┼",
  "╭", "╮", "╰", "╯", "═", "║", "╔", "╗", "╚", "╝", "╠", "╣", "╦", "╩", "╬",
  "▀", "▁", "▂", "▃", "▄", "▅", "▆", "▇", "█", "▉", "▊", "▋", "▌", "▍", "▎", "▏",
  "▐", "░", "▒", "▓", "╹", "╻", "╺", "╸", "╾", "╿",
}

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
  "^bash%(", "^search%(", "^read ", "^edit ", "^grep ", "^bash ", "^%$ ",
}

local function text_width(s)
  if type(rex) == "table" and type(rex.text) == "table" and type(rex.text.width) == "function" then
    return rex.text.width(s)
  end
  return #s
end

local function text_truncate(s, max_w, suffix)
  if type(rex) == "table" and type(rex.text) == "table" and type(rex.text.truncate) == "function" then
    return rex.text.truncate(s, max_w, suffix or "…")
  end
  if #s <= max_w then return s end
  if max_w <= 1 then return "…" end
  return s:sub(1, max_w - 1) .. "…"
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

function M.strip_controls(s)
  if type(s) ~= "string" then return "" end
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
  -- Remaining C0/DEL control bytes -> space
  s = s:gsub("[%c]", " ")
  s = s:gsub("%s+", " ")
  s = s:gsub("^%s+", ""):gsub("%s+$", "")
  return s
end

function M.strip_spinner_and_timer(s)
  local out = strip_utf8_prefixes(s or "", SPINNER_PREFIXES, true)
  out = out:gsub("%s*%(%s*%d+%.?%d*%s*[smh][^%)]*%)$", "")
  local low = out:lower()
  if not low:match("%s+in%s+%d+%.?%d*[smh]$")
    and not low:match("%s+for%s+%d+%.?%d*[smh]$")
    and not low:match("%s+took%s+%d+%.?%d*[smh]$")
    and not low:match("%s+after%s+%d+%.?%d*[smh]$") then
    out = out:gsub("%s+%d+%.?%d*[smh]$", "")
  end
  out = out:gsub("%s+$", "")
  return out
end

local function split_lines(text)
  local out = {}
  for line in (text .. "\n"):gmatch("([^\r\n]*)\r?\n") do
    out[#out + 1] = line
  end
  return out
end

local function starts_with_any(s, list)
  for i = 1, #list do
    local p = list[i]
    if s:sub(1, #p) == p then return true end
  end
  return false
end

local function is_border_or_art_line(s)
  if s == "" then return true end
  -- Divider rule with tiny centered/right label, e.g. "──── ctx 29% ──"
  local rule_dash = "─"
  local rule_heavy = "━"
  local rule_dbl = "═"
  if (s:sub(1, #rule_dash * 4) == string.rep(rule_dash, 4) and s:sub(-#rule_dash * 2) == string.rep(rule_dash, 2))
    or (s:sub(1, #rule_heavy * 4) == string.rep(rule_heavy, 4) and s:sub(-#rule_heavy * 2) == string.rep(rule_heavy, 2))
    or (s:sub(1, #rule_dbl * 4) == string.rep(rule_dbl, 4) and s:sub(-#rule_dbl * 2) == string.rep(rule_dbl, 2)) then
    return true
  end
  local rem = s
  for i = 1, #ART_LITERALS do
    rem = rem:gsub(ART_LITERALS[i], "")
  end
  rem = rem:gsub("[%-%=_~*·•|%s]+", "")
  return rem == ""
end

local function is_pure_spinner_line(s)
  local low = M.strip_spinner_and_timer(s):lower()
  low = low:gsub("%.+$", "")
  if low:sub(-#"…") == "…" then
    low = low:sub(1, -#("…") - 1)
  end
  low = low:gsub("%s+$", "")
  return low == "thinking" or low == "working" or low == "running"
    or low == "searching" or low == "generating" or low == "streaming"
    or low == "loading" or low == ""
end

local function is_generic_chrome(s)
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
  for i = 1, #CHROME_HINTS do
    if low:find(CHROME_HINTS[i], 1, true) then
      if not low:find("allow", 1, true) and not low:find("trust", 1, true) and not low:find("[y/n]", 1, true) then
        return true
      end
    end
  end
  -- Token / context / quota / MCP status bars
  if (low:find("in:", 1, true) and low:find("out:", 1, true))
    or (low:find("context ", 1, true) and low:find("/200k", 1, true))
    or (low:find("mcp ", 1, true) and low:find("servers", 1, true))
    or (low:find("model:", 1, true) and low:find("cwd:", 1, true)) then
    return true
  end
  -- opencode / grok / Nerd-Font status & model chrome (must run before CLI glyph cues!)
  if (s:find("⊙", 1, true) and low:find("/mcps", 1, true))
    or low:match("grok%-%d+%.%d+")
    or low:match("^grok build%s+%d+")
    or (low:find("build auto", 1, true) and s:find("·", 1, true))
    or ((low:find("· xhigh", 1, true) or low:find("· high", 1, true) or low:find("· medium", 1, true) or low:find("· low", 1, true))
        and s:find("·", 1, true))
    or (s:find("✓", 1, true) and low:find("server", 1, true) and s:find("○", 1, true) and low:find("ui", 1, true))
    or ((s:find("󰉋", 1, true) or s:find("", 1, true)) and s:find("|", 1, true)) then
    return true
  end
  -- Boxed header banners like "│ ~/projects/app │" or "│ Claude Code v2.1 │"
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
    local w = words[i]
    if low:find(w, 1, true) then return true end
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
end

local function is_permission_prompt(low)
  return is_explicit_permission_phrase(low)
    or low:find("[y/n]", 1, true)
    or low:find("(y/n)", 1, true)
end

local function is_prompt_input_echo(s, low)
  local has_prefix = (s:sub(1, 1) == ">" and not s:match("^>[=>]"))
    or starts_with_any(s, { "❯", "›" })
  if not has_prefix then return false end
  return not is_explicit_permission_phrase(low)
end

local function classify_step(s, agent)
  local low = s:lower()
  -- Error / failure signals (exclude zero-failure summaries such as "0 failed").
  local nonzero_failed = low
    :gsub("%f[%d]0%s+failed%f[%W]", "")
    :gsub("failed%s*[:=]%s*0%f[%W]", "")
    :find("failed", 1, true) ~= nil
  if low:find("error[", 1, true) or low:match("^error:") or low:match("^fatal:") or low:match("^panic:")
    or low:find("fail:", 1, true) or nonzero_failed
    or low:find("assertionerror", 1, true) or low:find("traceback", 1, true) then
    return "error"
  end
  -- Permission / prompt signals
  if is_permission_prompt(low) then
    return "prompt"
  end
  -- Result signals
  if low:find("passed", 1, true) or low:match("all %d+ tests ok")
    or low:find("test result:", 1, true) or low:match("^done!")
    or low:match("%d+ more actions") then
    return "result"
  end
  -- Generic action/tool verbs (after stripping safe UTF-8 bullet prefixes)
  local body = strip_utf8_prefixes(M.strip_spinner_and_timer(s), BULLET_PREFIXES, true)
  local body_low = body:lower()
  for i = 1, #STEP_VERBS do
    if body_low:match(STEP_VERBS[i]) then
      return "step"
    end
  end
  -- Controlled thin per-CLI cues (only run after chrome filtering above)
  if agent == "claude" and starts_with_any(s, { "⏺", "⎿" }) then
    return "step"
  elseif agent == "agy" and starts_with_any(s, { "▸", "▾" }) then
    return "step"
  elseif agent == "pi" and starts_with_any(s, { "→" }) then
    return "step"
  elseif agent == "codex" and starts_with_any(s, { "• ", "└ " }) then
    return "step"
  elseif agent == "opencode" and starts_with_any(s, { "┃" }) and has_word_cue(body_low, OPENCODE_VERBS) then
    return "step"
  end
  -- Meaningful CJK progress/conclusion lines (skip quoted user prompt echoes and box lines)
  if s:find("[\228-\233][\128-\191][\128-\191]")
    and text_width(body) >= 8
    and not starts_with_any(s, { ">", "│" }) then
    return "summary"
  end
  return nil
end

local function step_key(s)
  local clean = strip_utf8_prefixes(M.strip_spinner_and_timer(s), BULLET_PREFIXES, true)
  return clean:lower():gsub("%s+", " "):gsub("^[^%w\128-\255]+", ""):gsub("%s+$", "")
end

local function recompute_fp(st)
  local parts = {}
  for i = 1, #st.ring do
    local e = st.ring[i]
    parts[#parts + 1] = e.kind .. "\31" .. e.text
  end
  st.fp = table.concat(parts, "\30")
end

M.is_pure_spinner = is_pure_spinner_line
M.step_key = step_key
M.has_spinner_prefix = function(s)
  return type(s) == "string" and starts_with_any(s, SPINNER_PREFIXES)
end
M.is_prompt_input_echo = function(s)
  local cleaned = M.strip_controls(s)
  if cleaned == "" then return false end
  return is_prompt_input_echo(cleaned, cleaned:lower())
end

function M.new_state()
  return {
    ring = {},
    edge_counts = {},
    edge_size = 0,
    frame_num = 0,
    last_raw = nil,
    prev_frame_counts = nil,
    last_l1_sig = nil,
    fp = "",
  }
end

function M.fingerprint(st)
  return (st and st.fp) or ""
end

local function push_entry(st, text, kind, source, now_sec, fixed_key)
  local clean = M.strip_controls(text)
  if clean == "" then return false end
  local key = fixed_key or step_key(clean)
  if key == "" then return false end
  local old_fp = st.fp
  local n = #st.ring
  if fixed_key then
    -- Update fixed-key entries (such as "__progress__") in place within the recent window.
    for i = n, math.max(1, n - 3), -1 do
      local cur = st.ring[i]
      if cur.key == key then
        if cur.text ~= clean or cur.kind ~= kind then
          cur.text = clean
          cur.kind = kind
          cur.source = source
          cur.ts = now_sec
          recompute_fp(st)
          return st.fp ~= old_fp
        end
        return false
      end
    end
  elseif n > 0 and st.ring[n].key == key then
    local cur = st.ring[n]
    if cur.text ~= clean or cur.kind ~= kind then
      cur.text = clean
      cur.kind = kind
      cur.source = source
      cur.ts = now_sec
      recompute_fp(st)
      return st.fp ~= old_fp
    end
    return false
  end
  st.ring[n + 1] = {
    key = key,
    text = clean,
    kind = kind or "step",
    source = source or "text",
    ts = now_sec,
  }
  while #st.ring > M.MAX_STEPS do
    table.remove(st.ring, 1)
  end
  recompute_fp(st)
  return st.fp ~= old_fp
end

function M.push_anchor(st, text, kind, source, now_sec)
  if not st then return false end
  local fixed_key = (source == "progress") and "__progress__" or nil
  return push_entry(st, text, kind or "L1", source or "L1", now_sec, fixed_key)
end

function M.ingest_frame(st, agent, raw_text, now_sec)
  if not st or type(raw_text) ~= "string" then return false end
  if raw_text == st.last_raw then return false end
  st.last_raw = raw_text
  st.frame_num = st.frame_num + 1

  local raw_lines = split_lines(raw_text)
  local cleaned = {}
  for i = 1, #raw_lines do
    local s = M.strip_controls(raw_lines[i])
    if s ~= "" then cleaned[#cleaned + 1] = s end
  end

  local edge_this_frame = {}
  local n = #cleaned
  for i = 1, n do
    if i <= 3 or i >= n - 2 then
      local line = cleaned[i]
      edge_this_frame[line] = true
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
  local cur_counts = {}
  for i = 1, n do
    local s = cleaned[i]
    local low = s:lower()
    local suppress = is_border_or_art_line(s)
      or is_pure_spinner_line(s)
      or is_generic_chrome(s)
      or is_prompt_input_echo(s, low)
      or is_diff_or_build_noise(s)
    if not suppress then
      local kind = classify_step(s, agent)
      if kind then
        local body = strip_utf8_prefixes(M.strip_spinner_and_timer(s), BULLET_PREFIXES, true)
        local key = step_key(body)
        if body ~= "" and key ~= "" then
          candidates[#candidates + 1] = { key = key, text = body, kind = kind }
          cur_counts[key] = (cur_counts[key] or 0) + 1
        end
      end
    end
  end

  -- Guard against transient blank alt-screen redraws wiping the previous frame diff baseline.
  if #candidates == 0 then
    return false
  end

  local changed = false
  local seen_in_frame = {}
  local prev_counts = st.prev_frame_counts
  for i = 1, #candidates do
    local c = candidates[i]
    local idx = (seen_in_frame[c.key] or 0) + 1
    seen_in_frame[c.key] = idx
    local prev_n = (prev_counts and prev_counts[c.key]) or 0
    if idx > prev_n then
      if push_entry(st, c.text, c.kind, "text", now_sec) then
        changed = true
      end
    end
  end
  st.prev_frame_counts = cur_counts
  return changed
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
