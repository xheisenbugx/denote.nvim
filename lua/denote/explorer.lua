---@mod denote.explorer Interactive Denote Explorer (Dired / Menu / Sort-Dired buffer)
---@brief [[
--- Combines Emacs `denote-dired-mode`, `denote-sort-dired`, and `denote-menu` into
--- an idiomatic, colorized Neovim buffer with filtering, sorting, marking, and
--- single or batch renaming.
---@brief ]]

local config = require("denote.config")
local create = require("denote.create")
local files = require("denote.files")
local naming = require("denote.naming")
local pickers = require("denote.pickers")
local rename = require("denote.rename")
local sort = require("denote.sort")
local ui = require("denote.ui")
local utils = require("denote.utils")

local M = {}

local ns = vim.api.nvim_create_namespace("denote_explorer")
local marks = vim.api.nvim_create_namespace("denote_explorer_marks")

--- Open the interactive Denote Explorer buffer.
---@param opts? { dir?: string, regexp?: string, keyword?: string, sort_by?: string, reverse?: boolean, denote_only?: boolean }
---@return integer bufnr
function M.open(opts)
  opts = opts or {}
  ui.ensure_highlights()
  local cur_buf = vim.api.nvim_get_current_buf()
  local origin_buf = vim.bo[cur_buf].filetype ~= "denote-explorer" and cur_buf or nil
  local default_comp = config.opts.sort_dired_default_sort_component or "identifier"
  local default_rev = config.opts.sort_dired_default_reverse_sort
  if default_rev == nil then
    default_rev = true
  end

  local state = {
    dir = config.directory(opts.dir),
    regexp = opts.regexp or "",
    exclude_regexp = "",
    keyword = opts.keyword or "",
    sort_by = opts.sort_by or default_comp,
    reverse = opts.reverse == true or (opts.reverse == nil and default_rev),
    denote_only = opts.denote_only ~= false,
    marked = {}, -- { [path] = true }
    rows = {}, -- { [lnum] = path }
  }

  local buf_name = "denote://explorer/" .. vim.fn.fnamemodify(state.dir, ":t")
  local old_bufs = {}
  local existing_win
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b) and vim.api.nvim_buf_get_name(b) == buf_name then
      local w = vim.fn.bufwinid(b)
      if w ~= -1 and vim.api.nvim_win_is_valid(w) then
        existing_win = w
      end
      old_bufs[#old_bufs + 1] = b
    end
  end

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "denote-explorer"

  local function collect_files()
    local list = files.list({
      dir = state.dir,
      denote_only = state.denote_only,
      regexp = state.regexp ~= "" and state.regexp or nil,
      not_regexp = state.exclude_regexp ~= "" and state.exclude_regexp or nil,
    })
    local parsed, included = {}, {}
    local keyword = state.keyword ~= "" and naming.sluggify_keyword(state.keyword)
    for _, path in ipairs(list) do
      local item = naming.parse_filename(vim.fs.basename(path))
      if not keyword or vim.tbl_contains(item.keywords, keyword) then
        parsed[path] = item
        included[#included + 1] = path
      end
    end
    return sort.sort_files(included, state.sort_by, state.reverse, parsed), parsed
  end

  local count, marked_count = 0, 0
  local function header()
    local parts = { "Denote Explorer", count .. (count == 1 and " file" or " files") }
    if marked_count > 0 then
      parts[#parts + 1] = marked_count .. " marked"
    end
    parts[#parts + 1] = state.sort_by .. (state.reverse and " ↓" or " ↑")
    if not state.denote_only then
      parts[#parts + 1] = "all files"
    end
    if state.regexp ~= "" then
      parts[#parts + 1] = "/" .. state.regexp .. "/"
    end
    if state.keyword ~= "" then
      parts[#parts + 1] = "_" .. state.keyword
    end
    if state.exclude_regexp ~= "" then
      parts[#parts + 1] = "!/" .. state.exclude_regexp .. "/"
    end
    local summary = table.concat(parts, "  ·  ")
    local dir = vim.fn.fnamemodify(state.dir, ":~")
    local w = vim.fn.bufwinid(buf)
    local width = w ~= -1 and vim.api.nvim_win_get_width(w) or vim.o.columns
    if vim.fn.strdisplaywidth(summary .. "  ·  " .. dir) > width then
      dir = "…/" .. vim.fs.basename(state.dir)
    end
    return summary .. "  ·  " .. dir
  end

  local function render()
    if not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    local win = vim.fn.bufwinid(buf)
    local has_win = win ~= -1 and vim.api.nvim_win_is_valid(win)
    local cur_row = has_win and vim.api.nvim_win_get_cursor(win)[1] or 3
    local selected = state.rows[cur_row]
    local list, items = collect_files()
    count, marked_count = #list, vim.tbl_count(state.marked)
    state.rows = {}
    local hints = ui.hints(buf, { "<CR> open", "g? help", "/ filter", "S sort", "m mark", "n new", "q close" })
    local lines = { header(), hints }
    local hls = { { 0, 0, -1, "DenoteBacklinksHeader" } }
    local compact = has_win and vim.api.nvim_win_get_width(win) < 64
    local signature_width = 0
    for _, item in pairs(items) do
      if item.signature then
        signature_width = math.max(signature_width, math.min(10, vim.fn.strdisplaywidth(item.signature) + 3))
      end
    end

    if #list == 0 then
      lines[3] = (state.keyword ~= "" or state.regexp ~= "" or state.exclude_regexp ~= "")
          and "  No matches. Press c to clear filters."
        or "  No notes yet. Press n to create your first note."
      hls[#hls + 1] = { 2, 0, -1, "Comment" }
    else
      for _, path in ipairs(list) do
        local parsed = items[path]
        local mark = state.marked[path] and "* " or "  "
        local row = #lines + 1
        state.rows[row] = path
        if path == selected then
          cur_row = row
        end

        local parts = {}
        local col = 0
        local function push(text, hl)
          if text == "" then
            return
          end
          parts[#parts + 1] = text
          if hl then
            hls[#hls + 1] = { row - 1, col, col + #text, hl }
          end
          col = col + #text
        end

        push(mark)
        if not compact then
          push(parsed.identifier or string.rep(" ", 15), "DenoteIdentifier")
          local sig = parsed.signature and (" ==" .. parsed.signature) or ""
          local padding = signature_width - (parsed.signature and vim.fn.strdisplaywidth(sig) or 0)
          push(sig .. string.rep(" ", math.max(0, padding)), "DenoteSignature")
          push("  ")
        end
        local title = parsed.title and naming.desluggify("title", parsed.title)
          or (parsed.identifier and "(untitled)" or naming.split_extension(parsed.filename))
        push(title, "DenoteTitle")
        push(parsed.extension, "DenoteExtension")
        if compact and parsed.signature then
          push("  ==" .. parsed.signature, "DenoteSignature")
        end
        if #parsed.keywords > 0 then
          push("  " .. table.concat(parsed.keywords, " · "), "DenoteKeywords")
        end
        if compact and parsed.identifier then
          push("  " .. parsed.identifier, "DenoteIdentifier")
        end

        local subdir = path:sub(#state.dir + 2, -#parsed.filename - 2)
        if subdir ~= "" then
          push("  " .. subdir .. "/", "Directory")
        end
        lines[row] = table.concat(parts, "")
      end
    end

    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false

    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    vim.api.nvim_buf_clear_namespace(buf, marks, 0, -1)
    ui.highlight_hints(buf, ns, hints)
    if marked_count > 0 then
      for row, path in pairs(state.rows) do
        if state.marked[path] then
          utils.add_highlight(buf, marks, "DenoteMark", row - 1, 0, 1)
        end
      end
    end
    for _, h in ipairs(hls) do
      utils.add_highlight(buf, ns, h[4], h[1], h[2], h[3])
    end

    if has_win then
      local max_row = vim.api.nvim_buf_line_count(buf)
      local target_row = math.min(math.max(3, cur_row), math.max(1, max_row))
      pcall(vim.api.nvim_win_set_cursor, win, { target_row, 0 })
    end
  end

  if existing_win and vim.api.nvim_win_is_valid(existing_win) then
    vim.api.nvim_set_current_win(existing_win)
    vim.api.nvim_win_set_buf(existing_win, buf)
  else
    vim.api.nvim_win_set_buf(0, buf)
  end
  for _, old_b in ipairs(old_bufs) do
    if vim.api.nvim_buf_is_valid(old_b) then
      pcall(vim.api.nvim_buf_delete, old_b, { force = true })
    end
  end
  pcall(vim.api.nvim_buf_set_name, buf, buf_name)
  ui.list_window()
  render()
  local init_win = vim.fn.bufwinid(buf)
  if init_win ~= -1 and vim.api.nvim_win_is_valid(init_win) then
    pcall(vim.api.nvim_win_set_cursor, init_win, { math.min(3, vim.api.nvim_buf_line_count(buf)), 0 })
  end

  -- Auto-refresh Explorer whenever a Denote note is renamed or created anywhere (coalesced)
  local render_pending = false
  local function schedule_render()
    if render_pending then
      return
    end
    render_pending = true
    vim.schedule(function()
      render_pending = false
      if vim.api.nvim_buf_is_valid(buf) then
        render()
      end
    end)
  end

  local exp_augroup = vim.api.nvim_create_augroup("denote_explorer_" .. buf, { clear = true })
  vim.api.nvim_create_autocmd("User", {
    group = exp_augroup,
    pattern = { "DenoteRenameFile", "DenoteNewNote" },
    callback = function(ev)
      if not vim.api.nvim_buf_is_valid(buf) then
        pcall(vim.api.nvim_del_augroup_by_id, exp_augroup)
        return
      end
      if ev.data and ev.data.old_path then
        state.marked[ev.data.old_path] = nil
        local w = vim.fn.bufwinid(buf)
        if w ~= -1 then
          local row = vim.api.nvim_win_get_cursor(w)[1]
          if state.rows[row] == ev.data.old_path then
            state.rows[row] = ev.data.new_path
          end
        end
      end
      schedule_render()
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = exp_augroup,
    buffer = buf,
    once = true,
    callback = function()
      pcall(vim.api.nvim_del_augroup_by_id, exp_augroup)
    end,
  })

  local function current_file()
    return state.rows[vim.api.nvim_win_get_cursor(0)[1]]
  end

  local function target_files()
    local marked_list = {}
    for p, v in pairs(state.marked) do
      if v and utils.exists(p) then
        marked_list[#marked_list + 1] = p
      end
    end
    if next(state.marked) then
      table.sort(marked_list)
      return marked_list
    end
    local f = current_file()
    return f and { f } or {}
  end

  local map = function(lhs, fn, desc)
    vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = lhs ~= "g", desc = "denote: " .. desc })
  end

  map("<CR>", function()
    local f = current_file()
    if f then
      utils.open_file(f, "edit")
    end
  end, "open note")
  map("o", function()
    local f = current_file()
    if f then
      utils.open_file(f, "other")
    end
  end, "open note in other window")
  map("v", function()
    local f = current_file()
    if f then
      utils.open_file(f, "vsplit")
    end
  end, "open note in vsplit")
  map("s", function()
    local f = current_file()
    if f then
      utils.open_file(f, "split")
    end
  end, "open note in split")

  -- Update only the mark and count. Re-sorting here used to reshuffle
  -- random order and rebuild every highlight on every keypress.
  local function set_mark(value)
    local row = vim.api.nvim_win_get_cursor(0)[1]
    local path = state.rows[row]
    if not path then
      return
    end
    if state.marked[path] ~= value then
      state.marked[path] = value
      marked_count = marked_count + (value and 1 or -1)
      vim.bo[buf].modifiable = true
      vim.api.nvim_buf_set_text(buf, row - 1, 0, row - 1, 1, { value and "*" or " " })
      vim.api.nvim_buf_set_lines(buf, 0, 1, false, { header() })
      vim.bo[buf].modifiable = false
      vim.api.nvim_buf_clear_namespace(buf, marks, row - 1, row)
      if value then
        utils.add_highlight(buf, marks, "DenoteMark", row - 1, 0, 1)
      end
      vim.api.nvim_buf_clear_namespace(buf, ns, 0, 1)
      utils.add_highlight(buf, ns, "DenoteBacklinksHeader", 0, 0, -1)
    end
    if value and state.rows[row + 1] then
      vim.api.nvim_win_set_cursor(0, { row + 1, 0 })
    end
  end
  map("m", function()
    set_mark(true)
  end, "mark file")
  map("u", function()
    set_mark(nil)
  end, "unmark file")
  map("U", function()
    state.marked = {}
    render()
  end, "unmark all")

  local function filter()
    vim.ui.input({ prompt = "Filter regexp: ", default = state.regexp }, function(input)
      if input ~= nil then
        state.regexp = vim.trim(input)
        render()
      end
    end)
  end
  map("/", filter, "filter by regexp")
  map("f", filter, "filter by regexp")
  map("x", function()
    vim.ui.input({ prompt = "Exclude regexp: ", default = state.exclude_regexp }, function(input)
      if input ~= nil then
        state.exclude_regexp = vim.trim(input)
        render()
      end
    end)
  end, "exclude by regexp")
  map("k", function()
    local kws = files.keywords(state.dir)
    local items = {}
    for _, kw in ipairs(kws) do
      items[#items + 1] = { display = { { kw, "DenoteKeywords" } }, text = kw, value = kw }
    end
    pickers.pick({
      title = "Filter by Keyword",
      items = items,
      preview = false,
      on_choice = function(chosen)
        if chosen[1] then
          state.keyword = chosen[1].value
          render()
        end
      end,
    })
  end, "filter by keyword")
  map("c", function()
    state.regexp = ""
    state.exclude_regexp = ""
    state.keyword = ""
    render()
  end, "clear filters")

  map("S", function()
    local items = {}
    for _, comp in ipairs(sort.COMPONENTS) do
      items[#items + 1] = {
        display = { { comp, comp == state.sort_by and "DenoteIdentifier" or "DenoteTitle" } },
        text = comp,
        value = comp,
      }
    end
    pickers.pick({
      title = "Sort By Component",
      items = items,
      preview = false,
      on_choice = function(chosen)
        if chosen[1] then
          state.sort_by = chosen[1].value
          -- Identifier & last-modified default newest-first; signature/title/keywords ascending
          state.reverse = (state.sort_by == "identifier" or state.sort_by == "last-modified")
          render()
        end
      end,
    })
  end, "sort by component")
  map("r", function()
    state.reverse = not state.reverse
    render()
  end, "reverse sort order")

  map("G", function()
    local targets = {}
    if next(state.marked) then
      targets = target_files()
    else
      for row = 3, count + 2 do
        targets[#targets + 1] = state.rows[row]
      end
    end
    targets = vim.tbl_filter(function(path)
      return files.is_text_file(path)
    end, targets)
    if #targets == 0 then
      utils.notify("No text notes to search")
      return
    end
    require("denote.query").grep(nil, { dir = state.dir, files = targets })
  end, "grep marked / visible files")

  map("L", function()
    local targets = target_files()
    if #targets == 0 then
      return
    end
    local links = require("denote.links")
    local obuf = (origin_buf and vim.api.nvim_buf_is_valid(origin_buf)) and origin_buf or nil
    local syntax = obuf and links.buffer_syntax(obuf) or "markdown"
    local origin_name = obuf and vim.api.nvim_buf_get_name(obuf) or ""
    local from_dir = origin_name ~= "" and vim.fn.fnamemodify(utils.normalize(origin_name), ":h") or config.directory()
    local out = {}
    for _, p in ipairs(targets) do
      local id = naming.retrieve_identifier(p)
      if id then
        out[#out + 1] = "- "
          .. links.format_link(
            id,
            links.default_description(p),
            { syntax = syntax, file_path = p, from_dir = from_dir }
          )
      end
    end
    if #out == 0 then
      return
    end
    if obuf and vim.bo[obuf].buftype == "" and vim.bo[obuf].modifiable then
      local lc = vim.api.nvim_buf_line_count(obuf)
      vim.api.nvim_buf_set_lines(obuf, lc, lc, false, out)
      utils.notify(string.format("Inserted %d link(s) into %s", #out, vim.fn.fnamemodify(origin_name, ":t")))
    else
      vim.fn.setreg('"', table.concat(out, "\n") .. "\n")
      utils.notify(string.format("Yanked %d link(s) to default register", #out))
    end
  end, "link marked notes into previous buffer")

  local function finish_batch(errs)
    state.marked = {}
    if #errs > 0 then
      utils.warn(string.format("%d error(s) during batch rename: %s", #errs, errs[1]))
    end
    render()
  end

  map("R", function()
    local targets = target_files()
    if #targets == 0 then
      return
    end
    if #targets == 1 then
      local target = targets[1]
      rename.rename_file(target, function(new_path)
        if new_path then
          state.marked[target] = nil
        end
        render()
      end)
      return
    end
    -- Batch actions on marked files (matching denote-dired-rename-marked-files*)
    local actions = {
      { display = { { "Set/replace keywords on marked files", "DenoteTitle" } }, value = "set_kw" },
      { display = { { "Add keywords to marked files", "DenoteTitle" } }, value = "add_kw" },
      { display = { { "Remove keywords from marked files", "DenoteTitle" } }, value = "rem_kw" },
      { display = { { "Sync filenames from front matter", "DenoteTitle" } }, value = "from_fm" },
      { display = { { "Add front matter to marked files", "DenoteTitle" } }, value = "add_fm" },
    }
    pickers.pick({
      title = string.format("Batch Rename (%d marked files)", #targets),
      items = actions,
      preview = false,
      on_choice = function(chosen)
        if not chosen[1] then
          return
        end
        local act = chosen[1].value
        if act == "set_kw" then
          vim.ui.input({ prompt = "Set keywords on marked files: " }, function(input)
            if input ~= nil then
              local errs = {}
              for _, f in ipairs(targets) do
                local _, err = rename.rename_sync({ file = f, keywords = utils.parse_keywords_input(input) })
                if err then
                  errs[#errs + 1] = err
                end
              end
              finish_batch(errs)
            end
          end)
        elseif act == "add_kw" then
          vim.ui.input({ prompt = "Keywords to add: " }, function(input)
            if input and vim.trim(input) ~= "" then
              local errs = {}
              for _, f in ipairs(targets) do
                local _, err = rename.keywords_add(input, f)
                if err then
                  errs[#errs + 1] = err
                end
              end
              finish_batch(errs)
            end
          end)
        elseif act == "rem_kw" then
          vim.ui.input({ prompt = "Keywords to remove: " }, function(input)
            if input and vim.trim(input) ~= "" then
              local errs = {}
              for _, f in ipairs(targets) do
                local _, err = rename.keywords_remove(input, f)
                if err then
                  errs[#errs + 1] = err
                end
              end
              finish_batch(errs)
            end
          end)
        elseif act == "from_fm" then
          local errs = {}
          for _, f in ipairs(targets) do
            local _, err = rename.rename_file_using_front_matter(f)
            if err then
              errs[#errs + 1] = err
            end
          end
          finish_batch(errs)
        elseif act == "add_fm" then
          local errs = {}
          for _, f in ipairs(targets) do
            local _, err = rename.add_front_matter(f)
            if err then
              errs[#errs + 1] = err
            end
          end
          finish_batch(errs)
        end
      end,
    })
  end, "rename file / batch rename marked")

  map("D", function()
    local targets = target_files()
    if #targets == 0 then
      return
    end
    for _, path in ipairs(targets) do
      local b = utils.find_buffer(path)
      if b and vim.bo[b].modified then
        utils.warn("Delete cancelled. Save or discard changes in " .. vim.fs.basename(path) .. " first.")
        return
      end
    end
    local msg = #targets == 1 and ("Delete " .. vim.fn.fnamemodify(targets[1], ":t") .. "?")
      or string.format("Delete %d marked files?", #targets)
    if vim.fn.confirm(msg, "&No\n&Yes", 1) == 2 then
      for _, f in ipairs(targets) do
        local b = utils.find_buffer(f)
        local ok_rm, rerr = os.remove(f)
        if ok_rm then
          if b then
            pcall(vim.api.nvim_buf_delete, b, {})
          end
          state.marked[f] = nil
        else
          utils.error("Failed to delete " .. vim.fn.fnamemodify(f, ":t") .. ": " .. tostring(rerr))
        end
      end
      utils.notify_fs_change()
      render()
    end
  end, "delete file(s)")

  map("n", function()
    create.note({
      dir = state.dir,
      save = true,
      on_created = function()
        if vim.api.nvim_buf_is_valid(buf) then
          render()
        end
      end,
    })
  end, "create new note")

  map("a", function()
    state.denote_only = not state.denote_only
    render()
  end, "toggle denote-only / all files")

  map("g", function()
    files.invalidate(state.dir)
    render()
  end, "refresh")
  map("q", function()
    local win = vim.fn.bufwinid(buf)
    if
      win ~= -1
      and vim.api.nvim_win_is_valid(win)
      and origin_buf
      and origin_buf ~= buf
      and vim.api.nvim_buf_is_valid(origin_buf)
    then
      pcall(vim.api.nvim_win_set_buf, win, origin_buf)
    end
    if vim.api.nvim_buf_is_valid(buf) then
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
  end, "close explorer")
  map("g?", function()
    require("denote.ui").show_help("Denote Explorer", {
      { "<CR> / o / v / s", "Open note (current / other / vsplit / split)" },
      { "n", "Create a new note in this directory" },
      { "/ or f", "Filter by filename regexp" },
      { "k", "Filter by keyword" },
      { "x", "Exclude by filename regexp" },
      { "c", "Clear all filters" },
      { "S / r", "Change sort component / reverse sort order" },
      { "m / u / U", "Mark / unmark / unmark all files" },
      { "G / L", "Grep marked files / link marked notes into previous buffer" },
      { "R", "Rename file at cursor (or batch rename marked files)" },
      { "D", "Delete file(s) with confirmation" },
      { "a", "Toggle Denote-only vs all files (e.g. PDFs, images)" },
      { "g / q", "Refresh / close explorer" },
    })
  end, "help")

  return buf
end

--- Prompt for a regexp and sort component, then open the explorer (`denote-sort-dired`).
---@param opts? { dir?: string }
function M.sort_dired(opts)
  opts = opts or {}
  vim.ui.input({ prompt = "Match files regexp (empty for all): " }, function(regexp)
    if regexp == nil then
      return
    end
    local items = {}
    for _, comp in ipairs(sort.COMPONENTS) do
      items[#items + 1] = { display = { { comp, "DenoteTitle" } }, text = comp, value = comp }
    end
    pickers.pick({
      title = "Sort By Component",
      items = items,
      preview = false,
      on_choice = function(chosen)
        if chosen[1] then
          M.open({
            dir = opts.dir,
            regexp = vim.trim(regexp),
            sort_by = chosen[1].value,
            reverse = false,
          })
        end
      end,
    })
  end)
end

return M
