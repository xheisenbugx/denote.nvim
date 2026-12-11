-- Shared file traversal for searches and vault reports.
local utils = require("denote.utils")
local uv = vim.uv or vim.loop
local M = {}

--- Buffers whose unsaved contents must take precedence over the file on disk.
---@param allowed table<string, boolean>
---@return table<string, integer> path -> bufnr
function M.modified_buffers(allowed)
  local out = {}
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(bufnr) and vim.bo[bufnr].modified then
      local name = vim.api.nvim_buf_get_name(bufnr)
      if name ~= "" then
        local norm = utils.normalize(name)
        if not allowed[norm] then
          local real = (vim.uv or vim.loop).fs_realpath(norm) --[[@as string?]]
          norm = real or norm
        end
        if allowed[norm] then
          out[norm] = bufnr
        end
      end
    end
  end
  return out
end

-- In callback mode yield regularly so input and cancellation can run between files.
function M.each(paths, buffers, visit, done)
  local i, cancelled = 1, false
  local function step()
    local deadline = uv.hrtime() + 5000000
    local last = done and math.min(#paths, i + 63) or #paths
    while not cancelled and i <= last do
      local path = paths[i]
      local b = buffers[path]
      local lines = b and vim.api.nvim_buf_is_loaded(b) and vim.api.nvim_buf_get_lines(b, 0, -1, false)
        or utils.read_lines(path)
      visit(path, lines)
      i = i + 1
      if done and uv.hrtime() >= deadline then
        break
      end
    end
    if done and not cancelled then
      if i <= #paths then
        vim.schedule(step)
      else
        done()
      end
    end
  end
  if done then
    vim.schedule(step)
  else
    step()
  end
  return {
    cancel = function()
      cancelled = true
    end,
  }
end

return M
