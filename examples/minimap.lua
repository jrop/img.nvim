--[[
minimap - a code minimap of this very file, drawn along the right of its window

Open this file and run :luafile % in Neovim 0.10 or newer, on a terminal with
kitty graphics support (kitty or Ghostty). The example draws a minimap of the
current window's buffer, i.e. this file, on the right side of that window:

1. Each character is one pixel wide and each line two pixels tall, colored with
   the foreground your colorscheme gives its treesitter highlight.
2. The lines in view show as a lighter band, which follows <C-e>, <C-d>, G, and
   the other scroll motions, and the cursor's line has the CursorLine background.
3. Editing the buffer or changing the colorscheme redraws the map, and resizing
   the window resizes it.

The map is a window image, so it stays fixed to the window while the text
scrolls under it. It covers the window's rightmost columns, so long lines run
beneath it, but floats such as notifications stay on top of it. Closing the
window (:q) or deleting the buffer (:bd) removes it, and so does running
:luafile % again, which starts a fresh map in its place.
--]]

-- `:luafile` normally names the chunk `@/abs/path`, but a runner that executes
-- the file as a string chunk names it `/abs/path` with no `@`. Strip the marker
-- only when it is present, so an absolute path stays absolute.
local chunk = debug.getinfo(1, 'S')
local source = (((chunk ~= nil or nil) and chunk.source) or ''):gsub('^@', '')
local root = vim.fn.fnamemodify(source, ':p:h:h')
if root ~= '' then
  package.path = ('%s/lua/?.lua;%s/lua/?/init.lua;%s'):format(root, root, package.path)
end

local Img = require 'img'

if not Img.available() then
  vim.notify('examples/minimap.lua needs a terminal with kitty graphics', vim.log.levels.WARN)
  return
end

-- The map is this many cells wide; its height follows the window.
local MAP_COLS = 14
-- Wider lines are cut off, which keeps the map's pixels from getting too thin.
local MAP_CHARS = 100

--------------------------------------------------------------------------------
-- Colors, each as the 4-byte RGBA pixel the map is built from
--------------------------------------------------------------------------------

--- @param r integer
--- @param g integer
--- @param b integer
--- @return string
local function pixel(r, g, b) return string.char(r, g, b, 255) end

--- @param color integer 0xRRGGBB, as `nvim_get_hl` reports it.
--- @return integer r
--- @return integer g
--- @return integer b
local function channels(color)
  return math.floor(color / 65536) % 256, math.floor(color / 256) % 256, color % 256
end

--- The pixel for a highlight group's foreground, or nil when it sets none.
--- @param name string
--- @return string?
local function fg_pixel(name)
  local fg = vim.api.nvim_get_hl(0, { name = name, link = false }).fg
  return fg and pixel(channels(fg))
end

--- @param c integer One channel, 0-255.
--- @return integer
local function toward_white(c) return c + math.floor((255 - c) * 0.18) end

--- The map's base pixels, from the colorscheme in use now.
--- @class Palette
--- @field text string Text without a highlight of its own.
--- @field background string
--- @field band string The background of the lines in view.
--- @field cursor string The background of the cursor's line.

--- @return Palette
local function palette()
  local normal = vim.api.nvim_get_hl(0, { name = 'Normal', link = false })
  local r, g, b = channels(normal.bg or 0x1e1e2e)
  local band_r, band_g, band_b = toward_white(r), toward_white(g), toward_white(b)
  -- A colorscheme can mark the cursor line without a background, e.g. with an
  -- underline; then lighten the band once more so the line still stands out.
  local cursor_bg = vim.api.nvim_get_hl(0, { name = 'CursorLine', link = false }).bg
  return {
    text = pixel(channels(normal.fg or 0xc0c0c0)),
    background = pixel(r, g, b),
    band = pixel(band_r, band_g, band_b),
    cursor = ((cursor_bg) and {pixel(channels(cursor_bg))} or {pixel(toward_white(band_r), toward_white(band_g), toward_white(band_b))})[1],
  }
end

--------------------------------------------------------------------------------
-- The map's pixels
--------------------------------------------------------------------------------

