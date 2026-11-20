--- Project an image's anchor into concrete screen placements.
---
--- A placement is a function from a box to the slots it occupies on screen,
--- grouped by where they are: a window id, or `editor` for the grid. The image
--- owns the placement map and the drawing loop; these functions only answer where
--- the image should appear right now, which keeps the flicker-free replacement
--- and stale-placement cleanup in one place.
---
--- Each resolver finds the image's full box and the region it may paint in, such
--- as a window's text area. The slot is their overlap: a box that runs past the
--- region shows only the part inside it, so an image scrolling out of a window
--- stays visible until its last row leaves, and never paints over a statusline.
--- With `under_floats`, the floats above the box are left out too, so one box
--- can occupy several slots in one window.

local M = {}

--- One concrete placement on the terminal grid, and the part of the source it
--- shows.
--- @class img.Slot
--- @field row integer 1-based screen row.
--- @field col integer 1-based screen column.
--- @field width integer Width in screen cells.
--- @field height integer Height in screen cells.
--- @field x integer Left edge of the source rectangle shown, in source pixels.
--- @field y integer Top edge of the source rectangle shown, in source pixels.
--- @field w integer Width of the source rectangle shown, in source pixels.
--- @field h integer Height of the source rectangle shown, in source pixels.

--- A rectangle of screen cells.
--- @class img.Rect
--- @field row integer 1-based screen row.
--- @field col integer 1-based screen column.
--- @field width integer
--- @field height integer

--- What a placement places: an image's box, as of one projection.
--- @class img.Box
--- @field bufnr? integer The buffer a buffer placement anchors in.
--- @field win? integer The window a window placement anchors in.
--- @field row integer 0-based row in the placement's space.
--- @field col integer 0-based column in the placement's space.
--- @field width integer Screen cells.
--- @field height integer Screen cells.
--- @field source img.Source The pixels the box shows, which a slot crops.
--- @field under_floats? boolean Leave out the cells floats above the box cover.

--- @alias img.Placement fun(box: img.Box): table<string|integer, img.Slot[]>

--- @param v number
--- @return integer
local function round(v) return math.floor(v + 0.5) end

--- The cells two rectangles share, or nil when they share none.
--- @param a img.Rect
--- @param b img.Rect
--- @return img.Rect?
local function intersect(a, b)
  local top = math.max(a.row, b.row)
  local bottom = math.min(a.row + a.height, b.row + b.height)
  local left = math.max(a.col, b.col)
  local right = math.min(a.col + a.width, b.col + b.width)
  if bottom <= top or right <= left then return nil end
  return { row = top, col = left, width = right - left, height = bottom - top }
end

--- `rect` without the cells of `hole`, as up to four rectangles: the full-width
--- rows above and below the hole, then the parts left and right of it.
--- @param rect img.Rect
--- @param hole img.Rect
--- @return img.Rect[]
local function subtract(rect, hole)
  local shared = intersect(rect, hole)
  if not shared then return { rect } end
  local pieces = {}
  local rect_bottom, rect_right = rect.row + rect.height, rect.col + rect.width
  local shared_bottom, shared_right = shared.row + shared.height, shared.col + shared.width
  if rect.row < shared.row then
    table.insert(
      pieces,
      { row = rect.row, col = rect.col, width = rect.width, height = shared.row - rect.row }
    )
  end
  if shared_bottom < rect_bottom then
    table.insert(pieces, {
      row = shared_bottom,
      col = rect.col,
      width = rect.width,
      height = rect_bottom - shared_bottom,
    })
  end
  if rect.col < shared.col then
    table.insert(
      pieces,
      { row = shared.row, col = rect.col, width = shared.col - rect.col, height = shared.height }
    )
  end
  if shared_right < rect_right then
    table.insert(pieces, {
      row = shared.row,
      col = shared_right,
      width = rect_right - shared_right,
      height = shared.height,
    })
  end
  return pieces
end

--- The screen cells that floats stacked above `zindex` cover, borders and
--- winbars included. A window that is not a float stacks at 0.
--- @param zindex integer
--- @return img.Rect[]
local function floats_above(zindex)
  local covers = {}
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local config = vim.api.nvim_win_get_config(win)
    if config.relative ~= '' and not config.hide and (config.zindex or 0) > zindex then
      local info = assert(vim.fn.getwininfo(win)[1])
      -- getwininfo() places the window at its outer corner but sizes only its
      -- text, so add the border's sides back. The border lists 8 characters
      -- clockwise from the top-left corner, so 2, 4, 6, and 8 are the top,
      -- right, bottom, and left sides; a side is drawn unless it is empty.
      local border = config.border or {}
      local function side(i)
        local char = border[i]
        if type(char) == 'table' then char = char[1] end
        return (char and char ~= '') and 1 or 0
      end
      table.insert(covers, {
        row = info.winrow,
        col = info.wincol,
        width = side(8) + info.width + side(4),
        height = side(2) + info.winbar + info.height + side(6),
      })
    end
  end
  return covers
end

