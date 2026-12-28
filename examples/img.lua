--[[
img - a buffer image that crops as it scrolls, and an animated corner badge

Open this file and run :luafile % in Neovim 0.10 or newer, on a terminal with
kitty graphics support (kitty or Ghostty). The example adds this checkout to the
module path and opens a scratch buffer with two images:

1. A gradient anchored to a buffer line. Scroll with <C-e> and <C-y>: as its top
   rows leave the window, the rest of it stays on screen, cropped.
2. A badge anchored to the window's top-right corner. It stays put as the buffer
   scrolls, and it repaints a new frame ten times a second, which uploads new
   pixels each time.

Both images are raw RGBA built in plain Lua below, so the example needs nothing
but this repository. Wiping the buffer (:bwipeout) removes both images and stops
the animation.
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

-- A terminal without the protocol ignores every message, which would leave an
-- empty buffer with no explanation.
if not Img.available() then
  vim.notify('examples/img.lua needs a terminal with kitty graphics', vim.log.levels.WARN)
  return
end

--- RGBA pixels from a function of the pixel's position.
--- @param width integer
--- @param height integer
--- @param shade fun(x: integer, y: integer): integer, integer, integer
--- @return string
local function pixels(width, height, shade)
  local out = {}
  for y = 0, height - 1 do
    for x = 0, width - 1 do
      local r, g, b = shade(x, y)
      out[#out + 1] = string.char(r, g, b, 255)
    end
  end
  return table.concat(out)
end

local IMAGE_ROWS, IMAGE_COLS = 8, 32

-- The image covers blank lines, so the text above and below it stays readable.
local lines = { 'img.nvim example: scroll with <C-e> / <C-y>', '' }
for _ = 1, IMAGE_ROWS do
  lines[#lines + 1] = ''
end
for i = 1, 60 do
  lines[#lines + 1] = ('filler line %d'):format(i)
end

local buf = vim.api.nvim_create_buf(false, true)
vim.bo[buf].bufhidden = 'wipe'
vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
vim.cmd.tabnew()
vim.api.nvim_set_current_buf(buf)
local win = vim.api.nvim_get_current_win()

local gradient = Img.buffer { bufnr = buf }
gradient:update {
  src = Img.rgba(pixels(256, 128, function(x, y) return x, y * 2, 255 - x end), 256, 128),
  row = 2,
  col = 0,
  width = IMAGE_COLS,
  height = IMAGE_ROWS,
}

local BADGE = 32
local badge = Img.window { win = win, bufnr = buf }
local frame = 0

--- Paint the badge's next frame: a ring whose color turns with the frame count.
local function paint_badge()
  -- Stopping the timer on wipe does not cancel a frame it already scheduled, so
  -- that frame can run after the window is gone.
  if not vim.api.nvim_win_is_valid(win) then return end
  frame = frame + (1)
  local phase = frame / 10
  local bytes = pixels(BADGE, BADGE, function(x, y)
    local dx, dy = x - BADGE / 2, y - BADGE / 2
    local inside = math.abs(math.sqrt(dx * dx + dy * dy) - BADGE / 3) < 4
    if not inside then return 20, 20, 30 end
    local angle = math.atan2(dy, dx) + phase
    return math.floor(127 + 127 * math.sin(angle)),
      math.floor(127 + 127 * math.sin(angle + 2.1)),
      math.floor(127 + 127 * math.sin(angle + 4.2))
  end)
  local info = assert(vim.fn.getwininfo(win)[1])
  local text_width = info.width - info.textoff
  badge:update {
    src = Img.rgba(bytes, BADGE, BADGE),
    row = 0,
    col = text_width - 6,
    width = 6,
    height = 3,
    zindex = 1,
  }
end

paint_badge()
local timer = assert(vim.uv.new_timer())
timer:start(100, 100, vim.schedule_wrap(paint_badge))

-- Both images delete themselves when the buffer goes away; the timer does not.
vim.api.nvim_create_autocmd('BufWipeout', {
  buffer = buf,
  once = true,
  callback = function()
    timer:stop()
    timer:close()
  end,
})
