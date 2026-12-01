return {
  {
    "MeanderingProgrammer/render-markdown.nvim",
    dependencies = { "nvim-treesitter/nvim-treesitter", "nvim-tree/nvim-web-devicons" },
    ft = { "markdown" },
    ---@module 'render-markdown'
    ---@type render.md.UserConfig
    opts = {
      -- Callout and checkbox completions through an in-process LSP, which
      -- blink.cmp picks up with no extra source.
      completions = { lsp = { enabled = true } },
      -- Needs utftex or latex2text.
      latex = { enabled = false },
    },
  },
}
