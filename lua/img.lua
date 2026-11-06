--- Translate a placement anchor into vim.ui.img placements.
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

local Placements = require 'img.placement'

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

--- @class img.NewOpts
--- @field placement? img.Placement Placement strategy; defaults to buffer.
--- @field bufnr? integer Buffer to anchor in, or the image's lifetime owner.
--- @field win? integer Window to anchor in; required for a window placement.

--- Geometry and source fields for an update. Omitted fields keep their current
--- values. `src` is raw image bytes or a readable file path.
---
--- `row` and `col` are 0-based positions in the placement's space: a buffer
--- cell, an offset from a window's text area, or an offset from the editor grid.
--- `width` and `height` are always screen cells.
--- @class img.UpdateOpts
--- @field src? string
--- @field row? integer 0-based row in the placement's space.
--- @field col? integer 0-based column in the placement's space.
--- @field width? integer Box width, in screen cells.
--- @field height? integer Box height, in screen cells.
--- @field zindex? integer Stacking order passed to vim.ui.img.
--- @field clip? 'fit'|false Only paint when the whole image fits the region.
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
--- @field private clip? 'fit'|false
--- @field private source? string The last `src` argument.
--- @field private data? string Resolved image bytes.
--- @field private err? string Why the source did not resolve.
--- @field private drawn? string Bytes the current placements paint.
--- @field private placements table<string|integer, integer> Slot id -> placement id.
--- @field private alive boolean
--- @field private pending boolean
--- @field private viewport_autocmd_id? integer
--- @field private buffer_autocmd_id? integer
--- @field private window_autocmd_id? integer
local Image = {}
Image.__index = Image

--- Whether an image backend exists and the terminal supports image display.
--- The probe blocks, so callers should do this once per mount, not per render.
--- @return boolean
function M.available()
  local ui = vim.ui.img
  if not ui or type(ui.set) ~= 'function' then return false end
  if type(ui._supported) == 'function' then
    local ok, supported = pcall(ui._supported)
    return ok and supported == true
  end
  return true
end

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

--- Merge the provided fields, resolve `src` if it changed, and redraw.
--- @param opts? img.UpdateOpts
--- @return string? bytes
--- @return string? err
function Image:update(opts)
  if not self.alive then return self.data, self.err end
  opts = opts or {}

  -- A partial update leaves an omitted source alone. Removing the image is
  -- `delete()`, not an update with an empty source.
  if opts.src ~= nil and opts.src ~= self.source then self:_select_src(opts.src) end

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
  if opts.clip ~= nil then self.clip = opts.clip end

  self:_project()
  return self.data, self.err
end

--- Remove every placement and tracking autocmd. Idempotent.
function Image:delete()
  if not self.alive then return end
  self.alive = false
  self:_remove_all()
  self:_detach()
end

--- Whether a source string is raw image bytes rather than a path. A real PNG
--- always begins with the PNG signature, which cannot begin a filesystem path;
--- NUL, CR, or LF bytes are likewise impossible in the paths this API accepts.
--- @param src string
--- @return boolean
local function looks_like_bytes(src)
  if src:sub(1, 4) == '\137PNG' then return true end
  return src:find('\0', 1, true) ~= nil
    or src:find('\r', 1, true) ~= nil
    or src:find('\n', 1, true) ~= nil
end

--- Resolve a source string into bytes. Raw image bytes pass through; anything
--- else is a path and must be readable.
--- @param src string
function Image:_select_src(src)
  local data, err
  if looks_like_bytes(src) then
    data = src
  else
    local ok, readable = pcall(vim.fn.filereadable, src)
    if ok and readable == 1 then
      local read_ok, blob = pcall(vim.fn.readblob, src)
      if read_ok then
        data = blob
      else
        err = 'img: could not read ' .. tostring(src)
      end
    else
      err = 'img: could not read ' .. tostring(src)
    end
  end

  self.source, self.data, self.err = src, data, err
end

--- Project the current box and bytes onto every slot the placement resolves.
--- Runs after a render and from viewport events.
function Image:_project()
  if not self.alive then return end

  local ui = vim.ui.img
  if not ui or type(ui.set) ~= 'function' then return end

  -- Nothing to paint, or no complete box yet: remove whatever is on screen.
  if
    not self.data
    or self.row == nil
    or self.col == nil
    or self.width == nil
    or self.height == nil
  then
    self:_remove_all()
    return
  end

  local slots = self.placement(self)
  local seen = {}

  for key, slot in pairs(slots) do
    seen[key] = true
    local existing = self.placements[key]

    local opts = {
      row = slot.row,
      col = slot.col,
      width = slot.width,
      height = slot.height,
      zindex = self.zindex,
    }

    if existing then
      if self.data ~= self.drawn then
        -- New pixels for an image already on screen: transmit a fresh placement
        -- before dropping the old one. Deleting first would let the terminal
        -- paint a frame with nothing there, which reads as a flicker on every
        -- animated frame.
        self.placements[key] = ui.set(self.data, opts)
        ui.del(existing)
      else
        ui.set(existing, opts)
        self.placements[key] = existing
      end
    else
      self.placements[key] = ui.set(self.data, opts)
    end
  end

  -- Slots that closed, stopped showing the buffer, or moved off-grid.
  for key, id in pairs(self.placements) do
    if not seen[key] then
      ui.del(id)
      self.placements[key] = nil
    end
  end

  -- Every slot still on screen paints the current bytes now, so a later
  -- projection can reuse its placement in place until the bytes change.
  self.drawn = self.data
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
--- Delete every placement the object currently owns.
function Image:_remove_all()
  local ui = vim.ui.img
  if ui then
    for key, id in pairs(self.placements) do
      ui.del(id)
      self.placements[key] = nil
    end
  else
    self.placements = {}
  end
  self.drawn = nil
end

--- @private
--- Register the viewport and lifetime autocmds.
function Image:_attach()
  -- Scroll, resize, and window/tab changes move or hide text on screen without
  -- a buffer change for the caller's render cycle to see, so the library
  -- re-projects them itself.
  self.viewport_autocmd_id = vim.api.nvim_create_autocmd(VIEWPORT_EVENTS, {
    callback = function() self:_schedule() end,
  })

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
--- Remove the viewport and lifetime autocmds.
function Image:_detach()
  if self.viewport_autocmd_id then
    pcall(vim.api.nvim_del_autocmd, self.viewport_autocmd_id)
    self.viewport_autocmd_id = nil
  end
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
