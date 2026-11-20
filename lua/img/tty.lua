--- The terminal window's geometry: how many pixels one cell holds, which an
--- image needs to fill its box of cells without being resampled.
---
--- It lives apart from the kitty protocol module because it is not part of
--- the protocol: any image, whatever carries it, looks sharp only when it is
--- sized from the cells it covers.

local ffi = require 'ffi'

local M = {}

-- C declarations share one namespace per Lua state, and a second declaration
-- of a name is silently ignored, so a plain `ioctl` declared elsewhere with
-- other types would decide how this one is called. A private name bound to
-- the same symbol cannot collide.
ffi.cdef [[
  struct img_winsize { unsigned short ws_row, ws_col, ws_xpixel, ws_ypixel; };
  int img_ioctl(int fd, unsigned long request, ...) __asm__("ioctl");
]]

-- The request number differs per platform; BSD-derived systems share macOS's.
local TIOCGWINSZ = ffi.os == 'Linux' and 0x5413 or 0x40087468

--- `struct img_winsize`, as the type checker should see it.
--- @class img.tty.Winsize
--- @field ws_row integer
--- @field ws_col integer
--- @field ws_xpixel integer
--- @field ws_ypixel integer

--- The terminal window's size, in cells and in pixels.
--- @class img.tty.Window
--- @field rows integer
--- @field cols integer
--- @field width integer Pixels.
--- @field height integer Pixels.

--- Ask the kernel for the terminal window's size.
---
--- The terminal answers CSI 16 t with its cell size, but Neovim's UI keeps
--- such replies to itself, so `TermResponse` never sees them. The window size
--- the kernel holds for the terminal carries the same pixels, and the server's
--- stdout is that terminal on every supported version.
---
--- This is the one system call the module makes, so the specs replace it.
--- @return img.tty.Window? window Nil when stdout is not a terminal.
function M._window()
  -- Windows has no such call; its consoles do not show kitty graphics anyway.
  if ffi.os == 'Windows' then return nil end
  local ws = ffi.new('struct img_winsize', 0) --[[@as img.tty.Winsize]]
  if ffi.C.img_ioctl(1, TIOCGWINSZ, ws) ~= 0 then return nil end
  return { rows = ws.ws_row, cols = ws.ws_col, width = ws.ws_xpixel, height = ws.ws_ypixel }
end

-- The most common cell size, for a terminal that keeps its pixels to itself.
local FALLBACK_W, FALLBACK_H = 8, 16

--- The size of one cell, in pixels.
--- @return integer w
--- @return integer h
function M.cell_size()
  local window = M._window()
  if not window then return FALLBACK_W, FALLBACK_H end
  -- Some terminals leave the pixel fields at zero.
  if window.width == 0 or window.height == 0 then return FALLBACK_W, FALLBACK_H end
  return math.floor(window.width / window.cols), math.floor(window.height / window.rows)
end

return M
