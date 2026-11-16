# img.nvim

Place images in Neovim through `vim.ui.img` at buffer, window, or editor anchors.

## What it does

`lua/img.lua` translates a buffer-, window-, or editor-anchored image (a 0-based
row and column plus a screen-cell box) into `vim.ui.img` placements.
`lua/img/placement.lua` supplies the three slot resolvers. The facade finds every
window on the current tabpage that shows the buffer, projects the cell through
`screenpos`, and paints the box there. It owns the placement-to-window map and
the viewport tracking.

The canvas, color, font, and math modules live in the separate
[canvas.nvim](https://github.com/jrop/canvas.nvim) project. `img` accepts the PNG
bytes that `canvas:png()` produces, and it does not depend on canvas.

## Requirements

- Neovim 0.13 or newer for `vim.ui.img` placement.
- A terminal with Kitty graphics support for visible images.

## Installation

Vendor img.nvim into your plugin with
[nvim-bundle](https://github.com/jrop/nvim-bundle#install):

```sh
nvim-bundle install jrop/img.nvim img
```

This bundles `img` and `img.placement` into one file,
`lua/<your-plugin>/vendor/img.lua`, and records the release it used in
`nvim-bundle.json`. Your code loads it with
`require '<your-plugin>.vendor.img'`. Append `@<tag>` to the repository to pin
another release, and run `nvim-bundle update img` to move to the newest one.

The library is plain Lua, so adding the repository to your runtimepath also
works, in which case it loads as `require 'img'`.

## Placement API

```lua
local Img = require 'img'

--- Whether the backend exists and the terminal supports images.
Img.available()

--- A buffer cell, painted in every window showing the buffer.
local image = Img.buffer { bufnr = bufnr }

--- A fixed offset inside one window's text area. Scrolling does not move it.
local hud = Img.window { win = winid }

--- An absolute offset on the editor grid. It survives tab switches.
local overlay = Img.editor {}

--- Merge the provided fields, resolve src if it changed, then redraw.
--- Omitted fields keep their current values.
image:update {
  src = png_bytes_or_path,
  row = 0,
  col = 0,
  width = 40,
  height = 14,
  zindex = 0,
  clip = 'fit', -- optional: paint only when the whole box fits the region
}

--- Remove the placement and its tracking autocmds. Idempotent and terminal;
--- create a new image to show one again.
image:delete()
```

`row` and `col` are 0-based in the placement's space. For a buffer placement they
are a buffer cell; for a window or editor placement they are offsets from that
region's top-left corner. `width` and `height` are always screen cells.

`Img.new { bufnr = ... }` is the buffer-placement shorthand. Passing `win`
without a placement selects a window placement.

`src` is either raw PNG bytes or a readable file path. Raw bytes pass through;
anything else is treated as a path and must be readable. A readable path is read
with `vim.fn.readblob`; an unreadable path makes `update` return the error as
its second return value and removes any existing placement.

```lua
local bytes, err = image:update { src = 'banner.png' }
if not bytes then
  -- render err, or fall back to alt text
end
```

Viewport changes are tracked automatically, including `VimResized`. Call
`update` after a buffer render so a buffer placement follows its anchor's new
row and column.

## Canvas

The pure-Lua RGBA canvas, PNG encoder, bitmap text, and camera math have moved to
[canvas.nvim](https://github.com/jrop/canvas.nvim):

```lua
local Canvas = require 'canvas'
local c = Canvas.new(200, 120)
c:disc(100, 60, 40, Canvas.Color.rgb(255, 140, 40))

local image = Img.buffer { bufnr = bufnr }
image:update { src = c:png(), row = 0, col = 0, width = 40, height = 20 }
```

The two libraries compose without depending on each other: canvas produces
bytes, and img places them.

## Animated demo

The combined canvas and placement demo lives in
[canvas.nvim](https://github.com/jrop/canvas.nvim) under `examples/canvas.lua`.
It uses this repository as a development dependency for placement.

The animated canvas gallery lives in
[morph.nvim](https://github.com/jrop/morph.nvim), because it is a Morph
application that uses `Morph.Img` to place each frame. Run
`morph.nvim/examples/canvas.lua` with img.nvim, canvas.nvim, and morph.nvim on the
runtimepath, a Neovim 0.13 nightly build, and a Kitty-graphics terminal.

The demo's scenes live under `morph.nvim/examples/canvas/scenes/`; its gallery
component owns the clock, mouse input, and frame encoding. The canvas and PNG
encoder are the public modules in canvas.nvim.

Scenes that want the terminal background to show through clear with a
transparent color and draw with colors that carry alpha. Use `dim` for
motion-trail brightness and `fade` when the whole buffer should lose opacity.

## Development

```sh
mise run test        # nightly, because vim.ui.img is a 0.13 API
mise run fmt:check
mise run lint
mise run ci
```

The placement tests run host-side, and the viewport spec uses a child Neovim for
real window geometry. The suite is self-contained; it never locates or loads a
downstream consumer.
