-- Mark colors come from the colorscheme's Scrollbar* groups.
return {
  "petertriho/nvim-scrollbar",
  opts = {
    marks = { Cursor = false },
    scrollbar = { thumb = { highlight = "CursorLine" } },
  },
}
