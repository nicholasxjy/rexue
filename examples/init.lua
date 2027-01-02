-- Add this block to Rex's init.lua with Rexue's files beside it.
do
  local dir = rex.fs.script_dir()
  -- Enabling Diff + Agents registers rexue_layout_dev; Agents + Tasks (or studio = true) registers rexue_studio.
  dofile(dir .. "/rexue.lua")(dir .. "/rexue.toml", { diff = true, agents = true, notes = true, tasks = true })
end

-- Optional shortcuts
-- rex.bind("alt+a", "rexue_agents_all")
-- rex.bind("alt+s", "rexue_studio")
