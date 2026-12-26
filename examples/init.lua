-- Add this block to Rex's init.lua with rexue.lua, rexue_agents.lua, and rexue.toml beside it.
do
  local dir = rex.fs.script_dir()
  dofile(dir .. "/rexue.lua")(dir .. "/rexue.toml")
end