--- The pixel of each non-blank character, by 0-based line and column.
---
--- Captures come from Neovim's bundled Lua highlights query. A later capture
--- overrides an earlier one, as in the editor, where the more specific capture
--- is the later one. Only non-blank characters within the cut-off have a pixel,
--- so a capture never paints a blank or a column past it.
--- @param buf integer
--- @param text string The pixel of a character no capture colors.
--- @return table<integer, table<integer, string>>
local function character_pixels(buf, text)
  local pixels = {} --- @type table<integer, table<integer, string>>
  for row, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    local cells = {}
    for col = 1, math.min(#line, MAP_CHARS) do
      if not line:sub(col, col):match '%s' then cells[col - 1] = text end
    end
    pixels[row - 1] = cells
  end

  local tree = assert(assert(assert(vim.treesitter.get_parser(buf, 'lua')):parse())[1])
  local query = assert(vim.treesitter.query.get('lua', 'highlights'))
  for id, node in query:iter_captures(tree:root(), buf) do
    local name = assert(query.captures[id])
    local color = fg_pixel('@' .. name .. '.lua') or fg_pixel('@' .. name)
    local start_row, start_col, end_row, end_col = node:range()
    -- A node that ends a line ends at column 0 of the next, which paints nothing.
    for row = start_row, end_row do
      local cells = pixels[row] or {}
      local first = ((row == start_row) and {start_col} or {0})[1]
      local last = ((row == end_row) and {end_col - 1} or {MAP_CHARS - 1})[1]
      for col = first, last do
        if color and cells[col] then cells[col] = color end
      end
    end
  end
  return pixels
end

--- The minimap of `buf`, with the lines `top` to `bottom` in the band and the
--- `cursor` line marked, all 0-based.
--- @param buf integer
--- @param top integer
--- @param bottom integer
--- @param cursor integer
--- @return img.Source.Bytes
local function minimap(buf, top, bottom, cursor)
  local colors = palette()
  local pixels = character_pixels(buf, colors.text)
  local rows = {}
  for row = 0, vim.api.nvim_buf_line_count(buf) - 1 do
    local fill = colors.background
    if row == cursor then
      fill = colors.cursor
    elseif row >= top and row <= bottom then
      fill = colors.band
    end
    local cells = assert(pixels[row])
    local line = {}
    for col = 0, MAP_CHARS - 1 do
      line[col + 1] = cells[col] or fill
    end
    -- Two pixel rows per line keep a short file from looking squashed.
    local bytes = table.concat(line)
    rows[#rows + 1] = bytes
    rows[#rows + 1] = bytes
  end
  return Img.rgba(table.concat(rows), MAP_CHARS, #rows)
end

--------------------------------------------------------------------------------
-- The map, on the right of the current window
--------------------------------------------------------------------------------

-- Running the example again starts a new map, so remove the one before it.
if _G.img_example_minimap_stop then _G.img_example_minimap_stop() end

local buf = vim.api.nvim_get_current_buf()
local win = vim.api.nvim_get_current_win()
local map = Img.window { win = win }
local redraws = vim.api.nvim_create_namespace 'img.example.minimap'

-- What the map last showed: the text's version, the lines in view, and the
-- window's size and text columns. Most redraws (a cursor move) change none.
local shown = ''
local group = vim.api.nvim_create_augroup('img.example.minimap', {})

local stopped = false

--- Remove the map and everything that redraws it. A later run may call this
--- after the map already stopped itself, so a second call does nothing.
local function stop()
  if stopped then return end
  stopped = true
  map:delete()
  vim.api.nvim_set_decoration_provider(redraws, {})
  vim.api.nvim_del_augroup_by_id(group)
end
_G.img_example_minimap_stop = stop

local function draw()
  -- The window can close, or show another buffer after :edit, and :bdelete
  -- unloads the buffer before the window lets go of it. Then the map has
  -- nothing left to show.
  if
    not vim.api.nvim_win_is_valid(win)
    or vim.api.nvim_win_get_buf(win) ~= buf
    or not vim.api.nvim_buf_is_loaded(buf)
  then
    return stop()
  end

  local info = assert(vim.fn.getwininfo(win)[1])
  local cursor = vim.api.nvim_win_get_cursor(win)[1] - 1
  local state = table.concat({
    vim.api.nvim_buf_get_changedtick(buf),
    cursor,
    info.topline,
    info.botline,
    info.width,
    info.height,
    info.textoff,
  }, ',')
  if state == shown then return end
  shown = state

  local text_width = info.width - info.textoff
  map:update {
    src = minimap(buf, info.topline - 1, info.botline - 1, cursor),
    row = 0,
    col = math.max(0, text_width - MAP_COLS),
    width = math.min(MAP_COLS, text_width),
    height = info.height,
  }
end

draw()

-- Everything that changes the map also redraws its window: a scroll, an edit, a
-- resize, and a sign column opening, which fires no autocmd. So check after each
-- redraw of the window, once the redraw is done.
vim.api.nvim_set_decoration_provider(redraws, {
  on_win = function(_, winid)
    if winid == win then vim.schedule(draw) end
  end,
})

-- Moving the cursor does not always redraw the window, so follow it directly.
vim.api.nvim_create_autocmd({ 'CursorMoved', 'CursorMovedI' }, {
  group = group,
  buffer = buf,
  callback = draw,
})

-- A new colorscheme changes every pixel but nothing `shown` records, so forget
-- what the map showed and draw it again.
vim.api.nvim_create_autocmd('ColorScheme', {
  group = group,
  callback = function()
    shown = ''
    draw()
  end,
})
