-- Run in a Rex terminal with `rex do`. Lua block frames escape control bytes,
-- so only this terminal writes Kitty graphics. The detached Agents block owns
-- the layout, agent state, input handling and VT text, just like the text view.
local initial_sid = assert(rex.session_id)
local controller_sid = initial_sid
local host_sid = initial_sid
local target = assert(os.getenv("REX_BLOCK"))
local scope = (type(rex.args) == "table" and rex.args.scope) or "tab"
if scope ~= "tab" and scope ~= "session" and scope ~= "all" then scope = "tab" end
local window_id = (type(rex.args) == "table" and type(rex.args.window_id) == "string") and rex.args.window_id or nil
local dev_main = type(rex.args) == "table" and rex.args.dev_main or nil
local label = scope == "session" and "Agents (Session)" or (scope == "all" and "Agents (All)" or "Agents")
local tty = assert(io.open("/dev/tty", "r"))
local controller
local images_enabled = false
local current_scheme = nil
local cur_width, cur_height = nil, nil
local last_detail_open = false
local last_msg_expanded = false
local last_message_mode = "live"
local is_interact = false
local needs_redraw = false
local ESC, ST = "\27", "\27\\"
local function apc(command)
  return ESC .. "_G" .. command .. ST
end

local function load_images()
  local bytes = rex.fs.read(rex.fs.script_dir() .. "/rexue_bees.json")
  if not bytes then return end
  local ok, images = pcall(rex.json.decode, bytes)
  if not ok or type(images) ~= "table" then return end
  for _, name in ipairs({ "queen", "pi", "agy", "codex", "claude", "opencode", "grok" }) do
    local poses = images[name]
    if type(poses) ~= "table" or #poses ~= 5 then return end
    for _, png in ipairs(poses) do
      -- A single Kitty transfer may carry at most 4096 base64 bytes. Never
      -- interpolate arbitrary pack contents into the terminal control stream.
      if type(png) ~= "string" or #png > 4096 or not png:match("^iVBORw0KGgo[%w+/]+=*$") then return end
    end
  end
  return images
end

local attached_all = false
local function ensure_attached_all()
  if attached_all then return true end
  local res = rex.call("session.attach_all", { event_scope = "session" })
  if not res then return false end
  attached_all = true
  return true
end

local function resolve_block_session(bid)
  if not bid or bid == "" then return "not_found", nil end
  local res = rex.call("target.resolve", { kinds = { "session" }, queries = { bid } })
  local first = res and res.results and res.results[1]
  if not first then return "error", nil end
  if first.status == "resolved" and first.target and first.target.session_id then
    return "resolved", first.target.session_id
  end
  if first.status == "not_found" then
    return "not_found", nil
  end
  return "error", nil
end

local function find_block_in_session(s, bid)
  if not s or not bid then return nil end
  if s ~= initial_sid and not ensure_attached_all() then return nil end
  local list = rex.call("session.list_blocks", { session_id = s })
  for _, b in ipairs((list and list.blocks) or {}) do
    if b.block_id == bid then return b end
  end
  return nil
end

local function close_controller(ctrl_bid)
  if not ctrl_bid then return end
  local st, c_sid = resolve_block_session(ctrl_bid)
  if st ~= "resolved" or not c_sid then return end
  if c_sid ~= initial_sid and not ensure_attached_all() then return end
  rex.call("block.close", { session_id = c_sid, block_id = ctrl_bid })
end

