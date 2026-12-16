# oil-columns.nvim

lf/ranger-style columns for [oil.nvim](https://github.com/stevearc/oil.nvim): parent | current | preview.

The side columns are display-only (focus stays in the middle), `:q` closes all three, images and PDF first pages (with MuPDF's `mutool`) render in the preview pane via `vim.ui.img` (Nvim 0.13+, with ImageMagick/`sips` for non-PNGs), the preview statusline shows the entry filename, and unreadable directories show their error in the pane instead of as a message. Floating oil windows just get the preview.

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
	image_preview = true, -- render images in the preview pane via vim.ui.img (Nvim 0.13+)
})
```

`:OilColumns [enable|disable|toggle]` (default: toggle).

lf-style movement is plain oil config:

```lua
require("oil").setup({
	keymaps = { h = "actions.parent", l = "actions.select" },
})
```