--- The parts of `rect` inside `region` and, when the box asks, outside the
--- floats stacked above `zindex`, as slots.
---
--- The terminal crops in source pixels, so each visible cell edge maps to the
--- source pixel at the same fraction of the box. Rounding both edges, rather
--- than an edge and a width, keeps the rectangle inside the source's edges.
--- @param box img.Box
--- @param rect img.Rect Where the whole image would be on screen.
--- @param region img.Rect
--- @param zindex integer What the box stacks at: its window's zindex, or 0.
--- @return img.Slot[]
local function clip(box, rect, region, zindex)
  local visible = intersect(rect, region)
  if not visible then return {} end
  local pieces = { visible }
  for _, cover in ipairs(box.under_floats and floats_above(zindex) or {}) do
    local uncovered = {}
    for _, piece in ipairs(pieces) do
      vim.list_extend(uncovered, subtract(piece, cover))
    end
    pieces = uncovered
  end

  local px_per_col = box.source.width / rect.width
  local px_per_row = box.source.height / rect.height
  return vim.tbl_map(function(piece)
    local x0 = round((piece.col - rect.col) * px_per_col)
    local x1 = round((piece.col + piece.width - rect.col) * px_per_col)
    local y0 = round((piece.row - rect.row) * px_per_row)
    local y1 = round((piece.row + piece.height - rect.row) * px_per_row)
    return {
      row = piece.row,
      col = piece.col,
      width = piece.width,
      height = piece.height,
      x = x0,
      y = y0,
      w = x1 - x0,
      h = y1 - y0,
    }
  end, pieces)
end

--- A window's text area on screen, and its scroll, or nil when the window is not
--- on the grid.
---
--- The first visible text cell is the origin. screenpos() already accounts for
--- borders, winbars, number/sign columns, folds, and the current scroll, which
--- manual winrow/wincol arithmetic cannot do for a bordered float.
--- @param winid integer
--- @return img.Rect?
--- @return { topline: integer, leftcol: integer }?
local function text_area(winid)
  local info = vim.fn.getwininfo(winid)[1]
  if not info then return nil end
  -- getwininfo() only reports leftcol from 0.11 on.
  local view = vim.api.nvim_win_call(winid, vim.fn.winsaveview)
  local origin = vim.fn.screenpos(winid, view.topline, view.leftcol + 1)
  if origin.row == 0 then return nil end
  local area = {
    row = origin.row,
    col = origin.col,
    width = info.width - info.textoff,
    height = info.height,
  }
  return area, view
end

--- Screen rows from the window's first text row down to buffer line `row`
--- (0-based), negative when the line is above the window.
--- @param winid integer
--- @param topline integer 1-based.
--- @param row integer
--- @return integer
local function rows_below_top(winid, topline, row)
  local top = topline - 1
  if row == top then return 0 end
  if row < top then
    return -vim.api.nvim_win_text_height(winid, { start_row = row, end_row = top - 1 }).all
  end
  return vim.api.nvim_win_text_height(winid, { start_row = top, end_row = row - 1 }).all
end

--- @param winid integer
--- @return integer
local function zindex_of(winid) return vim.api.nvim_win_get_config(winid).zindex or 0 end

--- The pieces of a buffer box in one window showing its buffer.
--- @param box img.Box
--- @param bufnr integer
--- @param winid integer
--- @return img.Slot[]
local function buffer_slots(box, bufnr, winid)
  -- WinScrolled fires before update_screen() recomputes w_botline, and
  -- screenpos() judges visibility against w_botline. An anchor that just
  -- scrolled into view from below would read as invisible (row 0), so the
  -- image would be deleted but never redrawn. line('w$') runs
  -- validate_botline_win(), which recomputes it without moving the view.
  vim.fn.line('w$', winid)

  local region, view = text_area(winid)
  if not region or not view then return {} end

  local rect = { row = 0, col = 0, width = box.width, height = box.height }
  local pos = vim.fn.screenpos(winid, box.row + 1, box.col + 1)
  if pos.row > 0 then
    rect.row, rect.col = pos.row, pos.col
  else
    -- screenpos() only answers for a cell on screen. An anchor scrolled out of
    -- view may still have part of its image in view, so count the rows and
    -- columns between it and the window's first text cell instead.
    local line = vim.api.nvim_buf_get_lines(bufnr, box.row, box.row + 1, false)[1] or ''
    rect.row = region.row + rows_below_top(winid, view.topline, box.row)
    rect.col = region.col + vim.fn.strdisplaywidth(line:sub(1, box.col)) - view.leftcol
  end
  return clip(box, rect, region, zindex_of(winid))
end

--- Paint at a buffer cell in every window on the current tabpage showing it.
--- @param box img.Box
--- @return table<integer, img.Slot[]>
local function buffer(box)
  local slots = {} --- @type table<integer, img.Slot[]>
  local bufnr = box.bufnr
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then return slots end

  for _, winid in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_get_buf(winid) == bufnr then
      slots[winid] = buffer_slots(box, bufnr, winid)
    end
  end
  return slots
end

--- Whether `winid` belongs to the current tabpage's grid.
--- @param winid integer
--- @return boolean
local function on_grid(winid)
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if win == winid then return true end
  end
  return false
end

--- Paint at a fixed offset inside one window's text area.
---
--- Scrolling does not move the image: a window placement is for HUDs and other
--- overlays that belong to the window rectangle, not to its buffer text.
--- @param box img.Box
--- @return table<integer, img.Slot[]>
local function window(box)
  local winid = box.win
  if not winid or not vim.api.nvim_win_is_valid(winid) or not on_grid(winid) then return {} end

  local region = text_area(winid)
  if not region then return {} end

  local rect = {
    row = region.row + box.row,
    col = region.col + box.col,
    width = box.width,
    height = box.height,
  }
  return { [winid] = clip(box, rect, region, zindex_of(winid)) }
end

--- Paint at an offset from the editor grid's top-left corner.
--- @param box img.Box
--- @return table<string, img.Slot[]>
local function editor(box)
  local ui = vim.api.nvim_list_uis()[1]
  local grid = {
    row = 1,
    col = 1,
    width = ui and ui.width or vim.o.columns,
    height = ui and ui.height or vim.o.lines,
  }
  local rect = { row = box.row + 1, col = box.col + 1, width = box.width, height = box.height }
  -- An editor image belongs to no window, so every float stacks above it.
  return { editor = clip(box, rect, grid, 0) }
end

M.buffer = buffer
M.window = window
M.editor = editor

return M