local function open_controller(sid_for_ctrl, wid_for_ctrl)
  if not sid_for_ctrl then return nil end
  if sid_for_ctrl ~= initial_sid and not ensure_attached_all() then return nil end
  local opened, err = rex.call("session.new_block", {
    session_id = sid_for_ctrl, label = label, flavor = "rexue.agents.view",
    options = {
      session_id = sid_for_ctrl,
      scope = scope,
      dev_main = dev_main,
      window_id = (scope == "tab" and wid_for_ctrl or nil),
      image_target = target,
      text_only = not images_enabled,
    },
  })
  if not opened or not opened.block_id then return nil, err end
  local bid = opened.block_id
  if current_scheme then
    rex.call("block.method", {
      session_id = sid_for_ctrl, block_id = bid, method = "set_theme", args = { scheme = current_scheme },
    })
  end
  if cur_width and cur_height then
    rex.call("block.method", {
      session_id = sid_for_ctrl, block_id = bid, method = "resize", args = { columns = cur_width, rows = cur_height },
    })
  end
  if last_detail_open then
    rex.call("block.method", {
      session_id = sid_for_ctrl, block_id = bid, method = "toggle_detail",
    })
  end
  if last_message_mode and last_message_mode ~= "live" then
    rex.call("block.method", {
      session_id = sid_for_ctrl, block_id = bid, method = "set_message_mode", args = { mode = last_message_mode },
    })
  end
  if last_msg_expanded then
    rex.call("block.method", {
      session_id = sid_for_ctrl, block_id = bid, method = "toggle_expand",
    })
  end
  return bid
end

local migrating = false
local function migrate_controller(new_sid)
  if migrating or not new_sid then return false end
  if new_sid ~= initial_sid and not ensure_attached_all() then return false end
  migrating = true
  local old_ctrl = controller
  local ok, result = pcall(function()
    local old_selected
    if old_ctrl then
      local c_st, live_old_sid = resolve_block_session(old_ctrl)
      if c_st == "resolved" and live_old_sid then
        if live_old_sid ~= initial_sid and ensure_attached_all() or live_old_sid == initial_sid then
          local snap = rex.call("block.method", {
            session_id = live_old_sid, block_id = old_ctrl, method = "snapshot",
          })
          if snap then
            old_selected = snap.selected_id
            if type(snap.detail_open) == "boolean" then last_detail_open = snap.detail_open end
            if type(snap.msg_expanded) == "boolean" then last_msg_expanded = snap.msg_expanded end
            if snap.message_mode == "live" or snap.message_mode == "steps" then last_message_mode = snap.message_mode end
          end
        end
      end
    end
    local source = find_block_in_session(new_sid, target)
    local live_wid = source and source.window_id or nil
    local new_ctrl = open_controller(new_sid, live_wid)
    if not new_ctrl then return false end
    local r_ok = pcall(function()
      rex.call("block.method", {
        session_id = new_sid, block_id = new_ctrl, method = "refresh",
      })
      if old_selected then
        rex.call("block.method", {
          session_id = new_sid, block_id = new_ctrl, method = "select", args = { block_id = old_selected },
        })
      end
    end)
    if not r_ok then
      close_controller(new_ctrl)
      return false
    end
    controller_sid, controller, host_sid = new_sid, new_ctrl, new_sid
    needs_redraw = true
    if old_ctrl and old_ctrl ~= new_ctrl then
      close_controller(old_ctrl)
    end
    return true
  end)
  migrating = false
  return ok and result == true
end

local function controller_method(name, args)
  if controller_sid ~= initial_sid and not ensure_attached_all() then return nil end
  local res, err = rex.call("block.method", {
    session_id = controller_sid, block_id = controller, method = name, args = args,
  })
  if err == nil then return res end
  local t_st, t_sid = resolve_block_session(target)
  if t_st == "resolved" and t_sid then
    local c_st, c_sid = resolve_block_session(controller)
    if c_st == "not_found" or c_sid ~= t_sid then
      if migrate_controller(t_sid) then
        return rex.call("block.method", {
          session_id = controller_sid, block_id = controller, method = name, args = args,
        })
      end
    end
  end
  return nil, err
end

