--- @diagnostic disable: assign-type-mismatch
--- @diagnostic disable: need-check-nil

--- Viewport integration tests for img.nvim.
---
--- Runs in a child `nvim --headless --embed` because img projects its images
--- after each redraw, and the child redraws its screen while the host test
--- runner does not. The child also gives real window geometry for `screenpos`.
---
--- Two child-scheduling details shape these tests: `screenpos` is only valid on
--- an RPC round-trip after the buffer is created, and the child redraws, which
--- runs the pass, on the round-trip after the one that moved the text. Each
--- assertion therefore reads state in a chunk distinct from the one that caused
--- the move. Each
--- `run` closure is `string.dump`'d with no upvalues, so shared state
--- lives in child globals.
local Test = require 'nvl.test'
local describe, it = Test.describe, Test.it
local before_each, after_each = Test.before_each, Test.after_each
local assert = Test.assert
local Nvim = require('nvl.test.neovim').Nvim

describe('img viewport projection', function()
  --- @type nvl.test.Nvim
  local nv

  before_each(function()
    nv = Nvim.start { rows = 20, columns = 60 }
    -- The child's writes go to the same fake terminal the host specs use, and
    -- the terminal counts as local and outside tmux, whatever shell runs the
    -- specs.
    nv:run(function(...)
      --- @type string
      local terminal_path = ...
      _G.term = dofile(terminal_path).new()
      vim.api.nvim_ui_send = function(s) _G.term:write(s) end
      vim.env.SSH_CONNECTION, vim.env.SSH_TTY = nil, nil
      vim.env.TMUX, vim.env.TMUX_PANE = nil, nil
      vim.env.TERM_PROGRAM = nil
      -- A 40x20 PNG header, which is all img reads from a PNG.
      _G.PNG = '\137PNG\r\n\26\n\0\0\0\13IHDR\0\0\0\40\0\0\0\20'
    end, vim.fn.getcwd() .. '/spec/terminal.lua')
  end)
  after_each(function()
    if nv then nv:stop() end
    nv = nil
  end)

  --- What the child's terminal shows, top to bottom, without the pixel bytes.
  --- @return spec.TerminalPlacement[]
  local function visible()
    return nv:run(function()
      local shown = _G.term:visible() --- @type { data?: string }[]
      for _, placement in ipairs(shown) do
        placement.data = nil
      end
      return shown
    end) --[[@as spec.TerminalPlacement[] ]]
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
      --- @type integer, integer, integer, integer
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
      --- @type integer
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
    return nv:run(function(...)
      local lnum = ... --[[@as integer]]
      return vim.fn.screenpos(vim.api.nvim_get_current_win(), lnum, 1).row
    end, line)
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

  it('moves the image in the same redraw that scrolls its text', function()
    make_buffer()
    create_image(3, 2, 2, 0)

    --- @type integer
    local row = nv:run(function()
      vim.cmd 'execute "normal! \\<C-e>" | redraw'
      return _G.term:visible()[1].row
    end)
    assert.equal(row, screen_row(3))
  end)

  -- Neovim settles some geometry only after the redraw's last callback, e.g. a
  -- float it just opened reads one row off until then. Moving the caller's
  -- extmark through the API stands in for that here, since it redraws nothing.
  it('projects again after the redraw, for geometry that settles after it', function()
    make_buffer()
    nv:run(function()
      local Img = require 'img'
      _G.ns = vim.api.nvim_create_namespace 'late'
      vim.api.nvim_buf_set_extmark(_G.buf, _G.ns, 2, 0, { id = 1 })
      _G.image = Img.buffer { bufnr = _G.buf }
      _G.image:update {
        src = Img.png(_G.PNG),
        extmark = { ns = _G.ns, id = 1 },
        width = 3,
        height = 2,
      }
    end)

    nv:run(function()
      vim.cmd 'redraw!'
      vim.api.nvim_buf_set_extmark(_G.buf, _G.ns, 4, 0, { id = 1 })
    end)
    nv:drain()

    assert.equal(visible()[1].row, screen_row(5))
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
    nv:run(function()
      _G.float = vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), false, {
        relative = 'editor',
        row = 0,
        col = 6,
        width = 4,
        height = 2,
      })
    end)
    nv:drain()
    assert.deep_equal({ shown { row = 1, col = 7, rows = 2, cols = 4 } }, { 32, false })

    -- Moving it fires no autocmd, but the redraw moves where its text starts.
    nv:run(
      function()
        vim.api.nvim_win_set_config(_G.float, { relative = 'editor', row = 2, col = 0 })
      end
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

  it('keeps the image on its line as lines are added and removed above it', function()
    make_buffer()
    create_image(3, 2, 4, 2)
    assert.equal(visible()[1].row, screen_row(5))

    nv:run(function() vim.api.nvim_buf_set_lines(_G.buf, 0, 0, false, { 'a', 'b', 'c' }) end)
    nv:drain()
    assert.deep_equal({ visible()[1].row, visible()[1].col }, { screen_row(8), 3 })

    nv:run(function() vim.api.nvim_buf_set_lines(_G.buf, 0, 5, false, {}) end)
    nv:drain()
    assert.equal(visible()[1].row, screen_row(3))

    nv:run(function() vim.api.nvim_buf_set_lines(_G.buf, 10, 10, false, { 'below' }) end)
    nv:drain()
    assert.equal(visible()[1].row, screen_row(3))
  end)

  it('hides the image while deleting every line leaves its anchor past the end', function()
    make_buffer()
    create_image(3, 2, 4, 0)

    nv:run(function()
      vim.cmd 'normal! ggdG'
      _G.image:update {}
    end)
    nv:drain()
    assert.deep_equal(visible(), {})

    nv:run(function() vim.cmd 'normal! u' end)
    nv:drain()
    assert.equal(visible()[1].row, screen_row(5))
    assert.equal(uploads(), 1, 'the pixels stay uploaded while the image is hidden')
  end)

  it('keeps the column with its text, and deletes its own extmark with the image', function()
    make_buffer()
    create_image(3, 2, 4, 2)
    nv:run(function() vim.api.nvim_buf_set_text(_G.buf, 4, 0, 4, 0, { 'xyz' }) end)
    nv:drain()
    assert.deep_equal({ visible()[1].row, visible()[1].col }, { screen_row(5), 6 })

    local marks = nv:run(function()
      --- @type integer
      local ns = _G.image.mark.ns
      local before = #vim.api.nvim_buf_get_extmarks(_G.buf, ns, 0, -1, {})
      _G.image:delete()
      return { before, #vim.api.nvim_buf_get_extmarks(_G.buf, ns, 0, -1, {}) }
    end)
    assert.deep_equal(marks, { 1, 0 })
  end)

  it('shows the top of an image on a wrapped line only partly in view', function()
    make_buffer()
    local last = nv:run(function()
      local height = vim.api.nvim_win_get_height(0)
      vim.api.nvim_buf_set_lines(_G.buf, height - 1, height, false, { ('x'):rep(500) })
      return { height, vim.fn.line 'w$' }
    end)
    local height = last[1]
    assert.equal(last[2], height - 1)

    create_image(3, 2, height - 1, 0)
    local shown = visible()
    assert.equal(#shown, 1)
    assert.deep_equal({ shown[1].row, shown[1].rows }, { height, 1 })
  end)

  it(
    'shows the bottom of an image far above the window when a fold collapses the lines between',
    function()
      make_buffer()
      create_image(3, 3, 0, 0)
      nv:run(function()
        vim.wo.foldmethod = 'manual'
        vim.cmd '2,30fold'
        vim.fn.winrestview { topline = 31, lnum = 31 }
      end)
      nv:drain()
      local shown = visible()
      assert.equal(#shown, 1)
      assert.deep_equal({ shown[1].row, shown[1].rows }, { 1, 1 })
    end
  )

  it('treats a column past the end of the line as the end of the line', function()
    make_buffer()
    create_image(3, 2, 0, 40)
    assert.deep_equal({ visible()[1].row, visible()[1].col }, { screen_row(1), 9 })
  end)

  it('moves a pinned image to the row the caller states next', function()
    make_buffer()
    create_image(3, 2, 4, 0)
    nv:run(function() vim.api.nvim_buf_set_lines(_G.buf, 0, 0, false, { 'a', 'b' }) end)
    nv:drain()
    assert.equal(visible()[1].row, screen_row(7))

    nv:run(function() _G.image:update { row = 1 } end)
    nv:drain()
    assert.equal(visible()[1].row, screen_row(2))

    nv:run(function() _G.image:update { width = 4 } end)
    nv:drain()
    assert.deep_equal({ visible()[1].row, visible()[1].cols }, { screen_row(2), 4 })
  end)

  it("follows the caller's extmark in row and column, and leaves it in place", function()
    make_buffer()
    nv:run(function()
      local Img = require 'img'
      _G.ns = vim.api.nvim_create_namespace 'caller'
      _G.mark = vim.api.nvim_buf_set_extmark(_G.buf, _G.ns, 4, 3, {})
      _G.image = Img.buffer { bufnr = _G.buf }
      _G.image:update {
        src = Img.png(_G.PNG),
        extmark = { ns = _G.ns, id = _G.mark },
        width = 3,
        height = 2,
      }
    end)
    assert.deep_equal({ visible()[1].row, visible()[1].col }, { screen_row(5), 4 })

    nv:run(function()
      vim.api.nvim_buf_set_lines(_G.buf, 0, 0, false, { 'a', 'b' })
      vim.api.nvim_buf_set_text(_G.buf, 6, 0, 6, 0, { 'xx' })
    end)
    nv:drain()
    assert.deep_equal({ visible()[1].row, visible()[1].col }, { screen_row(7), 6 })

    nv:run(function() _G.image:delete() end)
    assert.deep_equal(
      nv:run(function() return vim.api.nvim_buf_get_extmark_by_id(_G.buf, _G.ns, _G.mark, {}) end),
      { 6, 5 }
    )
  end)

  it('hides the image when the caller deletes its extmark, and pins a row passed later', function()
    make_buffer()
    nv:run(function()
      local Img = require 'img'
      _G.ns = vim.api.nvim_create_namespace 'caller'
      _G.mark = vim.api.nvim_buf_set_extmark(_G.buf, _G.ns, 2, 0, {})
      _G.image = Img.buffer { bufnr = _G.buf }
      _G.image:update {
        src = Img.png(_G.PNG),
        extmark = { ns = _G.ns, id = _G.mark },
        width = 3,
        height = 2,
      }
    end)
    assert.equal(#visible(), 1)

    nv:run(function()
      vim.api.nvim_buf_del_extmark(_G.buf, _G.ns, _G.mark)
      _G.image:update {}
    end)
    nv:drain()
    assert.deep_equal(visible(), {})

    nv:run(function()
      _G.image:update { row = 3, col = 0 }
      vim.api.nvim_buf_set_lines(_G.buf, 0, 0, false, { 'a' })
    end)
    nv:drain()
    assert.equal(visible()[1].row, screen_row(5))
  end)

  it('rejects an extmark that does not exist, or one passed with a row', function()
    make_buffer()
    --- @type string[]
    local errors = nv:run(function()
      local Img = require 'img'
      local ns = vim.api.nvim_create_namespace 'caller'
      local image = Img.buffer { bufnr = _G.buf }
      local _, missing = pcall(image.update, image, { extmark = { ns = ns, id = 99 } })
      local _, both = pcall(image.update, image, { extmark = { ns = ns, id = 1 }, row = 0 })
      return { missing, both }
    end)
    assert.ok(errors[1]:find 'has no extmark 99', errors[1])
    assert.ok(errors[2]:find 'not both', errors[2])
  end)

  --- Show a window image, then resize the child's screen, which fires
  --- `VimResized` and redraws.
  --- @param clear boolean Whether the terminal deletes its images with the screen.
  local function resize(clear)
    make_buffer()
    nv:run(function()
      local Img = require 'img'
      _G.image = Img.window { win = 0 }
      _G.image:update { src = Img.png(_G.PNG), row = 0, col = 0, width = 4, height = 2 }
    end)
    assert.equal(uploads(), 1)
    if clear then nv:run(function() _G.term:write '\027[2J' end) end
    nv:run(function() vim.o.lines = 18 end)
    nv:drain()
  end

  it('shows an image again after a terminal resize clears the screen', function()
    resize(true)
    --- @type spec.TerminalShown[]
    local shown = nv:run(function() return _G.term:visible() end)
    assert.equal(#shown, 1)
    assert.equal(shown[1].data, nv:run(function() return _G.PNG end))
  end)

  it('uploads again after a terminal resize, and deletes the copy the terminal kept', function()
    resize(false)
    assert.equal(uploads(), 2)
    assert.equal(#visible(), 1)
    assert.equal(nv:run(function() return vim.tbl_count(_G.term.images) end), 1)
  end)

  it('puts no image back on a redraw after exit deleted it', function()
    make_buffer()
    create_image(3, 2, 0, 0)
    nv:run(function() vim.api.nvim_exec_autocmds('VimLeavePre', {}) end)
    scroll_to(1)
    nv:run(function() vim.cmd 'redraw!' end)
    nv:drain()
    assert.deep_equal(nv:run(function() return _G.term.images end), {})
  end)

  -- Neovim's full clears (<C-l>, :redraw!, startup) fire no event, and the
  -- terminal drops the visible placements with them. So every pass puts again.
  it('keeps its pixels through a full clear, where the terminal shows placeholders', function()
    make_buffer()
    nv:run(function() vim.g.img_placeholders = true end)
    create_image(3, 2, 4, 0)
    nv:drain()

    nv:run(function()
      _G.term:write '\027[2J'
      vim.cmd 'redraw!'
    end)
    nv:drain()

    --- @type spec.TerminalShown[]
    local shown = nv:run(function() return _G.term:visible() end)
    assert.equal(#shown, 1)
    assert.equal(shown[1].data, nv:run(function() return _G.PNG end))
    assert.equal(uploads(), 1)
  end)

  -- The caller shows the new id's text in the same tick as the update, so the
  -- redraw after it draws that text, and the old image can go after it.
  it('deletes the replaced virtual image after the redraw that follows new pixels', function()
    make_buffer()
    nv:run(function()
      local Img = require 'img'
      _G.virtual = Img.virtual { src = Img.png(_G.PNG), cols = 4, rows = 2 }
    end)
    nv:drain()

    nv:run(function()
      local Img = require 'img'
      _G.virtual:update { src = Img.png(_G.PNG .. 'next') }
      vim.api.nvim_buf_set_lines(_G.buf, 0, 1, false, { 'new text' })
    end)
    nv:drain()

    local ids = nv:run(function() return vim.tbl_keys(_G.term.images) end)
    assert.deep_equal(ids, { nv:run(function() return _G.virtual.id end) })
  end)

  it('puts the image again on a redraw that moves nothing', function()
    make_buffer()
    create_image(3, 2, 4, 0)
    nv:drain()

    nv:run(function()
      _G.term.placements = {}
      vim.cmd 'redraw!'
    end)
    nv:drain()

    assert.equal(#visible(), 1)
    assert.equal(uploads(), 1)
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
