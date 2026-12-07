-- @ and its nearest bookmarked ancestors, @ included.
local jj_revset = "@ | heads(::@ & bookmarks())"

-- An "@" line with the shortest change ID, ! for a conflict and + for a
-- non-empty change. A "b" line per commit with local bookmarks.
local jj_template = [[
if(current_working_copy,
  "@ " ++ change_id.shortest(8) ++ if(conflict, "!") ++ if(!empty, "+") ++ "\n")
++ if(local_bookmarks, "b " ++ local_bookmarks.map(|b| b.name()).join(" ") ++ "\n")
]]

-- "bookmark › change", or the change alone without a bookmarked ancestor.
local function jj_format(stdout)
  local change, bookmarks = nil, {}
  for _, line in ipairs(vim.split(stdout, "\n", { trimempty = true })) do
    local kind, rest = line:match("^(%S) (.*)$")
    if kind == "@" then
      change = rest
    elseif kind == "b" then
      table.insert(bookmarks, rest)
    end
  end
  if #bookmarks == 0 then
    return change
  end
  return table.concat(bookmarks, " ") .. " › " .. (change or "?")
end

-- Last label per repository root, filled in asynchronously.
local jj_labels = {}

local function jj_root()
  return vim.fs.root(0, ".jj")
end

-- Reads @ without snapshotting the working copy, so a refresh takes no lock
-- and never races a running jj command.
local function jj_update()
  local root = jj_root()
  if not root then
    return
  end
  vim.system(
    { "jj", "log", "--ignore-working-copy", "--no-graph", "--color=never", "-r", jj_revset, "-T", jj_template },
    { cwd = root, text = true },
    function(out)
      local label = out.code == 0 and jj_format(out.stdout) or nil
      if label ~= jj_labels[root] then
        jj_labels[root] = label
        vim.schedule(require("lualine").refresh)
      end
    end
  )
end

local function jj_label()
  return jj_labels[jj_root()] or ""
end

return {
  {
    'nvim-lualine/lualine.nvim',
    dependencies = {
      'nvim-tree/nvim-web-devicons',
      'linrongbin16/lsp-progress.nvim',
    },
    opts = {
      options = {
        -- Loads lualine's theme named after the colorscheme, or derives one.
        theme = "auto",
      },
      sections = {
        lualine_b = {
          { jj_label, icon = "", cond = function() return jj_root() ~= nil end },
          { "branch", cond = function() return jj_root() == nil end },
          "diff",
          "diagnostics",
        },
        lualine_c = {
          { "filename", path = 1, },
          function()
            return require('lsp-progress').progress()
          end
        },
      }
    },
    config = function(_, opts)
      local lualine = require('lualine')
      lualine.setup(opts)

      vim.api.nvim_create_augroup("lualine_augroup", { clear = true })
      vim.api.nvim_create_autocmd("User", {
        group = "lualine_augroup",
        pattern = "LspProgressStatusUpdated",
        callback = lualine.refresh,
      })
      -- BufEnter also follows jj.nvim, whose windows return focus on close.
      vim.api.nvim_create_autocmd({ "BufEnter", "BufWritePost", "FocusGained", "DirChanged", "ShellCmdPost" }, {
        group = "lualine_augroup",
        callback = jj_update,
      })
    end,
  },
}
