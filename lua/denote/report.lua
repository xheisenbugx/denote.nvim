---@mod denote.report Vault-wide reports: unlinked mentions, broken links, orphan notes
---@brief [[
--- - `:Denote unlinked_mentions` lists every line in other notes that mentions the current
---   note's title without linking to it (quickfix list). Jump to one and run
---   `:Denote link_mention` to turn that mention into a `denote:` link.
--- - `:Denote check` scans all notes and fills the quickfix list with broken `denote:` links
---   and orphan notes (notes no other note links to).
---@brief ]]

local config = require("denote.config")
local files = require("denote.files")
local frontmatter = require("denote.frontmatter")
local links = require("denote.links")
local naming = require("denote.naming")
local utils = require("denote.utils")

local M = {}

--- Target of the last `unlinked_mentions` run (used by `link_mention`).
---@type { path: string, identifier: string, title: string }|nil
M.last_mention_target = nil

---@param path string
---@return string[]
local function candidates_excluding(path)
  local out = {}
  local self_real = path and config.canonicalize(path) or nil
  for _, p in ipairs(files.list({ denote_only = true, text_only = true })) do
    if p ~= path and p ~= self_real then
      out[#out + 1] = p
    end
  end
  return out
end

--- Filter raw title matches down to genuine unlinked mentions.
---@param matches denote.SearchMatch[]
---@param identifier string
---@return denote.SearchMatch[]
local function keep_unlinked(matches, identifier)
  local fm_end, out = {}, {}
  for _, m in ipairs(matches) do
    if fm_end[m.file] == nil then
      local fm = frontmatter.parse_file(m.file)
      fm_end[m.file] = (fm and fm.has_front_matter) and fm.end_line or 0
    end
    if m.lnum > fm_end[m.file] and not m.text:find(identifier, 1, true) then
      out[#out + 1] = m
    end
  end
  return out
end

--- Find mentions of a note's title in other notes that do not link to it.
---@param opts? { file?: string, quickfix?: boolean, sync?: boolean }
---@param on_done? fun(matches: denote.SearchMatch[])
---@return denote.SearchMatch[]|denote.SearchHandle|nil
function M.unlinked_mentions(opts, on_done)
  opts = opts or {}
  local path = utils.normalize(opts.file or vim.api.nvim_buf_get_name(0))
  local id = naming.retrieve_identifier(path)
  if not id then
    utils.warn("Current file is not a Denote note (no identifier)")
    return nil
  end
  local title = frontmatter.extract_title(path)
  if not title or vim.trim(title) == "" then
    utils.warn("Current note has no title to search for")
    return nil
  end
  M.last_mention_target = { path = path, identifier = id, title = title }

  local use_word = title:match("^%w") ~= nil and title:match("%w$") ~= nil
  local spec = {
    pattern = title,
    fixed = true,
    word = use_word,
    case = "insensitive",
    files = candidates_excluding(path),
    root = config.directory(),
  }
  local quickfix = opts.quickfix ~= false and on_done == nil and opts.sync ~= true

  local function present(found)
    local items = {}
    for _, m in ipairs(found) do
      items[#items + 1] = { filename = m.file, lnum = m.lnum, col = m.col, text = m.text }
    end
    vim.fn.setqflist({}, " ", { title = 'Denote: unlinked mentions of "' .. title .. '"', items = items })
    if #items == 0 then
      utils.notify('No unlinked mentions of "' .. title .. '"')
    else
      vim.cmd("botright copen")
    end
  end

  local search = require("denote.search")
  if opts.sync then
    return keep_unlinked(search.run(spec) --[[@as denote.SearchMatch[] ]], id)
  end
  return search.run(spec, function(matches)
    local found = keep_unlinked(matches, id)
    if quickfix then
      present(found)
    end
    if on_done then
      on_done(found)
    end
  end)
end

---@param line string
---@return { [1]: integer, [2]: integer }[]
local function link_spans(line)
  local spans = {}
  for _, l in ipairs(links.parse_line(line)) do
    spans[#spans + 1] = { l.start_col, l.end_col }
  end
  for _, pat in ipairs({ "%[[^%]]*%]%([^%)]*%)", "%[%[[^%]]*%]%[[^%]]*%]%]", "%[%[[^%]]*%]%]" }) do
    local init = 1
    while true do
      local s, e = line:find(pat, init)
      if not s then
        break
      end
      spans[#spans + 1] = { s, e }
      init = e + 1
    end
  end
  return spans
end

---@param b integer|nil
---@return boolean
local function is_word_byte(b)
  if not b then
    return false
  end
  return (b >= 48 and b <= 57) or (b >= 65 and b <= 90) or (b >= 97 and b <= 122) or b == 95
end

--- Replace the first unlinked mention of the last `unlinked_mentions` target on the current line
--- with a `denote:` link (description keeps the text exactly as written).
---@param target? { identifier: string, title: string, path?: string }
---@return boolean
function M.link_mention(target)
  target = target or M.last_mention_target
  if not target then
    utils.warn("Run :Denote unlinked_mentions first")
    return false
  end
  local bufnr = vim.api.nvim_get_current_buf()
  local lnum = vim.api.nvim_win_get_cursor(0)[1]
  local line = vim.api.nvim_get_current_line()
  local low_line = line:lower()
  local low_title = target.title:lower()
  local need_wb_start = target.title:match("^%w") ~= nil
  local need_wb_end = target.title:match("%w$") ~= nil
  local spans = link_spans(line)

  local s, e
  local init = 1
  while true do
    local ms, me = low_line:find(low_title, init, true)
    if not ms then
      break
    end
    local overlaps = false
    for _, sp in ipairs(spans) do
      if not (me < sp[1] or ms > sp[2]) then
        overlaps = true
        break
      end
    end
    local wb_ok = (not need_wb_start or not is_word_byte(ms > 1 and line:byte(ms - 1) or nil))
      and (not need_wb_end or not is_word_byte(me < #line and line:byte(me + 1) or nil))
    if not overlaps and wb_ok then
      s, e = ms, me
      break
    end
    init = ms + 1
  end

  if not s then
    utils.warn('No mention of "' .. target.title .. '" on this line')
    return false
  end
  local original = line:sub(s, e)
  local buf_name = vim.api.nvim_buf_get_name(bufnr)
  local from_dir = buf_name ~= "" and vim.fn.fnamemodify(utils.normalize(buf_name), ":h") or config.directory()
  local link = links.format_link(target.identifier, original, {
    syntax = links.buffer_syntax(bufnr),
    file_path = target.path,
    from_dir = from_dir,
  })
  vim.api.nvim_buf_set_lines(bufnr, lnum - 1, lnum, false, { line:sub(1, s - 1) .. link .. line:sub(e + 1) })
  return true
end

---@class denote.CheckReport
---@field broken { file: string, lnum: integer, col: integer, identifier: string }[]
---@field orphans string[] Notes no other note links to

--- Scan every note for broken links and orphans.
--- Without `on_done` returns the report directly; with it, runs asynchronously.
---@param opts? { quickfix?: boolean, orphans?: boolean, sync?: boolean }
---@param on_done? fun(report: denote.CheckReport)
---@return denote.CheckReport|denote.SearchHandle
function M.check(opts, on_done)
  opts = opts or {}
  local notes = files.list({ denote_only = true })
  local dirs = files.search_dirs()
  local scan = require("denote.scan")
  local ui = require("denote.ui")
  local seen_text, text_notes, known = {}, {}, {}
  for _, d in ipairs(dirs) do
    for id in pairs(files.identifier_set(d)) do
      known[id] = true
    end
    for _, p in ipairs(files.list({ dir = d, text_only = true })) do
      if not seen_text[p] then
        seen_text[p] = true
        text_notes[#text_notes + 1] = p
      end
    end
  end

  -- Read each file just once. Parsing the original line keeps byte columns
  -- correct for indentation and repeated links, including relative Markdown.
  local linked, broken = {}, {}
  local function visit(path, lines)
    local in_code, self_id
    for lnum, line in ipairs(lines) do
      if line:find("denote:", 1, true) or line:find("](", 1, true) then
        if not in_code then
          in_code = ui.code_block_lines(lines, frontmatter.detect_file_type(path, lines))
          self_id = naming.retrieve_identifier(vim.fs.basename(path))
        end
        if not in_code[lnum] then
          for _, link in ipairs(links.parse_line(line, lnum)) do
            local id = link.identifier
            if id and id ~= self_id then
              linked[id] = true
              if not known[id] then
                broken[#broken + 1] = { file = path, lnum = lnum, col = link.start_col, identifier = id }
              end
            end
          end
        end
      end
    end
  end

  local function result()
    local orphans = {}
    for _, path in ipairs(notes) do
      local id = naming.retrieve_identifier(vim.fs.basename(path))
      if id and not linked[id] then
        orphans[#orphans + 1] = path
      end
    end
    return { broken = broken, orphans = orphans }
  end

  local function present(report)
    local items = {}
    for _, b in ipairs(report.broken) do
      items[#items + 1] = {
        filename = b.file,
        lnum = b.lnum,
        col = b.col,
        type = "W",
        text = "Broken link: no note with identifier " .. b.identifier,
      }
    end
    if opts.orphans ~= false then
      for _, p in ipairs(report.orphans) do
        items[#items + 1] = {
          filename = p,
          lnum = 1,
          col = 1,
          type = "I",
          text = "Orphan: no other note links to "
            .. frontmatter.list_title(p, naming.parse_filename(vim.fs.basename(p)), #report.orphans),
        }
      end
    end
    vim.fn.setqflist({}, " ", {
      title = string.format("Denote check: %d broken link(s), %d orphan(s)", #report.broken, #report.orphans),
      items = items,
    })
    utils.notify(string.format("Denote check: %d broken link(s), %d orphan note(s)", #report.broken, #report.orphans))
    if #items > 0 then
      vim.cmd("botright copen")
    end
  end

  local buffers = scan.modified_buffers(seen_text)
  if opts.sync or (not on_done and opts.quickfix == false) then
    scan.each(text_notes, buffers, visit)
    return result()
  end
  return scan.each(text_notes, buffers, visit, function()
    local report = result()
    if opts.quickfix ~= false then
      present(report)
    end
    if on_done then
      on_done(report)
    end
  end)
end

return M