local function controller_event(ev)
  if controller_sid ~= initial_sid and not ensure_attached_all() then return nil end
  local res, err = rex.call("block.event", {
    session_id = controller_sid, block_id = controller, event = ev,
  })
  if err == nil then return res end
  local t_st, t_sid = resolve_block_session(target)
  if t_st == "resolved" and t_sid then
    local c_st, c_sid = resolve_block_session(controller)
    if c_st == "not_found" or c_sid ~= t_sid then
      if migrate_controller(t_sid) then
        return rex.call("block.event", {
          session_id = controller_sid, block_id = controller, event = ev,
        })
      end
    end
  end
  return nil, err
end

local function locate_block(prefer_sid, bid)
  if prefer_sid then
    local b = find_block_in_session(prefer_sid, bid)
    if b then return prefer_sid, b end
  end
  local status, live_sid = resolve_block_session(bid)
  if status == "resolved" and live_sid and live_sid ~= prefer_sid then
    local b = find_block_in_session(live_sid, bid)
    if b then return live_sid, b end
  end
  return nil, nil
end

local function target_size()
  -- Resolve live session before calling size so cross-session moves never emit a 404 WARN.
  local status, live_sid = resolve_block_session(target)
  if status == "resolved" and live_sid then
    host_sid = live_sid
    if live_sid ~= controller_sid then
      migrate_controller(live_sid)
    end
  elseif status == "not_found" then
    return nil, "not_found"
  end
  if host_sid ~= initial_sid and not ensure_attached_all() then return nil, "error" end
  return rex.call("block.method", { session_id = host_sid, block_id = target, method = "size" }), status
end

