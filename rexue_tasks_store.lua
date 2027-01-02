-- Global tasks are stored in a single ordinary UTF-8 Markdown checklist file.
local fs = rex.fs
local M, Store = {}, {}
Store.__index = Store

M.PRIORITIES = { "P1", "P2", "P3" }

local VALID_PRIORITIES = { P1 = true, P2 = true, P3 = true }
local NEXT_PRIORITY = { P1 = "P2", P2 = "P3", P3 = nil }

local tasks_filename = "tasks.md"
local lock_filename = ".tasks.lock"
local draft_template = ".tasks-XXXXXXXXXXXXXXXX"
local conflict_message = "Tasks changed on disk. Press r to reload."
local c1_pattern = "\194[\128-\159]"
local sanitize_reject_pattern = "[%z\1-\8\11-\12\14-\31\127]"
local control_pattern = "[%z\1-\31\127]"

local function check(value, message)
  if not value then error(message or "Tasks storage failed", 0) end
  return value
end

local function is_valid_utf8(text)
  return type(text) == "string" and utf8.len(text) ~= nil
end

local function has_control_chars(text)
  return text:find(control_pattern) ~= nil or text:find(c1_pattern) ~= nil
end

function M.default_dir()
  return check(fs.realpath(fs.home_dir())) .. "/.rex/tasks"
end

function M.open(directory)
  if directory == nil then directory = M.default_dir() end
  if type(directory) == "string" then directory = directory:gsub("/+$", "") end
  return setmetatable({
    directory = directory,
    seen = false,
    preamble = "",
    epilogue = "",
  }, Store)
end

-- Normalize line breaks and tabs to single spaces while preserving internal spaces.
function M.sanitize_text(s)
  if type(s) ~= "string" then return nil, "Expected string task text" end
  if s:find(sanitize_reject_pattern) or s:find(c1_pattern) then
    return nil, "Task text contains unsupported control characters"
  end
  if not is_valid_utf8(s) then return nil, "Task text is not valid UTF-8" end
  local cleaned = s:gsub("\r\n", " "):gsub("[\r\n\t]", " ")
  return cleaned
end

