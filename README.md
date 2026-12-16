# oil-columns.nvim

lf/ranger-style columns for [oil.nvim](https://github.com/stevearc/oil.nvim): parent | current | preview.

The parent column is a normal oil buffer, so editing and `:w` work as usual. Floating oil windows just get the preview.

## Install

```lua
vim.pack.add({
	"https://github.com/stevearc/oil.nvim",
	"https://github.com/Aethar01/oil-columns.nvim",
})
require("oil").setup()
require("oil-columns").setup()
```

## Config

Defaults:

```lua
require("oil-columns").setup({
	ratios = { 1, 2, 3 }, -- parent : current : preview widths, like lf's `ratios`
	preview = true,       -- oil's preview window, on the right
})
```

`:OilColumns [enable|disable|toggle]` (default: toggle).

lf-style movement is plain oil config:

```lua
require("oil").setup({
	keymaps = { h = "actions.parent", l = "actions.select" },
})
```