-- The server's active window and the tab displayed by Rex.app can differ.
-- Recheck live scope membership before asking Rex.app to switch tabs/sessions.
local function jump()
  local live_host_sid, source = locate_block(host_sid, target)
  if not live_host_sid or not source then return "Pane closed" end
  if not source.window_id then return "Tab unavailable" end
  host_sid = live_host_sid
  if host_sid ~= controller_sid then
    migrate_controller(host_sid)
  end
  local snap = controller_method("snapshot")
  if not snap then return "Controller unavailable" end
  local selected = snap.selected_id
  if not selected then return end
  local hint_sid = host_sid
  for _, it in ipairs(snap.items or {}) do
    if it.block_id == selected and type(it.session_id) == "string" and it.session_id ~= "" then
      hint_sid = it.session_id
      break
    end
  end
  local dest_sid, dest
  if scope == "tab" then
    dest = find_block_in_session(host_sid, selected)
    if not dest or dest.window_id ~= source.window_id then
      local st = dest and "resolved" or (resolve_block_session(selected))
      controller_method("refresh")
      if st == "resolved" then return "Pane moved out of tab" end
      if st == "not_found" then return "Pane closed" end
      return "Session unavailable"
    end
    dest_sid = host_sid
  elseif scope == "session" then
    dest = find_block_in_session(host_sid, selected)
    if not dest or not dest.window_id then
      local st = dest and "resolved" or (resolve_block_session(selected))
      controller_method("refresh")
      if st == "resolved" then return "Pane moved out of session" end
      if st == "not_found" then return "Pane closed" end
      return "Session unavailable"
    end
    dest_sid = host_sid
  else
    dest_sid, dest = locate_block(hint_sid, selected)
    if not dest_sid or not dest or not dest.window_id then
      controller_method("refresh")
      return "Pane closed"
    end
  end
  if dest_sid ~= host_sid or dest.window_id ~= source.window_id then
    local result = rex.call("client.list", { session_id = host_sid, kinds = { "app" } })
    if not result then return "Cannot locate Rex client" end
    local clients = {}
    for _, app in ipairs(result.clients or {}) do
      if app.connection_state ~= "lost" then clients[#clients + 1] = app.client_id end
    end
    -- A headless session only needs the server focus operation below.
    if #clients > 0 then
      local client = #clients == 1 and clients[1] or nil
      for _, id in ipairs(clients) do
        if id == source.owner then client = id break end
      end
      if not client then return "Cannot identify the Rex client for this pane" end
      local shown = rex.call("client.perform", {
        client_id = client, action = "session.select", origin = "key", timeout_ms = 2500,
        args = { session_id = dest_sid, window_id = dest.window_id },
      })
      if not shown or shown.performed_by ~= client then
        return (dest_sid ~= host_sid and "Cannot switch session" or "Cannot switch tab") .. " · check Rex Remote Control"
      end
    end
  end
  -- Wait for the controller's reply before taking the same exit path as q.
  local focused = controller_method("jump", { block_id = selected })
  if not focused then return "Focus failed" end
  if not focused.ok then
    if focused.reason == "out_of_scope" then
      return scope == "tab" and "Pane moved out of tab" or "Pane moved out of session"
    end
    return focused.reason == "pane_closed" and "Pane closed" or "Focus failed"
  end
  return nil, scope == "all" and focused.board_layer_id and focused.board_layer_id == source.layer_id
    and focused.session_id == dest_sid and focused.window_id == dest.window_id and focused.block_id == selected
end

-- Keypad Enter in application mode, or an unmodified Kitty key press.
-- Ignore release events so one physical press causes only one jump.
local function enter_sequence(seq)
  if seq == "OM" then return true end
  local code, mods = seq:match("^%[(%d+)([;:%d]*)u$")
  return (code == "13" or code == "57414") and (mods == "" or mods == ";1" or mods == ";1:1")
end

local function render(images, vt, frame, notice, width, height)
  local output = { "\27[?2026h\27[H\27[2J", vt }
  if images then
    output[#output + 1] = apc("a=d,d=A,q=2")
    for i, pos in ipairs(frame.images) do
      local poses = images[pos.agent]
      local png = poses and poses[pos.pose]
      if png then
        output[#output + 1] = string.format("\27[%d;%dH", pos.y, pos.x)
        output[#output + 1] = apc(string.format("a=T,f=100,q=2,C=1,i=%d,c=%d,r=%d;%s", i, pos.cols, pos.rows, png))
      end
    end
  end
  if notice and width and height then
    output[#output + 1] = string.format("\27[%d;1H\27[2K\27[31m%s\27[0m", height, rex.text.truncate(notice, width, "…"))
  end
  output[#output + 1] = "\27[H\27[?2026l"
  io.write(table.concat(output))
  io.flush()
end

local function run()
  local images = load_images()
  io.write("\27[?1049h\27[?25l\27[?7l\27[?2031h\27[?2004h\27[?1000h\27[?1002h\27[?1006h\27[?996n", apc("i=99,a=q,f=24,s=1,v=1;AAAA"))
  io.flush()
  local reply = ""
  while #reply < 256 do
    local byte = tty:read(1)
    if not byte then break end
    reply = reply .. byte
  end
  if not reply:find("_Gi=99;OK", 1, true) then images = nil end
  images_enabled = (images ~= nil)
  controller = assert(open_controller(controller_sid, window_id))
  if scope == "all" then
    ensure_attached_all()
  end
  local function theme(seq)
    local mode = seq:match("%?997;([12])n")
    if mode then
      local next_scheme = mode == "2" and "light" or "dark"
      if next_scheme ~= current_scheme then
        current_scheme = next_scheme
        controller_method("set_theme", { scheme = current_scheme })
        needs_redraw = true
      end
    end
  end
  theme(reply)
  local width, height, last, last_slots, last_seq, last_draw_seq, notice
  local next_size, next_draw = 0, 0
  while true do
    local now = rex.time.monotonic()
    if now >= next_size then
      local size, tstatus = target_size()
      if tstatus == "not_found" then break end
      if size and (width ~= size.columns or height ~= size.rows) then
        width, height = size.columns, size.rows
        cur_width, cur_height = width, height
        controller_method("resize", { columns = width, rows = height })
        last, last_seq, last_draw_seq = nil, nil, nil
      end
      next_size = now + 0.6
    end
    if needs_redraw then
      last, last_seq, last_draw_seq = nil, nil, nil
      needs_redraw = false
    end
    -- Check lightweight sequence number before requesting full VT capture.
    if now >= next_draw or not last then
      local frame = controller_method("image_frame")
      if frame then
        is_interact = (frame.interact == true)
        if frame.message_mode == "live" or frame.message_mode == "steps" then
          last_message_mode = frame.message_mode
        end
        local seq, draw_seq = frame.seq, frame.draw_seq
        local slots = rex.json.encode(frame.images)
        if not last or seq == nil or seq ~= last_seq or draw_seq ~= last_draw_seq or slots ~= last_slots then
          local fmt = controller_method("format", { format = "vt" })
          if fmt then
            local vt = fmt.content
            if vt ~= last or slots ~= last_slots then render(images, vt, frame, notice, width, height) end
            last, last_slots, last_seq, last_draw_seq = vt, slots, seq, draw_seq
          end
        end
      end
      next_draw = now + (is_interact and 0.06 or 0.3)
    end
    local MAX_PASTE_BYTES = 262144
    local PASTE_END = { 27, 91, 50, 48, 49, 126 } -- "\27[201~"
    local function drain_bracketed_paste()
      local buf = {}
      local total = 0
      local match = 0
      local oversized = false
      local ended = false
      local nil_streak = 0
      while true do
        local byte = tty:read(1)
        if not byte then
          nil_streak = nil_streak + 1
          if nil_streak > 20 then break end
        else
          nil_streak = 0
          local b = byte:byte(1)
          if b == PASTE_END[match + 1] then
            match = match + 1
          elseif b == PASTE_END[1] then
            match = 1
          else
            match = 0
          end
          if not oversized then
            total = total + 1
            if total > MAX_PASTE_BYTES + #PASTE_END then
              oversized = true
              buf = nil
            else
              buf[#buf + 1] = byte
            end
          end
          if match == #PASTE_END then
            ended = true
            break
          end
        end
      end
      if not ended then
        notice = "Incomplete paste discarded"
        last, last_seq, last_draw_seq, next_draw = nil, nil, nil, 0
        return
      end
      local text = ""
      if not oversized then
        text = table.concat(buf):sub(1, -#PASTE_END - 1)
        if #text > MAX_PASTE_BYTES then
          oversized = true
        end
      end
      if oversized then
        notice = "Paste too large (>256 KiB), discarded"
        last, last_seq, last_draw_seq, next_draw = nil, nil, nil, 0
        return
      end
      if is_interact and text ~= "" then
        local pr = controller_method("interact_paste", { text = text })
        if pr and pr.ok == false then
          is_interact = false
        end
        notice, last, last_seq, last_draw_seq, next_draw = nil, nil, nil, nil, 0
      end
    end
    local function handle_sgr_mouse(seq)
      local b_s, x_s, y_s, final = seq:match("^%[<(%d+);(%d+);(%d+)([Mm])$")
      if not b_s then return false end
      local cb = tonumber(b_s)
      local cx = tonumber(x_s)
      local cy = tonumber(y_s)
      if not cb or not cx or not cy then return true end
      local x0 = math.max(0, cx - 1)
      local y0 = math.max(0, cy - 1)
      local mods_list = {}
      if math.floor(cb / 4) % 2 == 1 then mods_list[#mods_list + 1] = "shift" end
      if math.floor(cb / 8) % 2 == 1 then mods_list[#mods_list + 1] = "alt" end
      if math.floor(cb / 16) % 2 == 1 then mods_list[#mods_list + 1] = "ctrl" end
      local mods = #mods_list > 0 and table.concat(mods_list, "+") or nil
      if math.floor(cb / 64) % 2 == 1 then
        local low = cb % 4
        local dx, dy = 0, 0
        if low == 0 then dy = -3
        elseif low == 1 then dy = 3
        elseif low == 2 then dx = -1
        elseif low == 3 then dx = 1 end
        if dy ~= 0 then
          local payload = { x = x0, y = y0, delta_y = dy, delta_x = dx }
          if mods then payload.mods = mods end
          controller_event({ type = "wheel", payload = payload })
        elseif dx ~= 0 then
          local wr = controller_method("interact_wheel", { x = cx, y = cy, delta_x = dx, delta_y = 0, mods = mods })
          if wr and wr.ok == false and is_interact then is_interact = false end
        end
        notice, last, last_seq, last_draw_seq, next_draw = nil, nil, nil, nil, 0
        return true
      end
      local is_motion = (math.floor(cb / 32) % 2 == 1)
      local low = cb % 4
      local button = (low == 0 and "left") or (low == 1 and "middle") or (low == 2 and "right") or "none"
      local action = is_motion and "motion" or (final == "m" and "release" or "press")
      local payload = { action = action, button = button, x = x0, y = y0 }
      if mods then payload.mods = mods end
      controller_event({ type = "mouse", payload = payload })
      if action == "press" or action == "release" then
        local fr = controller_method("image_frame")
        if fr then is_interact = (fr.interact == true) end
      end
      notice, last, last_seq, last_draw_seq, next_draw = nil, nil, nil, nil, 0
      return true
    end
    local function handle_interact_key(k0)
      local raw_seq = k0
      if k0 == ESC then
        local seq = tty:read(1) or ""
        if seq == "" then
          raw_seq = ESC
        elseif seq == "[" or seq == "O" then
          repeat
            local byte = tty:read(1)
            if not byte then break end
            seq = seq .. byte
          until byte:match("[@-~]") or #seq > 32
          theme(seq)
          if seq == "[200~" then
            drain_bracketed_paste()
            return
          elseif handle_sgr_mouse(seq) then
            return
          elseif seq:match("^%[93;5[:%d]*u$") then
            controller_method("set_interact", { enabled = false })
            is_interact = false
            notice, last, last_seq, last_draw_seq, next_draw = nil, nil, nil, nil, 0
            return
          elseif seq:match("^%[%?997;[12]n$") then
            return
          else
            raw_seq = ESC .. seq
          end
        elseif seq == "_" or seq == "]" or seq == "P" then
          local prev = ""
          for _ = 1, 256 do
            local byte = tty:read(1)
            if not byte or byte == "\7" or (prev == ESC and byte == "\\") then break end
            prev = byte
          end
          return
        else
          raw_seq = ESC .. seq
        end
      elseif k0 == "\29" then
        controller_method("set_interact", { enabled = false })
        is_interact = false
        notice, last, last_seq, last_draw_seq, next_draw = nil, nil, nil, nil, 0
        return
      else
        local b0 = k0:byte(1)
        if b0 and b0 >= 0xC2 and b0 <= 0xF4 then
          local need = (b0 >= 0xF0 and 3) or (b0 >= 0xE0 and 2) or 1
          for _ = 1, need do
            local cont = tty:read(1)
            if not cont then break end
            raw_seq = raw_seq .. cont
          end
        end
      end
      if raw_seq and raw_seq ~= "" then
        local wr = controller_method("interact_write", { data = raw_seq })
        if wr and wr.ok == false then
          is_interact = false
        end
        notice, last, last_seq, last_draw_seq, next_draw = nil, nil, nil, nil, 0
      end
    end
    local key = tty:read(1)
    if key and is_interact then
      handle_interact_key(key)
      key = nil
    end
    if key == "q" or key == "\3" then break end
    if key == ESC then
      local seq = tty:read(1) or ""
      if seq == "" then
        key = "\27"
      elseif seq == "[" or seq == "O" then
        repeat
          local byte = tty:read(1)
          if not byte then break end
          seq = seq .. byte
        until byte:match("[@-~]") or #seq > 24
        theme(seq)
        if seq == "[200~" then
          drain_bracketed_paste()
          key = nil
        elseif handle_sgr_mouse(seq) then
          key = nil
        else
          local arrow = seq:match("^[%[O]([ABCD])$") or seq:match("^%[1;[0-9:]*([ABCD])$")
          local page = seq:match("^%[([56])~") or seq:match("^%[([56]);[0-9:]*~")
          key = enter_sequence(seq) and "\r"
            or (arrow and (ESC .. "[" .. arrow))
            or (page and (ESC .. "[" .. page .. "~"))
        end
      elseif seq == "_" or seq == "]" or seq == "P" then
        -- Drain APC/OSC/DCS reply body until BEL or ST (ESC \) so bytes don't leak as keys.
        local prev = ""
        for _ = 1, 256 do
          local byte = tty:read(1)
          if not byte or byte == "\7" or (prev == ESC and byte == "\\") then break end
          prev = byte
        end
        key = nil
      end
    end
    if key == "\r" or key == "\n" then
      local close_board
      if dev_main then
        -- The strip controller owns the in-place view; never select another tab.
        controller_method("jump")
        notice = nil
      else
        notice, close_board = jump()
      end
      if close_board then break end
      last, last_seq, last_draw_seq = nil, nil, nil
    elseif key == "\27" then
      local snap = controller_method("snapshot")
      local reset_message = snap and snap.message_mode == "steps" and (snap.msg_scrolled or snap.msg_expanded)
      if dev_main then
        controller_method("write", { data = "\27" })
      elseif snap and (snap.help_open or reset_message or snap.detail_open) then
        if not snap.help_open then
          if reset_message then
            last_msg_expanded = false
          elseif snap.detail_open then
            last_detail_open = false
          end
        end
        controller_method("write", { data = "\27" })
        notice, last, last_seq, last_draw_seq = nil, nil, nil, nil
      elseif (snap and snap.scope == "all") or (not snap and scope == "all") then
        break
      end
    elseif key == "i" and not dev_main then
      local res = controller_method("set_interact", { enabled = true })
      is_interact = (res and res.interact == true) or false
      if is_interact then last_message_mode = "live" end
      notice, last, last_seq, last_draw_seq, next_draw = nil, nil, nil, nil, 0
    elseif key == "m" and not dev_main then
      local next_mode = (last_message_mode == "live") and "steps" or "live"
      local res = controller_method("set_message_mode", { mode = next_mode })
      if res and (res.message_mode == "live" or res.message_mode == "steps") then
        last_message_mode = res.message_mode
      else
        last_message_mode = next_mode
      end
      notice, last, last_seq, last_draw_seq, next_draw = nil, nil, nil, nil, 0
    elseif key and (#key > 1 or key:match("[hjklHJKL0rdxe%[%]?]")) then
      -- The controller routes board keys using its current mode, which can change between frames.
      if key == "d" then last_detail_open = not last_detail_open end
      if key == "e" and last_message_mode == "steps" then last_msg_expanded = not last_msg_expanded end
      controller_method("write", { data = key })
      notice, last, last_seq, last_draw_seq = nil, nil, nil, nil
    end
  end
  close_controller(controller)
end

-- Read with a short timeout so the animation and resizes continue when idle.
local flag = "-f"
local saved = rex.exec{ "stty", flag, "/dev/tty", "-g" }
if not saved.ok then
  flag = "-F"
  saved = rex.exec{ "stty", flag, "/dev/tty", "-g" }
end
assert(saved.ok, saved.stderr)
assert(rex.exec{ "stty", flag, "/dev/tty", "raw", "-echo", "min", "0", "time", "1" }.ok)
local ok, problem = pcall(run)
io.write("\27[?1006l\27[?1002l\27[?1000l\27[?2004l\27[?2026l\27[?2031l\27[?7h\27[?25h\27[?1049l")
io.flush()
rex.exec{ "stty", flag, "/dev/tty", saved.stdout:match("%S+") }
tty:close()
if not ok then error(problem, 0) end
