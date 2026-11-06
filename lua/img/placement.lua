--- Project an image's anchor into concrete screen placements.
---
--- A placement is a function from an image to a table of screen cells, keyed by
--- a stable slot id. The image owns the placement map and the drawing loop; these
--- functions only answer where the image should appear right now, which keeps the
--- flicker-free replacement and stale-placement cleanup in one place.

local M = {}

--- One concrete placement on the terminal grid.
--- @class img.Slot
--- @field row integer 1-based screen row.
--- @field col integer 1-based screen column.
--- @field width integer Width in screen cells.
--- @field height integer Height in screen cells.

--- @alias img.Placement fun(image: img.Image): table<string|integer, img.Slot>

--- Whether `winid` belongs to the current tabpage's grid.
--- @param winid integer
--- @return boolean
local function on_grid(winid)
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if win == winid then return true end
  end
  return false
end

--- Whether the image fits entirely inside a region when clipping is requested.
---
--- `row` and `col` are offsets from the region's top-left corner. Without a
--- source-rectangle API on vim.ui.img, clipping can only accept or reject the
--- whole image; a partial crop would require the backend to resample.
--- @param image img.Image
--- @param row integer
--- @param col integer
--- @param width integer
--- @param height integer
--- @param region_width integer
--- @param region_height integer
--- @return boolean
local function fits(image, row, col, width, height, region_width, region_height)
  if image.clip ~= 'fit' then return true end
  return row >= 0 and col >= 0 and row + height <= region_height and col + width <= region_width
end

--- The size of the editor grid, preferring the attached UI's dimensions.
--- @return integer width
--- @return integer height
local function editor_grid()
  local ui = vim.api.nvim_list_uis()[1]
  if ui then return ui.width, ui.height end
  return vim.o.columns, vim.o.lines
end

--- Paint at a buffer cell in every window on the current tabpage showing it.
--- @param image img.Image
--- @return table<integer, img.Slot>
local function buffer(image)
  --- @type table<integer, img.Slot>
  local slots = {}
  local bufnr, row, col = image.bufnr, image.row, image.col
  local width, height = image.width, image.height
  if not bufnr or not row or not col or not width or not height then return slots end
  if not vim.api.nvim_buf_is_valid(bufnr) then return slots end

  for _, winid in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_get_buf(winid) == bufnr then
      -- WinScrolled fires before update_screen() recomputes w_botline, and
      -- screenpos() judges visibility against w_botline. An anchor that just
      -- scrolled into view from below would read as invisible (row 0), so the
      -- image would be deleted but never redrawn. line('w$') runs
      -- validate_botline_win(), which recomputes it without moving the view.
      vim.fn.line('w$', winid)

      local pos = vim.fn.screenpos(winid, row + 1, col + 1)
      local visible = pos.row > 0
      if visible and image.clip == 'fit' then
        local info = vim.fn.getwininfo(winid)[1]
        if not info then
          visible = false
        else
          local origin = vim.fn.screenpos(winid, info.topline, info.leftcol + 1)
          local region_width, region_height = info.width - info.textoff, info.height
          visible = origin.row > 0
            and fits(
              image,
              pos.row - origin.row,
              pos.col - origin.col,
              width,
              height,
              region_width,
              region_height
            )
        end
      end
      if visible then
        slots[winid] = {
          row = pos.row,
          col = pos.col,
          width = width,
          height = height,
        }
      end
    end
  end
  return slots
end

--- Paint at a fixed offset inside one window's text area.
---
--- Scrolling does not move the image: a window placement is for HUDs and other
--- overlays that belong to the window rectangle, not to its buffer text.
--- @param image img.Image
--- @return table<integer, img.Slot>
local function window(image)
  --- @type table<integer, img.Slot>
  local slots = {}
  local winid = image.win
  local row, col = image.row, image.col
  local width, height = image.width, image.height
  if not winid or not row or not col or not width or not height then return slots end
  if not vim.api.nvim_win_is_valid(winid) or not on_grid(winid) then return slots end

  local info = vim.fn.getwininfo(winid)[1]
  if not info then return slots end

  -- The first visible text cell is the origin. screenpos() already accounts for
  -- borders, winbars, number/sign columns, folds, and the current scroll, which
  -- manual winrow/wincol arithmetic cannot do for a bordered float.
  local pos = vim.fn.screenpos(winid, info.topline, info.leftcol + 1)
  if pos.row == 0 then return slots end

  local region_width, region_height = info.width - info.textoff, info.height
  if not fits(image, row, col, width, height, region_width, region_height) then return slots end

  slots[winid] = {
    row = pos.row + row,
    col = pos.col + col,
    width = width,
    height = height,
  }
  return slots
end

--- Paint at an offset from the editor grid's top-left corner.
--- @param image img.Image
--- @return table<string, img.Slot>
local function editor(image)
  --- @type table<string, img.Slot>
  local slots = {}
  local row, col = image.row, image.col
  local width, height = image.width, image.height
  if not row or not col or not width or not height then return slots end

  local region_width, region_height = editor_grid()
  if not fits(image, row, col, width, height, region_width, region_height) then return slots end

  slots.editor = {
    row = row + 1,
    col = col + 1,
    width = width,
    height = height,
  }
  return slots
end

M.buffer = buffer
M.window = window
M.editor = editor

return M
