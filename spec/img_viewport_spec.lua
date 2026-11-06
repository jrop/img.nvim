--- @diagnostic disable: assign-type-mismatch
--- @diagnostic disable: duplicate-set-field
--- @diagnostic disable: global-in-non-module
--- @diagnostic disable: missing-fields
--- @diagnostic disable: need-check-nil
--- @diagnostic disable: undefined-field

--- Viewport integration tests for img.nvim.
---
--- Runs in a child `nvim --headless --embed` because `WinScrolled` (the
--- scroll-tracking correctness condition) fires there but never in the host
--- busted runner. The child also gives real window geometry for `screenpos`.
---
--- Two child-scheduling details shape these tests: `screenpos` is only valid on
--- an RPC round-trip after the buffer is created, and `WinScrolled` callbacks
--- run on the round-trip after the one that scrolls. Each assertion therefore
--- reads state in a chunk distinct from the one that caused the move. Each
--- `exec_func` closure is `string.dump`'d with no upvalues, so shared state
--- lives in child globals.
local Nvim = require 'img._test.nvim'

describe('img viewport projection', function()
  -- vim.ui.img is a 0.13 API; there is nothing to exercise below it.
  if vim.fn.has 'nvim-0.13' == 0 then return end

  --- @type img._test.Nvim
  local nv

  before_each(function() nv = Nvim.start { rows = 20, columns = 60 } end)
  after_each(function()
    if nv then nv:stop() end
    nv = nil
  end)

  --- Install the recording vim.ui.img stub in the child.
  local function install_stub()
    nv:exec_func(function()
      _G.calls = {}
      _G.next_id = 0
      vim.ui.img = {
        set = function(data_or_id, opts)
          if type(data_or_id) == 'string' then
            _G.next_id = _G.next_id + 1
            table.insert(_G.calls, { kind = 'set', id = _G.next_id, opts = opts })
            return _G.next_id
          end
          table.insert(_G.calls, { kind = 'update', id = data_or_id, opts = opts })
          return data_or_id
        end,
        get = function() end,
        del = function(id) table.insert(_G.calls, { kind = 'del', id = id }) end,
      }
    end)
  end

  --- The last stub call, or nil when none happened.
  local function last_call()
    return nv:exec_func(function()
      local last = _G.calls[#_G.calls]
      if not last then return nil end
      return { kind = last.kind, id = last.id, opts = last.opts, calls = #_G.calls }
    end)
  end

  --- Every stub call so far, as plain data for host-side scanning.
  local function calls()
    return nv:exec_func(function() return vim.deepcopy(_G.calls) end)
  end

  --- Create a 60-line scratch buffer in the child.
  local function make_buffer()
    nv:exec_func(function()
      local util = require 'img._test.util'
      local filler = {}
      for i = 1, 60 do
        filler[i] = 'filler ' .. i
      end
      _G.buf = util.scratch_buf { focus = true, lines = filler }
    end)
  end

  --- Create one image at a 0-based buffer cell.
  --- @param width integer
  --- @param height integer
  --- @param row integer
  --- @param col integer
  local function create_image(width, height, row, col)
    nv:exec_func(function(...)
      local w, h, r, c = ...
      local Img = require 'img'
      _G.image = Img.new { bufnr = _G.buf }
      _G.image:update {
        src = '\137PNG\r\n\26\nPNG',
        row = r,
        col = c,
        width = w,
        height = h,
      }
    end, nil, width, height, row, col)
  end

  --- Create three images spread down the buffer.
  local function create_three_images()
    nv:exec_func(function()
      local Img = require 'img'
      local PNG = '\137PNG\r\n\26\n'
      _G.images = {
        Img.new { bufnr = _G.buf },
        Img.new { bufnr = _G.buf },
        Img.new { bufnr = _G.buf },
      }
      _G.images[1]:update { src = PNG .. 'A', row = 0, col = 0, width = 11, height = 2 }
      _G.images[2]:update { src = PNG .. 'B', row = 29, col = 0, width = 12, height = 2 }
      _G.images[3]:update { src = PNG .. 'C', row = 57, col = 0, width = 13, height = 2 }
    end)
  end

  --- Force a projection for all three images.
  local function project_all()
    nv:exec_func(function()
      for _, image in ipairs(_G.images) do
        image:update {}
      end
    end)
    nv:drain()
  end

  --- Scroll the current window so `line` is at the top, then flush events.
  --- @param line integer  1-based line number
  local function scroll_to(line)
    nv:exec_func(function(...)
      local l = ...
      vim.api.nvim_win_set_cursor(0, { l, 0 })
      vim.cmd 'normal! zt'
    end, nil, line)
    nv:drain()
  end

  it('places the image when its anchor is on screen', function()
    install_stub()
    make_buffer()
    create_image(3, 2, 0, 0)

    local placed = last_call()
    assert.is_not_nil(placed, 'expected a placement call')
    assert.are.same('set', placed.kind)
    assert.are.same(1, placed.opts.row)
    assert.are.same(1, placed.opts.col)
    assert.are.same(3, placed.opts.width)
    assert.are.same(2, placed.opts.height)
  end)

  it('deletes the placement when the anchor scrolls off-screen, and restores it', function()
    install_stub()
    make_buffer()
    create_image(3, 2, 0, 0)
    assert.are.same('set', last_call().kind)

    -- Scroll the anchor off the top: the placement must be deleted, because
    -- the terminal would otherwise keep painting it at a stale screen row.
    scroll_to(60)
    local scrolled = last_call()
    assert.are.same('del', scrolled.kind)
    assert.are.same(1, scrolled.id)

    -- Scroll back: the placement is recreated, not merely repositioned.
    scroll_to(1)
    local restored = last_call()
    assert.are.same('set', restored.kind)
    assert.are.same(1, restored.opts.row)
  end)

  it('follows a real scroll to the bottom: deletes scrolled-out, places scrolled-in', function()
    install_stub()
    make_buffer()
    create_three_images()
    project_all()

    -- Settle at the top: the first image is placed, the bottom one is not
    -- (its anchor never was on screen, so it must have no placement).
    local settled = calls()
    local first_id, first_row
    for _, call in ipairs(settled) do
      if call.opts and call.opts.width == 11 and call.kind == 'set' then
        first_id, first_row = call.id, call.opts.row
      end
    end
    assert.is_not_nil(first_id, 'expected the top image to be placed after settling')
    local top_row = nv:exec_func(
      function() return vim.fn.screenpos(vim.api.nvim_get_current_win(), 1, 1).row end
    )
    assert.are.same(top_row, first_row)

    local width_of, bottom_ever_placed = {}, false
    for _, call in ipairs(settled) do
      if call.kind == 'set' then width_of[call.id] = call.opts.width end
      if call.id and width_of[call.id] == 13 then bottom_ever_placed = true end
    end
    assert.is_false(
      bottom_ever_placed,
      'the bottom image must not be placed while its anchor is off screen'
    )

    -- Press G with real input: the viewport jumps to the bottom. The image
    -- that scrolled out must be deleted and the one that scrolled in must be
    -- placed at the row its anchor projects to.
    nv:exec_func(function() _G.calls = {} end)
    nv:input 'G'
    nv:drain()

    local bottom_row = nv:exec_func(
      function() return vim.fn.screenpos(vim.api.nvim_get_current_win(), 58, 1).row end
    )
    assert.is_true(bottom_row > 0, 'the bottom anchor should be on screen after G')

    local moved = calls()
    local deleted_first, placed_last
    for _, call in ipairs(moved) do
      if call.kind == 'del' and call.id == first_id then deleted_first = true end
      if call.kind == 'set' and call.opts.width == 13 then placed_last = call end
    end
    assert.is_truthy(deleted_first, 'expected the scrolled-out image to be deleted')
    assert.is_not_nil(placed_last, 'expected the scrolled-in image to be placed')
    assert.are.same(bottom_row, placed_last.opts.row)
  end)

  it('deletes placements hidden by a new tab, and restores them on return', function()
    install_stub()
    make_buffer()
    create_image(3, 2, 0, 0)
    local placed = last_call()
    assert.are.same('set', placed.kind)

    -- Opening a new tab replaces the whole grid: the old window keeps showing
    -- the buffer, but nothing it anchors is painted any more, so its placement
    -- must be deleted.
    nv:exec_func(function() _G.calls = {} end)
    nv:exec_func(function() vim.cmd 'tabnew' end)
    nv:drain()
    local hidden = calls()
    local deleted, phantom = {}, false
    for _, call in ipairs(hidden) do
      if call.kind == 'del' then deleted[call.id] = true end
      if call.kind == 'set' then phantom = true end
    end
    assert.is_truthy(deleted[placed.id], 'expected the hidden tab placement to be deleted')
    assert.is_false(phantom, 'no placement may be created while the window is hidden')

    -- Returning to the tab puts the window back on the grid; the placement is
    -- recreated, not merely repositioned.
    nv:exec_func(function() _G.calls = {} end)
    nv:exec_func(function() vim.cmd 'tabprevious' end)
    nv:drain()
    local back_row = nv:exec_func(
      function() return vim.fn.screenpos(vim.api.nvim_get_current_win(), 1, 1).row end
    )
    local restored = calls()
    local placed_again
    for _, call in ipairs(restored) do
      if call.kind == 'set' and call.opts.width == 3 then placed_again = call end
    end
    assert.is_not_nil(placed_again, 'expected the placement to be recreated on return')
    assert.are.same(back_row, placed_again.opts.row)
  end)

  it('deletes the placement when the buffer is wiped', function()
    install_stub()
    make_buffer()
    create_image(3, 2, 0, 0)
    assert.are.same('set', last_call().kind)

    -- Wiping the buffer must tear the placement down even though no explicit
    -- delete was requested.
    nv:exec_func(function() vim.api.nvim_buf_delete(_G.buf, { force = true }) end)
    local wiped = last_call()
    assert.are.same('del', wiped.kind)
    assert.are.same(1, wiped.id)
  end)

  it('keeps a window placement fixed through a real scroll', function()
    install_stub()
    make_buffer()
    nv:exec_func(function()
      local Img = require 'img'
      _G.win = vim.api.nvim_get_current_win()
      _G.image = Img.window { win = _G.win }
      _G.image:update {
        src = '\137PNG\r\n\26\nPNG',
        row = 1,
        col = 2,
        width = 3,
        height = 2,
      }
    end)

    local placed = last_call()
    assert.are.same('set', placed.kind)
    local origin = nv:exec_func(function() return vim.fn.screenpos(_G.win, 1, 1) end)
    assert.are.same(origin.row + 1, placed.opts.row)
    assert.are.same(origin.col + 2, placed.opts.col)

    -- Scrolling changes the window's text, not the window rectangle, so the
    -- placement must be updated in place rather than following the buffer.
    nv:exec_func(function()
      vim.api.nvim_win_set_cursor(_G.win, { 40, 0 })
      vim.cmd 'normal! zt'
    end)
    nv:drain()

    local moved = last_call()
    assert.are.same('update', moved.kind)
    assert.are.same(placed.opts.row, moved.opts.row)
    assert.are.same(placed.opts.col, moved.opts.col)
  end)

  it('finds the text origin of a bordered float with a winbar', function()
    install_stub()
    make_buffer()
    nv:exec_func(function()
      _G.float = vim.api.nvim_open_win(_G.buf, false, {
        relative = 'editor',
        row = 5,
        col = 10,
        width = 20,
        height = 5,
        style = 'minimal',
        border = 'single',
      })
      vim.wo[_G.float].winbar = 'bar'

      _G.image = require('img').window { win = _G.float }
      _G.image:update {
        src = '\137PNG\r\n\26\nPNG',
        row = 0,
        col = 0,
        width = 2,
        height = 1,
      }
    end)

    local placed = last_call()
    assert.are.same('set', placed.kind)
    local origin = nv:exec_func(function() return vim.fn.screenpos(_G.float, 1, 1) end)
    assert.are.same(origin.row, placed.opts.row)
    assert.are.same(origin.col, placed.opts.col)
  end)

  it('keeps an editor placement across a tab switch', function()
    install_stub()
    make_buffer()
    nv:exec_func(function()
      _G.image = require('img').editor {}
      _G.image:update {
        src = '\137PNG\r\n\26\nPNG',
        row = 2,
        col = 3,
        width = 3,
        height = 2,
      }
    end)

    local placed = last_call()
    assert.are.same('set', placed.kind)
    assert.are.same(3, placed.opts.row)
    assert.are.same(4, placed.opts.col)

    -- An editor anchor belongs to the screen grid, so the new tab must
    -- reposition it rather than deleting it.
    nv:exec_func(function() vim.cmd 'tabnew' end)
    nv:drain()
    local on_new_tab = last_call()
    assert.are.same('update', on_new_tab.kind)
    assert.are.same(3, on_new_tab.opts.row)

    nv:exec_func(function() vim.cmd 'tabprevious' end)
    nv:drain()
    local back = last_call()
    assert.are.same('update', back.kind)
    assert.are.same(3, back.opts.row)
  end)
end)
