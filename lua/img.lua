--- Translate a placement anchor into kitty graphics placements.
---
--- The library supports three anchors: a buffer cell painted in every window
--- showing that buffer, a fixed offset inside one window's text area, and an
--- absolute offset on the editor grid. A placement is a plain function that
--- answers which screen cells the image occupies right now; this module owns the
--- placement-to-window map, the drawing loop, and the viewport autocmds.
---
--- The library owns the map because the terminal paints in absolute screen cells:
--- a window that scrolls the anchor out of view, closes, or moves to another
--- tabpage must have its placement deleted, and callers should not have to
--- reimplement that bookkeeping.
--- @class img
local M = {}

local Kitty = require 'img.kitty'
local Placements = require 'img.placement'
local Source = require 'img.source'
local Tty = require 'img.tty'

M.png = Source.png
M.rgba = Source.rgba
M.file = Source.file

local VIEWPORT_EVENTS = {
  'WinScrolled',
  'WinResized',
  'WinEnter',
  'WinLeave',
  'WinNew',
  'WinClosed',
  'BufWinEnter',
  'BufWinLeave',
  'TabNew',
  'TabClosed',
  'VimResized',
}

--- Every image not yet deleted, so a layout change can reach them all.
--- @type table<img.Image, true>
local live = {}

--- Where each window on the current tabpage starts its text, as one comparable
--- value: the window's position, plus the sign, number, and fold columns before
--- its text (`textoff`).
--- @return string
local function text_origins()
  local tab = vim.fn.tabpagenr()
  local parts = {}
  for _, info in ipairs(vim.fn.getwininfo()) do
    if info.tabnr == tab then
      table.insert(
        parts,
        ('%d:%d,%d+%d'):format(info.winid, info.winrow, info.wincol, info.textoff)
      )
    end
  end
  return table.concat(parts, ' ')
end

local function schedule_all()
  for image in pairs(live) do
    image:_schedule()
  end
end

-- Scroll, resize, and window/tab changes move or hide text on screen without a
-- buffer change for the caller's render cycle to see, so the library re-projects
-- them itself.
vim.api.nvim_create_autocmd(VIEWPORT_EVENTS, {
  group = vim.api.nvim_create_augroup('img.viewport', {}),
  callback = schedule_all,
})

-- Images must go with Neovim, but on exit the window and buffer events that
-- delete them do not fire for every window and buffer. Outside tmux, the
-- terminal drops them anyway with the alternate screen Neovim leaves. Inside
-- tmux, the outer terminal never sees that screen switch, so the images stay on
-- its normal screen until a delete removes them.
--
-- The deletes must reach tmux while passthrough is still on, i.e., this handler
-- must run before the one in `img.kitty` that restores `allow-passthrough`.
-- Neovim runs `VimLeavePre` handlers in definition order, and this one is
-- defined when `img` loads, before the first terminal write defines that one.
vim.api.nvim_create_autocmd('VimLeavePre', {
  group = vim.api.nvim_create_augroup('img.exit', {}),
  callback = function()
    for image in pairs(live) do
      image:delete()
    end
  end,
})

--- How many times the terminal may have cleared its screen. An upload made
--- before the latest clear may be gone from the terminal.
local clears = 0

-- After a terminal resize, Neovim's UI clears the whole screen, and some
-- terminals (Ghostty) delete the images on screen with it, pixels included. A
-- put of such an id then shows nothing, and `q=2` hides the error. So treat
-- every upload as gone and send the pixels again. The projection the resize
-- causes is scheduled, so it runs after this count goes up.
vim.api.nvim_create_autocmd('VimResized', {
  group = vim.api.nvim_create_augroup('img.resize', {}),
  callback = function() clears = clears + 1 end,
})

local last_origins = ''

-- Text can move on screen without its window resizing or scrolling, and then no
-- autocmd fires: `:wincmd H` moves a whole window, and a sign column that opens
-- pushes the text right, and neither fires any. The screen is redrawn, though,
-- so compare where each window's text starts after each redraw, and re-project
-- when any moved.
vim.api.nvim_set_decoration_provider(vim.api.nvim_create_namespace 'img.layout', {
  on_end = function()
    local origins = text_origins()
    if origins == last_origins then return end
    last_origins = origins
    schedule_all()
  end,
})

--- @class img.NewOpts
--- @field placement? img.Placement Placement strategy; defaults to buffer.
--- @field bufnr? integer Buffer to anchor in, or the image's lifetime owner.
--- @field win? integer Window to anchor in; required for a window placement.

--- Geometry and source fields for an update. Omitted fields keep their current
--- values.
---
--- `row` and `col` are 0-based positions in the placement's space: a buffer
--- cell, an offset from a window's text area, or an offset from the editor grid.
--- `width` and `height` are always screen cells.
--- @class img.UpdateOpts
--- @field src? img.Source From `img.png`, `img.rgba`, or `img.file`.
--- @field row? integer 0-based row in the placement's space.
--- @field col? integer 0-based column in the placement's space.
--- @field width? integer Box width, in screen cells.
--- @field height? integer Box height, in screen cells.
--- @field zindex? integer Stacking order among images.
--- @field under_floats? boolean Leave out the cells that floating windows above
--- the image's window cover, so the image never paints over them. Off unless set.
--- @field placement? img.Placement Replace the placement strategy.
--- @field bufnr? integer Replace the buffer anchor or lifetime owner.
--- @field win? integer Replace the window anchor.

