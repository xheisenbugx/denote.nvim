---@mod denote.backlinks Backlinks discovery and interactive backlinks buffer
---@brief [[
--- Mirrors Emacs `denote-backlinks` and `denote-find-backlink`:
--- - Finds every note in the Denote directory referencing the current note's identifier.
--- - Works with zero external dependencies (pure Lua scanner) and accelerates with `rg` when available.
--- - Opens an interactive split buffer showing file headers + matching context lines
---   with `<CR>` to jump, `o` other window, `f` toggle context/filenames-only, `r` refresh, `q` close.
---@brief ]]

local config = require("denote.config")
local files = require("denote.files")
local frontmatter = require("denote.frontmatter")
local naming = require("denote.naming")
local pickers = require("denote.pickers")
local results = require("denote.results")
local sort = require("denote.sort")
local utils = require("denote.utils")

local M = {}

---@class denote.BacklinkMatch
---@field file string Absolute path of linking file
---@field lnum integer 1-based line number of reference
---@field col integer 1-based column of reference
---@field text string Trimmed line text

--- Build the search spec for backlinks to `identifier`.
---@param identifier string
---@param opts table
---@return denote.SearchSpec
local function backlink_spec(identifier, opts)
  local exclude = opts.exclude_file and utils.normalize(opts.exclude_file) or nil
  local exclude_real = exclude and config.canonicalize(exclude) or nil
  local dirs = opts._dirs or files.search_dirs(opts.dir)
  local seen_paths, candidates = {}, {}
  for _, d in ipairs(dirs) do
    for _, path in
      ipairs(files.list({
        dir = d,
        denote_only = true,
        text_only = true,
        not_regexp = opts.not_regexp,
        excluded_dirs_regexp = opts.excluded_dirs_regexp,
      }))
    do
      if path ~= exclude and path ~= exclude_real and not seen_paths[path] then
        seen_paths[path] = true
        candidates[#candidates + 1] = path
      end
    end
  end
  local root = (#dirs == 1) and dirs[1] or nil
  return { pattern = identifier, fixed = true, case = "sensitive", files = candidates, root = root }
end

--- Drop matches that are inside a file's own front matter (e.g. its `identifier:` line).
---@param matches denote.SearchMatch[]
---@return denote.BacklinkMatch[]
local function drop_front_matter(matches)
  local fm_end = {}
  local out = {}
  for _, m in ipairs(matches) do
    if fm_end[m.file] == nil then
      local fm = frontmatter.parse_file(m.file)
      fm_end[m.file] = (fm and fm.has_front_matter) and fm.end_line or 0
    end
    if m.lnum > fm_end[m.file] then
      out[#out + 1] = m
    end
  end
  return out
end

--- Collect all backlinks referencing `identifier` across `dir` (excluding `exclude_file`).
--- Uses `rg` when available (see `denote.search`); pass `on_done` to run asynchronously.
---@param identifier string
---@param opts? { dir?: string, exclude_file?: string, not_regexp?: string, excluded_dirs_regexp?: string }
---@param on_done? fun(matches: denote.BacklinkMatch[])
---@return denote.BacklinkMatch[]|denote.SearchHandle
function M.find(identifier, opts, on_done)
  opts = opts or {}
  local search = require("denote.search")
  if not identifier or identifier == "" then
    return search.run({ pattern = "", files = {} }, on_done)
  end
  local spec = backlink_spec(identifier, opts)
  if on_done then
    return search.run(spec, function(matches)
      on_done(drop_front_matter(matches))
    end)
  end
  return drop_front_matter(search.run(spec) --[[@as denote.SearchMatch[] ]])
end

---@type table<string, { value: boolean, pending?: boolean, time?: integer, generation?: integer }>
local has_cache = {}

--- Clear the cached backlink presence indicators (`%b` statusline cache).
function M.clear_cache()
  has_cache = {}
end

--- Return true if any note links to `identifier`. The answer is cached per directory & identifier and
--- refreshed asynchronously, so this is cheap enough to call from a statusline.
---@param identifier string
---@param path? string The note itself (excluded from the search)
---@return boolean
function M.has_backlinks(identifier, path)
  if not identifier or identifier == "" then
    return false
  end
  local cache_key = config.directory() .. "\0" .. identifier
  local entry = has_cache[cache_key]
  local now = (vim.uv or vim.loop).now()
  local ttl = (config.opts.search and config.opts.search.backlinks_indicator_ttl) or 10000
  if not entry or (not entry.pending and (now - entry.time > ttl or entry.generation ~= files.generation)) then
    entry = entry or { value = false }
    entry.pending = true
    has_cache[cache_key] = entry
    -- Record the generation the search started at: changes made while it runs trigger a re-check.
    local started_generation = files.generation
    M.find(identifier, { exclude_file = path }, function(matches)
      local changed = entry.value ~= (#matches > 0)
      entry.value = #matches > 0
      entry.pending = false
      entry.time = (vim.uv or vim.loop).now()
      entry.generation = started_generation
      if changed then
        pcall(vim.cmd.redrawstatus)
      end
    end)
  end
  return entry.value
end

--- Return deduplicated list of files that link to `identifier`.
---@param identifier string
---@param opts? { dir?: string, exclude_file?: string, sort_by?: string, reverse?: boolean, not_regexp?: string, excluded_dirs_regexp?: string }
---@return string[]
function M.files_for(identifier, opts)
  opts = opts or {}
  local raw = M.find(identifier, opts)
  local seen, out = {}, {}
  for _, m in ipairs(raw) do
    if not seen[m.file] then
      seen[m.file] = true
      out[#out + 1] = m.file
    end
  end
  return sort.sort_files(out, opts.sort_by or "identifier", opts.reverse)
end

--- Jump to a backlink file via fuzzy picker (`denote-find-backlink`).
---@param file? string
function M.find_backlink(file)
  local path = file or vim.api.nvim_buf_get_name(0)
  local id = naming.retrieve_identifier(path)
  if not id then
    utils.warn("Current file is not a Denote note (no identifier)")
    return
  end

  local backlink_files = M.files_for(id, { exclude_file = path })
  if #backlink_files == 0 then
    utils.notify("No backlinks found for " .. id)
    return
  end

  local items = {}
  for i, f in ipairs(backlink_files) do
    items[i] = pickers.file_item(f)
  end

  pickers.pick({
    title = "Backlinks to " .. frontmatter.extract_title(path),
    items = items,
    on_choice = function(chosen, _, how)
      if chosen[1] then
        utils.open_file(chosen[1].value, how)
      end
    end,
  })
end

--- Jump directly to the exact line of a backlink via fuzzy picker
--- (`denote-find-backlink-with-location`).
---@param file? string
function M.find_backlink_with_location(file)
  local path = file or vim.api.nvim_buf_get_name(0)
  local id = naming.retrieve_identifier(path)
  if not id then
    utils.warn("Current file is not a Denote note (no identifier)")
    return
  end

  local matches = M.find(id, { exclude_file = path })
  if #matches == 0 then
    utils.notify("No backlinks found for " .. id)
    return
  end

  local items = {}
  for _, m in ipairs(matches) do
    local title = frontmatter.extract_title(m.file)
    items[#items + 1] = {
      display = {
        { title, "DenoteTitle" },
        { string.format(":%d  ", m.lnum), "DenoteBacklinksLineNr" },
        { m.text, "DenoteBacklinksMatch" },
      },
      text = title .. " " .. m.text,
      filename = m.file,
      lnum = m.lnum,
      value = m,
    }
  end

  pickers.pick({
    title = "Backlink Locations for " .. frontmatter.extract_title(path),
    items = items,
    on_choice = function(chosen, _, how)
      if chosen[1] then
        local m = chosen[1].value
        utils.open_file(m.file, how)
        vim.api.nvim_win_set_cursor(0, { m.lnum, math.max(0, m.col - 1) })
      end
    end,
  })
end

--- Open the interactive Backlinks buffer for `file` (default: current buffer),
--- matching Emacs `denote-backlinks`.
---@param opts? { file?: string, show_context?: boolean, dir?: string }
function M.open(opts)
  opts = opts or {}
  local origin_win = vim.api.nvim_get_current_win()
  local target_file = utils.normalize(opts.file or vim.api.nvim_buf_get_name(0))
  local id = naming.retrieve_identifier(target_file)
  if not id then
    utils.warn("Current file is not a Denote note (no identifier)")
    return
  end

  local title = frontmatter.extract_title(target_file)
  local show_context = opts.show_context
  if show_context == nil then
    show_context = config.opts.backlinks_show_context ~= false
  end

  -- Detect directory-local silos before switching to the results buffer.
  local dirs = files.search_dirs(opts.dir)
  local view = results.new("backlinks", id, origin_win)
  local buf, map = view.buf, view.map
  local matches, loading = {}, true
  local function render()
    view.render({
      loading = loading,
      matches = matches,
      label = "Backlinks",
      title = title .. "  " .. id,
      pattern = id,
      fixed = true,
      context = show_context,
      sort_by = not show_context and "identifier" or nil,
      hint = "f context",
      empty = "No backlinks yet. Press r to refresh.",
    })
  end

  local function refresh()
    if view.handle then
      view.handle.cancel()
    end
    loading = true
    render()
    view.handle = M.find(id, { _dirs = dirs, exclude_file = target_file }, function(found)
      view.handle = nil
      matches, loading = found, false
      render()
    end)
  end
  refresh()

  local function toggle_context()
    show_context = not show_context
    render()
  end
  map("f", toggle_context, "toggle context / filenames-only")
  map("<Tab>", toggle_context, "toggle context / filenames-only")
  map("r", refresh, "refresh backlinks")
  map("g", refresh, "refresh backlinks")
  map("g?", function()
    require("denote.ui").show_help("Denote Backlinks", {
      { "<CR> / o", "Jump to backlink in other window" },
      { "v / s", "Open in vertical / horizontal split" },
      { "[f / ]f", "Previous / next file" },
      { "Q", "Send matches to quickfix" },
      { "f / <Tab>", "Toggle matching lines / file headings" },
      { "r / g", "Refresh backlinks" },
      { "q", "Close backlinks window" },
    })
  end, "help")

  return buf
end

return M
