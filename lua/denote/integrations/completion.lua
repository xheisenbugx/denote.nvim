-- Shared completion candidates and byte ranges for blink.cmp and nvim-cmp.
local config = require("denote.config")
local files = require("denote.files")
local frontmatter = require("denote.frontmatter")
local links = require("denote.links")
local naming = require("denote.naming")
local utils = require("denote.utils")

local M = {}

local cache = { gen = -1, dir = "", items = {} }

---@return { path: string, id: string, title: string, keywords: string[], filename: string }[]
local function candidate_notes()
  local root = config.directory()
  local paths = files.list({ dir = root })
  if cache.gen == files.generation and cache.dir == root then
    return cache.items
  end
  local out = {}
  for _, path in ipairs(paths) do
    local parsed = naming.parse_filename(vim.fs.basename(path))
    if parsed.identifier then
      out[#out + 1] = {
        path = path,
        id = parsed.identifier,
        filename = parsed.filename,
        keywords = parsed.keywords,
        title = frontmatter.list_title(path, parsed, #paths),
      }
    end
  end
  cache = { gen = files.generation, dir = root, items = out }
  return out
end

function M.items(bufnr, before, after, row0, match_start, prefix)
  local col = #before
  local syntax = links.buffer_syntax(bufnr)
  local buf_name = vim.api.nvim_buf_get_name(bufnr)
  local from_dir = buf_name ~= "" and vim.fn.fnamemodify(utils.normalize(buf_name), ":h") or config.directory()
  local in_org_bracket = before:match("%[%[denote:[%w%-_]*$") ~= nil
  local in_md_paren = before:match("%]%(denote:[%w%-_]*$") ~= nil
  local end_col = col
  if in_org_bracket and after:sub(1, 2) == "]]" then
    end_col = col + 2
  elseif in_md_paren and after:sub(1, 1) == ")" then
    end_col = col + 1
  end

  local items = {}
  for _, note in ipairs(candidate_notes()) do
    local kws = #note.keywords > 0 and ("[" .. table.concat(note.keywords, ", ") .. "]") or ""
    local new_text
    if in_org_bracket then
      new_text = "denote:" .. note.id .. "][" .. note.title .. "]]"
    elseif in_md_paren then
      new_text = "denote:" .. note.id .. ")"
    else
      new_text = links.format_link(note.id, note.title, {
        syntax = syntax,
        file_path = note.path,
        from_dir = from_dir,
      })
    end
    items[#items + 1] = {
      label = note.title .. " (" .. note.id .. ")",
      filterText = prefix .. note.id .. " " .. note.title .. " " .. table.concat(note.keywords, " "),
      detail = kws,
      kind = 17, -- File
      documentation = {
        kind = "markdown",
        value = string.format(
          "**%s**\n\n- ID: `%s`\n- File: `%s`\n- Keywords: %s",
          note.title,
          note.id,
          note.filename,
          kws ~= "" and kws or "(none)"
        ),
      },
      textEdit = {
        newText = new_text,
        range = {
          start = { line = row0, character = match_start - 1 },
          ["end"] = { line = row0, character = end_col },
        },
      },
    }
  end

  return items
end

return M
