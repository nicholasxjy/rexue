-- Rexue runs on the Rex server that owns the local terminal and its files.
local fs = rex.fs
local home = assert(fs.realpath(fs.home_dir()))
local store = home .. "/.rex/worktrees"
local terminal = "com.superlogical.terminal"
local diff_flavor = "com.rexue.diff.view"
local agents_flavor = "rexue.agents.view"
local notes_flavor = "com.rexue.notes.view"
local tasks_flavor = "com.rexue.tasks.view"
local script_dir = fs.script_dir()

local function check(value, message)
  if not value then error(message, 0) end
  return value
end

local function basename(path)
  return path:match("([^/]+)/?$")
end

local function parent(path)
  return path:match("^(.+)/[^/]+$") or "/"
end

local function roots(config)
  -- Only one setting, with double-quoted paths. Decode strings as data, never Lua.
  local text = check(fs.read(config))
  local lines = {}
  for line in text:gmatch("[^\r\n]+") do
    if not line:match("^%s*#") then lines[#lines + 1] = line end
  end
  local array = table.concat(lines, "\n"):match("^%s*projects%s*=%s*(%[.*%])%s*$")
  local paths = array and rex.json.decode((array:gsub(",%s*%]$", "]")))
  check(type(paths) == "table", 'Expected projects = ["~/projects"] in ' .. config)
  local result = {}
  for _, path in ipairs(paths) do
    check(type(path) == "string" and not path:find("%z"), "Invalid project root in " .. config)
    if path == "~" then path = home end
    if path:sub(1, 2) == "~/" then path = home .. path:sub(2) end
    check(path:sub(1, 1) == "/", "Use an absolute path or ~/ in " .. config)
    result[#result + 1] = path:gsub("/+$", "")
  end
  return result
end

local function git_args(dir, ...)
  return { "git", "-C", dir, ... }
end

local function git(dir, ...)
  local r = check(rex.exec(git_args(dir, ...)))
  check(r.ok, r.stderr ~= "" and r.stderr or "Git failed in " .. dir)
  return r.stdout
end

local function top(dir)
  return (git(dir, "rev-parse", "--show-toplevel"):gsub("\n$", ""))
end

local function projects(config)
  local items, seen, pending = {}, {}, {}
  local function collect()
    local p = table.remove(pending, 1)
    local r = check(p.job:wait())
    if r.ok and r.stdout == p.path .. "\n" then
      items[#items + 1] = { id = p.path, title = p.title, subtitle = p.path, icon = "folder" }
    end
  end
  for _, root in ipairs(roots(config)) do
    local entries, err = fs.list(root == "" and "/" or root)
    if not entries then rex.log("warn", "Rexue: " .. err) end
    for _, entry in ipairs(entries or {}) do
      local path = root .. "/" .. entry.name
      if entry.kind == "directory" and fs.exists(path .. "/.git") then
        path = fs.realpath(path)
        if path and not seen[path] then
          seen[path] = true
          pending[#pending + 1] = {
            path = path, title = (basename(root) or "") .. "/" .. entry.name,
            job = check(rex.exec.start(git_args(path, "rev-parse", "--show-toplevel"))),
          }
          if #pending == 12 then collect() end
        end
      end
    end
  end
  while #pending > 0 do collect() end
  table.sort(items, function(a, b)
    if a.title == b.title then return a.id < b.id end
    return a.title < b.title
  end)
  return items
end

local function prompt(options)
  check(#options.items <= 2000, "Too many items for the Rex picker (limit 2000): " .. options.title)
  local id, why, detail = rex.ui.pick(options)
  if not id and why ~= "cancelled" then error(detail or why, 0) end
  return id
end

local function pick(title, items)
  return prompt{ title = title, items = items }
end

local function shell(path)
  return rex.layout.block{ flavor = terminal .. ".shell", options = { cwd = path } }
end

local function open_project(config, ctx)
  check(ctx.client_id and not ctx.server, "Open Projects from a local Rex client")
  local items = projects(config)
  check(#items > 0, "No Git projects found. Check " .. config)
  local path = pick("Projects", items)
  if not path then return end
  for _, item in ipairs(items) do
    if item.id == path then
      check(fs.realpath(path) == path and top(path) == path, "Project has moved. Open Projects again.")
      local created, err = rex.call("session.create", {
        label = item.title, initial_windows = { { layout = shell(path) } },
      })
      if not created then error("Check Rex for " .. item.title .. " before retrying. " .. err, 0) end
      rex.client.queue("session.select", { session_id = created.session_id })
      return created
    end
  end
  error("Unknown project selection", 0)
end

-- Parse Git's NUL-delimited records. The first record is the main checkout.
local function registry(dir)
  local raw = git(dir, "worktree", "list", "--porcelain", "-z")
  local list, by_path, row = {}, {}, nil
  for field in raw:gmatch("([^%z]+)%z") do
    local key, value = field:match("^(%S+) ?(.*)$")
    if key == "worktree" then
      row = { path = value }
      list[#list + 1], by_path[value] = row, row
    elseif row then
      row[key] = value
    end
  end
  check(list[1] and not list[1].bare, "A non-bare Git repository is required")
  return { main = list[1].path, list = list, by_path = by_path }
end

-- Inspect only same-named candidates when resolving a storage collision.
local function bucket(config, main)
  local name = basename(main)
  local prefix = basename(parent(main))
  local key = name
  for _, root in ipairs(roots(config)) do
    local other = fs.realpath(root .. "/" .. name)
    if other and other ~= main and fs.exists(other .. "/.git") then
      local r = check(rex.exec(git_args(other, "rev-parse", "--show-toplevel")))
      if r.ok and r.stdout == other .. "\n" then
        check(prefix and prefix ~= basename(parent(other)), "Ambiguous project roots for " .. name)
        key = prefix .. "-" .. name
      end
    end
  end
  return store .. "/" .. key
end

local function ensure_bucket(dir)
  for _, path in ipairs({ home .. "/.rex", store, dir }) do
    if not fs.exists(path) then check(fs.mkdir(path)) end
    check(fs.realpath(path) == path and fs.stat(path).kind == "directory", "Unsafe directory: " .. path)
  end
end

local function view(sid)
  return check(rex.session.view{ session_id = sid })
end

local function process(sid, bid)
  return check(rex.call("block.method", { session_id = sid, block_id = bid, method = "process" }))
end

local function current(ctx, action)
  action = action or "Worktrees"
  check(ctx.client_id and ctx.session_id and ctx.block_id and not ctx.server, "Open " .. action .. " from a local terminal")
  local b = check(rex.session.describe_block{ session_id = ctx.session_id, block_id = ctx.block_id }).block
  local host = check(rex.call("server.status")).host_id
  check(b.creator_name == terminal and b.host_id == host, action .. " requires a local terminal")
  local p = process(ctx.session_id, ctx.block_id)
  local cwd = check(p.foreground and p.foreground.cwd, "Cannot read the terminal working directory")
  local dir = top(cwd)
  local repo = registry(dir)
  repo.host, repo.here = host, check(repo.by_path[dir], "Checkout is no longer registered")
  return repo
end

local function same_checkout(repo, row)
  local fresh = registry(repo.main)
  local now = fresh.by_path[row.path]
  check(fresh.main == repo.main and now and now.HEAD == row.HEAD and now.branch == row.branch
    and now.locked == row.locked and not now.prunable and fs.realpath(row.path) == row.path
    and top(row.path) == row.path and registry(row.path).main == repo.main,
    "Checkout changed. Reopen Worktrees.")
end

local function blocks(window)
  local result = {}
  for _, layer in ipairs(window.layers or {}) do
    for _, b in ipairs(layer.blocks or {}) do result[#result + 1] = b end
  end
  return result
end

local function inside(cwd, path)
  return cwd == path or cwd:sub(1, #path + 1) == path .. "/"
end

-- Recompute association from live directories, including subdirectories. A renamed
-- tab still matches. A terminal that has left the checkout no longer belongs to it.
local function matches(repo, sid, path, top_cache)
  top_cache = top_cache or {}
  local found, snapshot = {}, view(sid)
  local candidates = {}
  local to_resolve = {}
  local queued = {}
  for _, window in ipairs(snapshot.windows or {}) do
    local panes = blocks(window)
    for _, b in ipairs(panes) do
      if b.host_id == repo.host and b.creator_name == terminal then
        local p = process(sid, b.block_id)
        local fg = p.foreground
        local cwd = fg and fg.cwd and fs.realpath(fg.cwd)
        if cwd and inside(cwd, path) then
          candidates[#candidates + 1] = {
            session = sid, window = window.window_id, block = b.block_id,
            cwd = cwd, pid = fg.pid, name = fg.name, panes = #panes, windows = #snapshot.windows,
          }
          if top_cache[cwd] == nil and not queued[cwd] then
            queued[cwd] = true
            to_resolve[#to_resolve + 1] = cwd
          end
        end
      end
    end
  end
  -- Resolve distinct candidate cwds concurrently via rex.exec.start when available.
  if #to_resolve > 1 and type(rex.exec) == "table" and type(rex.exec.start) == "function" then
    local pending = {}
    for _, cwd in ipairs(to_resolve) do
      pending[#pending + 1] = { cwd = cwd, job = check(rex.exec.start(git_args(cwd, "rev-parse", "--show-toplevel"))) }
    end
    for _, item in ipairs(pending) do
      local r = check(item.job:wait())
      check(r.ok, r.stderr ~= "" and r.stderr or "Git failed in " .. item.cwd)
      top_cache[item.cwd] = (r.stdout:gsub("\n$", ""))
    end
  else
    for _, cwd in ipairs(to_resolve) do
      top_cache[cwd] = top(cwd)
    end
  end
  local matched_win = {}
  for _, c in ipairs(candidates) do
    if not matched_win[c.window] and top_cache[c.cwd] == path then
      matched_win[c.window] = true
      found[#found + 1] = {
        session = c.session, window = c.window, block = c.block,
        pid = c.pid, name = c.name, panes = c.panes, windows = c.windows,
      }
    end
  end
  return found
end

-- The app can still display the previous tab even after the server changed
-- active_window_id. Wait for the invoking client's reply to session.select.
local function show_tab(sid, wid)
  local shown, err = rex.client.perform{
    action = "session.select", args = { session_id = sid, window_id = wid },
  }
  if not shown then error("Tab is open. Select it manually (" .. wid .. "). " .. err, 0) end
end

local function open_tab(repo, sid, path, created)
  local found = not created and matches(repo, sid, path)
  if found and #found > 0 then
    local focused = check(rex.session.focus_block{ session_id = sid, block_id = found[1].block })
    show_tab(sid, found[1].window)
    return focused
  end
  local tab, err = rex.session.new_window{
    session_id = sid, window_label = basename(path), layout = shell(path), focus = true,
  }
  if not tab then
    local prefix = created and ("Worktree created at " .. path .. ". ") or ""
    error(prefix .. "Tab creation unconfirmed. Check Worktrees before retrying. " .. err, 0)
  end
  show_tab(sid, tab.window_id)
  return tab
end

local function create(config, ctx, repo, name)
  check(name ~= "" and name ~= "HEAD" and not name:find("[/\\%c]") and name:sub(1, 1) ~= "-",
    "Use one directory name and a valid new branch name")
  local ref = "refs/heads/" .. name
  local valid = check(rex.exec(git_args(repo.main, "check-ref-format", ref)))
  check(valid.ok, "Invalid branch name: " .. name)
  local here = repo.here
  check(here.HEAD and here.HEAD:find("[^0]"), "Commit to the current branch before creating a worktree")
  check(current(ctx).here.path == here.path, "The invoking terminal changed checkout. Reopen Worktrees.")
  same_checkout(repo, here)
  local dir = bucket(config, repo.main)
  ensure_bucket(dir)
  local path = dir .. "/" .. name
  for _, entry in ipairs(check(fs.list(dir))) do
    check(entry.name ~= name, "Path already exists: " .. path)
  end
  check(not fs.exists(path), "Path already exists: " .. path)
  -- A failing post-checkout hook can leave a registered checkout behind.
  local result = check(rex.exec(git_args(repo.main, "worktree", "add", "-b", name, "--", path, here.HEAD),
    { timeout = 20 }))
  local added = registry(repo.main).by_path[path]
  if not result.ok then
    local state = added and "Worktree registered. Inspect it in Worktrees before continuing: "
      or "Check the branch and directory before retrying: "
    error("Git worktree add did not finish successfully. " .. state .. path .. "\n" .. result.stderr, 0)
  end
  check(added and added.branch == ref and fs.realpath(path) == path,
    "Git completed but the new checkout could not be verified. Inspect " .. path)
  return open_tab(repo, ctx.session_id, path, true)
end

local shells = { bash = true, zsh = true, sh = true, fish = true, nu = true, dash = true, ksh = true }

local function close_target(repo, sid, path)
  local target
  local top_cache = {}
  local sessions = check(rex.call("session.list"))
  for _, session in ipairs(sessions.sessions or {}) do
    for _, tab in ipairs(matches(repo, session.session_id, path, top_cache)) do
      check(not target, "Multiple tabs use this worktree. Close the extra tabs first.")
      target = tab
    end
  end
  if target then
    check(target.session == sid, "This worktree is open in another session")
    check(target.panes == 1 and target.windows > 1, "Move extra panes or open another tab before deleting")
    check(shells[target.name], "Return to a supported shell or close the worktree tab before deleting")
  end
  return target
end

local function still_same_tab(sid, tab, path)
  local snapshot = view(sid)
  for _, w in ipairs(snapshot.windows or {}) do
    if w.window_id == tab.window then
      local panes = blocks(w)
      if #snapshot.windows < 2 or #panes ~= 1 or panes[1].block_id ~= tab.block then return false end
      local fg = process(sid, tab.block).foreground
      return fg and fg.pid == tab.pid and fg.name == tab.name and (not fg.cwd or inside(fg.cwd, path))
    end
  end
  return false
end

local function choose_removal(repo, dir)
  local items = {}
  for _, row in ipairs(repo.list) do
    if row.path ~= repo.main and parent(row.path) == dir and not row.locked and not row.prunable then
      items[#items + 1] = { id = row.path, title = basename(row.path), subtitle = row.path, icon = "branch" }
    end
  end
  items[#items + 1] = { id = "back", title = "← Back to Worktrees",
    subtitle = #items == 0 and "No unlocked managed worktrees to delete" or nil }
  return pick("Delete Worktree", items)
end

local function remove(config, ctx, repo, dir, path)
  local sid = ctx.session_id
  local row = check(repo.by_path[path], "Unknown checkout")
  check(path ~= repo.main and parent(path) == dir and not row.locked and not row.prunable,
    "Only unlocked managed worktrees can be removed")
  local tab = close_target(repo, sid, path)
  local answer = pick("Delete " .. basename(path) .. "?", {
    { id = "back", title = "← Back to Delete Worktree", subtitle = path },
    { id = "cancel", title = "Cancel" },
    { id = "delete", title = tab and "Delete worktree and close tab" or "Delete worktree (no open tab)",
      subtitle = path, detail = "Keep branch" },
  })
  if not answer or answer == "back" then return "back" end
  if answer ~= "delete" then return end
  check(current(ctx).here.path == repo.here.path, "The invoking terminal changed checkout. Reopen Worktrees.")
  check(bucket(config, repo.main) == dir and fs.realpath(dir) == dir, "Managed directory changed")
  same_checkout(repo, row)
  local now = close_target(repo, sid, path)
  check((not tab and not now) or (tab and now and tab.window == now.window and tab.block == now.block
    and tab.pid == now.pid), "Tabs changed. Reopen Worktrees.")
  local removed = check(rex.exec(git_args(repo.main, "worktree", "remove", "--", path), { timeout = 20 }))
  local registered = registry(repo.main).by_path[path]
  if not removed.ok then
    local state = registered and "Worktree still registered. " or "Worktree no longer registered. "
    error(state .. "No tabs closed. Inspect " .. path .. "\n" .. removed.stderr, 0)
  end
  check(not registered and not fs.exists(path),
    "Removal could not be verified. Check Git and the directory before retrying.")
  if tab then
    local message = "Worktree deleted. Check the tab manually: " .. tab.window
    check(still_same_tab(sid, tab, path), message)
    local closed, err = rex.session.close_window{ session_id = sid, window_id = tab.window }
    if not closed then error(message .. ". " .. err, 0) end
  end
  pick("Worktree deleted", { { id = "ok", title = basename(path), subtitle = path, detail = "Branch kept" } })
end

local function choose_worktree(repo)
  local items = {
    { id = "new", title = "New Worktree", icon = "plus" },
    { id = "delete", title = "Delete Worktree", icon = "gear" },
  }
  for _, row in ipairs(repo.list) do
    local title = row.branch and row.branch:gsub("^refs/heads/", "") or "Detached HEAD"
    local detail = row.prunable and "Missing" or row.locked and "Locked" or row == repo.here and "Current"
      or row.path == repo.main and "Main" or nil
    items[#items + 1] = { id = row.path, title = title, subtitle = row.path, icon = "branch", detail = detail }
  end
  return pick("Worktrees · " .. basename(repo.main), items)
end

local function worktrees(config, ctx)
  local deleting = false
  while true do
    -- Re-read Git and the invoking terminal on each return to a list.
    local repo = current(ctx)
    if deleting then
      local dir = bucket(config, repo.main)
      local path = choose_removal(repo, dir)
      if not path or path == "back" then
        deleting = false
      elseif remove(config, ctx, repo, dir, path) ~= "back" then
        return
      end
    else
      local choice = choose_worktree(repo)
      if not choice then return end
      if choice == "new" then
        local answer = prompt{
          title = "New Worktree", placeholder = "New branch from current HEAD", confirm = "Create",
          allow_other = true, items = { { id = "back", title = "← Back to Worktrees" } },
        }
        -- Rex returns typed names as { text = ... }, even for a branch named 'back'.
        if type(answer) == "table" then return create(config, ctx, repo, answer.text) end
      elseif choice == "delete" then
        deleting = true
      else
        same_checkout(repo, check(repo.by_path[choice], "Unknown checkout"))
        return open_tab(repo, ctx.session_id, choice)
      end
    end
  end
end

local function find_diff_block(repo, sid, target)
  local snapshot = view(sid)
  for _, window in ipairs(snapshot.windows or {}) do
    for _, b in ipairs(blocks(window)) do
      if b.host_id == repo.host and b.flavor == diff_flavor then
        local info = rex.call("block.method", {
          session_id = sid, block_id = b.block_id, method = "info",
        })
        if type(info) == "table" and type(info.repo) == "string" then
          local canon = fs.realpath(info.repo) or info.repo
          if canon == target then
            return { session = sid, window = window.window_id, block = b.block_id }
          end
        end
      end
    end
  end
  return nil
end

local function diff_layout(target)
  return rex.layout.block{ flavor = diff_flavor, options = { repo = target } }
end

local function open_diff(ctx)
  local repo = current(ctx)
  local sid = ctx.session_id
  local target = check(fs.realpath(repo.here.path), "Checkout path cannot be resolved")
  local found = find_diff_block(repo, sid, target)
  if found then
    check(rex.session.focus_block{ session_id = sid, block_id = found.block })
    show_tab(sid, found.window)
    local refreshed, err = rex.call("block.method", {
      session_id = sid, block_id = found.block, method = "refresh",
    })
    if not refreshed then
      rex.log("warn", "Rexue: diff refresh failed for " .. found.block .. ": " .. tostring(err))
    end
    return {
      session_id = sid,
      window_id = found.window,
      block_ids = { found.block },
      reused = true,
      refreshed = refreshed ~= nil,
    }
  end
  local split, err = rex.session.new_split{
    session_id = sid,
    anchor_id = ctx.block_id,
    direction = "horizontal",
    side = "after",
    ratio = 0.5,
    focus = true,
    layout = diff_layout(target),
  }
  if not split then
    error("Could not open Diff pane. Ensure rexue_diff is loaded and run rex config reload. " .. err, 0)
  end
  return split
end

local function find_block_window(sid, bid)
  if not bid then return nil end
  local snapshot = view(sid)
  for _, window in ipairs(snapshot.windows or {}) do
    for _, b in ipairs(blocks(window)) do
      if b.block_id == bid then return window.window_id, window end
    end
  end
  return nil
end

local function find_notes_block(window, host)
  for _, layer in ipairs(window.layers or {}) do
    for _, b in ipairs(layer.blocks or {}) do
      if b.flavor == notes_flavor and b.host_id == host then return b.block_id, layer end
    end
  end
end

-- A CLI action has no client to switch tabs, so use the invoking pane's window.
local function open_notes(ctx)
  local sid = check(ctx.session_id, "Open Notes in a Rex session")
  local wid, window = find_block_window(sid, ctx.block_id)
  check(window, "Open Notes from a pane in this session")
  local host = check(rex.call("server.status")).host_id
  local bounds = { 0.15, 0.15, 0.7, 0.7 }
  local bid, layer = find_notes_block(window, host)
  if bid then
    if layer.kind == "tiled" then
      -- Keep the editor and selection from an existing Notes split.
      layer = check(rex.session.float_block{ session_id = sid, block_id = bid, bounds = bounds })
    else
      -- Focusing restores a minimized layer but leaves its stacking order unchanged.
      check(rex.session.raise_layer{ session_id = sid, layer_id = layer.layer_id })
    end
    check(rex.session.focus_block{ session_id = sid, block_id = bid })
    local refreshed, err = rex.call("block.method", {
      session_id = sid, block_id = bid, method = "refresh",
    })
    if not refreshed or refreshed.error then
      error("Could not refresh Notes. " .. tostring(refreshed and refreshed.error or err), 0)
    end
    return { session_id = sid, window_id = wid, layer_id = layer.layer_id, block_ids = { bid }, reused = true }
  end
  local created, err = rex.session.new_layer{
    session_id = sid, window_id = wid,
    bounds = bounds, focus = true,
    layout = rex.layout.block{ flavor = notes_flavor, label = "Notes" },
  }
  if not created then error("Could not open Notes. " .. tostring(err), 0) end
  return created
end

local function find_tasks_block(window, host)
  for _, layer in ipairs(window.layers or {}) do
    for _, b in ipairs(layer.blocks or {}) do
      if b.flavor == tasks_flavor and b.host_id == host then return b.block_id, layer end
    end
  end
end

local function tasks_layout(label)
  return rex.layout.block{ flavor = tasks_flavor, label = label or "Tasks" }
end

local function studio_label(target, suffix)
  local name = (basename(target) or ""):gsub("[%z\1-\31\127]", "")
  if name == "" then return "Rexue " .. suffix end
  local tail = " · " .. suffix
  local max_name = 128 - #tail
  if #name > max_name then
    local last = utf8.offset(name, 0, max_name + 1)
    name = last and name:sub(1, last - 1) or name:sub(1, max_name)
  end
  return name .. tail
end

-- A CLI action has no client to switch tabs, so use the invoking pane's window.
local function open_tasks(ctx)
  check(ctx.session_id and not ctx.server, "Open Tasks from a local Rex session")
  local sid = ctx.session_id
  local wid, window = find_block_window(sid, ctx.block_id)
  check(window, "Open Tasks from a pane in this session")
  local host = check(rex.call("server.status")).host_id
  local bid, layer = find_tasks_block(window, host)
  if bid then
    if layer.kind ~= "tiled" then
      -- Focusing restores a minimized layer but leaves its stacking order unchanged.
      check(rex.session.raise_layer{ session_id = sid, layer_id = layer.layer_id })
    end
    check(rex.session.focus_block{ session_id = sid, block_id = bid })
    local refreshed, err = rex.call("block.method", {
      session_id = sid, block_id = bid, method = "refresh",
    })
    if not refreshed or refreshed.error then
      error("Could not refresh Tasks. " .. tostring(refreshed and refreshed.error or err), 0)
    end
    return { session_id = sid, window_id = wid, block_ids = { bid }, reused = true }
  end
  local root = window.layers and window.layers[1] and window.layers[1].layout
  local anchor = (root and (root.block_id or (root.split and root.split.split_id))) or ctx.block_id
  check(anchor, "Open Tasks from a pane in this session")
  local created, err = rex.session.new_split{
    session_id = sid,
    anchor_id = anchor,
    direction = "horizontal",
    side = "after",
    ratio = 0.7,
    focus = true,
    layout = tasks_layout("Tasks"),
  }
  if not created then error("Could not open Tasks. " .. tostring(err), 0) end
  return created
end

local function agents_label(scope)
  if scope == "session" then return "Agents (Session)" end
  if scope == "all" then return "Agents (All)" end
  return "Agents"
end

local function agents_layout(sid, scope, window_id, dev_main, label)
  label = label or agents_label(scope)
  local opts = { scope = scope, dev_main = dev_main, label = label }
  if scope == "tab" and window_id then opts.window_id = window_id end
  -- Only the local PTY accepts Kitty images. Pin the child to this server,
  -- including when running against a private or non-default Rex socket.
  local script = script_dir .. "/rexue_agents_kitty.lua"
  if fs.exists(script) and fs.exists(script_dir .. "/rexue_bees.json") then
    local server = rex.call("server.status")
    for _, listener in ipairs(server and server.listeners or {}) do
      if listener.primary and listener.transport == "unix" then
        return rex.layout.block{
          flavor = terminal .. ".shell", label = label,
          options = {
            shell = "none",
            command = {
              "rex", "-S", listener.endpoint, "--autostart=false", "do", script,
              "-s", sid, "--args", rex.json.encode(opts),
            },
          },
        }
      end
    end
  end
  return rex.layout.block{
    flavor = agents_flavor,
    label = label,
    options = { session_id = sid, scope = scope, dev_main = dev_main, window_id = opts.window_id },
  }
end

local function open_agents(ctx, scope)
  scope = scope or "tab"
  check(ctx.session_id and not ctx.server and (ctx.client_id or scope == "all"),
    "Open Agents from a local Rex session")
  local sid = ctx.session_id
  local anchor_window = find_block_window(sid, ctx.block_id)
  local layout = agents_layout(sid, scope, anchor_window)
  if scope == "all" then
    local wid = check(anchor_window or (not ctx.block_id and view(sid).active_window_id),
      "Open Agents (All) from a window in this session")
    local layer, err = rex.session.new_layer{
      session_id = sid, window_id = wid,
      bounds = { 0.1, 0.1, 0.8, 0.8 },
      layout = layout, focus = true,
    }
    if not layer then error("Agents floating pane could not be opened. " .. tostring(err), 0) end
    -- The layer already has focus in the invoking tab, including for CLI calls.
    return {
      reused = false, scope = scope, session_id = sid, window_id = wid, layer_id = layer.layer_id,
      block_id = check(layer.block_ids and layer.block_ids[1], "Missing block ID for Agents floating pane"),
    }
  end

  local bid, wid
  if anchor_window and rex.session.new_split then
    local split = rex.session.new_split{
      session_id = sid,
      anchor_id = ctx.block_id,
      direction = "horizontal",
      side = "after",
      ratio = 0.6,
      layout = layout,
      focus = true,
    }
    if split and split.block_ids and split.block_ids[1] then
      bid = split.block_ids[1]
      wid = find_block_window(sid, bid) or anchor_window
    end
  end
  if not bid then
    local tab, err = rex.session.new_window{
      session_id = sid,
      window_label = agents_label(scope),
      layout = layout,
      focus = true,
    }
    if not tab then error("Agents view could not be opened. " .. tostring(err), 0) end
    bid = tab.block_ids[1]
    wid = tab.window_id
  end
  show_tab(sid, wid)
  return { reused = false, scope = scope, session_id = sid, window_id = wid, block_id = bid }
end

-- A vertical stack of Diff and Tasks beside a vertical stack of the strip and the original tree.
local before_right = 1 - 0.20
local before_main = 0.15
local before_tasks = 0.5
local studio_windows = {}

local function has_block(node, bid)
  if node.block_id then return node.block_id == bid end
  return has_block(node.split.before, bid) or has_block(node.split.after, bid)
end

local function dev_read(sid, id, method)
  return rex.call("block.method", { session_id = sid, block_id = id, method = method })
end

local function block_flavors(tiled)
  local flavors = {}
  for _, b in ipairs(tiled and tiled.blocks or {}) do flavors[b.block_id] = b.flavor end
  return flavors
end

local function studio_controller(sid, tiled, agents, diff, tasks)
  local flavors = block_flavors(tiled)
  if diff and flavors[diff] ~= diff_flavor then return end
  if tasks and flavors[tasks] ~= tasks_flavor then return end
  local controller
  if flavors[agents] == agents_flavor then
    controller = agents
  elseif flavors[agents] == terminal .. ".shell" then
    local all = check(rex.call("session.list_blocks", { session_id = sid }))
    for _, b in ipairs(all.blocks) do
      if b.placement == "detached" and b.flavor == agents_flavor then
        local frame = dev_read(sid, b.block_id, "image_frame")
        if frame and frame.target == agents then controller = b.block_id break end
      end
    end
  end
  return controller
end

-- After a config reload the views outlive this script. Recover only matching
-- panes on the outer borders. A Kitty view has a separate, detached controller.
local function recover_studio_layout(sid, tiled, bid)
  local outer = tiled.layout.split
  if not outer then return end
  local flavors = block_flavors(tiled)
  local inner, diff, tasks
  if outer.direction == "horizontal" then
    inner = outer.before.split
    if outer.after.block_id then
      if flavors[outer.after.block_id] == diff_flavor then
        diff = outer.after.block_id
      elseif flavors[outer.after.block_id] == tasks_flavor then
        tasks = outer.after.block_id
      else
        return
      end
    elseif outer.after.split then
      local side = outer.after.split
      if side.direction ~= "vertical" then return end
      diff, tasks = side.before.block_id, side.after.block_id
      if not diff or not tasks then return end
    else
      return
    end
  elseif outer.direction == "vertical" then
    inner = outer
  else
    return
  end
  if not inner or inner.direction ~= "vertical" then return end
  local agents = inner.before.block_id
  if not agents then return end
  local controller = studio_controller(sid, tiled, agents, diff, tasks)
  local state = controller and dev_read(sid, controller, "snapshot")
  if not state or not state.dev_main or state.scope ~= "session" or state.session_id ~= sid then return end
  local info = diff and check(dev_read(sid, diff, "info"))
  local main = has_block(inner.after, bid) and bid or state.dev_main
  return { session = sid, main = main, agents = agents, diff = diff, tasks = tasks, target = info and info.repo or nil }
end

local function studio_borders(sid, tiled, previous)
  local center = tiled.layout
  local right, top, sidebar
  local has_diff, has_tasks = false, false
  if previous and previous.session == sid then
    has_diff = previous.diff ~= nil and has_block(center, previous.diff)
    has_tasks = previous.tasks ~= nil and has_block(center, previous.tasks)
    if has_diff and has_tasks then
      right = center.split
      sidebar = right and right.direction == "horizontal" and right.after.split or nil
      check(sidebar and sidebar.direction == "vertical"
        and sidebar.before.block_id == previous.diff and sidebar.after.block_id == previous.tasks,
        "The Studio sidebar panes have moved. Restore their position before running Rexue Studio.")
      center = right.before
    elseif has_diff then
      right = center.split
      check(right and right.direction == "horizontal" and right.after.block_id == previous.diff,
        "The Studio Diff pane has moved. Restore its position before running Rexue Studio.")
      center = right.before
    elseif has_tasks then
      right = center.split
      check(right and right.direction == "horizontal" and right.after.block_id == previous.tasks,
        "The Studio Tasks pane has moved. Restore its position before running Rexue Studio.")
      center = right.before
    end
    if has_block(center, previous.agents) then
      top = center.split
      check(top and top.direction == "vertical" and top.before.block_id == previous.agents,
        "The Studio Agents pane has moved. Restore its position before running Rexue Studio.")
      center = top.after
    end
  end
  return center, right, top, sidebar, has_diff, has_tasks
end

local function studio_layout(ctx)
  local sid, bid = ctx.session_id, ctx.block_id
  check(sid and bid and not ctx.server, "Open Rexue Studio from a local terminal")
  local wid, window = find_block_window(sid, bid)
  local tiled = window and window.layers[1]
  check(tiled and tiled.kind == "tiled",
    "Open Rexue Studio from a tiled terminal")

  -- Kitty renders Agents in a PTY. Track both kinds by ID, never by the pane title.
  local previous = studio_windows[wid] or recover_studio_layout(sid, tiled, bid)
  local center, right, top, sidebar, has_diff, has_tasks = studio_borders(sid, tiled, previous)
  local agents = top and previous.agents
  local controller = agents and check(studio_controller(sid, tiled, agents),
    "Studio Agents controller not ready. Retry Rexue Studio.")
  if not has_block(tiled.layout, bid) then
    -- Only the interactive Studio view can invoke this from a floating layer.
    local state = controller and dev_read(sid, controller, "snapshot")
    check(state and state.workspace_id == bid, "Open Rexue Studio from a tiled terminal")
  end
  if not has_block(center, bid) then bid = previous.main end
  check(bid and has_block(center, bid), "Run Rexue Studio from the working pane")
  local repo = current({ client_id = ctx.client_id, session_id = sid, block_id = bid }, "Rexue Studio")
  local target = check(fs.realpath(repo.here.path), "Checkout path cannot be resolved")
  local agents_pane_label = studio_label(target, "Session")
  local tasks_pane_label = studio_label(target, "Tasks")
  local function split(node, direction, side, ratio, layout)
    local result, err = rex.session.new_split{
      session_id = sid, anchor_id = node.block_id or node.split.split_id,
      direction = direction, side = side, ratio = ratio, focus = false, layout = layout,
    }
    return result and result.block_ids[1], err
  end
  local function resize(border, ratio, before, after)
    if border.ratio ~= ratio then
      check(rex.session.resize_pane{ session_id = sid, direction = border.direction, ratio = ratio,
        before_block_id = before, after_block_id = after })
    end
  end
  local function close_sidebar_pane(id, expected_flavor)
    -- Never touch a pane that has since moved out of this tab or changed position.
    local current_id, live = find_block_window(sid, id)
    local live_tiled = live and live.layers[1]
    local outer = live_tiled and live_tiled.layout.split
    local flavors = block_flavors(live_tiled)
    check(current_id == wid and outer and outer.direction == "horizontal"
      and has_block(outer.before, bid) and has_block(outer.after, id)
      and id ~= bid and flavors[id] == expected_flavor,
      "Layout changed. Check the Studio sidebar before retrying.")
    check(rex.call("block.close", { session_id = sid, block_id = id, keep_last = true }))
  end

  if controller then
    local reset = rex.call("block.method", { session_id = sid, block_id = controller,
      method = "dev_reset", args = { main = bid } })
    check(reset and reset.ok, "Check the Studio workspace before retrying.")
  end

  local reuse_diff = has_diff and previous.target == target
  local created_diff = false
  local diff
  if reuse_diff then
    diff = previous.diff
    check(rex.call("block.method", { session_id = sid, block_id = diff, method = "refresh" }))
  elseif has_diff then
    -- Keep an old Diff alive until the new panes exist, even on a checkout change.
    diff = check(split({ block_id = previous.diff }, "vertical", "before", before_tasks, diff_layout(target)))
    created_diff = true
  elseif has_tasks then
    diff = check(split({ block_id = previous.tasks }, "vertical", "before", before_tasks, diff_layout(target)))
    created_diff = true
  else
    diff = check(split(tiled.layout, "horizontal", "after", before_right, diff_layout(target)))
    created_diff = true
  end

  local reuse_tasks = has_tasks
  local created_tasks = false
  local tasks
  if reuse_tasks then
    tasks = previous.tasks
    check(rex.call("block.method", { session_id = sid, block_id = tasks, method = "refresh" }))
    check(rex.call("session.set_block_label", { session_id = sid, block_id = tasks, label = tasks_pane_label }))
  else
    local err
    tasks, err = split({ block_id = diff }, "vertical", "after", before_tasks, tasks_layout(tasks_pane_label))
    if not tasks then
      if created_diff then close_sidebar_pane(diff, diff_flavor) end
      error("Could not open Tasks. " .. tostring(err), 0)
    end
    created_tasks = true
  end

  if agents then
    check(rex.call("session.set_block_label", { session_id = sid, block_id = agents, label = agents_pane_label }))
  else
    local err
    agents, err = split(center, "vertical", "before", before_main, agents_layout(sid, "session", wid, bid, agents_pane_label))
    if not agents then
      if created_tasks then close_sidebar_pane(tasks, tasks_flavor) end
      if created_diff then close_sidebar_pane(diff, diff_flavor) end
      error("Could not open Agents (Session). " .. tostring(err), 0)
    end
  end

  if has_diff and not reuse_diff then close_sidebar_pane(previous.diff, diff_flavor) end
  local state = { session = sid, main = bid, agents = agents, diff = diff, tasks = tasks, target = target }
  studio_windows[wid] = state
  local reused = top ~= nil and reuse_diff == true and reuse_tasks == true
  if not reused then
    -- Rex.app can autobalance a tab shortly after a pane opens or closes.
    -- Read back the borders after the client has processed the splits.
    rex.sleep(0.12)
    local live_wid, live = find_block_window(sid, bid)
    check(live_wid == wid, "The working pane moved while creating Rexue Studio")
    local _, outer, inner, side = studio_borders(sid, live.layers[1], state)
    right = check(outer, "Studio sidebar no longer present")
    top = check(inner, "Agents pane no longer present")
    sidebar = check(side, "Tasks pane no longer present")
  end
  resize(right, before_right, bid, diff)
  resize(top, before_main, agents, bid)
  resize(sidebar, before_tasks, diff, tasks)
  if window.focused_block_id ~= bid then
    check(rex.session.focus_block{ session_id = sid, block_id = bid })
  end
  if window.tiled_zoomed_block_id then
    check(rex.session.zoom_block{ session_id = sid, window_id = wid, zoom = false })
  end
  return { session_id = sid, window_id = wid, block_ids = { agents, diff, tasks }, reused = reused }
end

return function(config, opts)
  rex.action{ name = "rexue_projects", title = "Projects", category = "Rexue",
    run = function(ctx) return open_project(config, ctx) end }
  rex.action{ name = "rexue_worktrees", title = "Worktrees", category = "Rexue",
    run = function(ctx) return worktrees(config, ctx) end }
  if opts and opts.diff == true then
    rex.plugin{ name = "rexue_diff", module = "rexue_diff" }
    rex.action{ name = "rexue_diff", title = "Diff", category = "Rexue",
      run = function(ctx) return open_diff(ctx) end }
  end
  if opts and opts.agents == true and opts.diff == true and opts.tasks == true then
    rex.action{ name = "rexue_studio", title = "Rexue Studio", category = "Rexue", run = studio_layout }
  end
  if opts and opts.notes == true then
    rex.plugin{ name = "rexue_notes", module = "rexue_notes" }
    rex.action{ name = "rexue_notes", title = "Notes", category = "Rexue", run = open_notes }
  end
  if opts and opts.tasks == true then
    rex.plugin{ name = "rexue_tasks", module = "rexue_tasks" }
    rex.action{ name = "rexue_tasks", title = "Tasks", category = "Rexue", run = open_tasks }
  end
  if opts and opts.agents == true then
    rex.plugin{ name = "rexue_agents", module = "rexue_agents" }
    rex.action{ name = "rexue_agents", title = "Agents", category = "Rexue",
      run = function(ctx) return open_agents(ctx, "tab") end }
    rex.action{ name = "rexue_agents_session", title = "Agents (Session)", category = "Rexue",
      run = function(ctx) return open_agents(ctx, "session") end }
    rex.action{ name = "rexue_agents_all", title = "Agents (All)", category = "Rexue",
      run = function(ctx) return open_agents(ctx, "all") end }
  end
end
