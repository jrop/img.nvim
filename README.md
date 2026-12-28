# img.nvim

Place images in Neovim at buffer, window, or editor anchors, using the kitty
graphics protocol.

## What it does

`lua/img.lua` translates a buffer-, window-, or editor-anchored image (a 0-based
row and column plus a screen-cell box) into kitty graphics placements. For a
buffer anchor, it finds every window on the current tabpage that shows the
buffer and paints the box there. It owns the placement-to-window map, and it
re-projects every image after each redraw, so callers only state the current
cell and box. From Neovim 0.12 on, it does so at the end of the redraw itself,
so an image moves on the same frame as its text.

An image is clipped to the region it may paint in, not hidden. For example, a
4-row image whose first row scrolls above the window keeps showing its lower 3
rows on the window's first 3 lines, and an image that runs past the window's
last line stops at it instead of painting over the statusline.

The canvas, color, font, and math modules live in the separate
[canvas.nvim](https://github.com/jrop/canvas.nvim) project. `img` accepts the PNG
bytes that `canvas:png()` produces, and it does not depend on canvas.

## Requirements

- Neovim 0.10 or newer.
- A terminal with kitty graphics support, such as kitty or Ghostty.

From 0.12 on, `img` sends its messages through Neovim's UI output, and
`available()` asks the terminal whether it supports the protocol. Older versions
write to the terminal directly and never see its reply, so `available()` returns
true there without asking, as it does inside tmux.

The same question also asks whether the terminal reads pixels from a file,
which `img` uses on the local machine because a large frame then does not
delay the redraws queued behind it. A terminal that takes pixels only inline,
such as Herdr, gets them as base64 instead, as a terminal over SSH does.

Where the terminal cannot be asked, i.e. before 0.12 and inside tmux,
`available()` assumes it shows images and warns once per session. Set
`vim.g.img = true` to silence the warning once you have seen images work.
Some terminals answer the question and then draw nothing. Only you can see
that, so `vim.g.img = false` makes `available()` return false without asking.

### tmux

Inside tmux (`$TMUX` set), `img` wraps each message so tmux passes it to the
outer terminal, and offsets each image by the pane's position on screen. tmux
drops such messages unless the pane allows passthrough, so on first use `img`
turns `allow-passthrough` on for its own pane only. When Neovim exits, it puts
back what the pane had, unsetting the option when the pane had no value of its
own. A value someone else set in the meantime stays.

tmux passes the graphics query through but keeps the terminal's reply to
itself, so `img` cannot learn the answer from inside tmux. `available()`
therefore returns true there without asking.

tmux does not know about the images, so a layout change Neovim cannot see
leaves them where they were. For example, swapping two panes of the same size
or entering copy mode does not move or hide them. Resizing or zooming a pane
reaches Neovim as `VimResized`, so images follow those.

## Installation

Vendor img.nvim into your plugin with
[nvelope](https://github.com/jrop/nvelope.nvim#install):

```sh
nvl install jrop/img.nvim img
```

This bundles `img`, `img.placement`, `img.kitty`, and `img.source` into one file,
`lua/<your-plugin>/vendor/img.lua`, and records the release it used in
`nvelope.json`. Your code loads it with
`require '<your-plugin>.vendor.img'`. Append `@<tag>` to the repository to pin
another release, and run `nvl update img` to move to the newest one.

The library is plain Lua, so adding the repository to your runtimepath also
works, in which case it loads as `require 'img'`.

## Placement API

```lua
local Img = require 'img'

--- Whether the terminal supports kitty graphics. Blocks for up to a second.
Img.available()

--- The size of one terminal cell, in pixels: w, h.
local cw, ch = Img.cell_size()

--- The pixels to show. Each constructor checks its input and raises on a bad one.
local src = Img.png(png_bytes)
local src = Img.rgba(rgba_bytes, width_px, height_px)
local src = Img.file '/path/to/banner.png'

--- A buffer cell, painted in every window showing the buffer.
local image = Img.buffer { bufnr = bufnr }

--- A fixed offset inside one window's text area. Scrolling does not move it.
local hud = Img.window { win = winid }

--- An absolute offset on the editor grid. It survives tab switches.
local overlay = Img.editor {}

--- Merge the provided fields, then redraw. Omitted fields keep their current
--- values.
image:update {
  src = src,
  row = 0,
  col = 0,
  width = 40,
  height = 14,
  zindex = 0,
  under_floats = true,
}

--- Follow an extmark of your own in the image's buffer, in place of row and col.
image:update { extmark = { ns = ns, id = mark_id } }

--- Remove the placement and its tracking autocmds. Idempotent and terminal;
--- create a new image to show one again.
image:delete()
```

`row` and `col` are 0-based in the placement's space. For a buffer placement they
are a buffer cell; for a window or editor placement they are offsets from that
region's top-left corner. `width` and `height` are always screen cells.

An image's anchor is fixed when you create it. To show it somewhere else,
delete it and create another.

`src` comes from one of three constructors:

- **`Img.png(bytes)`** reads the pixel size from the PNG header.
- **`Img.rgba(bytes, width, height)`** takes raw pixels, four bytes each, and
  raises when the length does not match the size.
- **`Img.file(path)`** reads only the PNG header. A local terminal reads the
  file itself, so its pixels never pass through Neovim. Naming the same path
  again uploads it again only when its mtime or size changed.

An image uploads its pixels once per new source and then only moves its
placements, so scrolling costs under a hundred bytes per window. A local terminal
receives the pixels through a file it reads and deletes, which keeps a large
frame from delaying Neovim's own redraws. Over SSH (`SSH_CONNECTION` or `SSH_TTY`
set), the terminal cannot read our files, so the pixels go through Neovim's
output as base64 instead. Raw pixels from `Img.rgba` are zlib-compressed on
that path when the system has zlib, which macOS and Linux ship, because the
terminal has one channel and an uncompressed frame would hold up everything
behind it. PNG and file sources go as they are, since they are compressed
already.

Each copy of `img` numbers its uploads from a random start, so two plugins that
each vendor `img` do not replace each other's images on the terminal.

An image does not paint over floating windows, such as notifications and
completion menus. The terminal cannot do this itself,
because a float is only more text cells to it, and `zindex` only orders images
among themselves and against text. So `img` leaves out the cells a float covers
and shows the rest of the image as several placements, each cropping its own
part of one upload. A float covers an image when it is stacked above the
image's window, which for an editor image means every float. Its border and
winbar count. `under_floats = false` turns this off, so the image paints over
every float.

`Img.cell_size()` tells you how many pixels one cell holds, which is what an
image needs to look sharp. The terminal stretches an image over its box of
`width` by `height` cells, so an image of exactly `width * cw` by
`height * ch` pixels shows one image pixel per screen pixel, while any other
size is resampled and blurs. The size comes from the terminal's window size,
which the kernel holds alongside the cell grid, so the call answers at once
and reflects a font-size change on the next call. A terminal that reports no
pixel size, output that is not a terminal (an embedding GUI, a pipe), and
Windows all get 8×16, the most common cell size.

Anything that moves text on screen makes Neovim redraw, such as a scroll, a
resize, a tab switch, a float, or an edit, so `img` projects every image after
each redraw. Each pass puts every image again, about 75 bytes per piece, even
when nothing moved. Neovim's full clears (`<C-l>`, `:redraw!`, startup) fire no
event, and the terminal drops the images on screen with them, so the next pass
puts them back. Some terminals (Ghostty) also free the pixels on a clear. Where
the terminal shows Unicode placeholders (see `Img.placeholders()`), each upload
also gets a virtual placement that draws nothing, which no clear removes, so the
pixels stay. Elsewhere, an image can stay missing after a full clear until its
source changes.

A buffer image always follows an extmark, so it stays with its text as the text
changes. For example, an image at row 4, column 3 moves to row 6, column 5 when
two lines are added above it and two characters are typed before it, and an
edit below it leaves it alone. The extmark comes from one of two places:

- **`row` and `col`** place an extmark that `img` owns, and `img` deletes it with
  the image. The row must exist in the buffer, so render the lines first. A
  column past the end of the line means the end of the line, which is also
  where the terminal would show it.
- **`extmark = { ns = ns, id = id }`** follows an extmark you already keep, and
  `img` never deletes it. Edits redraw the screen, which is when `img` notices
  the extmark moved. Moving or deleting it through the extmark API redraws
  nothing, so call `image:update {}` after doing that.

Passing `row` or `col` later moves the image to an extmark of its own again,
and an omitted one keeps its current value.

### Unicode placeholders

A virtual image shows wherever text holds Kitty's Unicode placeholder cells
for its id. The caller puts that text in the buffer, so the terminal moves the
image with the text and hides it under floats with no work from `img`.

```lua
if Img.placeholders() then
  local image = Img.virtual { src = src, cols = 38, rows = 8 }
  vim.api.nvim_set_hl(0, 'MyImage', { fg = image.fg })
  for row, line in ipairs(image:lines()) do
    -- Show `line` at `row`, e.g. as overlay virtual text with hl 'MyImage'.
  end
  image:update { src = next_src }
  -- New pixels change image.id and image.fg: set the color and write the
  -- lines again before yielding to the event loop.
  image:delete()
end
```

`image:lines()` returns one string per row of the box. Each cell carries the
image id and the cell's position, and the text's foreground color must be
`image.fg`. The cells need `termguicolors`, because the color is part of the
id, and single-width cells, so `ambiwidth=double` breaks the image. A box spans
at most `Img.VIRTUAL_MAX` (297) cells a side, and a larger one is an error.

`update` sends only what changed. New pixels go up under a new id, so they
change `image.fg` and `image:lines()`, and a new size changes `lines()`. After
an update, write the text again in the same event-loop turn. The old image
stays until the next redraw, which draws the new text, so an animated image
does not flicker.

`img` writes no text, and a virtual image belongs to no buffer or window, so
only `delete` removes it.

`Img.placeholders()` is true when the terminal says, in its answer to the probe
`Img.available()` makes, that it shows placeholders (kitty 0.50 and later), and
in Ghostty, which `$TERM_PROGRAM` names, since it does not say. Where the
terminal cannot be asked (before Neovim 0.12, inside tmux, Ghostty over SSH), it
is false. It is also false in a terminal that does not report its size in
pixels, such as Herdr: images are scaled there, and scaling each row of
placeholders by itself can leave a seam between rows. Set
`vim.g.img_placeholders = true` to use placeholders anyway, or `false` to turn
them off.

## Examples

Both examples build plain-Lua RGBA pixels, so they need nothing but this
repository. Open one and run `:luafile %`.

- **`examples/img.lua`** opens a buffer with a gradient anchored to a line,
  which crops as you scroll with `<C-e>` and `<C-y>`, and an animated badge
  fixed to the window's top-right corner. `:bwipeout` removes both.
- **`examples/minimap.lua`** draws a code minimap of the current window's buffer,
  i.e. its own source, along the window's right edge. Each character is a pixel in its
  treesitter highlight color, a lighter band marks the lines in view, and the
  cursor's line has the `CursorLine` background. The
  map redraws as you scroll, edit, resize, or change the colorscheme, and `:q`
  or `:bd` removes it.

## Canvas

The pure-Lua RGBA canvas, PNG encoder, bitmap text, and camera math have moved to
[canvas.nvim](https://github.com/jrop/canvas.nvim). Sized from `Img.cell_size()`,
a canvas fills its box of cells exactly, so it shows sharp:

```lua
local canvas = require 'canvas'
local cols, rows = 40, 10
local cw, ch = Img.cell_size()
local c = canvas.image(cols * cw, rows * ch)
c:fill_path(canvas.path():circle(c.w / 2, c.h / 2, c.h / 3), canvas.color.rgb(255, 140, 40))

local image = Img.buffer { bufnr = bufnr }
image:update { src = Img.rgba(c:bytes(), c.w, c.h), row = 0, col = 0, width = cols, height = rows }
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

The source is on the branch `src`, and `master` holds the releases. The source
needs Neovim 0.13 or later, and a release does not. After a
clone, `nvl install` makes the files that git ignores.

```sh
nvl run test        # the Neovim that mise.toml pins
nvl run test:all    # 0.10.4, 0.11.7, 0.12.6, 0.13.0, and nightly
nvl run test:coverage   # the default Neovim, with line coverage of lua/
nvl run --neovim 0.10.4 test
nvl run fmt:check
nvl run lint
nvl run ci
```

The placement tests run host-side against a fake kitty terminal
(`spec/terminal.lua`) that parses what img writes into images and placements,
and the viewport spec uses a child Neovim for real window geometry. The suite is self-contained; it never locates or loads a
downstream consumer.
