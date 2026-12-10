-- Files that `rev` adds or modifies, each with the hunks it changes.
-- Paths are relative to the repository root.
local function changed_files(rev)
  local output = require("jj.core.runner").execute(
    { "jj", "diff", "--git", "--color=never", "--context=0", "-r", rev },
    "Error getting diff"
  )
  if not output then
    return nil
  end
  local files, file, hunk = {}, nil, nil
  for _, line in ipairs(vim.split(output, "\n", { trimempty = true })) do
    local path = line:match("^diff %-%-git a/.- b/(.*)$")
    if path then
      file, hunk = { path = path, hunks = {} }, nil
      table.insert(files, file)
    elseif file and line:match("^deleted file mode") then
      table.remove(files)
      file = nil
    elseif file and line:match("^new file mode") then
      file.new = true
    elseif file then
      local start = line:match("^@@ %-%S+ %+(%d+)")
      if start then
        -- A pure deletion reports the line before it, possibly 0.
        hunk = { lnum = math.max(tonumber(start), 1) }
        table.insert(file.hunks, hunk)
      elseif hunk and (not hunk.text or (hunk.text:match("^%-") and line:match("^%+"))) then
        -- Prefer the first added line, which the buffer shows.
        hunk.text = line
      end
    end
  end
  -- Empty and binary files have no hunks, so point at their first line.
  for _, f in ipairs(files) do
    if #f.hunks == 0 then
      f.hunks[1] = { lnum = 1, text = f.new and "new file" or nil }
    end
  end
  return files
end

local header_exts = { h = true, hh = true, hpp = true, hxx = true }

local function split_ext(path)
  local stem, ext = path:match("^(.*)%.([^./]*)$")
  return stem or path, (ext or ""):lower()
end

-- Orders by path without extension, then each header before its source.
local function header_first(a, b)
  local a_stem, a_ext = split_ext(a.path)
  local b_stem, b_ext = split_ext(b.path)
  if a_stem ~= b_stem then
    return a_stem < b_stem
  end
  local a_header, b_header = header_exts[a_ext] or false, header_exts[b_ext] or false
  if a_header ~= b_header then
    return a_header
  end
  return a.path < b.path
end

-- Deletes listed buffers of files under `root` but outside `keep`, sparing
-- modified ones.
-- TODO: Spare untracked and ignored files too?
local function close_others(root, keep)
  local skipped = 0
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    local name = vim.api.nvim_buf_get_name(buf)
    if
      vim.bo[buf].buflisted
      and vim.bo[buf].buftype == ""
      and name ~= ""
      and not keep[name]
      and vim.fs.relpath(root, name)
    then
      if vim.bo[buf].modified then
        skipped = skipped + 1
      else
        vim.api.nvim_buf_delete(buf, {})
      end
    end
  end
  if skipped > 0 then
    require("jj.utils").notify("Kept " .. skipped .. " modified buffer(s)", vim.log.levels.WARN)
  end
end

-- Edits `rev` (default @), then opens each file it adds or modifies at its
-- first change and lists every hunk in a new quickfix list. With `only`,
-- closes the buffers of other files in the repository.
local function open(rev, only)
  local utils = require("jj.utils")
  local root = utils.get_jj_root()
  if not root then
    return
  end
  rev = rev or "@"
  if rev ~= "@" then
    local _, ok = require("jj.core.runner").execute({ "jj", "edit", rev }, "Error editing change")
    if not ok then
      return
    end
    utils.reload_changed_file_buffers()
  end
  local files = changed_files("@")
  if not files then
    return
  end
  if #files == 0 then
    utils.notify("No added or modified files in " .. rev)
    return
  end
  table.sort(files, header_first)
  local items = {}
  for _, file in ipairs(files) do
    file.path = vim.fs.joinpath(root, file.path)
    for _, hunk in ipairs(file.hunks) do
      table.insert(items, { filename = file.path, lnum = hunk.lnum, text = hunk.text })
    end
  end
  vim.fn.setqflist({}, " ", { title = "J open " .. rev, items = items })
  -- Reverse order leaves the first file in the window, on the first entry.
  local keep = {}
  for i = #files, 1, -1 do
    vim.cmd("edit +" .. files[i].hunks[1].lnum .. " " .. vim.fn.fnameescape(files[i].path))
    keep[vim.api.nvim_buf_get_name(0)] = true
  end
  if only then
    close_others(root, keep)
  end
end

-- Index into `lines`, a one-file git diff, of new-side line `lnum`.
local function diff_line_index(lines, lnum)
  local nr
  for i, line in ipairs(lines) do
    local start = line:match("^@@ %-%S+ %+(%d+)")
    if start then
      nr = tonumber(start)
    elseif nr and line:match("^[ +]") then
      if nr == lnum then
        return i
      end
      nr = nr + 1
    end
  end
end

-- Index into `lines`, a one-file git diff, of the first of any lines removed
-- beside new-side line `lnum`.
local function removal_index(lines, lnum)
  local nr, removing
  for i, line in ipairs(lines) do
    local start = line:match("^@@ %-%S+ %+(%d+)")
    if start then
      nr, removing = tonumber(start), false
    elseif nr and line:match("^%-") then
      -- A run of removals sits between new lines `nr - 1` and `nr`.
      if not removing and (lnum == nr - 1 or lnum == nr) then
        return i
      end
      removing = true
    elseif nr and line:match("^[ +]") then
      nr, removing = nr + 1, false
    end
  end
end

-- `path`'s git diff in `rev` as lines.
local function file_diff(runner, rev, path)
  local diff = runner.execute(
    { "jj", "diff", "--git", "--color=never", "-r", rev, require("jj.core.args").fileset(path) },
    "Error getting diff"
  )
  return vim.split(diff or "", "\n", { trimempty = true })
