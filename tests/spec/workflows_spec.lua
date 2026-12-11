local denote = require("denote")
local files = require("denote.files")
local utils = require("denote.utils")
local links = require("denote.links")
local search = require("denote.search")
local uv = vim.uv or vim.loop

local function vault(fn)
  with_temp_dir(function(dir)
    denote.setup({ directory = dir, file_type = "markdown-yaml", mappings = { enabled = false } })
    fn(require("denote.config").directory())
  end)
end

local function keys(seq)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(seq, true, false, true), "x", false)
end

describe("note integrity", function()
  it("keeps incoming links intact through metadata sync and type conversion", function()
    vault(function(dir)
      local path = dir .. "/20261101T120000--original.md"
      utils.write_lines(path, { "---", "title: Updated", "identifier: 20261101T130000", "---", "Body" })
      local renamed = assert(denote.rename_file_using_front_matter(path))
      eq(dir .. "/20261101T120000--updated.md", renamed)
      local converted = assert(denote.change_file_type_and_front_matter(renamed, "org"))
      eq(dir .. "/20261101T120000--updated.org", converted)
      eq(converted, files.find_by_id("20261101T120000"))
      eq("20261101T120000", require("denote.frontmatter").parse_file(converted).identifier)
    end)
  end)

  it("refuses duplicate identifiers, absent sources and attempts to overwrite existing files", function()
    vault(function(dir)
      local a = denote.create_sync({ title = "Original", open = false })
      local b = denote.create_sync({ title = "Other", open = false })
      local path, err = denote.rename_sync({ file = a.path, identifier = b.identifier })
      eq(nil, path)
      ok(err:find("already in use", 1, true))
      eq(nil, (denote.rename_sync({ file = dir .. "/missing.org", title = "Missing" })))
      local before = utils.read_file(a.path)
      eq(false, (utils.write_file(a.path, "oops", true)))
      eq(before, utils.read_file(a.path))
    end)
  end)

  it("preserves CRLF, missing final newline and private permissions when updating closed notes", function()
    vault(function(dir)
      local path = dir .. "/20261101T120000--old.md"
      utils.write_file(path, "---\r\ntitle: Old\r\n---\r\n\r\nBody\r\n尾")
      assert(uv.fs_chmod(path, 384))
      local renamed = assert(denote.rename_sync({ file = path, title = "New" }))
      local text = utils.read_file(renamed)
      ok(text:find("\r\n\r\nBody\r\n尾$", 1))
      eq(nil, text:gsub("\r\n", ""):find("\n"))
      eq(384, uv.fs_stat(renamed).mode % 512)
    end)
  end)

  it("renames wrapped files without parsing, previewing or rewriting their payload", function()
    vault(function(dir)
      for _, ext in ipairs({ ".md.age", ".org.gpg", ".txt.gz", ".pdf" }) do
        local path = dir .. "/20261101T120000--secret" .. ext
        local payload = "---\ntitle: Do not parse\n---\n\0\255"
        utils.write_file(path, payload)
        local renamed = assert(denote.rename_sync({ file = path, title = "Private", add_front_matter = true }))
        eq(false, files.is_text_file(renamed))
        eq(false, (denote.add_front_matter(renamed)))
        eq(nil, (denote.change_file_type_and_front_matter(renamed, "org")))
        eq("(no text preview)", require("denote.preview").build(renamed)[4])
        eq(payload, utils.read_file(renamed))
      end
      eq(4, #files.list())
      eq(0, #files.list({ text_only = true }))
    end)
  end)

  it("does not save draft edits during a rename or discard them in Explorer", function()
    vault(function()
      local note = denote.create_sync({ title = "Draft", open = true, save = true })
      vim.api.nvim_buf_set_lines(note.bufnr, -1, -1, false, { "private draft" })
      local renamed, err = denote.rename_sync({ file = note.path, title = "Edited" })
      eq(nil, err)
      ok(vim.bo[note.bufnr].modified)
      eq(nil, utils.read_file(renamed):find("private draft", 1, true))
      denote.explorer()
      keys("D")
      ok(utils.exists(renamed))
      keys("q")
      eq(note.bufnr, vim.api.nvim_get_current_buf())
      eq("private draft", buf_lines()[#buf_lines()])
      vim.cmd("silent write")
      ok(utils.read_file(renamed):find("private draft", 1, true))
    end)
  end)

  it("respects a failed Neovim write hook and reports the actual path", function()
    vault(function()
      local note = denote.create_sync({ title = "Old", open = true, save = true })
      local before = utils.read_file(note.path)
      vim.api.nvim_create_autocmd("BufWritePre", {
        buffer = note.bufnr,
        once = true,
        callback = function()
          error("intentional write failure")
        end,
      })
      local renamed, err = denote.rename_sync({ file = note.path, title = "Changed" })
      ok(err and err:find("intentional write failure", 1, true))
      eq(before, utils.read_file(renamed))
      ok(vim.bo[note.bufnr].modified)
    end)
  end)
end)

describe("link and search workflows", function()
  it("round-trips grouped regex queries, bracketed labels and custom identifiers", function()
    vault(function(dir)
      utils.write_lines(dir .. "/@@reference-id--alpha.md", { "## Section" })
      local pattern = "(note|file)-[0-9]+"
      for _, syntax in ipairs({ "org", "markdown", "text" }) do
        local raw = links.format_link("query-contents:" .. pattern, "Find [notes]", { syntax = syntax })
        local parsed = links.parse_line("See " .. raw .. " and [[denote:reference-id::#section]]")
        eq(2, #parsed)
        eq(pattern, parsed[1].query)
        eq("Find [notes]", parsed[1].description)
        eq("reference-id", parsed[2].identifier)
        eq("#section", parsed[2].search)
      end
      eq("query-contents", links.parse_target("query-contents:reference-id").kind)
      eq("query-contents", links.parse_target("unknown").kind)
    end)
  end)

  it("counts relative links, skips code blocks and reports repeated broken links at distinct byte columns", function()
    vault(function(dir)
      local a = dir .. "/20261101T120000--target.md"
      local b = dir .. "/20261101T120001--source.md"
      local bad = "[x](denote:20261101T000000)"
      utils.write_lines(a, { "Target" })
      utils.write_lines(b, { "[T](20261101T120000--target.md)", "```", bad, "```", "  " .. bad .. " " .. bad })
      local r = denote.check({ quickfix = false })
      eq({ b }, r.orphans)
      eq(2, #r.broken)
      eq(3, r.broken[1].col)
      eq(4 + #bad, r.broken[2].col)
    end)
  end)

  it("yields and honours cancellation before completing a Lua scan, including empty results", function()
    vault(function(dir)
      require("denote.config").opts.search.ripgrep = false
      local paths = {}
      for i = 1, 130 do
        paths[i] = dir .. "/" .. i .. ".md"
        utils.write_lines(paths[i], { "match" })
      end
      local done, cancelled = false, false
      local function callback()
        done = true
      end
      local handle = search.run({ files = paths, pattern = "match" }, callback)
      search.run({ files = {}, pattern = "match" }, callback).cancel()
      vim.schedule(function()
        handle.cancel()
        cancelled = true
      end)
      ok(vim.wait(1000, function()
        return cancelled
      end))
      vim.wait(10)
      eq(false, done)
    end)
  end)

  it("handles colons in paths and returns one hit per line in both backends", function()
    vault(function(dir)
      local path = dir .. "/part:12:34:notes/20261101T120000--alpha.md"
      utils.write_lines(path, { "  one one", "two", "one" })
      for _, rg in ipairs({ true, false }) do
        require("denote.config").opts.search.ripgrep = rg
        local hits = search.run({ files = { path, path }, pattern = "one" })
        eq(2, #hits)
        eq(path, hits[1].file)
        eq(3, hits[1].col)
        eq(3, hits[2].lnum)
      end
    end)
  end)
end)

describe("interactive note lists", function()
  it("keeps focus and marks by path and restores window options after closing", function()
    vault(function(dir)
      utils.write_lines(dir .. "/one/20261101T120000--alpha.md", { "First" })
      utils.write_lines(dir .. "/two/20261101T120001--beta.md", { "Second" })
      vim.wo.number = true
      vim.wo.wrap = true
      denote.explorer({ reverse = false })
      eq(false, vim.wo.wrap)
      ok(buf_lines()[3]:find("one/", 1, true))
      keys("m")
      ok(buf_lines()[1]:find("1 marked", 1, true))
      eq("*", buf_lines()[3]:sub(1, 1))
      keys("r")
      ok(vim.api.nvim_get_current_line():find("Beta", 1, true))
      eq("*", buf_lines()[4]:sub(1, 1))
      keys("ju")
      eq(" ", buf_lines()[4]:sub(1, 1))
      keys("g?")
      eq("editor", vim.api.nvim_win_get_config(0).relative)
      keys("qq")
      eq(true, vim.wo.number)
      eq(true, vim.wo.wrap)
    end)
  end)

  it("navigates groups, toggles context, highlights hits and exports current results", function()
    vault(function(dir)
      utils.write_lines(dir .. "/20261101T120000--alpha.md", { "  first match", "a match" })
      utils.write_lines(dir .. "/20261101T120001--beta.md", { "last match" })
      local buf = wait_loaded(denote.grep("match"))
      ok(buf_lines()[1]:find("3 matches in 2 files", 1, true))
      local marks =
        vim.api.nvim_buf_get_extmarks(buf, vim.api.nvim_create_namespace("denote_query"), 0, -1, { details = true })
      local hits = vim.tbl_filter(function(m)
        return m[4].hl_group == "DenoteMatch"
      end, marks)
      eq(3, #hits)
      keys("]f")
      ok(vim.api.nvim_get_current_line():find("Beta", 1, true))
      keys("<Tab>")
      eq(4, #buf_lines())
      ok(vim.api.nvim_get_current_line():find("Beta", 1, true))
      keys("[f<Tab>")
      eq(3, vim.api.nvim_win_get_cursor(0)[1])
      keys("Q")
      local qf = vim.fn.getqflist()
      eq(3, #qf)
      eq(9, qf[1].col)
      vim.cmd("cclose")
      keys("q")
    end)
  end)
end)

describe("editor integration", function()
  it("updates both completion sources after external changes and replaces only the autopaired closer", function()
    vault(function(dir)
      local before, after = "See [label](denote:al", ") next"
      local cmp = require("denote.integrations.cmp").new()
      local blink = require("denote.integrations.blink").new()
      local function request()
        local a, b
        cmp:complete({
          context = { cursor_before_line = before, cursor_after_line = after, cursor = { row = 1, col = #before + 1 } },
        }, function(res)
          a = res.items
        end)
        blink:get_completions({ line = before .. after, cursor = { 1, #before } }, function(res)
          b = res.items
        end)
        eq(#a, #b)
        if a[1] then
          eq(a[1].textEdit, b[1].textEdit)
          eq(#before + 1, a[1].textEdit.range["end"].character)
        end
        return a
      end
      eq(0, #request())
      local path = dir .. "/20261101T120000--alpha.md"
      vim.fn.writefile({ "Body" }, path)
      vim.wait(10)
      eq(1, #request())
      os.remove(path)
      vim.wait(10)
      eq(0, #request())
    end)
  end)

  it("keeps the detected silo when opening and refreshing backlinks", function()
    vault(function(dir)
      local silo = dir .. "/project"
      local target = silo .. "/20261101T120000--alpha.md"
      local source = silo .. "/20261101T120001--beta.md"
      utils.write_file(silo .. "/.denote.json", "{}")
      utils.write_lines(target, { "Target" })
      utils.write_lines(source, { "Body", "See [alpha](denote:20261101T120000)" })
      denote.setup({ directory = dir .. "/other", silos_auto_detect = true, mappings = { enabled = false } })
      vim.cmd("edit " .. vim.fn.fnameescape(target))
      local buf = wait_loaded(denote.backlinks())
      ok(buf_lines(buf)[1]:find("1 match in 1 file", 1, true))
      keys("<Tab>r")
      wait_loaded(buf)
      eq(3, #buf_lines(buf))
      keys("<CR>")
      eq(source, vim.api.nvim_buf_get_name(0))
      eq(2, vim.api.nvim_win_get_cursor(0)[1])
    end)
  end)

  it("renames a hidden modified note from Explorer without moving focus or saving edits", function()
    vault(function()
      local note = denote.create_sync({ title = "Original", open = true, save = true })
      vim.api.nvim_buf_set_lines(note.bufnr, -1, -1, false, { "Pending" })
      local exp = denote.explorer()
      local win = vim.api.nvim_get_current_win()
      local count = #vim.api.nvim_list_wins()
      local path, err = denote.rename_sync({ file = note.path, title = "Renamed" })
      eq(nil, err)
      vim.wait(10)
      eq(exp, vim.api.nvim_get_current_buf())
      eq(win, vim.api.nvim_get_current_win())
      eq(count, #vim.api.nvim_list_wins())
      eq(nil, utils.read_file(path):find("Pending", 1, true))
      keys("q")
      vim.cmd("silent write")
      ok(utils.read_file(path):find("Pending", 1, true))
    end)
  end)
end)
