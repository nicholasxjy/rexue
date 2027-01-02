-- Layout (Dev) keeps the original tiled tree and every other tab intact. A single
-- interactive VT view covers the main subtree, never the strip or the Diff.
local M = {}

local function strip_id(strip)
  return strip.image_target or strip.block_id
end

local function contains(node, bid)
  if not node then return false end
  if node.block_id then return node.block_id == bid end
  return contains(node.split.before, bid) or contains(node.split.after, bid)
end

function M.find_rect(node, bid)
  if not node or not bid then return nil end
  if node.block_id then
    return node.block_id == bid and node.rect or nil
  end
  if node.split then
    return M.find_rect(node.split.before, bid) or M.find_rect(node.split.after, bid)
  end
  return nil
end

local function main_tree(strip, window)
  local tiled = window and window.layers[1]
  local outer = tiled and tiled.layout.split
  local stack = outer
  if outer and outer.direction == "horizontal" then stack = outer.before.split end
  if stack and stack.direction == "vertical" and stack.before.block_id == strip_id(strip) then
    return stack.after
  end
end

function M.studio_target_rect(strip, window)
  local tiled = window and window.layers and window.layers[1]
  local root = tiled and tiled.layout
  if not root then return nil end
  if strip.studio_agent then
    local r = M.find_rect(root, strip.studio_agent)
    if r then return r, strip.studio_agent end
  end
  if strip.studio_editor then
    local r = M.find_rect(root, strip.studio_editor)
    if r then return r, strip.studio_editor end
  end
  return nil
end

-- An ID alone is not permission to close, resize or redirect a moved view.
local function owns_layer(view, link)
  if not view or view.session_id ~= link.session_id then return false end
  for _, window in ipairs(view.windows) do
    if window.window_id == link.window_id then
      for _, layer in ipairs(window.layers) do
        if layer.layer_id == link.layer_id then
          return layer.kind == "floating" and layer.layout.block_id == link.block_id
        end
      end
    end
  end
  return false
end

function M.dismiss(strip)
  local link = strip.workspace
  if not link then return true end
  local view = rex.call("session.view", { session_id = link.session_id })
  if not view then return false end
  if owns_layer(view, link) then
    if not rex.call("block.close", { session_id = link.session_id, block_id = link.block_id }) then return false end
  end
  strip.workspace = nil
  strip.render_seq = strip.render_seq + 1
  return true
end

function M.home(strip, window)
  if strip.studio then
    return M.studio_home(strip, window)
  end
  if not contains(main_tree(strip, window), strip.dev_main) then return end
  if M.dismiss(strip) then
    return rex.call("session.focus_block", { session_id = strip.session_id, block_id = strip.dev_main })
  end
end

function M.studio_home(strip, window)
  if not M.dismiss(strip) then return end
  local tiled = window and window.layers and window.layers[1]
  local root = tiled and tiled.layout
  local target = nil
  if strip.studio_editor and contains(root, strip.studio_editor) then
    target = strip.studio_editor
  elseif strip.studio_agent and contains(root, strip.studio_agent) then
    target = strip.studio_agent
  end
  if target then
    return rex.call("session.focus_block", { session_id = strip.session_id, block_id = target })
  end
end

function M.back(strip, view, window, bid)
  if M.matches(strip, view, window, bid) then
    return rex.call("session.focus_block", { session_id = view.session_id, block_id = strip_id(strip) })
  end
end

function M.matches(strip, view, window, bid)
  local link = strip and strip.workspace
  if not (link and link.block_id == bid and owns_layer(view, link)) then return false end
  if strip.studio then
    return M.studio_target_rect(strip, window) ~= nil
  end
  return main_tree(strip, window) ~= nil
end

