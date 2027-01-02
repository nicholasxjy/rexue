-- Pure-Lua defensive VT/SGR parser, viewport calculator, and strictly clipped
-- rex.tui sub-rectangle renderer for Rexue Agents Live Message view.
local M = {}

local MAX_STYLE_CACHE = 512
local MAX_CUF_SPACES = 512

local style_cache = {}
local style_cache_count = 0

local function clear_style_cache_if_full()
  if style_cache_count >= MAX_STYLE_CACHE then
    style_cache = {}
    style_cache_count = 0
  end
end

local function color_key(c)
  if c == nil then return "_" end
  if type(c) == "table" then
    return tostring(c.light or "") .. "/" .. tostring(c.dark or "")
  end
  return tostring(c)
end

local function make_style(st, default_fg, default_bg)
  if not (type(rex) == "table" and type(rex.tui) == "table" and type(rex.tui.style) == "function") then
    return nil
  end
  local fg = (st and st.fg ~= nil) and st.fg or default_fg
  local bg = (st and st.bg ~= nil) and st.bg or default_bg
  local bold = st and st.bold or false
  local dim = st and st.dim or false
  local italic = st and st.italic or false
  local underline = st and st.underline or false
  local strike = st and st.strike or false
  local reverse = st and st.reverse or false
  local has_any = fg ~= nil or bg ~= nil or bold or dim or italic
    or underline or strike or reverse
  if not has_any then return nil end
  local key = table.concat({
    color_key(fg), color_key(bg),
    bold and "1" or "0",
    dim and "1" or "0",
    italic and "1" or "0",
    underline and "1" or "0",
    strike and "1" or "0",
    reverse and "1" or "0",
  }, "|")
  local cached = style_cache[key]
  if cached ~= nil then
    return cached ~= false and cached or nil
  end
  local spec = {}
  if fg ~= nil then spec.fg = fg end
  if bg ~= nil then spec.bg = bg end
  if bold then spec.bold = true end
  if dim then spec.dim = true end
  if italic then spec.italic = true end
  if underline then spec.underline = true end
  if strike then spec.strikethrough = true end
  if reverse then spec.reverse = true end
  clear_style_cache_if_full()
  local ok, obj = pcall(rex.tui.style, spec)
  if ok and obj ~= nil then
    style_cache[key] = obj
    style_cache_count = style_cache_count + 1
    return obj
  end
  style_cache[key] = false
  style_cache_count = style_cache_count + 1
  return nil
end

local function text_width(s)
  if type(rex) == "table" and type(rex.text) == "table" and type(rex.text.width) == "function" then
    return rex.text.width(s)
  end
  local w = 0
  local i, len = 1, #s
  while i <= len do
    local b = s:byte(i)
    local slen = (b >= 0xF0 and 4) or (b >= 0xE0 and 3) or (b >= 0xC0 and 2) or 1
    if slen >= 3 then w = w + 2 else w = w + 1 end
    i = i + slen
  end
  return w
end

