---@mod denote.search Shared full-text search engine (ripgrep with pure-Lua fallback)
---@brief [[
--- Every content search in denote.nvim (grep, query links, backlinks, unlinked mentions)
--- goes through `M.run`, so results are consistent no matter which backend runs:
---
--- - `rg` is used when installed (`search.ripgrep = true`), always with `--no-ignore --hidden`
---   so `.gitignore`d or dot-directories never hide notes. Candidates are always filtered by the
---   Denote file index, so excluded directories/files behave the same as in the Lua path.
--- - Exit code 1 ("no matches") is a valid empty result, not a reason to rescan in Lua.
--- - Loaded buffers with unsaved changes are searched from the buffer, not from disk.
--- - Case handling is the same everywhere: "smart" (default) is case-insensitive unless the
---   pattern contains an uppercase letter.
--- - Regex dialect: Rust regex with `rg`, Vim "very magic" (`\v`) without it. Both treat
---   `| ( ) + ? {n}` as operators, so common patterns behave the same.
---
--- Pass a callback to run asynchronously (UI never blocks); omit it to get results directly.
---@brief ]]

local config = require("denote.config")
local scan = require("denote.scan")
local utils = require("denote.utils")

local M = {}

---@class denote.SearchMatch
---@field file string Absolute path
---@field lnum integer 1-based line number
---@field col integer 1-based byte column of the first match on the line
---@field text string Trimmed line text

---@class denote.SearchSpec
---@field pattern string Regex (or literal string with `fixed = true`)
---@field files string[] Candidate files (only matches inside these are returned)
---@field fixed? boolean Treat `pattern` as a literal string
---@field word? boolean Require word boundaries around matches
---@field case? 'smart'|'sensitive'|'insensitive' Default "smart"
---@field root? string Directory to hand to `rg` when there are many candidates

local rg_available
--- Return true when ripgrep should be used.
---@return boolean
function M.use_ripgrep()
  local opt = config.opts.search and config.opts.search.ripgrep
  if opt == false then
    return false
  end
  if rg_available == nil then
    rg_available = vim.fn.executable("rg") == 1
  end
  return rg_available
end

--- Reset the cached `rg` executable check (tests / PATH changes).
function M.reset()
  rg_available = nil
end

---@param spec denote.SearchSpec
---@return boolean
local function is_case_sensitive(spec)
  local case = spec.case or "smart"
  if case == "sensitive" then
    return true
  elseif case == "insensitive" then
    return false
  end
  local pat = spec.fixed and spec.pattern or spec.pattern:gsub("\\\\", ""):gsub("\\.", "")
  return pat:find("%u") ~= nil
end

---@param b integer|nil
---@return boolean
local function is_word_byte(b)
  if not b then
    return false
  end
  return (b >= 48 and b <= 57) or (b >= 65 and b <= 90) or (b >= 97 and b <= 122) or b == 95
end

