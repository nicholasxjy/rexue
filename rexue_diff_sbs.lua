-- Build contiguous change-block ranges over aligned side-by-side view rows.
local M = {}

function M.build(rows)
  local blocks = {}
  local block
  for i, row in ipairs(rows or {}) do
    local kind = row.kind
    if kind == "change" or kind == "add" or kind == "del" then
      if not block then
        block = { first = i, last = i, kind = kind }
        blocks[#blocks + 1] = block
      else
        if block.kind ~= kind then block.kind = "change" end
        block.last = i
      end
    else
      block = nil
    end
  end
  return { blocks = blocks }
end

return M