--- @class img.Image
--- @field private placement img.Placement
--- @field private bufnr? integer
--- @field private win? integer
--- @field private row? integer
--- @field private col? integer
--- @field private width? integer
--- @field private height? integer
--- @field private zindex integer
--- @field private under_floats? boolean
--- @field private source? img.Source
--- @field private upload? { id: integer, source: img.Source, clears: integer } The terminal's copy of a source, and the screen clears it has seen.
--- @field private placements table<string, integer> Slot key -> placement id.
--- @field private next_placement integer
--- @field private alive boolean
--- @field private pending boolean
--- @field private buffer_autocmd_id? integer
--- @field private window_autocmd_id? integer
local Image = {}
Image.__index = Image

--- Whether the terminal shows kitty graphics. The probe blocks for up to a
--- second, so callers should do this once per mount, not per render.
--- @return boolean
function M.available() return Kitty.supported() end

--- The size of one terminal cell, in pixels. An image of `cols * w` by
--- `rows * h` pixels fills a box of `cols` by `rows` cells exactly, so the
--- terminal shows it without scaling.
--- @return integer w
--- @return integer h
function M.cell_size() return Tty.cell_size() end

--- @param bufnr? integer
--- @return integer
local function resolve_bufnr(bufnr)
  if bufnr == nil or bufnr == 0 then return vim.api.nvim_get_current_buf() end
  return bufnr
end

--- @param win? integer
--- @return integer
local function resolve_win(win)
  if win == nil or win == 0 then return vim.api.nvim_get_current_win() end
  return win
end

--- Create a placement object. Nothing is painted until both a source and a
--- complete box have been supplied to `update`.
--- @param opts? img.NewOpts
--- @return img.Image
function M.new(opts)
  opts = opts or {}
  local placement = opts.placement
  if placement == nil then
    placement = opts.win ~= nil and Placements.window or Placements.buffer
  end

  local bufnr = opts.bufnr
  local win = opts.win
  if placement == Placements.buffer then
    bufnr = resolve_bufnr(bufnr)
    win = nil
  elseif placement == Placements.window then
    win = resolve_win(win)
  else
    win = nil
  end

  local self = setmetatable({
    placement = placement,
    bufnr = bufnr,
    win = win,
    zindex = 0,
    placements = {},
    next_placement = 0,
    alive = true,
    pending = false,
  }, Image)

  self:_attach()
  return self
end

--- Create an image anchored to a buffer cell.
--- @param opts? img.NewOpts
--- @return img.Image
function M.buffer(opts)
  return M.new(vim.tbl_extend('force', opts or {}, { placement = Placements.buffer }))
end

--- Create an image anchored to a fixed offset inside one window.
--- @param opts? img.NewOpts
--- @return img.Image
function M.window(opts)
  return M.new(vim.tbl_extend('force', opts or {}, { placement = Placements.window }))
end

--- Create an image anchored to the editor grid.
--- @param opts? img.NewOpts
--- @return img.Image
function M.editor(opts)
  return M.new(vim.tbl_extend('force', opts or {}, { placement = Placements.editor }))
end

--- Merge the provided fields and redraw.
--- @param opts? img.UpdateOpts
function Image:update(opts)
  if not self.alive then return end
  opts = opts or {}

  -- A partial update leaves an omitted source alone. Removing the image is
  -- `delete()`, not an update with an empty source.
  if opts.src ~= nil then self.source = opts.src end

  local retarget = false
  if opts.placement ~= nil and opts.placement ~= self.placement then
    self.placement = opts.placement
    -- A reference belongs to the space that used it. Drop the old one unless the
    -- caller supplies a replacement in the same update.
    if self.placement ~= Placements.window then self.win = nil end
    if self.placement ~= Placements.buffer and opts.bufnr == nil then self.bufnr = nil end
    retarget = true
  end
  if opts.bufnr ~= nil then
    self.bufnr = resolve_bufnr(opts.bufnr)
    retarget = true
  end
  if opts.win ~= nil and self.placement == Placements.window then
    self.win = resolve_win(opts.win)
    retarget = true
  end

  if self.placement == Placements.buffer and self.bufnr == nil then
    self.bufnr = resolve_bufnr(nil)
    retarget = true
  end
  if self.placement == Placements.window and self.win == nil then
    self.win = resolve_win(nil)
    retarget = true
  end

  if retarget then
    self:_remove_all()
    self:_reattach()
  end

  if opts.row ~= nil then self.row = opts.row end
  if opts.col ~= nil then self.col = opts.col end
  if opts.width ~= nil then self.width = opts.width end
  if opts.height ~= nil then self.height = opts.height end
  if opts.zindex ~= nil then self.zindex = opts.zindex end
  if opts.under_floats ~= nil then self.under_floats = opts.under_floats end

  self:_project()
