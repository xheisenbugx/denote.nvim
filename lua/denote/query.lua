---@mod denote.query Full-text grep and Denote 4.0 query links
---@brief [[
--- Implements:
--- - `grep(query, opts)`: fast full-text search across Denote notes (uses `rg` if installed,
---   with pure-Lua fallback so it works with zero external binaries).
--- - Interactive `*Denote query*` buffer matching Emacs `denote-query-mode`:
---   `<CR>` jump, `o` other window, `f` narrow/filter, `x` exclude matches, `c` clear filters,
---   `r` refresh, `q` close.
--- - `query_contents_link` (`denote-query-contents-link`): inserts `denote:query-contents:...`
--- - `query_filenames_link` (`denote-query-filenames-link`): inserts `denote:query-filenames:...`
---@brief ]]

local config = require("denote.config")
local files = require("denote.files")
local results = require("denote.results")
local links = require("denote.links")
local naming = require("denote.naming")
local pickers = require("denote.pickers")
local sort = require("denote.sort")
local utils = require("denote.utils")

local M = {}

---@class denote.GrepMatch
---@field file string
---@field lnum integer
---@field col integer
---@field text string

--- Search contents of Denote text files in `dir` (or explicit `opts.files`) matching `query`.
--- Uses `rg` when available with a pure-Lua fallback so it works with zero external binaries
--- (see `denote.search`). Pass `on_done` to search asynchronously.
---@param query string
---@param opts? { dir?: string, files?: string[], file_regexp?: string, case_sensitive?: boolean, fixed?: boolean }
---@param on_done? fun(matches: denote.GrepMatch[])
---@return denote.GrepMatch[]|denote.SearchHandle
function M.search_contents(query, opts, on_done)
  opts = opts or {}
  local root = config.directory(opts.dir)
  local candidates = opts.files
    or files.list({
      dir = root,
      denote_only = true,
      text_only = true,
      regexp = opts.file_regexp,
    })
  return require("denote.search").run({
    pattern = query or "",
    files = candidates,
    root = not opts.files and root or nil,
    fixed = opts.fixed,
    case = opts.case_sensitive and "sensitive" or "smart",
  }, on_done)
end

