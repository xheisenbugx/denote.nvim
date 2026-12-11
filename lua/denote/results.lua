-- Shared navigation and rendering for query results and backlinks.
local config = require("denote.config")
local frontmatter = require("denote.frontmatter")
local naming = require("denote.naming")
local search = require("denote.search")
local sort = require("denote.sort")
local ui = require("denote.ui")
local utils = require("denote.utils")

local M = {}

function M.new(kind, name, origin_win)
  ui.ensure_highlights()
  local ns = vim.api.nvim_create_namespace("denote_" .. kind)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "denote-" .. kind
  local buf_name = "denote://" .. kind .. "/" .. name
  local existing
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(b) == buf_name then
      existing = b
      break
    end
  end
  local win = existing and vim.fn.bufwinid(existing) or -1
  if win ~= -1 then
    vim.api.nvim_set_current_win(win)
  else
    vim.cmd(config.opts.window_cmd or "botright 15split")
  end
  vim.api.nvim_win_set_buf(0, buf)
  if existing and vim.api.nvim_buf_is_valid(existing) then
    pcall(vim.api.nvim_buf_delete, existing, { force = true })
  end
  vim.api.nvim_buf_set_name(buf, buf_name)
  ui.list_window()

  local targets, headers, visible = {}, {}, {}
  local selected, selected_header
  local view = { buf = buf }

  function view.render(opts)
    if not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    local w = vim.fn.bufwinid(buf)
    if w ~= -1 and not vim.b[buf].denote_loading then
      local row = vim.api.nvim_win_get_cursor(w)[1]
      selected, selected_header = targets[row], headers[row]
    end
    vim.b[buf].denote_loading = opts.loading
    targets, headers, visible = {}, {}, {}
    local lines, hls, cursor = {}, {}, 3
    local function hl(group, start, finish)
      hls[#hls + 1] = { group, #lines - 1, start, finish }
    end
    local grouped, order = {}, {}
    if not opts.loading then
      for _, m in ipairs(opts.matches) do
        if not grouped[m.file] then
          grouped[m.file] = {}
          order[#order + 1] = m.file
        end
        table.insert(grouped[m.file], m)
      end
      if opts.sort_by then
        order = sort.sort_files(order, opts.sort_by, opts.reverse)
      end
    end
    local n = #opts.matches
    local status = opts.loading and "Searching…"
      or string.format("%d match%s in %d file%s", n, n == 1 and "" or "es", #order, #order == 1 and "" or "s")
    lines[1] = opts.label .. "  ·  " .. status .. (opts.filters or "") .. "  ·  " .. opts.title
    hl("DenoteBacklinksHeader", 0, -1)
    lines[2] = ui.hints(buf, { "<CR> open", "g? help", "[f/]f files", "Q quickfix", opts.hint, "q close" })
    if not opts.loading and #order == 0 then
      lines[3] = "  " .. opts.empty
      hl("Comment", 0, -1)
    end
    local match = search.matcher({ pattern = opts.pattern, fixed = opts.fixed, files = {} })
    for _, path in ipairs(order) do
      local parsed = naming.parse_filename(vim.fs.basename(path))
      local title = frontmatter.list_title(path, parsed, #order)
      local id = parsed.identifier or ""
      local kws = #parsed.keywords > 0 and ("  [" .. table.concat(parsed.keywords, ", ") .. "]") or ""
      lines[#lines + 1] = id .. "  " .. title .. kws
      headers[#lines], targets[#lines] = true, grouped[path][1]
      hl("DenoteIdentifier", 0, #id)
      hl("DenoteBacklinksFile", #id + 2, #id + 2 + #title)
      if kws ~= "" then
        hl("DenoteKeywords", #id + 2 + #title, -1)
      end
      local same_file = selected and selected.file == path
      if same_file then
        cursor = #lines
      end
      for _, m in ipairs(grouped[path]) do
        visible[#visible + 1] = m
        if opts.context then
          local prefix = string.format("  %4d  ", m.lnum)
          lines[#lines + 1] = prefix .. m.text
          targets[#lines] = m
          hl("DenoteBacklinksLineNr", 0, #prefix)
          hl("DenoteBacklinksMatch", #prefix, -1)
          local first, last = match(m.text)
          if first and last and last >= first then
            hl("DenoteMatch", #prefix + first - 1, #prefix + last)
          end
          if same_file and not selected_header and m.lnum == selected.lnum then
            cursor = #lines
          end
        end
      end
    end
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    ui.highlight_hints(buf, ns, lines[2])
    for _, h in ipairs(hls) do
      utils.add_highlight(buf, ns, h[1], h[2], h[3], h[4])
    end
    if w ~= -1 and not opts.loading then
      vim.api.nvim_win_set_cursor(w, { cursor, 0 })
    end
  end

  local function jump(how)
    local target = targets[vim.api.nvim_win_get_cursor(0)[1]]
    if not target then
      return
    end
    if
      how == "other"
      and origin_win ~= vim.api.nvim_get_current_win()
      and vim.api.nvim_win_is_valid(origin_win)
      and vim.api.nvim_win_get_config(origin_win).relative == ""
      and vim.bo[vim.api.nvim_win_get_buf(origin_win)].buftype == ""
    then
      vim.api.nvim_set_current_win(origin_win)
      how = "edit"
    end
    utils.open_file(target.file, how)
    vim.api.nvim_win_set_cursor(0, { math.min(target.lnum, vim.api.nvim_buf_line_count(0)), target.col - 1 })
    vim.cmd("normal! zv")
  end

  local function move_file(step)
    local row = vim.api.nvim_win_get_cursor(0)[1] + step
    while row >= 3 and targets[row] do
      if headers[row] then
        vim.api.nvim_win_set_cursor(0, { row, 0 })
        return
      end
      row = row + step
    end
  end

  function view.map(lhs, fn, desc)
    vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = lhs ~= "g", desc = "denote: " .. desc })
  end
  for lhs, how in pairs({ ["<CR>"] = "other", o = "other", v = "vsplit", s = "split" }) do
    view.map(lhs, function()
      jump(how)
    end, "open match (" .. how .. ")")
  end
  view.map("]f", function()
    move_file(1)
  end, "next file")
  view.map("[f", function()
    move_file(-1)
  end, "previous file")
  view.map("Q", function()
    if #visible == 0 then
      return
    end
    local items = {}
    for i, m in ipairs(visible) do
      items[i] = { filename = m.file, lnum = m.lnum, col = m.col, text = m.text }
    end
    vim.fn.setqflist({}, " ", { title = vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1], items = items })
    vim.cmd("botright copen")
  end, "send matches to quickfix")
  view.map("q", "<Cmd>bwipeout<CR>", "close results")
  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = buf,
    once = true,
    callback = function()
      if view.handle then
        view.handle.cancel()
      end
    end,
  })
  return view
end

return M