end

--- Remove every placement and tracking autocmd. Idempotent.
function Image:delete()
  if not self.alive then return end
  self.alive = false
  self:_remove_all()
  self:_detach()
end

--- Project the current box and source onto every slot the placement resolves.
--- Runs after a render and from viewport events.
function Image:_project()
  if not self.alive then return end

  -- Nothing to paint, or no complete box yet: remove whatever is on screen.
  if
    not self.source
    or self.row == nil
    or self.col == nil
    or self.width == nil
    or self.height == nil
  then
    self:_remove_all()
    return
  end

  --- @type img.Box
  local box = {
    bufnr = self.bufnr,
    win = self.win,
    row = self.row,
    col = self.col,
    width = self.width,
    height = self.height,
    source = self.source,
    under_floats = self.under_floats,
  }
  -- Key each slot by where it is and its place there, so a slot that stays
  -- keeps its placement from one projection to the next.
  local slots = {} --- @type table<string, img.Slot>
  for where, pieces in pairs(self.placement(box)) do
    for i, piece in ipairs(pieces) do
      slots[where .. ':' .. i] = piece
    end
  end
  local upload = self.upload
  local current = upload
      and upload.clears == clears
      and Source.same(upload.source, self.source)
      and upload
    or nil
  if next(slots) == nil then
    -- Keep pixels that are still current, so scrolling back needs only a put.
    if current then
      self:_remove_placements(current.id)
    else
      self:_remove_all()
    end
    return
  end

  -- New pixels go up under a new id, and the old image is deleted only after
  -- every slot shows the new one. Deleting first would let the terminal paint a
  -- frame with nothing there, which reads as a flicker on every animated frame.
  local replaced --- @type integer?
  if not current then
    replaced = upload and upload.id
    current = { id = Kitty.new_id(), source = self.source, clears = clears }
    self.upload = current
    Kitty.transmit(current.id, current.source)
    -- The old placements belong to the replaced image and go with it below.
    self.placements = {}
  end

  for key, slot in pairs(slots) do
    if not self.placements[key] then
      self.next_placement = self.next_placement + 1
      self.placements[key] = self.next_placement
    end
    Kitty.put(current.id, self.placements[key], slot, self.zindex)
  end

  -- Slots that closed, stopped showing the buffer, or moved off-grid.
  for key, placement in pairs(self.placements) do
    if not slots[key] then
      Kitty.delete_placement(current.id, placement)
      self.placements[key] = nil
    end
  end
  if replaced then Kitty.delete(replaced) end
end

--- @private
--- Coalesce a burst of viewport events into one projection. One gesture can
--- fire several events with intermediate states in between, so only the state
--- after the last event is worth projecting.
function Image:_schedule()
  if self.pending or not self.alive then return end
  self.pending = true
  vim.schedule(function()
    self.pending = false
    if self.alive then self:_project() end
  end)
end

--- @private
--- Remove every placement and keep the uploaded image for later puts.
--- @param id integer The uploaded image.
function Image:_remove_placements(id)
  for key, placement in pairs(self.placements) do
    Kitty.delete_placement(id, placement)
    self.placements[key] = nil
  end
end

--- @private
--- Remove every placement and the uploaded image.
function Image:_remove_all()
  if self.upload then Kitty.delete(self.upload.id) end
  self.upload = nil
  self.placements = {}
end

--- @private
--- Track the image for viewport changes, and register its lifetime autocmds.
function Image:_attach()
  live[self] = true

  -- A placement cannot outlive the buffer that owns it, and a standalone caller
  -- may never call delete(). Tear it down when the buffer goes away.
  if self.bufnr and vim.api.nvim_buf_is_valid(self.bufnr) then
    self.buffer_autocmd_id = vim.api.nvim_create_autocmd(
      { 'BufDelete', 'BufUnload', 'BufWipeout' },
      { buffer = self.bufnr, callback = function() self:delete() end }
    )
  end

  -- A window placement is bound to one window; closing that window has the same
  -- terminal effect as wiping a buffer.
  if self.win and vim.api.nvim_win_is_valid(self.win) then
    self.window_autocmd_id = vim.api.nvim_create_autocmd('WinClosed', {
      pattern = tostring(self.win),
      callback = function() self:delete() end,
    })
  end
end

--- @private
--- Stop tracking the image, and remove its lifetime autocmds.
function Image:_detach()
  live[self] = nil
  if self.buffer_autocmd_id then
    pcall(vim.api.nvim_del_autocmd, self.buffer_autocmd_id)
    self.buffer_autocmd_id = nil
  end
  if self.window_autocmd_id then
    pcall(vim.api.nvim_del_autocmd, self.window_autocmd_id)
    self.window_autocmd_id = nil
  end
end

--- @private
function Image:_reattach()
  self:_detach()
  if self.alive then self:_attach() end
end

return M
