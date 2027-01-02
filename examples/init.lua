-- Add this block to Rex's init.lua with Rexue's files beside it.
do
  local dir = rex.fs.script_dir()
  -- Enabling both Diff and Agents also registers rexue_layout_dev.
  dofile(dir .. "/rexue.lua")(dir .. "/rexue.toml", { diff = true, agents = true, notes = true, tasks = true })
end

-- Optional shortcut for Agents (All)
-- rex.bind("alt+a", "rexue_agents_all")
