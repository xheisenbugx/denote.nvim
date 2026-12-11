---@mod denote.integrations.blink blink.cmp completion source for Denote links
---
--- Setup in blink.cmp:
--- ```lua
--- sources = {
---   default = { "lsp", "path", "snippets", "buffer", "denote" },
---   providers = {
---     denote = { name = "Denote", module = "denote.integrations.blink" },
---   },
--- }
--- ```

local completion = require("denote.integrations.completion")

local M = {}

function M.new()
  return setmetatable({}, { __index = M })
end

function M:enabled()
  if vim.bo.buftype ~= "" then
    return false
  end
  local ft = vim.bo.filetype
  return ft == "org" or ft == "markdown" or ft == "md" or ft == "text"
end

function M:get_trigger_characters()
  return { ":", "[" }
end

function M:get_completions(ctx, callback)
  local line = ctx.line or ""
  local col = ctx.cursor and ctx.cursor[2] or #line
  local before = line:sub(1, col)
  local after = line:sub(col + 1)

  -- Trigger when typing `denote:` or `[[denote:` or `](denote:`
  local match_start = before:find("denote:[%w%-_]*$")
  if not match_start then
    callback({ is_incomplete_forward = false, is_incomplete_backward = false, items = {} })
    return
  end

  local bufnr = ctx.bufnr or vim.api.nvim_get_current_buf()
  local row0 = (ctx.cursor and ctx.cursor[1] or 1) - 1

  local items = completion.items(bufnr, before, after, row0, match_start, "")
  callback({
    is_incomplete_forward = false,
    is_incomplete_backward = false,
    items = items,
  })
end

return M
