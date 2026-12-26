-- Map side-by-side view rows to two independently packed panes.
local M = {}

function M.build(rows)
  local left, right, blocks = {}, {}, {}
  local old_pos, new_pos = {}, {}
  local old_count, new_count = 0, 0
  local block

  for i, row in ipairs(rows) do
    local kind = row.kind
    -- Record the next slot before consuming a row, even on an absent side.
    old_pos[i], new_pos[i] = old_count + 1, new_count + 1
    if kind ~= "add" and (kind ~= "meta" or row.old_text) then
      old_count = old_count + 1
      left[old_count] = i
    end
    if kind ~= "del" and (kind ~= "meta" or row.new_text) then
      new_count = new_count + 1
      right[new_count] = i
    end

    -- Only changed lines contribute to the half-open connector ranges.
    if kind == "change" or kind == "add" or kind == "del" then
      if not block then
        block = { a = old_pos[i] - 1, b = new_pos[i] - 1, first = i, kind = kind }
        blocks[#blocks + 1] = block
      elseif block.kind ~= kind then
        block.kind = "change"
      end
      block.c, block.d, block.last = old_count, new_count, i
    else
      block = nil
    end
  end

  return {
    left = left, right = right, blocks = blocks,
    old_pos = old_pos, new_pos = new_pos,
    old_count = old_count, new_count = new_count,
  }
end

-- The logical top and cursor are 1-based. Return physical rows to skip.
function M.offsets(model, logical_top, cursor, height)
  local total = #model.old_pos
  if total == 0 then return 0, 0 end
  height = math.max(1, height)
  cursor = math.max(1, math.min(cursor, total))
  local top = math.max(1, cursor - height + 1, math.min(logical_top, cursor))

  -- A logical window occupies at most its height in either pane. Anchoring
  -- its top keeps the opposite pane still throughout a one-sided run.
  local old_skip = math.min(model.old_pos[top] - 1, math.max(0, model.old_count - height))
  local new_skip = math.min(model.new_pos[top] - 1, math.max(0, model.new_count - height))
  return old_skip, new_skip
end

return M