function M.open(strip, view, window, target)
  local tree = main_tree(strip, window)
  if not tree or not tree.rect or not contains(tree, strip.dev_main) or view.session_id ~= target.session_id then
    return nil, "Layout changed"
  end
  local sid, wid = view.session_id, window.window_id
  local link = strip.workspace
  if link and owns_layer(view, link) and link.window_id == wid then
    if not rex.call("session.resize_layer", { session_id = sid, layer_id = link.layer_id, bounds = tree.rect })
      or not rex.call("session.focus_block", { session_id = sid, block_id = link.block_id }) then
      return nil, "Could not focus workspace"
    end
    link.target = target
  else
    local layer, err = rex.call("session.new_layer", {
      session_id = sid, window_id = wid, bounds = tree.rect, focus = true,
      layout = { block = { flavor = "rexue.agents.view", label = "Agent",
        options = {
          session_id = sid, scope = "session", dev_owner = strip.block_id,
          theme_mode = strip.theme_mode,
        } } },
    })
    if not layer then return nil, tostring(err) end
    link = { session_id = sid, window_id = wid, layer_id = layer.layer_id, block_id = layer.block_ids[1], target = target }
    strip.workspace = link
    -- The plugin connection created the layer; let the displaying client size it.
    rex.call("session.disown_block", { session_id = sid, block_ids = { link.block_id } })
  end
  return link
end

-- Studio in-place peek: binds a floating live-VT overlay strictly to Studio's
-- Agent CLI slot rect (or Editor rect in compact mode) without altering the
-- target agent's home tab or triggering SIGWINCH.
function M.studio_open(strip, view, window, target)
  local rect = M.studio_target_rect(strip, window)
  if not rect then return nil, "Studio slot unavailable" end
  local sid, wid = view.session_id, window.window_id
  local link = strip.workspace
  if link and owns_layer(view, link) and link.window_id == wid then
    if not rex.call("session.resize_layer", { session_id = sid, layer_id = link.layer_id, bounds = rect })
      or not rex.call("session.focus_block", { session_id = sid, block_id = link.block_id }) then
      return nil, "Could not focus peek overlay"
    end
    link.target = target
  else
    local layer, err = rex.call("session.new_layer", {
      session_id = sid, window_id = wid, bounds = rect, focus = true,
      layout = { block = { flavor = "rexue.agents.view", label = "Agent Peek",
        options = {
          session_id = sid, scope = strip.scope or "session",
          dev_owner = strip.block_id, studio_peek = true,
          theme_mode = strip.theme_mode,
        } } },
    })
    if not layer then return nil, tostring(err) end
    link = { session_id = sid, window_id = wid, layer_id = layer.layer_id, block_id = layer.block_ids[1], target = target }
    strip.workspace = link
    rex.call("session.disown_block", { session_id = sid, block_ids = { link.block_id } })
  end
  return link
end

-- A Dev view has exactly one explicit binding. Never auto-select a different
-- process when a target disappears, even if another agent takes its place.
function M.bind(inst, strip)
  local link = strip and strip.workspace
  local item = link and link.block_id == inst.block_id and link.target
  if not item then return end
  inst.items, inst.selected_id = { item }, item.block_id
  inst.message_mode = "live"
  inst.interact, inst.interact_target, inst.notice = true, item, nil
  inst.vt_cache, inst.vt_order, inst.vt_next_poll = {}, {}, 0
  inst.vt_follow, inst.vt_pan_x, inst.vt_pan_y = true, 0, 0
  inst.render_seq = inst.render_seq + 1
end

-- Ten columns leave room for a centered bee, status and name label below.
-- Prefer status and names below when at least five rows are available; use
-- three-row side cards on shorter strips or when they fit more agents on screen.
local function cards(w, h, count)
  if h < 3 or w < 10 or (h < 5 and w < 12) then
    return math.max(1, math.floor(w / 18)), 1, "text"
  end
  local below = math.max(1, math.floor(w / 10))
  local side = math.max(1, math.floor(w / 16))
  local below_cap = below * math.floor(h / 5)
  local side_cap = side * math.floor(h / 3)
  if h < 5 or (count > below_cap and side_cap > below_cap) then
    return side, 3, "side"
  end
  return below, 5, "below"
end

-- Navigation and drawing share the roster bounds. On narrow strips pin a
-- single summary line above the cards so the list flows top-to-bottom.
function M.grid(inst)
  local w, h = inst.width, inst.height
  local left, top = 0, 0
  if w >= 80 then
    left = math.max(28, math.min(52, math.floor(w / 3)))
  elseif h >= 2 then
    top = 1
  end
  w, h = w - left, h - top
  local columns, rows, mode = cards(w, h, #inst.items)
  return { left = left, top = top, width = w, height = h, columns = columns, rows = rows, mode = mode }
end

return M
