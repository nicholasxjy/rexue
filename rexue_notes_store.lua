-- Each note is an ordinary UTF-8 Markdown file. Only generated IDs are filenames.
local fs = rex.fs
local M, Store = {}, {}
Store.__index = Store
local template = "note-XXXXXXXXXXXXXXXX"

local function check(value, message)
  if not value then error(message or "Notes storage failed", 0) end
  return value
end

function M.default_dir()
  return check(fs.realpath(fs.home_dir())) .. "/.rex/notes"
end

function M.open(directory)
  if directory == nil then directory = M.default_dir() end
  if type(directory) == "string" then directory = directory:gsub("/+$", "") end
  return setmetatable({ directory = directory, seen = {}, file_cache = {} }, Store)
end

local function valid_id(id)
  return type(id) == "string" and #id == #template and id:match("^note%-[A-Za-z0-9]+$")
end

local function valid_text(text)
  return type(text) == "string" and not text:find("%z") and utf8.len(text)
end

-- Recheck all components before creating missing parents. Never follow a redirected store.
local function ensure_directory(directory)
  check(type(directory) == "string" and directory:match("^/.") and not directory:find("%z")
    and not directory:find("//") and not (directory .. "/"):find("/%.%.?/"),
    "Expected a canonical absolute notes directory")
  local path = ""
  for part in directory:gmatch("[^/]+") do
    path = path .. "/" .. part
    if not fs.exists(path) then check(fs.mkdir(path)) end
    check(fs.realpath(path) == path, "Unsafe notes directory: " .. path)
  end
end

local function read_note(path, id)
  check(fs.realpath(path) == path, "Note missing or unsafe: " .. path)
  local stat = check(fs.stat(path))
  check(stat.kind == "file", "Unsafe note file: " .. path)
  local text = check(fs.read(path))
  check(#text == stat.size and valid_text(text), "Cannot read complete UTF-8 note: " .. path)
  return { id = id, text = text, updated = stat.mtime }
end

local function list(self, cleanup, opts)
  local force = type(opts) == "table" and opts.force == true
  local notes, seen, next_cache = {}, {}, {}
  local prev_cache = self.file_cache or {}
  for _, entry in ipairs(check(fs.list(self.directory))) do
    local id = entry.name:match("^(.+)%.md$")
    if valid_id(id) then
      local path = self.directory .. "/" .. entry.name
      check(fs.realpath(path) == path, "Note missing or unsafe: " .. path)
      local stat = check(fs.stat(path))
      check(stat.kind == "file", "Unsafe note file: " .. path)
      local cached = prev_cache[id]
      local note
      if not force and cached and cached.mtime == stat.mtime and cached.size == stat.size then
        note = cached.note
      else
        local text = check(fs.read(path))
        check(#text == stat.size and valid_text(text), "Cannot read complete UTF-8 note: " .. path)
        note = { id = id, text = text, updated = stat.mtime }
      end
      notes[#notes + 1], seen[id] = note, note.text
      next_cache[id] = { mtime = stat.mtime, size = stat.size, note = note }
    end
  end
  table.sort(notes, function(a, b)
    if a.updated == b.updated then return a.id < b.id end
    return a.updated > b.updated
  end)
  self.seen = seen
  self.file_cache = next_cache
  return notes
end

-- Rex panes can run in separate Lua VMs. Hold an exclusive directory lock across
-- the comparison and rename/unlink, so two editors cannot both pass a stale check.
local function lock_note(self, cleanup, id, creating)
  local path = self.directory .. "/" .. id .. ".md"
  local lock = self.directory .. "/." .. id .. ".lock"
  local locked, err = fs.mkdir(lock, { exclusive = true })
  check(locked, "Cannot lock note. Retry or inspect " .. lock .. ": " .. tostring(err))
  cleanup.lock = lock
  if creating then
    -- exists() misses dangling links. Also guard against case-insensitive aliases.
    local name = id:lower() .. ".md"
    for _, entry in ipairs(check(fs.list(self.directory))) do
      check(entry.name:lower() ~= name, "Note ID already exists")
    end
  else
    local note = read_note(path, id)
    check(not self.seen[id] or self.seen[id] == note.text, "Note changed on disk. Reload before retrying.")
  end
  return path
end

-- mktemp reserves a private file beside the destination. An interrupted save leaves
-- at most a hidden draft and lock, never a partially written Markdown file.
local function save(self, cleanup, id, text)
  check(valid_text(text), "Expected UTF-8 Markdown text")
  if id ~= nil then check(valid_id(id), "Invalid note ID") end
  local prefix = self.directory .. "/."
  local result = check(rex.exec({ "/usr/bin/mktemp", prefix .. template }))
  check(result.ok, "Cannot create a note draft: " .. result.stderr)
  local temp = result.stdout:gsub("\n$", "")
  local generated = temp:sub(#prefix + 1)
  check(temp:sub(1, #prefix) == prefix and valid_id(generated), "Invalid note draft path")
  cleanup.draft = temp
  check(fs.write(temp, text))
  local stat = check(fs.stat(temp))
  check(stat.size == #text, "Incomplete note write")
  local path = lock_note(self, cleanup, id or generated, id == nil)
  check(os.rename(temp, path))
  cleanup.draft = nil
  id = id or generated
  self.seen[id] = text
  local record = { id = id, text = text, updated = stat.mtime }
  if self.file_cache then
    self.file_cache[id] = { mtime = stat.mtime, size = stat.size, note = record }
  end
  return record
end

local function delete(self, cleanup, id)
  check(valid_id(id), "Invalid note ID")
  local path = lock_note(self, cleanup, id, false)
  check(os.remove(path))
  self.seen[id] = nil
  if self.file_cache then self.file_cache[id] = nil end
  return true
end

local function run(self, operation, ...)
  local cleanup = {}
  local ok, result = pcall(function(...)
    ensure_directory(self.directory)
    return operation(self, cleanup, ...)
  end, ...)
  for _, path in pairs(cleanup) do
    local removed, err = os.remove(path)
    if not removed then rex.log("warn", "Rexue Notes: " .. tostring(err)) end
  end
  if not ok then return nil, tostring(result) end
  return result
end

function Store:list(opts)
  return run(self, list, opts)
end

function Store:save(id, text)
  return run(self, save, id, text)
end

function Store:delete(id)
  return run(self, delete, id)
end

return M
