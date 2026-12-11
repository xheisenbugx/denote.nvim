---@mod denote.integrations.cmp nvim-cmp completion source for Denote links
---
--- Setup in nvim-cmp:
--- ```lua
--- require("cmp").register_source("denote", require("denote.integrations.cmp").new())
--- ```

local completion = require("denote.integrations.completion")

local M = {}

function M.new()
  return setmetatable({}, { __index = M })
end

function M:is_available()
  if vim.bo.buftype ~= "" then
    return false
  end
  local ft = vim.bo.filetype
  return ft == "org" or ft == "markdown" or ft == "md" or ft == "text"
end

function M:get_trigger_characters()
  return { ":" }
end

function M:get_keyword_pattern()
  return [[denote:[[:alnum:]_-]*]]
end

function M:complete(params, callback)
  local before = params.context.cursor_before_line or ""
  local match_start = before:find("denote:[%w%-_]*$")
  if not match_start then
    callback({ items = {}, isIncomplete = false })
    return
  end

  local bufnr = params.context.bufnr or vim.api.nvim_get_current_buf()
  local after = params.context.cursor_after_line or ""
  local row0 = ((params.context.cursor or {}).row or 1) - 1
  local items = completion.items(bufnr, before, after, row0, match_start, "denote:")
  callback({ items = items, isIncomplete = false })
end

return M