--------------------------------------------------------------------------------
-- Inline Metadata Helpers: Priority ([P1]/[P2]/[P3]) & UTF-8 Tags (#tag)
--------------------------------------------------------------------------------
function M.normalize_priority(p)
  if type(p) ~= "string" then return nil end
  local trimmed = p:match("^%s*(.-)%s*$")
  local inner = trimmed:match("^%[([Pp][123])%]$") or trimmed:match("^([Pp][123])$")
  if not inner then return nil end
  local up = inner:upper()
  return VALID_PRIORITIES[up] and up or nil
end

function M.next_priority(p)
  local norm = M.normalize_priority(p)
  if not norm then return "P1" end
  return NEXT_PRIORITY[norm]
end

-- Strip a leading [P1]/[P2]/[P3] token (case-insensitive) and return (priority, body).
-- If no leading priority is present, also check for a standalone inline [P1]/[P2]/[P3] token.
function M.parse_priority(text)
  if type(text) ~= "string" then return nil, "" end
  local p_lead, rest_lead = text:match("^%s*%[([Pp][123])%]%s+(.*)$")
  if p_lead and rest_lead and rest_lead:match("%S") then
    return p_lead:upper(), rest_lead
  end
  local p_only = text:match("^%s*%[([Pp][123])%]%s*$")
  if p_only then
    return p_only:upper(), ""
  end
  -- Standalone inline token bounded by whitespace or string end.
  local found
  local body = text:gsub("(%s+)%[([Pp][123])%](%s*)", function(sp1, tok, sp2)
    if found then return sp1 .. "[" .. tok .. "]" .. sp2 end
    found = tok:upper()
    if sp2 == "" then return "" end
    return " "
  end)
  if found then
    return found, (body:gsub("^%s+", ""):gsub("%s+$", ""))
  end
  return nil, text
end

-- Extract canonical UTF-8 #tags (preserving first-seen order, deduplicated).
-- Trailing ASCII sentence punctuation is trimmed so "(#ui)," resolves to "#ui".
local function clean_tag_token(tok)
  local cleaned = tok:gsub("[,.;:!?%)%]}\"'`]+$", "")
  if #cleaned < 2 or cleaned:sub(1, 1) ~= "#" then return nil end
  -- Exclude Markdown heading runs like "##" or "#-".
  if cleaned:sub(2, 2) == "#" then return nil end
  local rest = cleaned:sub(2)
  if rest == "" or rest:match("^[%p]+$") then return nil end
  return cleaned
end

function M.extract_tags(text)
  local tags, seen = {}, {}
  if type(text) ~= "string" or text == "" then return tags end
  local pos = 1
  local len = #text
  while pos <= len do
    local hash = text:find("#", pos, true)
    if not hash then break end
    local prev = hash > 1 and text:sub(hash - 1, hash - 1) or ""
    local boundary_ok = (hash == 1) or (prev:match("[%s%(%[{]") ~= nil)
    if boundary_ok then
      local stop = text:find("%s", hash) or (len + 1)
      local raw_tok = text:sub(hash, stop - 1)
      local tag = clean_tag_token(raw_tok)
      if tag and not seen[tag] then
        seen[tag] = true
        tags[#tags + 1] = tag
      end
      pos = stop
    else
      pos = hash + 1
    end
  end
  return tags
end

-- Parse priority and #tags from a task text string without mutating the Markdown string.
function M.parse_meta(text)
  text = type(text) == "string" and text or ""
  local priority, body = M.parse_priority(text)
  local tags = M.extract_tags(body)
  return {
    priority = priority,
    tags = tags,
    body = body,
    raw = text,
  }
end

-- Format canonical task text given body, optional priority, and optional extra tags.
-- Plain tasks (no priority, no extra tags) return body verbatim.
function M.format_task(body, priority, extra_tags)
  body = type(body) == "string" and body or ""
  local existing_p, stripped = M.parse_priority(body)
  local p = M.normalize_priority(priority)
  local out = (existing_p ~= nil) and stripped or body
  if type(extra_tags) == "table" and #extra_tags > 0 then
    local present = {}
    for _, t in ipairs(M.extract_tags(out)) do present[t] = true end
    for _, raw in ipairs(extra_tags) do
      if type(raw) == "string" and raw ~= "" then
        local tok = raw:sub(1, 1) == "#" and raw or ("#" .. raw)
        local cleaned = clean_tag_token(tok)
        if cleaned and not present[cleaned] then
          present[cleaned] = true
          out = (out == "") and cleaned or (out .. " " .. cleaned)
        end
      end
    end
  end
  if p then
    return out ~= "" and ("[" .. p .. "] " .. out) or ("[" .. p .. "]")
  end
  return out
end

-- Return updated task text with priority set (or removed when priority == nil).
function M.set_priority(text, priority)
  local existing_p, body = M.parse_priority(text or "")
  local p = M.normalize_priority(priority)
  if not p then
    return existing_p and body or (text or "")
  end
  return body ~= "" and ("[" .. p .. "] " .. body) or ("[" .. p .. "]")
end

-- Cycle priority on a task text string: nil -> P1 -> P2 -> P3 -> nil.
-- Returns (updated_text, new_priority).
function M.cycle_priority(text)
  local cur_p = M.parse_priority(text or "")
  local nxt = M.next_priority(cur_p)
  return M.set_priority(text or "", nxt), nxt
end

--------------------------------------------------------------------------------
-- Filesystem Safety & Markdown Persistence
--------------------------------------------------------------------------------
local function validate_directory_syntax(directory)
  check(type(directory) == "string" and directory:match("^/.") and not directory:find("%z")
    and not directory:find("//") and not (directory .. "/"):find("/%.%.?/"),
    "Expected a canonical absolute tasks directory")
end

local function entry_exists(dir, name)
  local entries = fs.list(dir)
  if type(entries) ~= "table" then return false end
  for _, entry in ipairs(entries) do
    if entry.name == name then return true end
  end
  return false
end

-- Walk existing components without creating anything. Returns false if the target
-- directory does not exist yet, and raises if any existing component is unsafe.
local function check_existing_directory(directory)
  validate_directory_syntax(directory)
  local path = ""
  for part in directory:gmatch("[^/]+") do
    local parent = path == "" and "/" or path
    path = path .. "/" .. part
    if not fs.exists(path) then
      check(not entry_exists(parent, part), "Unsafe tasks directory: " .. path)
      return false
    end
    check(fs.realpath(path) == path, "Unsafe tasks directory: " .. path)
    local stat = check(fs.stat(path))
    check(stat.kind == "directory", "Unsafe tasks directory: " .. path)
  end
  return true
end

-- Recheck all components before creating missing parents. Never follow a redirected store.
local function ensure_directory(directory)
  validate_directory_syntax(directory)
  local path = ""
  for part in directory:gmatch("[^/]+") do
    local parent = path == "" and "/" or path
    path = path .. "/" .. part
    if not fs.exists(path) then
      check(not entry_exists(parent, part), "Unsafe tasks directory: " .. path)
      check(fs.mkdir(path))
    end
    check(fs.realpath(path) == path, "Unsafe tasks directory: " .. path)
    local stat = check(fs.stat(path))
    check(stat.kind == "directory", "Unsafe tasks directory: " .. path)
  end
end

local function read_raw_file(path)
  check(fs.realpath(path) == path, "Tasks file missing or unsafe: " .. path)
  local stat = check(fs.stat(path))
  check(stat.kind == "file", "Unsafe tasks file: " .. path)
  local raw = check(fs.read(path))
  check(#raw == stat.size, "Cannot read complete tasks file: " .. path)
  return raw
end

local function split_lines(raw)
  local lines = {}
  local pos = 1
  while pos <= #raw do
    local nl = raw:find("\n", pos, true)
    if nl then
      local content = raw:sub(pos, nl - 1)
      if content:sub(-1) == "\r" then content = content:sub(1, -2) end
      lines[#lines + 1] = { content = content, raw = raw:sub(pos, nl) }
      pos = nl + 1
    else
      local content = raw:sub(pos)
      lines[#lines + 1] = { content = content, raw = content }
      pos = #raw + 1
    end
  end
  return lines
end

local function parse_tasks_markdown(raw)
  check(is_valid_utf8(raw), "Cannot read valid UTF-8 tasks file")
  local lines = split_lines(raw)
  local first_task, last_task
  local parsed = {}

  for i, line in ipairs(lines) do
    local mark, text = line.content:match("^%- %[([ xX])%] (.+)$")
    if mark then
      check(not has_control_chars(text),
        "Invalid control character in task on line " .. i .. " in " .. tasks_filename)
      parsed[i] = { done = (mark ~= " "), text = text }
      if not first_task then first_task = i end
      last_task = i
    end
  end

  if not first_task then
    return {}, raw, ""
  end

  local preamble_parts, tasks, epilogue_parts = {}, {}, {}
  for i = 1, first_task - 1 do
    preamble_parts[#preamble_parts + 1] = lines[i].raw
  end
  for i = first_task, last_task do
    local item = parsed[i]
    if item then
      tasks[#tasks + 1] = item
    elseif not lines[i].content:match("^%s*$") then
      error("Unsupported non-task line " .. i .. " in " .. tasks_filename, 0)
    end
  end
  for i = last_task + 1, #lines do
    epilogue_parts[#epilogue_parts + 1] = lines[i].raw
  end

  return tasks, table.concat(preamble_parts), table.concat(epilogue_parts)
end

local function validate_task_entry(entry, index)
  check(type(entry) == "table", "Task " .. index .. " must be a table")
  check(type(entry.done) == "boolean", "Task " .. index .. " done field must be a boolean")
  local text = entry.text
  check(type(text) == "string", "Task " .. index .. " text must be a string")
  check(not has_control_chars(text), "Task " .. index .. " text contains unsupported control characters")
  check(is_valid_utf8(text), "Task " .. index .. " text is not valid UTF-8")
  check(text:match("%S") ~= nil, "Task " .. index .. " text cannot be empty")
  -- Canonicalize priority token when present (explicit entry.priority or lowercase [p1]/[p2]/[p3]).
  -- Plain tasks without priority are written byte-for-byte unchanged.
  if entry.priority ~= nil then
    local p = M.normalize_priority(entry.priority)
    check(p ~= nil, "Task " .. index .. " has invalid priority: " .. tostring(entry.priority))
    text = M.set_priority(text, p)
  else
    local parsed_p = M.parse_priority(text)
    if parsed_p then
      text = M.set_priority(text, parsed_p)
    end
  end
  return text, entry.done
end

local function serialize_tasks(tasks, preamble, epilogue)
  check(type(tasks) == "table", "Expected tasks array")
  local parts = {}
  local pre = preamble or ""
  local epi = epilogue or ""
  if #tasks > 0 and pre ~= "" and pre:sub(-1) ~= "\n" then
    parts[#parts + 1] = pre .. "\n"
  elseif pre ~= "" then
    parts[#parts + 1] = pre
  end
  for i = 1, #tasks do
    local text, done = validate_task_entry(tasks[i], i)
    parts[#parts + 1] = "- [" .. (done and "x" or " ") .. "] " .. text .. "\n"
  end
  if epi ~= "" then
    parts[#parts + 1] = epi
  end
  return table.concat(parts)
end

local function run_with_cleanup(operation)
  local cleanup = {}
  local ok, result = pcall(operation, cleanup)
  for _, path in pairs(cleanup) do
    local removed, err = os.remove(path)
    if not removed then rex.log("warn", "Rexue Tasks: " .. tostring(err)) end
  end
  if not ok then return nil, tostring(result) end
  return result
end

function Store:load()
  local ok, tasks, preamble, epilogue, seen = pcall(function()
    if not check_existing_directory(self.directory) then
      return {}, "", "", false
    end
    local path = self.directory .. "/" .. tasks_filename
    if not fs.exists(path) then
      check(not entry_exists(self.directory, tasks_filename), "Tasks file missing or unsafe: " .. path)
      return {}, "", "", false
    end
    local raw = read_raw_file(path)
    local parsed, pre, epi = parse_tasks_markdown(raw)
    return parsed, pre, epi, raw
  end)
  if not ok then return nil, tostring(tasks) end
  self.preamble = preamble
  self.epilogue = epilogue
  self.seen = seen
  return tasks, nil
end

function Store:save(tasks)
  local ok, err = run_with_cleanup(function(cleanup)
    local serialized = serialize_tasks(tasks, self.preamble, self.epilogue)
    ensure_directory(self.directory)
    local prefix = self.directory .. "/"
    local result = check(rex.exec({ "/usr/bin/mktemp", prefix .. draft_template }))
    check(result.ok, "Cannot create a tasks draft: " .. tostring(result.stderr))
    local temp = result.stdout:gsub("\n$", "")
    local generated = temp:sub(#prefix + 1)
    check(temp:sub(1, #prefix) == prefix and #generated == #draft_template
      and generated:match("^%.tasks%-[A-Za-z0-9]+$"), "Invalid tasks draft path")
    cleanup.draft = temp
    check(fs.write(temp, serialized))
    local stat = check(fs.stat(temp))
    check(stat.size == #serialized, "Incomplete tasks write")

    local lock = self.directory .. "/" .. lock_filename
    local locked, lock_err = fs.mkdir(lock, { exclusive = true })
    check(locked, "Cannot lock tasks. Retry or inspect " .. lock .. ": " .. tostring(lock_err))
    cleanup.lock = lock

    local path = self.directory .. "/" .. tasks_filename
    local exists = fs.exists(path)
    if not exists then
      check(not entry_exists(self.directory, tasks_filename), "Tasks file missing or unsafe: " .. path)
    end
    if self.seen == false then
      check(not exists, conflict_message)
    else
      check(exists, conflict_message)
      local current = read_raw_file(path)
      check(current == self.seen, conflict_message)
    end

    check(os.rename(temp, path))
    cleanup.draft = nil
    self.seen = serialized
    return true
  end)
  if not ok then return nil, err end
  return true, nil
end

-- Synchronize baseline metadata from a sibling in-plugin Tasks pane after a save.
function Store:sync_from(other)
  if type(other) ~= "table" or other.directory ~= self.directory then return false end
  self.seen = other.seen
  self.preamble = other.preamble
  self.epilogue = other.epilogue
  return true
end

return M
