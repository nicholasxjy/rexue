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

local function is_array(t)
  if type(t) ~= "table" then return false end
  local count = 0
  for k in pairs(t) do
    if type(k) ~= "number" or k < 1 or k ~= math.floor(k) then return false end
    count = count + 1
  end
  return count == #t
end

local function scan_array(body, start)
  local n = #body
  if body:sub(start, start) ~= "[" then return nil end
  local i, in_str, escaped = start + 1, false, false
  while i <= n do
    local ch = body:sub(i, i)
    if in_str then
      if escaped then
        escaped = false
      elseif ch == "\\" then
        escaped = true
      elseif ch == '"' then
        in_str = false
      end
    else
      if ch == '"' then
        in_str = true
      elseif ch == "]" then
        return body:sub(start, i), i + 1
      elseif ch == "[" then
        return nil
      end
    end
    i = i + 1
  end
  return nil
end

local function decode_string_array(raw, key, config)
  local cleaned = raw:gsub(",%s*%]$", "]")
  local ok, arr = pcall(rex.json.decode, cleaned)
  check(ok and is_array(arr), 'Expected projects = ["~/projects"] in ' .. config)
  for _, item in ipairs(arr) do
    check(type(item) == "string" and not item:find("%z"), "Invalid " .. key .. " entry in " .. config)
  end
  return arr
end

local allowed_config_keys = { projects = true, editor = true, agent = true }