--- Open the interactive Denote grep / query results buffer (`denote-grep`).
--- Supports all Denote 4.3.1 query refinement commands:
---   f: include files matching regexp (`denote-query-only-include-files`)
---   x: exclude files matching regexp (`denote-query-exclude-files`)
---   k: include files with keyword(s) (`denote-query-only-include-files-with-keywords`)
---   K: exclude files with keyword(s) (`denote-query-exclude-files-with-keywords`)
---   /: focus search — grep new query only in currently matched files (`denote-query-focus-last-search`)
---   S: sort matched files by component (`denote-query-sort-last-search`)
---   c: clear all filters (`denote-query-clear-all-filters`)
---@param query? string
---@param opts? { dir?: string, files?: string[], file_regexp?: string }
function M.grep(query, opts)
  opts = opts or {}
  local origin_win = vim.api.nvim_get_current_win()
  local function open_results(q)
    if not q or vim.trim(q) == "" then
      return
    end
    local current_query = vim.trim(q)
    local root = config.directory(opts.dir)
    local scoped_files = opts.files
    local all_matches = {}
    local loading = true
    local include_filters = {}
    local exclude_filters = {}
    local include_keywords = {}
    local exclude_keywords = {}
    local sort_by = nil
    local reverse_sort = false
    local view = results.new("query", current_query, origin_win)
    local buf, map = view.buf, view.map
    local context = true

    local function filtered_matches()
      if #include_filters + #exclude_filters + #include_keywords + #exclude_keywords == 0 then
        return all_matches
      end
      local out = {}
      local need_kw = #include_keywords > 0 or #exclude_keywords > 0
      local root_prefix = root .. "/"
      for _, m in ipairs(all_matches) do
        local keep = true
        local rel = m.file:sub(1, #root_prefix) == root_prefix and m.file:sub(#root_prefix + 1)
          or utils.relpath(m.file, root)
        local hay = rel .. " " .. m.text
        local parsed = need_kw and naming.parse_filename(m.file) or nil
        for _, f in ipairs(include_filters) do
          if not utils.matches_pattern(hay, f) then
            keep = false
            break
          end
        end
        if keep then
          for _, ex in ipairs(exclude_filters) do
            if utils.matches_pattern(hay, ex) then
              keep = false
              break
            end
          end
        end
        if keep and parsed and #include_keywords > 0 then
          for _, kw in ipairs(include_keywords) do
            if not vim.tbl_contains(parsed.keywords or {}, kw) then
              keep = false
              break
            end
          end
        end
        if keep and parsed and #exclude_keywords > 0 then
          for _, kw in ipairs(exclude_keywords) do
            if vim.tbl_contains(parsed.keywords or {}, kw) then
              keep = false
              break
            end
          end
        end
        if keep then
          out[#out + 1] = m
        end
      end
      return out
    end

    local function current_file_list()
      local seen, out = {}, {}
      for _, m in ipairs(filtered_matches()) do
        if not seen[m.file] then
          seen[m.file] = true
          out[#out + 1] = m.file
        end
      end
      return out
    end

    local function render()
      local filter_info = ""
      if #include_filters > 0 then
        filter_info = filter_info .. "  +[" .. table.concat(include_filters, ", ") .. "]"
      end
      if #exclude_filters > 0 then
        filter_info = filter_info .. "  -[" .. table.concat(exclude_filters, ", ") .. "]"
      end
      if #include_keywords > 0 then
        filter_info = filter_info .. "  +kw:[" .. table.concat(include_keywords, ",") .. "]"
      end
      if #exclude_keywords > 0 then
        filter_info = filter_info .. "  -kw:[" .. table.concat(exclude_keywords, ",") .. "]"
      end
      if sort_by then
        filter_info = filter_info .. "  sort:" .. sort_by .. (reverse_sort and "↓" or "↑")
      end

      view.render({
        loading = loading,
        matches = loading and {} or filtered_matches(),
        label = "Query",
        title = current_query,
        pattern = current_query,
        context = context,
        sort_by = sort_by,
        reverse = reverse_sort,
        filters = filter_info,
        hint = "f filter",
        empty = filter_info ~= "" and "No matches. Press c to clear filters." or "No matches. Press r to refresh.",
      })
    end

    local function refresh()
      if view.handle then
        view.handle.cancel()
      end
      loading = true
      render()
      view.handle = M.search_contents(
        current_query,
        { dir = root, files = scoped_files, file_regexp = opts.file_regexp },
        function(matches)
          view.handle = nil
          all_matches = matches
          loading = false
          render()
        end
      )
    end
    refresh()
    map("<Tab>", function()
      context = not context
      render()
    end, "toggle matching lines")
    map("f", function()
      vim.ui.input({ prompt = "Keep matches matching: " }, function(pat)
        if pat and vim.trim(pat) ~= "" then
          include_filters[#include_filters + 1] = vim.trim(pat)
          render()
        end
      end)
    end, "keep matching lines")
    map("x", function()
      vim.ui.input({ prompt = "Exclude matches matching: " }, function(pat)
        if pat and vim.trim(pat) ~= "" then
          exclude_filters[#exclude_filters + 1] = vim.trim(pat)
          render()
        end
      end)
    end, "exclude matching lines")
    map("k", function()
      vim.ui.input({ prompt = "Only include files with keywords: " }, function(input)
        if input and vim.trim(input) ~= "" then
          for _, kw in ipairs(naming.sluggify_keywords(input)) do
            include_keywords[#include_keywords + 1] = kw
          end
          render()
        end
      end)
    end, "only include files with keywords")
    map("K", function()
      vim.ui.input({ prompt = "Exclude files with keywords: " }, function(input)
        if input and vim.trim(input) ~= "" then
          for _, kw in ipairs(naming.sluggify_keywords(input)) do
            exclude_keywords[#exclude_keywords + 1] = kw
          end
          render()
        end
      end)
    end, "exclude files with keywords")
    map("/", function()
      local matched_files = current_file_list()
      if #matched_files == 0 then
        utils.notify("No files in current query to focus on")
        return
      end
      vim.ui.input({ prompt = string.format("Focus search in %d matched file(s): ", #matched_files) }, function(nq)
        if nq and vim.trim(nq) ~= "" then
          current_query = vim.trim(nq)
          scoped_files = matched_files
          include_filters, exclude_filters, include_keywords, exclude_keywords = {}, {}, {}, {}
          refresh()
        end
      end)
    end, "focus search in matched files")
    map("S", function()
      local items = {}
      for _, comp in ipairs(sort.COMPONENTS) do
        items[#items + 1] = { display = { { comp, "DenoteTitle" } }, text = comp, value = comp }
      end
      pickers.pick({
        title = "Sort Query Results By",
        items = items,
        preview = false,
        on_choice = function(chosen)
          if chosen[1] then
            sort_by = chosen[1].value
            reverse_sort = (sort_by == "identifier" or sort_by == "last-modified")
            render()
          end
        end,
      })
    end, "sort matched files")
    map("c", function()
      include_filters = {}
      exclude_filters = {}
      include_keywords = {}
      exclude_keywords = {}
      if scoped_files ~= opts.files then
        scoped_files = opts.files
        refresh()
      else
        render()
      end
    end, "clear all filters")
    map("r", refresh, "refresh results")
    map("g?", function()
      require("denote.ui").show_help("Denote Query Results", {
        { "<CR> / o", "Jump to match in other window" },
        { "v / s", "Open in vertical / horizontal split" },
        { "[f / ]f", "Previous / next file" },
        { "<Tab>", "Toggle matching lines / file headings" },
        { "Q", "Send filtered matches to quickfix" },
        { "f / x", "Include / exclude matches by regexp" },
        { "k / K", "Include / exclude files by keyword" },
        { "/", "Focus search: new grep within matched files" },
        { "S", "Sort matched files by component" },
        { "c", "Clear all active filters" },
        { "r / q", "Refresh / close query buffer" },
      })
    end, "help")

    return buf
  end

  if query ~= nil then
    return open_results(query)
  end

  vim.ui.input({ prompt = "Denote grep: " }, function(input)
    if input and vim.trim(input) ~= "" then
      open_results(input)
    end
  end)
end

--- Search `query` only inside Denote files referenced between `line1` and `line2`
--- (`denote-grep-files-referenced-in-region`).
---@param query? string
---@param opts? { line1?: integer, line2?: integer, bufnr?: integer }
function M.grep_files_referenced_in_region(query, opts)
  opts = opts or {}
  local bufnr = opts.bufnr or vim.api.nvim_get_current_buf()
  local line1 = opts.line1 or vim.fn.line("'<")
  local line2 = opts.line2 or vim.fn.line("'>")
  if line1 > line2 then
    line1, line2 = line2, line1
  end
  local lines = vim.api.nvim_buf_get_lines(bufnr, math.max(0, line1 - 1), line2, false)
  local seen, ref_files = {}, {}
  for _, line in ipairs(lines) do
    for id in line:gmatch(naming.ID_PATTERN) do
      if not seen[id] then
        seen[id] = true
        local path = files.find_by_id(id)
        if path then
          ref_files[#ref_files + 1] = path
        end
      end
    end
  end
  if #ref_files == 0 then
    utils.notify("No Denote identifiers referenced in selected region")
    return nil
  end
  return M.grep(query, { files = ref_files })
end

--- Insert a `query-contents` link at cursor (`denote-query-contents-link`).
---@param query? string
---@param description? string
function M.query_contents_link(query, description)
  local bufnr = vim.api.nvim_get_current_buf()
  local origin_win = vim.api.nvim_get_current_win()
  local origin_pos = vim.api.nvim_win_get_cursor(origin_win)
  local syntax = links.buffer_syntax(bufnr)
  local function insert(q, desc)
    local text = links.format_link("query-contents:" .. q, desc or q, { syntax = syntax })
    if vim.api.nvim_win_is_valid(origin_win) then
      vim.api.nvim_set_current_win(origin_win)
      pcall(vim.api.nvim_win_set_cursor, origin_win, origin_pos)
    end
    links.insert_text(text, bufnr)
  end

  if query then
    insert(query, description)
    return
  end
  vim.ui.input({ prompt = "Query contents regexp: " }, function(q)
    if not q or vim.trim(q) == "" then
      return
    end
    vim.ui.input({ prompt = "Link description: ", default = q }, function(desc)
      if desc ~= nil then
        insert(vim.trim(q), desc ~= "" and desc or vim.trim(q))
      end
    end)
  end)
end

--- Insert a `query-filenames` link at cursor (`denote-query-filenames-link`).
---@param query? string
---@param description? string
function M.query_filenames_link(query, description)
  local bufnr = vim.api.nvim_get_current_buf()
  local origin_win = vim.api.nvim_get_current_win()
  local origin_pos = vim.api.nvim_win_get_cursor(origin_win)
  local syntax = links.buffer_syntax(bufnr)
  local function insert(q, desc)
    local text = links.format_link("query-filenames:" .. q, desc or q, { syntax = syntax })
    if vim.api.nvim_win_is_valid(origin_win) then
      vim.api.nvim_set_current_win(origin_win)
      pcall(vim.api.nvim_win_set_cursor, origin_win, origin_pos)
    end
    links.insert_text(text, bufnr)
  end

  if query then
    insert(query, description)
    return
  end
  vim.ui.input({ prompt = "Query filenames regexp: " }, function(q)
    if not q or vim.trim(q) == "" then
      return
    end
    vim.ui.input({ prompt = "Link description: ", default = q }, function(desc)
      if desc ~= nil then
        insert(vim.trim(q), desc ~= "" and desc or vim.trim(q))
      end
    end)
  end)
end

return M
