-- Loaded only by the isolated test server. Use the real action callbacks, Rex
-- sessions, terminal processes, filesystem and Git. Supply just the UI answers.
local dir = rex.fs.script_dir()
local register, handlers = rex.action, {}
rex.action = function(spec) handlers[spec.name] = spec.run end
dofile(dir .. "/init.lua")
rex.action = register
local new_window, close_window = rex.session.new_window, rex.session.close_window
local new_split = rex.session.new_split

register{
  name = "test_rexue", title = "Test Rexue",
  run = function(ctx, args)
    local result = { prompts = {} }
    ctx.client_id = "fixture-client"
    rex.client.queue = function(action, target)
      assert(action == "session.select")
      result.selected = target.session_id
    end
    rex.client.perform = function(request)
      assert(request.action == "session.select")
      if args.fail == "select" then return nil, "injected selection failure" end
      if request.action == "session.select" then
        result.selected = request.args.session_id
        result.window = request.args.window_id
        result.block = request.args.block_id
      end
      return { performed_by = ctx.client_id }
    end
    rex.session.new_window = new_window
    rex.session.close_window = close_window
    rex.session.new_split = new_split
    if args.autobalance then
      -- Rex.app can resize each new border asynchronously after it sees the split.
      rex.session.new_split = function(request)
        local split = assert(new_split(request))
        local anchor = (type(request.anchor_id) == "string" and request.anchor_id:sub(1, 6) == "block:")
          and request.anchor_id or ctx.block_id
        local before, after = anchor, split.block_ids[1]
        if request.side == "before" then before, after = after, before end
        local balanced_ratio = request.ratio == 0.5 and 0.3 or 0.5
        rex.after(0.02, function()
          assert(rex.session.resize_pane{ session_id = ctx.session_id, direction = request.direction,
            before_block_id = before, after_block_id = after, ratio = balanced_ratio })
          result.balanced = (result.balanced or 0) + 1
        end)
        return split
      end
    end
    local function fail() return nil, "injected Rex failure" end
    if args.fail == "open" then rex.session.new_window = fail end
    if args.fail == "close" then rex.session.close_window = fail end
    if args.fail == "timeout" then
      rex.session.new_window = function(request)
        assert(new_window(request))
        return nil, "timeout after creating the tab"
      end
    end
    local function answer(prompt)
      table.insert(result.prompts, prompt)
      local i = #result.prompts
      local choice = args.answers[i]
      if not choice then return nil, "cancelled" end
      if prompt.items then
        local found = false
        for _, item in ipairs(prompt.items) do
          if item.id == choice then found = true end
        end
        if not found and prompt.allow_other then
          if type(choice) == "string" then choice = { text = choice } end
          assert(type(choice.text) == "string")
        else
          assert(found, "Missing choice " .. tostring(choice) .. " in " .. rex.json.encode(prompt.items))
        end
      end
      if i == args.change_at then
        if args.change == "lock" then
          assert(rex.exec({"git", "-C", args.main, "worktree", "lock", args.path}).ok)
        elseif args.change == "close" then
          assert(close_window{session_id = ctx.session_id, window_id = args.window})
        end
      end
      return choice
    end
    rex.ui.pick, rex.ui.input = answer, answer
    result.created = assert(handlers["rexue_" .. args.action])((function()
      if args.no_block then ctx.block_id = nil end
      return ctx
    end)())
    return result
  end,
}
