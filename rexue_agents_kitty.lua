-- Run in a Rex terminal with `rex do`. Lua block frames escape control bytes,
-- so only this terminal writes Kitty graphics. The detached Agents block owns
-- the layout, agent state, input handling and VT text, just like the text view.
local sid = assert(rex.session_id)
local target = assert(os.getenv("REX_BLOCK"))
local tty = assert(io.open("/dev/tty", "r"))
local controller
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

local function method(bid, name, args)
  return assert(rex.call("block.method", { session_id = sid, block_id = bid, method = name, args = args }))
end

-- The server's active window and the tab displayed by Rex.app can differ.
-- Select the tab on the board's own client before focusing its exact pane.
local function jump()
  local selected = method(controller, "snapshot").selected_id
  if not selected then return end
  local list = rex.call("session.list_blocks", { session_id = sid })
  local source, dest
  for _, b in ipairs(list and list.blocks or {}) do
    if b.block_id == target then source = b end
    if b.block_id == selected then dest = b end
  end
  if not source or not dest or not dest.window_id then return "Pane closed" end
  if dest.window_id ~= source.window_id then
    local result = rex.call("client.list", { session_id = sid, kinds = { "app" } })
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
        args = { session_id = sid, window_id = dest.window_id },
      })
      if not shown or shown.performed_by ~= client then return "Cannot switch tab · check Rex Remote Control" end
    end
  end
  -- The controller rechecks membership after the client request completes.
  local focused = method(controller, "jump", { block_id = selected })
  if not focused.ok then return focused.reason == "pane_closed" and "Pane closed" or "Focus failed" end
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
      local png = images[pos.agent][pos.pose]
      output[#output + 1] = string.format("\27[%d;%dH", pos.y, pos.x)
      output[#output + 1] = apc(string.format("a=T,f=100,q=2,C=1,i=%d,c=%d,r=%d;%s", i, pos.cols, pos.rows, png))
    end
  end
  if notice then
    output[#output + 1] = string.format("\27[%d;1H\27[2K\27[31m%s\27[0m", height, rex.text.truncate(notice, width, "…"))
  end
  output[#output + 1] = "\27[H\27[?2026l"
  io.write(table.concat(output))
  io.flush()
end

local function run()
  local images = load_images()
  io.write("\27[?1049h\27[?25l\27[?7l\27[?2031h\27[?996n", apc("i=99,a=q,f=24,s=1,v=1;AAAA"))
  io.flush()
  local reply = ""
  while #reply < 256 do
    local byte = tty:read(1)
    if not byte then break end
    reply = reply .. byte
  end
  if not reply:find("_Gi=99;OK", 1, true) then images = nil end
  local opened = assert(rex.call("session.new_block", {
    session_id = sid, label = "Agents", flavor = "rexue.agents.view",
    options = { session_id = sid, image_target = target, text_only = not images },
  }))
  controller = assert(opened.block_id)
  local function theme(seq)
    local mode = seq:match("%?997;([12])n")
    if mode then method(controller, "set_theme", { scheme = mode == "2" and "light" or "dark" }) end
  end
  theme(reply)
  local width, height, last, last_slots, notice
  local next_size, next_draw = 0, 0
  while true do
    local now = rex.time.monotonic()
    if now >= next_size then
      local size = method(target, "size")
      if width ~= size.columns or height ~= size.rows then
        width, height = size.columns, size.rows
        method(controller, "resize", { columns = width, rows = height })
        last = nil
      end
      next_size = now + 0.3
    end
    -- Reading the controller can itself schedule a redraw. Compare what is
    -- displayed, so unchanged frames don't retransmit every PNG.
    if now >= next_draw or not last then
      -- A plugin method flushes pending draws before the terminal is read.
      local frame = method(controller, "image_frame")
      local slots = rex.json.encode(frame.images)
      local vt = method(controller, "format", { format = "vt" }).content
      if vt ~= last or slots ~= last_slots then render(images, vt, frame, notice, width, height) end
      last, last_slots, next_draw = vt, slots, now + 0.18
    end
    local key = tty:read(1)
    if key == "q" or key == "\3" then break end
    if key == ESC then
      local seq = tty:read(1) or ""
      if seq == "[" or seq == "O" then
        repeat
          local byte = tty:read(1)
          if not byte then break end
          seq = seq .. byte
        until byte:match("[@-~]") or #seq > 24
      end
      theme(seq)
      key = enter_sequence(seq) and "\r" or (seq:match("^[%[O]([ABCD])$") and (ESC .. "[" .. seq:sub(2)))
    end
    if key == "\r" or key == "\n" then
      notice, last = jump(), nil
    elseif key and (#key > 1 or key:match("[hjklrdx]")) then
      method(controller, "write", { data = key })
      notice, last = nil, nil
    end
  end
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
io.write("\27[?2026l\27[?2031l\27[?7h\27[?25h\27[?1049l")
io.flush()
rex.exec{ "stty", flag, "/dev/tty", saved.stdout:match("%S+") }
tty:close()
if not ok then error(problem, 0) end