end

-- Floats the current file's diff in the change that last touched the cursor
-- line, with the cursor on that line. Lines removed beside the cursor by the
-- buffer's own revision win, since annotation cannot see them. Handles the
-- plugin's jj:// buffers too.
local function line_diff()
  local utils = require("jj.utils")
  local runner = require("jj.core.runner")
  local name = vim.api.nvim_buf_get_name(0)
  if name == "" then
    utils.notify("Buffer has no file", vim.log.levels.WARN)
    return
  end
  -- A jj:// path is cwd-relative, as the plugin wrote it.
  local rev, path = utils.parse_jj_uri(name)
  path = path or name
  rev = rev or "@"
  local lnum = vim.fn.line(".")
  local change, lines, index
  lines = file_diff(runner, rev, path)
  index = removal_index(lines, lnum)
  if index then
    change = runner.execute(
      { "jj", "log", "--no-graph", "-r", rev, "-T", "change_id.short(8)" },
      "Error naming change"
    )
  else
    local out = runner.execute({
      "jj",
      "file",
      "annotate",
      path,
      "-r",
      rev,
      "-T",
      ('if(line_number == %d, commit.change_id().short(8) ++ " " ++ commit.commit_id() ++ " " ++ original_line_number)'):format(
        lnum
      ),
    }, "Error annotating line")
    local commit, orig
    change, commit, orig = (out or ""):match("^(%S+) (%S+) (%d+)$")
    if not change then
      return
    end
    -- The commit ID stays unambiguous when the change is divergent.
    lines = file_diff(runner, commit, path)
    index = diff_line_index(lines, tonumber(orig))
  end
  if #lines == 0 then
    utils.notify("No diff for this file in " .. (change or rev), vim.log.levels.WARN)
    return
  end
  local buf, win = require("jj.core.buffer").create_float({
    title = " " .. (change or rev) .. " ",
    filetype = "diff",
    bufhidden = "wipe",
    enter = true,
  })
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false
  vim.keymap.set("n", "q", "<cmd>close<cr>", { buffer = buf, desc = "Close diff" })
  if index then
    vim.api.nvim_win_set_cursor(win, { index, 0 })
    vim.cmd("normal! zz")
  end
end

local function J(lhs, args, desc)
  return { lhs, "<cmd>J " .. args .. "<cr>", desc = "JJ " .. desc }
end

return {
  "NicolasGB/jj.nvim",
  version = "*", -- Use the latest stable release
  lazy = false,
  init = function()
    -- The plugin's PAGER=cat loses to ui.pager and JJ_PAGER, and the plugin
    -- offers no per-command env hook, so force cat for all of Neovim.
    -- TODO: Fixed upstream in the release > v0.8.1; delete when released.
    vim.env.JJ_PAGER = "cat"
  end,
  opts = {},
  config = function(_, opts)
    require("jj").setup(opts)
    -- The parser knows only builtin node symbols, so a line with the
    -- templates.log_node "◇" reads as a description of the change above it.
    local parser = require("jj.core.parser")
    local get_revset = parser.get_revset
    parser.get_revset = function(line)
      return get_revset((line:gsub("◇", "◆")))
    end
    -- :J dispatches through cmd.j at call time, so wrapping it adds `open`.
    local cmd = require("jj.cmd")
    local j = cmd.j
    cmd.j = function(args)
      local argv = type(args) == "string" and vim.split(args, "%s+") or args
      if argv[1] == "open" then
        local only = argv[2] == "--only"
        return open(argv[only and 3 or 2], only)
      end
      return j(args)
    end
    -- The subcommand list is local to the plugin's completer, so extend that.
    local existing = vim.api.nvim_get_commands({}).J
    vim.api.nvim_create_user_command("J", existing.callback, {
      nargs = existing.nargs,
      desc = existing.definition,
      complete = function(arglead, line, pos)
        local matches = existing.complete(arglead, line, pos)
        if vim.startswith("open", arglead) then
          table.insert(matches, "open")
        end
        return matches
      end,
    })
  end,
  keys = {
    J("<leader>jd", "describe", "describe"),
    J("<leader>jj", "log", "log"),
    J("<leader>jl", "log", "log"),
    J("<leader>jL", "log -r all()", "log all"),
    J("<leader>je", "edit", "edit"),
    J("<leader>jn", "new", "new"),
    J("<leader>js", "status", "status"),
    J("<leader>ju", "undo", "undo"),
    J("<leader>jy", "redo", "redo"),
    J("<leader>jr", "rebase", "rebase"),
    J("<leader>jS", "split", "split"),
    J("<leader>jba", "bookmark advance", "bookmark advance"),
    J("<leader>jbc", "bookmark create", "bookmark create"),
    J("<leader>jbd", "bookmark delete", "bookmark delete"),
    J("<leader>jbm", "bookmark move", "bookmark move"),
    J("<leader>jts", "tag set", "tag set"),
    J("<leader>jtd", "tag delete", "tag delete"),
    J("<leader>ja", "annotate", "annotate file"),
    J("<leader>jA", "annotate_line", "annotate line"),
    { "<leader>jD", line_diff, desc = "JJ diff of line's change" },
    J("<leader>jx", "abandon", "abandon"),
    J("<leader>jf", "fetch", "fetch"),
    J("<leader>jp", "push", "push"),
    J("<leader>jpr", "open_pr", "open PR"),
    J("<leader>jpl", "open_pr --list", "open PR from bookmark list"),
    J("<leader>jo", "open", "open changed files"),
    J("<leader>jO", "open --only", "open only changed files"),
  },
}