local function read_config(config, allow_missing)
  -- Decode settings as data, never Lua. Supports projects plus optional editor/agent argv arrays.
  if allow_missing and not fs.exists(config) then
    return { projects = {}, has_projects = false, editor = nil, agent = nil }
  end
  local text = check(fs.read(config))
  local lines = {}
  for line in text:gmatch("[^\r\n]+") do
    if not line:match("^%s*#") then lines[#lines + 1] = line end
  end
  local body = table.concat(lines, "\n")
  local pos, len = 1, #body
  local seen = {}
  local cfg = { projects = {}, has_projects = false, editor = nil, agent = nil }

  while pos <= len do
    local ws_end = body:match("^%s*()", pos)
    pos = ws_end or (len + 1)
    if pos > len then break end
    if body:sub(pos, pos) == "#" then
      local nl = body:find("\n", pos, true)
      pos = nl and (nl + 1) or (len + 1)
    else
      local key, after_eq = body:match("^([%a_][%w_%-]*)%s*=%s*()", pos)
      check(key and allowed_config_keys[key] and not seen[key],
        'Expected projects = ["~/projects"] in ' .. config)
      seen[key] = true
      local raw, next_pos = scan_array(body, after_eq)
      check(raw, 'Expected projects = ["~/projects"] in ' .. config)
      local arr = decode_string_array(raw, key, config)
      if key == "projects" then
        cfg.has_projects = true
        for _, path in ipairs(arr) do
          if path == "~" then path = home end
          if path:sub(1, 2) == "~/" then path = home .. path:sub(2) end
          check(path:sub(1, 1) == "/", "Use an absolute path or ~/ in " .. config)
          cfg.projects[#cfg.projects + 1] = path:gsub("/+$", "")
        end
      else
        check(#arr >= 1 and arr[1]:match("%S") ~= nil,
          "Expected a non-empty " .. key .. ' = ["command", ...] array in ' .. config)
        cfg[key] = arr
      end
      pos = next_pos
      local trail_end = body:match("^[ \t]*()", pos)
      pos = trail_end or pos
      if pos <= len then
        local ch = body:sub(pos, pos)
        if ch == "#" then
          local nl = body:find("\n", pos, true)
          pos = nl and (nl + 1) or (len + 1)
        elseif ch == "\n" or ch == "\r" then
          pos = pos + 1
        else
          error('Expected projects = ["~/projects"] in ' .. config, 0)
        end
      end
    end
  end
  return cfg
end

local function roots(config)
  local cfg = read_config(config, false)
  check(cfg.has_projects, 'Expected projects = ["~/projects"] in ' .. config)
  return cfg.projects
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
    layout = rex.layout.block{ flavor = tasks_flavor, label = "Tasks" },
  }
  if not created then error("Could not open Tasks. " .. tostring(err), 0) end
  return created
end

local function agents_label(scope)
  if scope == "session" then return "Agents (Session)" end
  if scope == "all" then return "Agents (All)" end
  return "Agents"
end

local function agents_layout(sid, scope, window_id, dev_main)
  local label = agents_label(scope)
  local opts = { scope = scope, dev_main = dev_main }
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

-- A full-height Diff beside a vertical stack of the strip and the original tree.
local before_diff = 1 - 0.20
local before_main = 0.15
local dev_windows = {}

local function has_block(node, bid)
  if node.block_id then return node.block_id == bid end
  return has_block(node.split.before, bid) or has_block(node.split.after, bid)
end

local function dev_read(sid, id, method)
  return rex.call("block.method", { session_id = sid, block_id = id, method = method })
end

local function dev_controller(sid, tiled, agents, diff)
  local flavors = {}
  for _, b in ipairs(tiled.blocks) do flavors[b.block_id] = b.flavor end
  if diff and flavors[diff] ~= diff_flavor then return end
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

-- After a config reload the views outlive this script. Recover only a matching
-- pair on the outer borders. A Kitty view has a separate, detached controller.
local function recover_dev_layout(sid, tiled, bid)
  local outer = tiled.layout.split
  local inner = outer and outer.before.split
  if not inner or outer.direction ~= "horizontal" or inner.direction ~= "vertical" then return end
  local diff, agents = outer.after.block_id, inner.before.block_id
  if not diff or not agents then return end
  local controller = dev_controller(sid, tiled, agents, diff)
  local state = controller and dev_read(sid, controller, "snapshot")
  if not state or not state.dev_main or state.scope ~= "session" or state.session_id ~= sid then return end
  local info = check(dev_read(sid, diff, "info"))
  local main = has_block(inner.after, bid) and bid or state.dev_main
  return { session = sid, main = main, agents = agents, diff = diff, target = info.repo }
end

local function dev_borders(sid, tiled, previous)
  local center = tiled.layout
  local right, top
  if previous and previous.session == sid then
    if has_block(center, previous.diff) then
      right = center.split
      check(right and right.direction == "horizontal" and right.after.block_id == previous.diff,
        "The Dev Diff pane has moved. Restore its position before running Layout (Dev).")
      center = right.before
    end
    if has_block(center, previous.agents) then
      top = center.split
      check(top and top.direction == "vertical" and top.before.block_id == previous.agents,
        "The Dev Agents pane has moved. Restore its position before running Layout (Dev).")
      center = top.after
    end
  end
  return center, right, top
end

local function dev_layout(ctx)
  local sid, bid = ctx.session_id, ctx.block_id
  check(sid and bid and not ctx.server, "Open Layout (Dev) from a local terminal")
  local wid, window = find_block_window(sid, bid)
  local tiled = window and window.layers[1]
  check(tiled and tiled.kind == "tiled",
    "Open Layout (Dev) from a tiled terminal")

  -- Kitty renders Agents in a PTY. Track both kinds by ID, never by the pane title.
  local previous = dev_windows[wid] or recover_dev_layout(sid, tiled, bid)
  local center, right, top = dev_borders(sid, tiled, previous)
  local agents = top and previous.agents
  local controller = agents and check(dev_controller(sid, tiled, agents),
    "Dev Agents controller not ready. Retry Layout (Dev).")
  if not has_block(tiled.layout, bid) then
    -- Only the interactive Dev view can invoke this from a floating layer.
    local state = controller and dev_read(sid, controller, "snapshot")
    check(state and state.workspace_id == bid, "Open Layout (Dev) from a tiled terminal")
  end
  if not has_block(center, bid) then bid = previous.main end
  check(bid and has_block(center, bid), "Run Layout (Dev) from the working pane")
  local repo = current({ client_id = ctx.client_id, session_id = sid, block_id = bid }, "Layout (Dev)")
  local target = check(fs.realpath(repo.here.path), "Checkout path cannot be resolved")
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
  local function close_diff(id)
    -- Never touch a pane that has since moved out of this tab or changed position.
    local current_id, live = find_block_window(sid, id)
    local outer = live and live.layers[1].layout.split
    if outer and right and outer.after.block_id == previous.diff and id ~= previous.diff then
      outer = outer.before.split
    end
    check(current_id == wid and outer and outer.after.block_id == id and has_block(outer.before, bid),
      "Layout changed. Check the Diff pane before retrying.")
    check(rex.call("block.close", { session_id = sid, block_id = id, keep_last = true }))
  end

  if controller then
    local reset = rex.call("block.method", { session_id = sid, block_id = controller,
      method = "dev_reset", args = { main = bid } })
    check(reset and reset.ok, "Check the Dev workspace before retrying.")
  end
  local reuse_diff = right and previous.target == target
  local diff
  if reuse_diff then
    diff = previous.diff
    check(rex.call("block.method", { session_id = sid, block_id = diff, method = "refresh" }))
  else
    -- Keep an old Diff alive until both new panes exist, even on a checkout change.
    diff = check(split(right and right.before or tiled.layout, "horizontal", "after", before_diff, diff_layout(target)))
  end
  if not agents then
    local err
    agents, err = split(center, "vertical", "before", before_main, agents_layout(sid, "session", wid, bid))
    if not agents then
      if not reuse_diff then close_diff(diff) end
      error("Could not open Agents (Session). " .. tostring(err), 0)
    end
  end
  if right and not reuse_diff then close_diff(previous.diff) end
  local state = { session = sid, main = bid, agents = agents, diff = diff, target = target }
  dev_windows[wid] = state
  local reused = top ~= nil and reuse_diff == true
  if not reused then
    -- Rex.app can autobalance a tab shortly after a pane opens or closes.
    -- Read back the two new borders after the client has processed the split.
    rex.sleep(0.12)
    local live_wid, live = find_block_window(sid, bid)
    check(live_wid == wid, "The working pane moved while creating Layout (Dev)")
    local _, outer, inner = dev_borders(sid, live.layers[1], state)
    right, top = check(outer, "Diff pane no longer present"), check(inner, "Agents pane no longer present")
  end
  resize(right, before_diff, bid, diff)
  resize(top, before_main, agents, bid)
  if window.focused_block_id ~= bid then
    check(rex.session.focus_block{ session_id = sid, block_id = bid })
  end
  if window.tiled_zoomed_block_id then
    check(rex.session.zoom_block{ session_id = sid, window_id = wid, zoom = false })
  end
  return { session_id = sid, window_id = wid, block_ids = { agents, diff }, reused = reused }
end

local studio_windows = {}

local function find_node(node, bid)
  if not node or not bid then return nil end
  if node.block_id then return node.block_id == bid and node or nil end
  return find_node(node.split.before, bid) or find_node(node.split.after, bid)
end

local function find_split_between(node, a, b)
  if not node or not node.split or not a or not b then return nil end
  local sp = node.split
  if has_block(sp.before, a) and has_block(sp.after, b) then return sp end
  return find_split_between(sp.before, a, b) or find_split_between(sp.after, a, b)
end

local function proc_base(path)
  if type(path) ~= "string" or path == "" then return "" end
  local stripped = path:gsub("/+$", "")
  return (stripped:match("([^/]+)$") or stripped):lower()
end

local function match_agent_proc(proc)
  if type(proc) ~= "table" then return nil end
  local name = (proc.name or ""):lower()
  local argv0 = (proc.argv0 or ""):gsub("^%-", "")
  local argv0_base = proc_base(argv0:match("^(%S+)") or "")
  local invoked = (proc.invoked_path or ""):lower()
  local invoked_base = proc_base(invoked)
  local path = (proc.path or ""):lower()
  local path_base = proc_base(path)
  local script = (proc.script or ""):lower()
  local script_base = proc_base(script)

  local function any_eq(target)
    return name == target or argv0_base == target or invoked_base == target
      or path_base == target or script_base == target
  end
  local function any_grok_ver(s)
    return s:match("^grok%-%d+%.%d+%.%d+") ~= nil
  end

  if any_eq("pi") then return "pi" end
  if (name == "node" or name == "nodejs" or path_base == "node")
    and (script:find("pi%-coding%-agent") or script_base == "pi.js") then
    return "pi"
  end
  if any_eq("agy") or any_eq("antigravity") or any_eq("antigravity-cli")
    or path:find("/antigravity%-cli/", 1, false) or invoked:find("/antigravity%-cli/", 1, false) then
    return "agy"
  end
  if any_eq("codex")
    or ((name == "node" or name == "nodejs" or path_base == "node") and script:find("@openai/codex", 1, true)) then
    return "codex"
  end
  if any_eq("claude") or any_eq("claude-code")
    or ((name == "node" or name == "nodejs" or path_base == "node") and script:find("claude%-code")) then
    return "claude"
  end
  if any_eq("opencode")
    or ((name == "node" or name == "nodejs" or name == "bun" or path_base == "node" or path_base == "bun")
      and script:find("/opencode", 1, true)) then
    return "opencode"
  end
  if any_eq("grok") or any_eq("grok-build-cli")
    or any_grok_ver(name) or any_grok_ver(argv0_base)
    or any_grok_ver(invoked_base) or any_grok_ver(path_base) or any_grok_ver(script_base)
    or invoked:find("/%.grok/") or path:find("/%.grok/") or script:find("/%.grok/") then
    return "grok"
  end
  return nil
end

local function is_agent_process(proc_info)
  if type(proc_info) ~= "table" then return nil end
  local candidates = {}
  if type(proc_info.foreground) == "table" then candidates[#candidates + 1] = proc_info.foreground end
  for _, anc in ipairs(proc_info.ancestors or {}) do
    if type(anc) == "table" then candidates[#candidates + 1] = anc end
  end
  if type(proc_info.child) == "table" then candidates[#candidates + 1] = proc_info.child end
  for _, proc in ipairs(candidates) do
    local agent = match_agent_proc(proc)
    if agent then return agent end
  end
  return nil
end

local function studio_terminal_layout(path, argv, label)
  if type(argv) == "table" and #argv >= 1 then
    return rex.layout.block{
      flavor = terminal .. ".shell",
      label = label,
      options = { cwd = path, shell = "none", login = false, command = argv },
    }
  end
  return rex.layout.block{
    flavor = terminal .. ".shell",
    label = label,
    options = { cwd = path },
  }
end

local function studio_agents_layout(sid, opts)
  local label = "Studio · Agents"
  local script = script_dir .. "/rexue_agents_kitty.lua"
  if fs.exists(script) and fs.exists(script_dir .. "/rexue_bees.json") then
    local server = rex.call("server.status")
    for _, listener in ipairs(server and server.listeners or {}) do
      if listener.primary and listener.transport == "unix" then
        return rex.layout.block{
          flavor = terminal .. ".shell", label = label,
          options = {
            shell = "none",
            login = false,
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
    options = opts,
  }
end

local function studio_tasks_layout()
  return rex.layout.block{
    flavor = tasks_flavor,
    label = "Studio · Tasks",
    options = { studio = true },
  }
end

local function studio_profile(cols, rows, has_diff)
  if has_diff then
    if cols >= 188 and rows >= 24 then
      return {
        mode = "wide",
        want_diff = true,
        r_diff = 0.78,
        r_rail = 0.23,
        r_agents = 0.58,
        r_editor = 0.54,
        workspace_dir = "horizontal",
      }
    elseif cols >= 132 and rows >= 28 then
      return {
        mode = "laptop",
        want_diff = true,
        r_diff = 0.76,
        r_rail = 0.26,
        r_agents = 0.58,
        r_editor = 0.54,
        workspace_dir = "vertical",
      }
    elseif cols >= 104 and rows >= 30 then
      return {
        mode = "split",
        want_diff = false,
        r_rail = 0.27,
        r_agents = 0.58,
        r_editor = 0.53,
        workspace_dir = "vertical",
      }
    end
    return {
      mode = "compact",
      want_diff = false,
      r_top = 0.21,
      workspace_dir = "single",
    }
  end
  if cols >= 144 and rows >= 24 then
    return {
      mode = "wide",
      want_diff = false,
      r_rail = (cols >= 200) and 0.22 or 0.20,
      r_agents = 0.58,
      r_editor = (cols >= 200) and 0.55 or 0.53,
      workspace_dir = "horizontal",
    }
  elseif cols >= 104 and rows >= 30 then
    return {
      mode = "split",
      want_diff = false,
      r_rail = 0.27,
      r_agents = 0.58,
      r_editor = 0.53,
      workspace_dir = "vertical",
    }
  end
  return {
    mode = "compact",
    want_diff = false,
    r_top = 0.21,
    workspace_dir = "single",
  }
end

local function estimate_window_grid(sid, tiled, bid)
  local target_bid = (bid and has_block(tiled.layout, bid)) and bid
    or (tiled.blocks and tiled.blocks[1] and tiled.blocks[1].block_id)
  local node = find_node(tiled.layout, target_bid)
  local sz = target_bid and rex.call("block.method", {
    session_id = sid, block_id = target_bid, method = "size",
  })
  if not node or not node.rect or not sz or not sz.columns or not sz.rows then
    return 160, 45
  end
  local rw, rh = node.rect[3], node.rect[4]
  local cols = (rw and rw > 0) and math.floor(sz.columns / rw + 0.5) or sz.columns
  local rows = (rh and rh > 0) and math.floor(sz.rows / rh + 0.5) or sz.rows
  return cols, rows
end

local function optional_git_checkout(cwd)
  if not cwd or cwd == "" then return nil end
  local r = rex.exec(git_args(cwd, "rev-parse", "--show-toplevel"))
  if not r or not r.ok then return nil end
  local dir = (r.stdout or ""):gsub("\n$", "")
  if dir == "" then return nil end
  local ok, repo = pcall(registry, dir)
  if not ok or not repo or not repo.by_path[dir] then return nil end
  return fs.realpath(dir) or dir
end

-- Recover Studio state after `rex config reload` using only live block flavors,
-- split geometry, and plugin block.method metadata (never pane or window labels).
local function recover_studio(sid, tiled, host)
  local by_id = {}
  for _, b in ipairs(tiled.blocks or {}) do by_id[b.block_id] = b end

  -- Primary recovery: inspect live rexue.agents.view block snapshot.
  for _, b in ipairs(tiled.blocks or {}) do
    local ctrl
    if b.flavor == agents_flavor and b.host_id == host then
      ctrl = b.block_id
    elseif b.flavor == terminal .. ".shell" and b.host_id == host then
      ctrl = dev_controller(sid, tiled, b.block_id)
    end
    if ctrl then
      local snap = dev_read(sid, ctrl, "snapshot")
      if type(snap) == "table" and snap.studio == true and snap.session_id == sid then
        return {
          session = sid,
          agents = b.block_id,
          controller = ctrl,
          tasks = (snap.studio_tasks and has_block(tiled.layout, snap.studio_tasks)) and snap.studio_tasks or nil,
          diff = (snap.studio_diff and has_block(tiled.layout, snap.studio_diff)) and snap.studio_diff or nil,
          editor = (snap.studio_editor and has_block(tiled.layout, snap.studio_editor)) and snap.studio_editor or nil,
          agent = (snap.studio_agent and has_block(tiled.layout, snap.studio_agent)) and snap.studio_agent or nil,
          mode = snap.studio_mode,
          cwd = snap.studio_cwd,
          workspace_id = snap.workspace_id,
        }
      end
    end
  end

  -- Fallback recovery when Agents was closed before a config reload: locate a Studio Tasks rail.
  local root = tiled.layout and tiled.layout.split
  local diff_id
  if root and root.direction == "horizontal" and root.after.block_id then
    local db = by_id[root.after.block_id]
    if db and db.flavor == diff_flavor and db.host_id == host then
      diff_id = db.block_id
      root = root.before and root.before.split or nil
    end
  end
  if root and root.direction == "horizontal" then
    local tasks_id
    if root.before.block_id then
      local tb = by_id[root.before.block_id]
      if tb and tb.flavor == tasks_flavor and tb.host_id == host then
        local info = dev_read(sid, tb.block_id, "info")
        if type(info) == "table" and info.studio == true then tasks_id = tb.block_id end
      end
    elseif root.before.split and root.before.split.direction == "vertical" and root.before.split.after.block_id then
      local tb = by_id[root.before.split.after.block_id]
      if tb and tb.flavor == tasks_flavor and tb.host_id == host then
        local info = dev_read(sid, tb.block_id, "info")
        if type(info) == "table" and info.studio == true then tasks_id = tb.block_id end
      end
    end
    if tasks_id then
      local work = root.after
      local editor_id, agent_id
      if work.split then
        local w1, w2 = work.split.before.block_id, work.split.after.block_id
        if w1 and by_id[w1] and by_id[w1].creator_name == terminal then editor_id = w1 end
        if w2 and by_id[w2] and by_id[w2].creator_name == terminal then agent_id = w2 end
      elseif work.block_id and by_id[work.block_id] and by_id[work.block_id].creator_name == terminal then
        local p = process(sid, work.block_id)
        if is_agent_process(p) then agent_id = work.block_id else editor_id = work.block_id end
      end
      if editor_id or agent_id then
        return {
          session = sid,
          agents = nil,
          tasks = tasks_id,
          diff = diff_id,
          editor = editor_id,
          agent = agent_id,
        }
      end
    end
  end
  return nil
end

local function process_cwd(p)
  if type(p) ~= "table" then return nil end
  if type(p.foreground) == "table" and type(p.foreground.cwd) == "string" and p.foreground.cwd ~= "" then
    return p.foreground.cwd
  end
  if type(p.child) == "table" and type(p.child.cwd) == "string" and p.child.cwd ~= "" then
    return p.child.cwd
  end
  for _, anc in ipairs(p.ancestors or {}) do
    if type(anc) == "table" and type(anc.cwd) == "string" and anc.cwd ~= "" then
      return anc.cwd
    end
  end
  return nil
end

local function open_studio(config, ctx, diff_enabled)
  local sid, bid = ctx.session_id, ctx.block_id
  check(sid and bid and not ctx.server, "Open Studio from a local terminal")
  local cfg = read_config(config, true)
  local host = check(rex.call("server.status")).host_id
  local wid, window = find_block_window(sid, bid)
  local tiled = window and window.layers and window.layers[1]
  check(tiled and tiled.kind == "tiled", "Open Studio from a tiled terminal")

  local previous = studio_windows[wid] or recover_studio(sid, tiled, host)
  local by_id = {}
  for _, b in ipairs(tiled.blocks or {}) do by_id[b.block_id] = b end

  local live = {}
  if previous and previous.session == sid then
    if previous.agents and has_block(tiled.layout, previous.agents) then live.agents = previous.agents end
    if previous.tasks and has_block(tiled.layout, previous.tasks) then live.tasks = previous.tasks end
    if previous.diff and has_block(tiled.layout, previous.diff) then live.diff = previous.diff end
    if previous.editor and has_block(tiled.layout, previous.editor) then live.editor = previous.editor end
    if previous.agent and has_block(tiled.layout, previous.agent) then live.agent = previous.agent end
  end

  local existing_ctrl = live.agents and (dev_controller(sid, tiled, live.agents) or (by_id[live.agents] and by_id[live.agents].flavor == agents_flavor and live.agents))
  if not has_block(tiled.layout, bid) then
    -- Allow re-invoking Studio from its own floating Live-VT peek layer.
    local snap = existing_ctrl and dev_read(sid, existing_ctrl, "snapshot")
    check(type(snap) == "table" and snap.studio == true and snap.workspace_id == bid,
      "Open Studio from a tiled terminal")
  end

  -- Choose a live local terminal block for cwd/repo detection and (on fresh open) PID reuse.
  local seed_bid = live.editor or live.agent
  local invoking_term = by_id[bid] and by_id[bid].creator_name == terminal and by_id[bid].host_id == host and bid or nil
  local cwd_bid = invoking_term or seed_bid
  check(cwd_bid and by_id[cwd_bid] and by_id[cwd_bid].creator_name == terminal and by_id[cwd_bid].host_id == host,
    "Studio requires a local terminal")
  local seed_proc = process(sid, cwd_bid)
  local raw_cwd = process_cwd(seed_proc)
  if not raw_cwd then
    local alt_bid = (cwd_bid == live.agent and live.editor) or (cwd_bid == live.editor and live.agent) or nil
    if alt_bid and by_id[alt_bid] and by_id[alt_bid].creator_name == terminal and by_id[alt_bid].host_id == host then
      raw_cwd = process_cwd(process(sid, alt_bid))
    end
  end
  if not raw_cwd and previous and type(previous.cwd) == "string" and previous.cwd ~= "" then
    raw_cwd = previous.cwd
  end
  check(raw_cwd, "Cannot read the terminal working directory")
  local cwd = fs.realpath(raw_cwd) or raw_cwd
  local studio_repo = optional_git_checkout(cwd)

  if not seed_bid then
    if is_agent_process(seed_proc) then
      live.agent = cwd_bid
    else
      live.editor = cwd_bid
    end
  end

  local cols, rows = estimate_window_grid(sid, tiled, cwd_bid)
  local has_diff = (diff_enabled == true and studio_repo ~= nil)
  local prof = studio_profile(cols, rows, has_diff)

  local created_ids = {}
  local moved_existing = false
  local function rollback()
    for i = #created_ids, 1, -1 do
      local cid = created_ids[i]
      local cur_wid = find_block_window(sid, cid)
      if cur_wid == wid then
        rex.call("block.close", { session_id = sid, block_id = cid, keep_last = true })
      end
    end
  end

  local function do_split(anchor_id, direction, side, ratio, layout, label)
    local res, err = rex.session.new_split{
      session_id = sid,
      anchor_id = anchor_id,
      direction = direction,
      side = side,
      ratio = ratio,
      focus = false,
      layout = layout,
    }
    if not res or not res.block_ids or not res.block_ids[1] then
      rollback()
      error("Could not open Studio " .. label .. " pane. " .. tostring(err), 0)
    end
    local new_id = res.block_ids[1]
    created_ids[#created_ids + 1] = new_id
    return new_id
  end

  local function current_tiled()
    local cur_wid, cur_win = find_block_window(sid, live.editor or live.agent)
    check(cur_wid == wid and cur_win and cur_win.layers and cur_win.layers[1],
      "Studio window changed while arranging panes")
    return cur_win.layers[1], cur_win
  end

  local function build_agents_opts()
    return {
      session_id = sid,
      scope = "session",
      studio = true,
      studio_editor = live.editor,
      studio_agent = live.agent,
      studio_tasks = live.tasks,
      studio_diff = live.diff,
      studio_mode = prof.mode,
      studio_repo = studio_repo,
      studio_cwd = cwd,
      studio_config = { editor = cfg.editor, agent = cfg.agent },
    }
  end

  local primary = live.editor or live.agent
  if prof.mode == "compact" and not (live.editor and live.agent) and not live.tasks and not live.diff then
    if not live.agents then
      local root = current_tiled().layout
      local anchor = root.block_id or (root.split and root.split.split_id) or primary
      live.agents = do_split(anchor, "vertical", "before", prof.r_top, studio_agents_layout(sid, build_agents_opts()), "Agents")
    end
  else
    -- Upgrade a compact top-strip Studio cleanly to left-rail when viewport grows.
    local root_now = current_tiled().layout
    if live.agents and not live.tasks and root_now.split and root_now.split.direction == "vertical"
      and root_now.split.before.block_id == live.agents and has_block(root_now.split.after, primary) then
      local moved = rex.call("session.move_block", {
        session_id = sid,
        block_id = live.agents,
        anchor_block_id = primary,
        direction = "horizontal",
        side = "before",
        ratio = prof.r_rail,
      })
      if moved then moved_existing = true end
    end

    -- 1. Ensure both Editor and Agent CLI exist in the workspace subtree.
    local ws_dir = prof.workspace_dir == "single" and "horizontal" or prof.workspace_dir
    local ws_ratio = prof.r_editor or 0.54
    if not live.editor and live.agent then
      live.editor = do_split(live.agent, ws_dir, "before", ws_ratio,
        studio_terminal_layout(cwd, cfg.editor, "Editor"), "Editor")
    elseif live.editor and not live.agent then
      live.agent = do_split(live.editor, ws_dir, "after", ws_ratio,
        studio_terminal_layout(cwd, cfg.agent, "Agent"), "Agent CLI")
    end

    -- 2. Ensure Tasks (left rail bottom) before Diff and Agents so Agents receives
    --    every live slot ID immediately on creation (including in Kitty PTY mode).
    local rail_ratio = prof.r_rail or 0.23
    local agents_ratio = prof.r_agents or 0.58
    if not live.agents and not live.tasks then
      local cur_layout = current_tiled().layout
      local left_root = cur_layout
      if live.diff and cur_layout.split and cur_layout.split.direction == "horizontal"
        and cur_layout.split.after.block_id == live.diff then
        left_root = cur_layout.split.before
      end
      local anchor = left_root.block_id or (left_root.split and left_root.split.split_id)
      live.tasks = do_split(anchor, "horizontal", "before", rail_ratio, studio_tasks_layout(), "Tasks")
    elseif live.agents and not live.tasks then
      live.tasks = do_split(live.agents, "vertical", "after", agents_ratio, studio_tasks_layout(), "Tasks")
    end

    -- 3. Ensure full-height live Diff on the far right in wide/laptop modes inside Git repos.
    if prof.want_diff then
      if live.diff then
        rex.call("block.method", { session_id = sid, block_id = live.diff, method = "refresh" })
      else
        local root = current_tiled().layout
        local anchor = root.block_id or (root.split and root.split.split_id)
        live.diff = do_split(anchor, "horizontal", "after", prof.r_diff, diff_layout(studio_repo), "Diff")
      end
    end

    -- 4. Ensure Agents (left rail top) last so initial opts carry all live slot IDs.
    if not live.agents and live.tasks then
      live.agents = do_split(live.tasks, "vertical", "before", agents_ratio,
        studio_agents_layout(sid, build_agents_opts()), "Agents")
    end
  end

  local reused = (#created_ids == 0 and not moved_existing)
  if not reused then
    -- Allow Rex.app's asynchronous autobalance to finish before calibrating split borders.
    rex.sleep(0.12)
  end

  local final_tiled, final_window = current_tiled()
  local function calibrate(before_id, after_id, expected_dir, ratio)
    if not before_id or not after_id or not ratio then return end
    local border = find_split_between(final_tiled.layout, before_id, after_id)
    if not border then return end
    if expected_dir and border.direction ~= expected_dir then return end
    if math.abs((border.ratio or 0) - ratio) > 1e-4 then
      check(rex.session.resize_pane{
        session_id = sid,
        direction = border.direction,
        before_block_id = before_id,
        after_block_id = after_id,
        ratio = ratio,
      })
    end
  end

  local ws_anchor = live.editor or live.agent
  if prof.mode == "compact" and not live.tasks and not live.diff and not (live.editor and live.agent) then
    calibrate(live.agents, ws_anchor, "vertical", prof.r_top)
  else
    if prof.r_diff and live.diff then
      calibrate(ws_anchor, live.diff, "horizontal", prof.r_diff)
    end
    calibrate(live.agents or live.tasks, ws_anchor, "horizontal", prof.r_rail or 0.23)
    calibrate(live.agents, live.tasks, "vertical", prof.r_agents or 0.58)
    calibrate(live.editor, live.agent, nil, prof.r_editor or 0.54)
  end

  -- Sync live slot IDs and dismiss any stale live-VT peek in rexue.agents.view.
  -- In Kitty PTY mode the detached controller can still be starting briefly.
  local ctrl
  if live.agents then
    for attempt = 1, 13 do
      ctrl = dev_controller(sid, final_tiled, live.agents)
      if ctrl then break end
      local ab = nil
      for _, b in ipairs(final_tiled.blocks or {}) do
        if b.block_id == live.agents then ab = b break end
      end
      if not ab or ab.flavor ~= terminal .. ".shell" then break end
      if attempt < 13 then rex.sleep(0.08) end
    end
  end
  if ctrl then
    local updated, uerr = rex.call("block.method", {
      session_id = sid,
      block_id = ctrl,
      method = "studio_update",
      args = {
        editor = live.editor,
        agent = live.agent,
        tasks = live.tasks,
        diff = live.diff,
        mode = prof.mode,
        repo = studio_repo,
        cwd = cwd,
        config = { editor = cfg.editor, agent = cfg.agent },
        reset_peek = true,
      },
    })
    if not updated and uerr then
      rex.log("warn", "Rexue: studio_update failed for " .. ctrl .. ": " .. tostring(uerr))
    end
  end

  if final_window.tiled_zoomed_block_id then
    check(rex.session.zoom_block{ session_id = sid, window_id = wid, zoom = false })
  end
  local focus_target = (bid == live.agent and live.agent) or live.editor or live.agent
  if focus_target and final_window.focused_block_id ~= focus_target then
    check(rex.session.focus_block{ session_id = sid, block_id = focus_target })
  end

  local state = {
    session = sid,
    window_id = wid,
    agents = live.agents,
    tasks = live.tasks,
    diff = live.diff,
    editor = live.editor,
    agent = live.agent,
    mode = prof.mode,
    repo = studio_repo,
    cwd = cwd,
  }
  studio_windows[wid] = state

  local block_ids = {}
  for _, id in ipairs({ live.agents, live.tasks, live.diff, live.editor, live.agent }) do
    if id then block_ids[#block_ids + 1] = id end
  end
  return {
    session_id = sid,
    window_id = wid,
    mode = prof.mode,
    cols = cols,
    rows = rows,
    reused = reused,
    block_ids = block_ids,
    agents = live.agents,
    tasks = live.tasks,
    diff = live.diff,
    editor = live.editor,
    agent = live.agent,
    repo = studio_repo,
    cwd = cwd,
  }
end

return function(config, opts)
  rex.action{ name = "rexue_projects", title = "Projects", category = "Rexue",
    run = function(ctx) return open_project(config, ctx) end }
  rex.action{ name = "rexue_worktrees", title = "Worktrees", category = "Rexue",
    run = function(ctx) return worktrees(config, ctx) end }
  local enable_studio = opts and ((opts.agents == true and opts.tasks == true) or opts.studio == true)
  local register_agents_plugin = opts and (opts.agents == true or opts.studio == true)
  local register_tasks_plugin = opts and (opts.tasks == true or opts.studio == true)

  if opts and opts.diff == true then
    rex.plugin{ name = "rexue_diff", module = "rexue_diff" }
    rex.action{ name = "rexue_diff", title = "Diff", category = "Rexue",
      run = function(ctx) return open_diff(ctx) end }
  end
  if opts and opts.agents == true and opts.diff == true then
    rex.action{ name = "rexue_layout_dev", title = "Layout (Dev)", category = "Rexue", run = dev_layout }
  end
  if opts and opts.notes == true then
    rex.plugin{ name = "rexue_notes", module = "rexue_notes" }
    rex.action{ name = "rexue_notes", title = "Notes", category = "Rexue", run = open_notes }
  end
  if register_tasks_plugin then
    rex.plugin{ name = "rexue_tasks", module = "rexue_tasks" }
  end
  if opts and opts.tasks == true then
    rex.action{ name = "rexue_tasks", title = "Tasks", category = "Rexue", run = open_tasks }
  end
  if register_agents_plugin then
    rex.plugin{ name = "rexue_agents", module = "rexue_agents" }
  end
  if opts and opts.agents == true then
    rex.action{ name = "rexue_agents", title = "Agents", category = "Rexue",
      run = function(ctx) return open_agents(ctx, "tab") end }
    rex.action{ name = "rexue_agents_session", title = "Agents (Session)", category = "Rexue",
      run = function(ctx) return open_agents(ctx, "session") end }
    rex.action{ name = "rexue_agents_all", title = "Agents (All)", category = "Rexue",
      run = function(ctx) return open_agents(ctx, "all") end }
  end
  if enable_studio then
    local diff_enabled = opts and opts.diff == true
    rex.action{ name = "rexue_studio", title = "Studio", category = "Rexue",
      run = function(ctx) return open_studio(config, ctx, diff_enabled) end }
  end
end