--- Build a line matcher for the pure-Lua path. Returns the first and last matching byte columns.
---@param spec denote.SearchSpec
---@return fun(line: string): integer|nil, integer|nil
function M.matcher(spec)
  local sensitive = is_case_sensitive(spec)
  if spec.fixed then
    local needle = sensitive and spec.pattern or spec.pattern:lower()
    if not spec.word then
      return function(line)
        return (sensitive and line or line:lower()):find(needle, 1, true)
      end
    end
    return function(line)
      local hay = sensitive and line or line:lower()
      local init = 1
      while true do
        local s, e = hay:find(needle, init, true)
        if not s then
          return nil
        end
        if
          not is_word_byte(s > 1 and hay:byte(s - 1) or nil) and not is_word_byte(e < #hay and hay:byte(e + 1) or nil)
        then
          return s, e
        end
        init = s + 1
      end
    end
  end
  local case_flag = sensitive and "\\C" or "\\c"
  local pat_v = spec.word and ("<(" .. spec.pattern .. ")>") or spec.pattern
  local pat_m = spec.word and ("\\<\\(" .. spec.pattern .. "\\)\\>") or spec.pattern
  local ok_re, re = pcall(vim.regex, "\\v" .. case_flag .. pat_v)
  if not ok_re then
    ok_re, re = pcall(vim.regex, case_flag .. pat_m)
  end
  if ok_re and re then
    return function(line)
      local s, e = re:match_str(line)
      return s and (s + 1) or nil, e
    end
  end
  -- Invalid regex in both dialects: fall back to a literal search.
  return M.matcher(vim.tbl_extend("force", spec, { fixed = true }))
end

---@param lines string[]
---@param path string
---@param match fun(line: string): integer|nil
---@param out denote.SearchMatch[]
local function scan_lines(lines, path, match, out)
  for lnum, line in ipairs(lines) do
    local col = match(line)
    if col then
      out[#out + 1] = { file = path, lnum = lnum, col = col, text = vim.trim(line) }
    end
  end
end

--- Convert a simple anchored Lua directory pattern (e.g. `^%.git$`) to a literal name for `rg --glob`.
---@param pat string
---@return string|nil
local function glob_from_lua_pattern(pat)
  local inner = pat:match("^%^(.+)%$$")
  if not inner then
    return nil
  end
  local chars = {}
  local i, n = 1, #inner
  while i <= n do
    local ch = inner:sub(i, i)
    if ch == "%" then
      local nx = inner:sub(i + 1, i + 1)
      if nx == "" or nx:match("[%w]") then
        return nil
      end
      if nx == "*" or nx == "?" or nx == "[" or nx == "]" or nx == "{" or nx == "}" or nx == "!" then
        return nil
      end
      chars[#chars + 1] = nx
      i = i + 2
    elseif ch:match("[%^%$%(%)%.%[%]%*%+%-%?%{%}]") then
      return nil
    else
      chars[#chars + 1] = ch
      i = i + 1
    end
  end
  local name = table.concat(chars)
  return name ~= "" and name or nil
end

--- Above this many candidates, `rg` searches the root directory instead of an explicit file list.
M.MAX_EXPLICIT_FILES = 200

---@param spec denote.SearchSpec
---@return string[]
local function rg_command(spec)
  local cmd = {
    "rg",
    "--with-filename",
    "--line-number",
    "--column",
    "--null",
    "--no-heading",
    "--color=never",
    "--no-ignore",
    "--hidden",
    "--no-messages",
    "--no-config",
  }
  if spec.fixed then
    cmd[#cmd + 1] = "--fixed-strings"
  end
  if spec.word then
    cmd[#cmd + 1] = "--word-regexp"
  end
  local case = spec.case or "smart"
  cmd[#cmd + 1] = case == "sensitive" and "--case-sensitive"
    or case == "insensitive" and "--ignore-case"
    or "--smart-case"
  local use_root = spec.root and #spec.files > M.MAX_EXPLICIT_FILES
  if use_root then
    cmd[#cmd + 1] = "--follow"
    for _, pat in ipairs(config.opts.excluded_directories_patterns or {}) do
      local dir_name = glob_from_lua_pattern(pat)
      if dir_name then
        cmd[#cmd + 1] = "--glob"
        cmd[#cmd + 1] = "!" .. dir_name
      end
    end
  end
  cmd[#cmd + 1] = "-e"
  cmd[#cmd + 1] = spec.pattern
  cmd[#cmd + 1] = "--"
  if use_root then
    cmd[#cmd + 1] = spec.root
  else
    vim.list_extend(cmd, spec.files)
  end
  return cmd
end

---@param stdout string
---@param allowed table<string, boolean>
---@param skip table<string, integer>
---@return denote.SearchMatch[]
local function parse_rg(stdout, allowed, skip)
  -- --column reports the first hit per line. NUL separates filenames even
  -- when a directory contains colons, digits, or a newline.
  local out = {}
  local pos = 1
  while pos <= #stdout do
    local sep = stdout:find("\0", pos, true)
    if not sep then
      break
    end
    local path = stdout:sub(pos, sep - 1)
    local eol = stdout:find("\n", sep + 1, true) or (#stdout + 1)
    if not allowed[path] then
      path = utils.normalize(path)
    end
    if allowed[path] and not skip[path] then
      local lnum, col, text = stdout:sub(sep + 1, eol - 1):match("^(%d+):(%d+):(.*)$")
      if lnum then
        out[#out + 1] = { file = path, lnum = tonumber(lnum), col = tonumber(col), text = vim.trim(text) }
      end
    end
    pos = eol + 1
  end
  return out
end

--- Stable ordering: by candidate order, then line number.
---@param matches denote.SearchMatch[]
---@param files string[]
---@return denote.SearchMatch[]
local function order(matches, files)
  local rank = {}
  for i, f in ipairs(files) do
    rank[f] = i
  end
  table.sort(matches, function(a, b)
    local ra, rb = rank[a.file] or math.huge, rank[b.file] or math.huge
    if ra ~= rb then
      return ra < rb
    end
    return a.lnum < b.lnum
  end)
  return matches
end

---@class denote.SearchHandle
---@field cancel fun()

--- Run a search. With `on_done`, runs asynchronously and returns a handle; otherwise blocks
--- and returns the matches.
---@param spec denote.SearchSpec
---@param on_done? fun(matches: denote.SearchMatch[])
---@return denote.SearchMatch[]|denote.SearchHandle
function M.run(spec, on_done)
  local files, allowed = {}, {}
  for _, f in ipairs(spec.files or {}) do
    local path = utils.normalize(f)
    if not allowed[path] then
      files[#files + 1] = path
      allowed[path] = true
    end
  end
  spec = vim.tbl_extend("force", spec, { files = files })

  local buffers = scan.modified_buffers(allowed)
  local function lua_search(paths, out)
    local match = M.matcher(spec)
    local function visit(path, lines)
      scan_lines(lines, path, match, out)
    end
    local function results()
      -- A full Lua scan already visits candidates and lines in order.
      return paths == files and out or order(out, files)
    end
    if on_done then
      return scan.each(paths, buffers, visit, function()
        on_done(results())
      end)
    end
    scan.each(paths, buffers, visit)
    return results()
  end

  if not spec.pattern or spec.pattern == "" or #files == 0 then
    if on_done then
      return scan.each({}, {}, function() end, function()
        on_done({})
      end)
    end
    return {}
  end
  if not M.use_ripgrep() then
    return lua_search(files, {})
  end

  local function finish_rg(res)
    if res.code ~= 0 and res.code ~= 1 and not (res.code == 2 and (res.stdout or "") ~= "") then
      return lua_search(files, {})
    end
    local out = parse_rg(res.stdout or "", allowed, buffers)
    if next(buffers) then
      return lua_search(vim.tbl_keys(buffers), out)
    end
    order(out, files)
    if on_done then
      on_done(out)
    end
    return out
  end

  local cmd = rg_command(spec)
  if not on_done then
    local ok_sys, proc = pcall(vim.system, cmd, { text = true })
    if not ok_sys then
      return lua_search(files, {})
    end
    return finish_rg(proc:wait())
  end

  local cancelled, fallback = false, nil
  local ok_sys, proc = pcall(vim.system, cmd, { text = true }, function(res)
    vim.schedule(function()
      if not cancelled then
        local result = finish_rg(res)
        if result.cancel then
          fallback = result
        end
      end
    end)
  end)
  if not ok_sys then
    return lua_search(files, {})
  end
  return {
    cancel = function()
      cancelled = true
      if fallback then
        fallback.cancel()
      else
        pcall(proc.kill, proc, 15)
      end
    end,
  }
end

return M
