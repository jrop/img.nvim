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
--- test runner. The child also gives real window geometry for `screenpos`.
---
--- Two child-scheduling details shape these tests: `screenpos` is only valid on
--- an RPC round-trip after the buffer is created, and `WinScrolled` callbacks
--- run on the round-trip after the one that scrolls. Each assertion therefore
--- reads state in a chunk distinct from the one that caused the move. Each
--- `run` closure is `string.dump`'d with no upvalues, so shared state
--- lives in child globals.
local Test = require 'img.vendor.test'
local describe, it = Test.describe, Test.it
local before_each, after_each = Test.before_each, Test.after_each
local Nvim, assert = Test.Nvim, Test.assert

describe('img viewport projection', function()
  --- @type test.Nvim
  local nv

  before_each(function()
    nv = Nvim.start { rows = 20, columns = 60 }
    -- The child's writes go to the same fake terminal the host specs use, and
    -- the terminal counts as local, as it does for most sessions.
    nv:run(function(...)
      local terminal_path = ...
      _G.term = dofile(terminal_path).new()
      vim.api.nvim_ui_send = function(s) _G.term:write(s) end
      vim.env.SSH_CONNECTION, vim.env.SSH_TTY = nil, nil
      -- A 40x20 PNG header, which is all img reads from a PNG.
      _G.PNG = '\137PNG\r\n\26\n\0\0\0\13IHDR\0\0\0\40\0\0\0\20'
    end, vim.fn.getcwd() .. '/spec/terminal.lua')
  end)
  after_each(function()
    if nv then nv:stop() end
    nv = nil
  end)

  --- What the child's terminal shows, top to bottom, without the pixel bytes.
  --- @return table[]
  local function visible()
    return nv:run(function()
      return vim.tbl_map(function(p)
        p.data = nil
        return p
      end, _G.term:visible())
    end)
  end

  --- @return integer
  local function uploads()
    return nv:run(function() return _G.term.uploads end)
  end

  --- Create a 60-line scratch buffer in the child.
  local function make_buffer()
    nv:run(function()
      local filler = {}
      for i = 1, 60 do
        filler[i] = 'filler ' .. i
      end
      _G.buf = vim.api.nvim_create_buf(false, true)
      vim.bo[_G.buf].bufhidden = 'wipe'
      vim.api.nvim_buf_set_lines(_G.buf, 0, -1, false, filler)
      vim.api.nvim_set_current_buf(_G.buf)
    end)
  end

  --- Create one image at a 0-based buffer cell.
  --- @param width integer
  --- @param height integer
  --- @param row integer
  --- @param col integer
  local function create_image(width, height, row, col)
    nv:run(function(...)
      local w, h, r, c = ...
      local Img = require 'img'
      _G.image = Img.buffer { bufnr = _G.buf }
      _G.image:update { src = Img.png(_G.PNG), row = r, col = c, width = w, height = h }
    end, width, height, row, col)
  end

  --- Scroll the current window so `line` is at the top, then flush events.
  --- @param line integer  1-based line number
  local function scroll_to(line)
    nv:run(function(...)
      local l = ...
      vim.api.nvim_win_set_cursor(0, { l, 0 })
      vim.cmd 'normal! zt'
    end, line)
    nv:drain()
  end

  --- The screen row of a 1-based buffer line in the current window.
  --- @param line integer
  --- @return integer
  local function screen_row(line)
    return nv:run(
      function(...) return vim.fn.screenpos(vim.api.nvim_get_current_win(), ..., 1).row end,
      line
    )
  end

  it('places the image when its anchor is on screen', function()
    make_buffer()
    create_image(3, 2, 0, 0)

    local shown = visible()
    assert.equal(#shown, 1)
    assert.deep_equal({ shown[1].row, shown[1].col, shown[1].cols, shown[1].rows }, { 1, 1, 3, 2 })
  end)

  it('crops the image as a real scroll moves its top row out of the window', function()
    make_buffer()
    create_image(3, 2, 0, 0)

    -- One line up: the image's first row is above the window and its second row
    -- is still in it, so the lower half of the source shows on the first row.
    nv:input '<C-e>'
    nv:drain()

    local shown = visible()
    assert.equal(#shown, 1)
    assert.deep_equal(
      { shown[1].row, shown[1].rows, shown[1].y, shown[1].h },
      { screen_row(2), 1, 10, 10 }
    )
    assert.equal(uploads(), 1, 'a scroll only moves the placement')
  end)

  it(
    'hides the image when its anchor scrolls far away, and restores it without uploading',
    function()
      make_buffer()
      create_image(3, 2, 0, 0)
      assert.equal(#visible(), 1)

      scroll_to(60)
      assert.deep_equal(visible(), {})

      scroll_to(1)
      local shown = visible()
      assert.equal(#shown, 1)
      assert.equal(shown[1].row, 1)
      assert.equal(uploads(), 1, 'the terminal kept the pixels while the image was hidden')
    end
  )

  it(
    'follows a real jump to the bottom: hides scrolled-out images, shows scrolled-in ones',
    function()
      make_buffer()
      nv:run(function()
        local Img = require 'img'
        _G.images = {}
        for i, row in ipairs { 0, 29, 57 } do
          _G.images[i] = Img.buffer { bufnr = _G.buf }
          _G.images[i]:update {
            src = Img.png(_G.PNG),
            row = row,
            col = 0,
            width = 10 + i,
            height = 2,
          }
        end
      end)
      nv:drain()

      local shown = visible()
      assert.equal(#shown, 1, 'only the top image is on screen')
      assert.deep_equal({ shown[1].cols, shown[1].row }, { 11, screen_row(1) })

      -- Press G with real input: the viewport jumps to the bottom. The image that
      -- scrolled out must be hidden and the one that scrolled in must be shown at
      -- the row its anchor projects to.
      nv:input 'G'
      nv:drain()

      shown = visible()
      assert.equal(#shown, 1, 'only the bottom image is on screen')
      assert.deep_equal({ shown[1].cols, shown[1].row }, { 13, screen_row(58) })
    end
  )

  it('follows its window when a layout change moves the window without resizing it', function()
    make_buffer()
    create_image(3, 2, 0, 0)

    -- With splitright, :vnew shrinks the image's window in place. :wincmd H then
    -- moves the new window to the far left, which pushes the image's window right
    -- at the same size and scroll.
    nv:run(function()
      _G.win = vim.api.nvim_get_current_win()
      vim.o.splitright = true
      vim.cmd 'vnew'
    end)
    nv:drain()
    nv:run(function() vim.cmd 'wincmd H' end)
    nv:drain()

    local anchor = nv:run(function() return vim.fn.screenpos(_G.win, 1, 1) end)
    assert.ok(anchor.col > 1, 'the window moved right')
    local shown = visible()
    assert.equal(#shown, 1)
    assert.deep_equal({ shown[1].row, shown[1].col }, { anchor.row, anchor.col })
  end)

  it('follows the text when the sign column grows without resizing the window', function()
    make_buffer()
    nv:run(function() vim.wo.signcolumn = 'auto' end)
    create_image(3, 2, 0, 0)
    nv:drain()
    assert.equal(visible()[1].col, 1)

    -- With signcolumn=auto, the first sign opens the column and pushes the text
    -- right, at the same window size and scroll.
    nv:run(function()
      local ns = vim.api.nvim_create_namespace 'spec.signs'
      vim.api.nvim_buf_set_extmark(_G.buf, ns, 5, 0, { sign_text = 'S' })
    end)
    nv:drain()

    local anchor = nv:run(function() return vim.fn.screenpos(0, 1, 1) end)
    assert.ok(anchor.col > 1, 'the sign column opened')
    assert.equal(visible()[1].col, anchor.col)
  end)

  it('under_floats: follows a float as it opens, moves, and closes', function()
    make_buffer()
    nv:run(function()
      local Img = require 'img'
      _G.win = vim.api.nvim_get_current_win()
      _G.image = Img.window { win = _G.win }
      _G.image:update {
        src = Img.png(_G.PNG),
        row = 0,
        col = 0,
        width = 10,
        height = 4,
        under_floats = true,
      }
    end)
    nv:drain()

    --- Cells the image shows, and whether any shown cell is inside `cover`.
    local function shown(cover)
      local cells, overlaps = 0, false
      for _, p in ipairs(visible()) do
        cells = cells + p.rows * p.cols
        if
          cover
          and p.row < cover.row + cover.rows
          and cover.row < p.row + p.rows
          and p.col < cover.col + cover.cols
          and cover.col < p.col + p.cols
        then
          overlaps = true
        end
      end
      return cells, overlaps
    end
    assert.deep_equal({ shown() }, { 40, false })

    -- Opening the float fires WinNew; nothing calls update.
    nv:run(
      function()
        _G.float = vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), false, {
          relative = 'editor',
          row = 0,
          col = 6,
          width = 4,
          height = 2,
        })
      end
    )
    nv:drain()
    assert.deep_equal({ shown { row = 1, col = 7, rows = 2, cols = 4 } }, { 32, false })

    -- Moving it fires no autocmd, but the redraw moves where its text starts.
    nv:run(
      function() vim.api.nvim_win_set_config(_G.float, { relative = 'editor', row = 2, col = 0 }) end
    )
    nv:drain()
    assert.deep_equal({ shown { row = 3, col = 1, rows = 2, cols = 4 } }, { 32, false })

    nv:run(function() vim.api.nvim_win_close(_G.float, true) end)
    nv:drain()
    assert.deep_equal({ shown() }, { 40, false })
  end)

  it('hides placements on a new tab, and restores them on return', function()
    make_buffer()
    create_image(3, 2, 0, 0)
    assert.equal(#visible(), 1)

    -- Opening a new tab replaces the whole grid: the old window keeps showing
    -- the buffer, but nothing it anchors is painted any more.
    nv:run(function() vim.cmd 'tabnew' end)
    nv:drain()
    assert.deep_equal(visible(), {})

    nv:run(function() vim.cmd 'tabprevious' end)
    nv:drain()
    local shown = visible()
    assert.equal(#shown, 1)
    assert.equal(shown[1].row, screen_row(1))
  end)

  it('deletes the image when the buffer is wiped', function()
    make_buffer()
    create_image(3, 2, 0, 0)
    assert.equal(#visible(), 1)

    -- Wiping the buffer must tear the image down even though no explicit delete
    -- was requested.
    nv:run(function() vim.api.nvim_buf_delete(_G.buf, { force = true }) end)
    assert.deep_equal(nv:run(function() return vim.tbl_count(_G.term.images) end), 0)
  end)

  it('keeps a window placement fixed through a real scroll', function()
    make_buffer()
    nv:run(function()
      local Img = require 'img'
      _G.win = vim.api.nvim_get_current_win()
      _G.image = Img.window { win = _G.win }
      _G.image:update { src = Img.png(_G.PNG), row = 1, col = 2, width = 3, height = 2 }
    end)

    local origin = nv:run(function() return vim.fn.screenpos(_G.win, 1, 1) end)
    local placed = visible()[1]
    assert.deep_equal({ placed.row, placed.col }, { origin.row + 1, origin.col + 2 })

    -- Scrolling changes the window's text, not the window rectangle, so the
    -- placement stays where it was rather than following the buffer.
    nv:run(function()
      vim.api.nvim_win_set_cursor(_G.win, { 40, 0 })
      vim.cmd 'normal! zt'
    end)
    nv:drain()

    local moved = visible()[1]
    assert.deep_equal({ moved.row, moved.col }, { placed.row, placed.col })
  end)

  it('finds the text origin of a bordered float with a winbar', function()
    make_buffer()
    nv:run(function()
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

      local Img = require 'img'
      _G.image = Img.window { win = _G.float }
      _G.image:update { src = Img.png(_G.PNG), row = 0, col = 0, width = 2, height = 1 }
    end)

    local origin = nv:run(function() return vim.fn.screenpos(_G.float, 1, 1) end)
    local placed = visible()[1]
    assert.deep_equal({ placed.row, placed.col }, { origin.row, origin.col })
  end)

  it('keeps an editor placement across a tab switch', function()
    make_buffer()
    nv:run(function()
      local Img = require 'img'
      _G.image = Img.editor {}
      _G.image:update { src = Img.png(_G.PNG), row = 2, col = 3, width = 3, height = 2 }
    end)
    assert.deep_equal({ visible()[1].row, visible()[1].col }, { 3, 4 })

    -- An editor anchor belongs to the screen grid, so a new tab keeps it.
    nv:run(function() vim.cmd 'tabnew' end)
    nv:drain()
    assert.equal(visible()[1].row, 3)

    nv:run(function() vim.cmd 'tabprevious' end)
    nv:drain()
    assert.equal(visible()[1].row, 3)
  end)
end)