local function text_truncate(s, max_w)
  if max_w <= 0 then return "" end
  if type(rex) == "table" and type(rex.text) == "table" and type(rex.text.truncate) == "function" then
    return rex.text.truncate(s, max_w, "")
  end
  local out = {}
  local w = 0
  local i, len = 1, #s
  while i <= len do
    local b = s:byte(i)
    local slen = (b >= 0xF0 and 4) or (b >= 0xE0 and 3) or (b >= 0xC0 and 2) or 1
    local ch = s:sub(i, i + slen - 1)
    local cw = text_width(ch)
    if w + cw > max_w then break end
    out[#out + 1] = ch
    w = w + cw
    i = i + slen
  end
  return table.concat(out)
end

local function hex2(n)
  n = math.max(0, math.min(255, math.floor(n or 0)))
  return string.format("%02x", n)
end

local function reset_sgr(s)
  s.fg, s.bg = nil, nil
  s.bold, s.dim, s.italic = false, false, false
  s.underline, s.strike, s.reverse = false, false, false
end

local function clone_sgr(s)
  return {
    fg = s.fg, bg = s.bg,
    bold = s.bold, dim = s.dim, italic = s.italic,
    underline = s.underline, strike = s.strike, reverse = s.reverse,
  }
end

local function same_sgr(a, b)
  return a.fg == b.fg and a.bg == b.bg
    and a.bold == b.bold and a.dim == b.dim and a.italic == b.italic
    and a.underline == b.underline and a.strike == b.strike and a.reverse == b.reverse
end

-- Parse canonical Ghostty SGR parameter lists (supports ';' and ':' subparams).
-- Note: Rex's rex.tui renderer drops undercurl (4:3) and blink (5/6), and does not
-- support underline color (58). Undercurl degrades cleanly to underline so wavy
-- diagnostics/spell marks stay visible.
local function apply_sgr(s, params)
  if params == "" then
    reset_sgr(s)
    return
  end
  local tokens = {}
  for tok in (params .. ";"):gmatch("([^;]*);") do
    tokens[#tokens + 1] = tok
  end
  local i = 1
  while i <= #tokens do
    local tok = tokens[i]
    if tok == "" then
      reset_sgr(s)
    elseif tok:find(":", 1, true) then
      local subs = {}
      for part in (tok .. ":"):gmatch("([^:]*):") do
        subs[#subs + 1] = part
      end
      local head = tonumber(subs[1]) or 0
      if head == 4 then
        local mode = tonumber(subs[2]) or 0
        s.underline = (mode >= 1 and mode <= 5)
      elseif head == 38 or head == 48 then
        local kind = tonumber(subs[2])
        local color
        if kind == 5 and subs[3] and subs[3] ~= "" then
          local idx = tonumber(subs[3])
          if idx and idx >= 0 and idx <= 255 then color = math.floor(idx) end
        elseif kind == 2 then
          local r, g, b
          if #subs >= 6 then
            r, g, b = tonumber(subs[4]), tonumber(subs[5]), tonumber(subs[6])
          else
            r, g, b = tonumber(subs[3]), tonumber(subs[4]), tonumber(subs[5])
          end
          if r and g and b then
            color = "#" .. hex2(r) .. hex2(g) .. hex2(b)
          end
        end
        if color ~= nil then
          if head == 38 then s.fg = color else s.bg = color end
        end
      end
      -- head == 58 (underline color) intentionally skipped.
    else
      local n = tonumber(tok)
      if n == 0 then
        reset_sgr(s)
      elseif n == 1 then
        s.bold = true
      elseif n == 2 then
        s.dim = true
      elseif n == 3 then
        s.italic = true
      elseif n == 4 then
        s.underline = true
      elseif n == 7 then
        s.reverse = true
      elseif n == 9 then
        s.strike = true
      elseif n == 22 then
        s.bold, s.dim = false, false
      elseif n == 23 then
        s.italic = false
      elseif n == 24 then
        s.underline = false
      elseif n == 27 then
        s.reverse = false
      elseif n == 29 then
        s.strike = false
      elseif n and n >= 30 and n <= 37 then
        s.fg = n - 30
      elseif n == 39 then
        s.fg = nil
      elseif n and n >= 40 and n <= 47 then
        s.bg = n - 40
      elseif n == 49 then
        s.bg = nil
      elseif n and n >= 90 and n <= 97 then
        s.fg = n - 90 + 8
      elseif n and n >= 100 and n <= 107 then
        s.bg = n - 100 + 8
      elseif n == 38 or n == 48 then
        local mode = tonumber(tokens[i + 1])
        local color
        if mode == 5 and tokens[i + 2] then
          local idx = tonumber(tokens[i + 2])
          if idx and idx >= 0 and idx <= 255 then color = math.floor(idx) end
          i = i + 2
        elseif mode == 2 and tokens[i + 4] then
          local r, g, b = tonumber(tokens[i + 2]), tonumber(tokens[i + 3]), tonumber(tokens[i + 4])
          if r and g and b then
            color = "#" .. hex2(r) .. hex2(g) .. hex2(b)
          end
          i = i + 4
        end
        if color ~= nil then
          if n == 38 then s.fg = color else s.bg = color end
        end
      elseif n == 58 then
        local mode = tonumber(tokens[i + 1])
        if mode == 5 then
          i = i + 2
        elseif mode == 2 then
          i = i + 4
        end
      end
      -- 5, 6 (blink), 25 (blink off), and unknown SGR params safely ignored.
    end
    i = i + 1
  end
end

-- Remove C0/DEL control bytes and skip invalid/truncated UTF-8 sequences so U+FFFD
-- never leaks into the Rex UI frame.
local function safe_text(s)
  if s == "" then return "" end
  local out = s:gsub("[%z\1-\8\11-\31\127]", "")
  -- Rex may have decoded an incomplete sequence into a one-cell replacement.
  -- Keep subsequent text and the cursor in their original columns.
  out = out:gsub("\239\191\189", " ")
  if out == "" or utf8.len(out) then return out end
  local parts = {}
  local pos, len = 1, #out
  while pos <= len do
    local b = out:byte(pos)
    local slen = 1
    if b >= 0xF0 and b <= 0xF4 then slen = 4
    elseif b >= 0xE0 and b <= 0xEF then slen = 3
    elseif b >= 0xC2 and b <= 0xDF then slen = 2
    end
    local seg = out:sub(pos, pos + slen - 1)
    if #seg == slen and utf8.len(seg) then
      parts[#parts + 1] = seg
      pos = pos + slen
    else
      pos = pos + 1
    end
  end
  return table.concat(parts)
end

-- Parse Ghostty format(vt, area={..., rectangle=true}, extra_cursor=true, extra_modes=true).
function M.parse(raw)
  if type(raw) ~= "string" then raw = "" end
  local lines = {}
  local cur_runs = {}
  local sgr = {}
  reset_sgr(sgr)
  local default_sgr = {}
  reset_sgr(default_sgr)
  local cur_row, cur_col = nil, nil
  local cursor_visible = true
  local alt_screen = false
  local has_visible_text = false
  local stripped_osc, stripped_csi, dropped_ctrl = 0, 0, 0

  local function push_text(t, style_src)
    if t == "" then return end
    t = safe_text(t)
    if t == "" then return end
    if not has_visible_text and t:find("[^%s]") then
      has_visible_text = true
    end
    local st_ref = style_src or sgr
    local last = cur_runs[#cur_runs]
    if last and same_sgr(last, st_ref) then
      last.text = last.text .. t
    else
      local run = clone_sgr(st_ref)
      run.text = t
      cur_runs[#cur_runs + 1] = run
    end
  end

  local function finish_line()
    lines[#lines + 1] = cur_runs
    cur_runs = {}
  end

  local i, n = 1, #raw
  while i <= n do
    local b = raw:byte(i)
    if b == 27 then -- ESC
      local nxt = raw:byte(i + 1)
      if nxt == 91 then -- CSI '['
        local j = i + 2
        while j <= n do
          local c = raw:byte(j)
          if c >= 0x40 and c <= 0x7E then break end
          j = j + 1
        end
        if j <= n then
          local body = raw:sub(i + 2, j - 1)
          local final = raw:sub(j, j)
          if final == "m" then
            apply_sgr(sgr, body)
          elseif final == "C" then
            -- Ghostty emits CUF for skipped default blank cells.
            local count = tonumber(body) or 1
            if count > 0 then
              if count > MAX_CUF_SPACES then count = MAX_CUF_SPACES end
              push_text(string.rep(" ", count), default_sgr)
            end
          elseif final == "H" or final == "f" then
            local r, c = body:match("^(%d*);(%d*)$")
            if r ~= nil then
              cur_row = tonumber(r) or 1
              cur_col = tonumber(c) or 1
            elseif body == "" then
              cur_row, cur_col = 1, 1
            end
          elseif final == "l" and body == "?25" then
            cursor_visible = false
          elseif final == "h" and body == "?25" then
            cursor_visible = true
          elseif final == "h" and (body == "?1049" or body == "?47" or body == "?1047") then
            alt_screen = true
          elseif final == "l" and (body == "?1049" or body == "?47" or body == "?1047") then
            alt_screen = false
          else
            stripped_csi = stripped_csi + 1
          end
          i = j + 1
        else
          stripped_csi = stripped_csi + 1
          break
        end
      elseif nxt == 93 or nxt == 95 or nxt == 80 or nxt == 94 or nxt == 88 then
        -- OSC ']', APC '_', DCS 'P', PM '^', SOS 'X' -> skip through BEL or ST (ESC \).
        local j = i + 2
        while j <= n do
          local c = raw:byte(j)
          if c == 7 then
            j = j + 1
            break
          end
          if c == 27 and raw:byte(j + 1) == 92 then
            j = j + 2
            break
          end
          j = j + 1
        end
        stripped_osc = stripped_osc + 1
        i = j
      elseif nxt == nil then
        stripped_csi = stripped_csi + 1
        break
      else
        stripped_csi = stripped_csi + 1
        i = i + 2
      end
    elseif b == 13 then -- CR
      if raw:byte(i + 1) == 10 then
        finish_line()
        i = i + 2
      else
        i = i + 1
      end
    elseif b == 10 then -- LF
      finish_line()
      i = i + 1
    elseif b == 9 then -- HT
      push_text(" ", sgr)
      i = i + 1
    elseif b < 32 or b == 127 then
      dropped_ctrl = dropped_ctrl + 1
      i = i + 1
    else
      local j = i + 1
      while j <= n do
        local c = raw:byte(j)
        if c < 32 or c == 127 then break end
        j = j + 1
      end
      push_text(raw:sub(i, j - 1), sgr)
      i = j
    end
  end
  if #cur_runs > 0 or #lines == 0 then
    finish_line()
  end

  return {
    lines = lines,
    cursor_row = cur_row,
    cursor_col = cur_col,
    cursor_visible = cursor_visible,
    alt_screen = alt_screen,
    has_visible_text = has_visible_text,
    stats = {
      stripped_osc = stripped_osc,
      stripped_csi = stripped_csi,
      dropped_ctrl = dropped_ctrl,
    },
  }
end

-- Compute cropped active-screen rectangle (0-based inclusive from/to) without resizing target.
function M.compute_viewport(target_cols, target_rows, view_w, view_h, cursor_col, cursor_row, pan_x, pan_y, follow)
  local tc = math.max(1, math.floor(tonumber(target_cols) or 1))
  local tr = math.max(1, math.floor(tonumber(target_rows) or 1))
  local vw = math.max(1, math.floor(tonumber(view_w) or 1))
  local vh = math.max(1, math.floor(tonumber(view_h) or 1))
  local max_x = math.max(0, tc - vw)
  local max_y = math.max(0, tr - vh)

  local sx, sy
  if follow ~= false then
    if cursor_row and cursor_row >= 1 then
      sy = (cursor_row > vh) and math.min(max_y, math.floor(cursor_row) - vh) or 0
    else
      sy = max_y
    end
    if cursor_col and cursor_col >= 1 then
      sx = (cursor_col > vw) and math.min(max_x, math.floor(cursor_col) - vw) or 0
    else
      sx = 0
    end
  else
    sx = math.max(0, math.min(math.floor(tonumber(pan_x) or 0), max_x))
    sy = math.max(0, math.min(math.floor(tonumber(pan_y) or 0), max_y))
  end

  local ex = math.min(tc - 1, sx + vw - 1)
  local ey = math.min(tr - 1, sy + vh - 1)
  return sx, sy, ex, ey, max_x, max_y
end

-- Slice a line of runs starting at target column 0 down to viewport columns [sx, sx + w - 1].
-- Wide chars straddling the left or right boundary are replaced with same-style spaces so
-- every subsequent column and mouse hit coordinate stays aligned with the source terminal.
local function slice_line_runs(runs, sx, w)
  if not runs or w <= 0 then return {} end
  local out = {}
  local col = 0
  local v_end = sx + w
  local last_is_real = false

  local function emit(text, style_src)
    if text == "" then return end
    local last = out[#out]
    if last and same_sgr(last, style_src) then
      last.text = last.text .. text
    else
      local seg = clone_sgr(style_src)
      seg.text = text
      out[#out + 1] = seg
    end
  end

  for i = 1, #runs do
    if col >= v_end then break end
    local run = runs[i]
    local txt = run.text
    local pos, rlen = 1, #txt
    while pos <= rlen do
      local b = txt:byte(pos)
      local slen = (b >= 0xF0 and 4) or (b >= 0xE0 and 3) or (b >= 0xC0 and 2) or 1
      local ch = txt:sub(pos, pos + slen - 1)
      local cw = text_width(ch)
      if cw <= 0 then
        -- Attach combining / zero-width codepoints only to an emitted real glyph inside viewport.
        if last_is_real and col > sx and col <= v_end then
          emit(ch, run)
        end
      else
        if col + cw <= sx then
          last_is_real = false
        elseif col >= v_end then
          return out
        elseif col < sx and col + cw > sx then
          local pad = math.min(col + cw, v_end) - sx
          emit(string.rep(" ", pad), run)
          last_is_real = false
        elseif col + cw > v_end then
          local pad = v_end - col
          emit(string.rep(" ", pad), run)
          return out
        else
          emit(ch, run)
          last_is_real = true
        end
        col = col + cw
      end
      pos = pos + slen
    end
  end
  return out
end

M.slice_line_runs = slice_line_runs

-- Render parsed VT runs (fetched from target column 0) strictly clipped inside rect = { x1, y1, w, h }.
function M.render(ui, frame, rect, scroll_x, scroll_y, opts)
  if not ui or not frame or not rect then return end
  local x1, y1, w, h = rect.x1, rect.y1, rect.w, rect.h
  if not x1 or not y1 or not w or not h or w <= 0 or h <= 0 then return end
  opts = opts or {}
  local sx = math.max(0, math.floor(scroll_x or 0))
  local sy = math.max(0, math.floor(scroll_y or 0))
  local x_max = x1 + w - 1
  local blank = string.rep(" ", w)
  local default_fg = opts.default_fg
  local default_bg = opts.default_bg
  local canvas_st = opts.canvas_style or ((default_fg ~= nil or default_bg ~= nil) and make_style(nil, default_fg, default_bg) or nil)
  local cur_local_r = (opts.show_cursor ~= false and frame.cursor_visible and frame.cursor_row)
    and (frame.cursor_row - sy) or nil
  local cur_runs = nil

  for row = 1, h do
    local y = y1 + row - 1
    ui:print(x1, y, canvas_st and canvas_st(blank) or blank)
    local raw_runs = frame.lines[row]
    if raw_runs then
      local runs = slice_line_runs(raw_runs, sx, w)
      if row == cur_local_r then cur_runs = runs end
      local cx = x1
      for i = 1, #runs do
        local rem = x_max - cx + 1
        if rem <= 0 then break end
        local run = runs[i]
        local txt = run.text
        local tw = text_width(txt)
        if tw > rem then
          txt = text_truncate(txt, rem)
          tw = text_width(txt)
        end
        if tw > 0 then
          local st = make_style(run, default_fg, default_bg)
          if st then
            ui:print(cx, y, st(txt))
          else
            ui:print(cx, y, txt)
          end
          cx = cx + tw
        end
      end
    end
  end

  -- Draw reverse-video cursor if visible and inside the cropped viewport.
  if cur_local_r and frame.cursor_col then
    local local_c = frame.cursor_col - sx
    if cur_local_r >= 1 and cur_local_r <= h and local_c >= 1 and local_c <= w then
      local under = " "
      local target_col = local_c
      if cur_runs then
        local col_acc = 1
        for i = 1, #cur_runs do
          local txt = cur_runs[i].text
          local pos, rlen = 1, #txt
          local found = false
          while pos <= rlen do
            local b = txt:byte(pos)
            local slen = (b >= 0xF0 and 4) or (b >= 0xE0 and 3) or (b >= 0xC0 and 2) or 1
            local ch = txt:sub(pos, pos + slen - 1)
            local cw = text_width(ch)
            if cw <= 0 then cw = 1 end
            if col_acc == local_c then
              under = ch
              found = true
              break
            elseif col_acc < local_c and col_acc + cw > local_c then
              under = ch
              target_col = col_acc
              found = true
              break
            end
            col_acc = col_acc + cw
            pos = pos + slen
          end
          if found then break end
        end
      end
      local cw = text_width(under)
      if target_col + math.max(1, cw) - 1 <= w then
        local cst = make_style({ reverse = true }, default_fg, default_bg)
        ui:print(x1 + target_col - 1, y1 + cur_local_r - 1, cst and cst(under) or under)
      end
    end
  end
end

return M
