-- Add this block to Rex's init.lua with Rexue's files beside it.
do
  local dir = rex.fs.script_dir()
  dofile(dir .. "/rexue.lua")(dir .. "/rexue.toml", { diff = true, agents = true, notes = true })
end
