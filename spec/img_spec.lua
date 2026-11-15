--- @diagnostic disable: assign-type-mismatch
--- @diagnostic disable: duplicate-set-field
--- @diagnostic disable: missing-fields
--- @diagnostic disable: need-check-nil
--- @diagnostic disable: undefined-field

--- Host-side img tests.

local Img = require 'img'
local Test = require 'img.vendor.test'
local describe, it = Test.describe, Test.it
local assert = Test.assert

-- Raw bytes for the backend; real PNG bytes always carry this signature.
local PNG = '\137PNG\r\n\26\nDATA'

--------------------------------------------------------------------------------
-- TEST HELPERS
--------------------------------------------------------------------------------

--- Run `f` inside a temporary scratch buffer, cleaned up afterward.
--- @param lines string[]?
--- @param f fun()
local function with_buf(lines, f)
  vim.go.swapfile = false
  vim.cmd.new()
  if lines then vim.api.nvim_buf_set_lines(0, 0, -1, false, lines) end
  local ok, err = pcall(f)
  vim.cmd.bdelete { bang = true }
  if not ok then error(err) end
end

--- Install `stub` as vim.ui.img for the duration of `f`.
--- @param stub table
--- @param f fun()
local function with_img_stub(stub, f)
  local saved = vim.ui.img
  vim.ui.img = stub
  local ok, err = pcall(f)
  vim.ui.img = saved
  if not ok then error(err) end
end

--- A stub that records calls, hands out incrementing placement ids, and tracks
--- which placements the backend currently considers live.
--- @return table, table[], table<integer, boolean>
local function recording_stub()
  local calls = {} --- @type table[]
  local live = {} --- @type table<integer, boolean>
  local next_id = 0
  local stub = {
    set = function(data_or_id, opts)
      if type(data_or_id) == 'string' then
        next_id = next_id + 1
        live[next_id] = true
        table.insert(calls, { kind = 'set', id = next_id, data = data_or_id, opts = opts })
        return next_id
      end
      table.insert(calls, { kind = 'update', id = data_or_id, opts = opts })
      return data_or_id
    end,
    get = function() end,
    del = function(id)
      live[id] = nil
      table.insert(calls, { kind = 'del', id = id })
      return true
    end,
  }
  return stub, calls, live
end

--- @param calls table[]
--- @param kind string
--- @return table[]
local function calls_of(calls, kind)
  return vim.tbl_filter(function(call) return call.kind == kind end, calls)
end

--------------------------------------------------------------------------------
-- TESTS
--------------------------------------------------------------------------------

describe('img', function()
  describe('available', function()
    it('reports whether the backend exists and supports images', function()
      local saved = vim.ui.img
      local ok, err = pcall(function()
        vim.ui.img = nil
        assert.equal(Img.available(), false)

        vim.ui.img = { set = function() end }
        assert.equal(Img.available(), true)

        vim.ui.img._supported = function() return false end
        assert.equal(Img.available(), false)

        vim.ui.img._supported = function() return true end
        assert.equal(Img.available(), true)

        vim.ui.img._supported = function() error 'probe failed' end
        assert.equal(Img.available(), false)
      end)
      vim.ui.img = saved
      if not ok then error(err) end
    end)
  end)

  describe('update', function()
    it('places the image at the projected screen cell', function()
      with_buf({}, function()
        local stub, calls = recording_stub()
        with_img_stub(stub, function()
          local image = Img.new { bufnr = 0 }
          local bytes, err = image:update {
            src = PNG,
            row = 0,
            col = 0,
            width = 4,
            height = 2,
          }

          assert.deep_equal(bytes, PNG)
          assert.is_nil(err)
          assert.deep_equal(#calls, 1)
          assert.deep_equal(calls[1].kind, 'set')
          assert.deep_equal(calls[1].data, PNG)
          assert.deep_equal(calls[1].opts, { row = 1, col = 1, width = 4, height = 2, zindex = 0 })

          image:delete()
        end)
      end)
    end)

    it('does not paint until both a source and a box are present', function()
      with_buf({}, function()
        local stub, calls = recording_stub()
        with_img_stub(stub, function()
          local image = Img.new { bufnr = 0 }

          image:update { src = PNG }
          assert.deep_equal(#calls, 0)

          image:update { row = 0, col = 0, width = 4, height = 2 }
          assert.deep_equal(#calls, 1)

          image:delete()
        end)
      end)
    end)

    it('updates the existing placement in place when the image moves', function()
      with_buf({ 'one', 'two', 'three' }, function()
        local stub, calls = recording_stub()
        with_img_stub(stub, function()
          local image = Img.new { bufnr = 0 }
          image:update { src = PNG, row = 0, col = 0, width = 4, height = 2 }
          assert.deep_equal(calls[1].kind, 'set')
          assert.deep_equal(calls[1].opts.row, 1)

          image:update { row = 1 }

          assert.deep_equal(#calls, 2)
          assert.deep_equal(calls[2].kind, 'update')
          assert.deep_equal(calls[2].id, 1)
          assert.deep_equal(calls[2].opts.row, 2)

          image:delete()
        end)
      end)
    end)

    it('replaces the image in place when data changes, placing before deleting', function()
      with_buf({}, function()
        local stub, calls = recording_stub()
        with_img_stub(stub, function()
          local image = Img.new { bufnr = 0 }
          image:update { src = PNG .. 'FRAME-0', row = 0, col = 0, width = 4, height = 2 }

          image:update { src = PNG .. 'FRAME-1' }

          -- The replacement is placed before the old placement is deleted:
          -- deleting first would let the terminal paint one frame without the
          -- image, which reads as a flicker during animation.
          assert.deep_equal(#calls, 3)
          assert.deep_equal(calls[2].kind, 'set')
          assert.deep_equal(calls[2].data, PNG .. 'FRAME-1')
          assert.deep_equal(calls[3].kind, 'del')
          assert.deep_equal(calls[3].id, 1)
          assert.deep_equal(calls[2].opts, calls[1].opts)

          image:delete()
        end)
      end)
    end)

    it('keeps exactly one placement alive across sustained frame updates', function()
      with_buf({}, function()
        local stub, calls, live = recording_stub()
        with_img_stub(stub, function()
          local image = Img.new { bufnr = 0 }
          image:update { src = PNG .. 'FRAME-0', row = 0, col = 0, width = 4, height = 2 }

          for i = 1, 20 do
            image:update { src = PNG .. ('FRAME-%d'):format(i) }
            local count = 0
            for _ in pairs(live) do
              count = count + 1
            end
            assert.deep_equal(count, 1, 'exactly one placement alive after frame ' .. i)
          end

          assert.deep_equal(#calls_of(calls, 'set'), 21)
          assert.deep_equal(#calls_of(calls, 'del'), 20)

          image:delete()
        end)
      end)
    end)

    it('does not re-transmit bytes that did not change', function()
      with_buf({ 'one', 'two' }, function()
        local stub, calls = recording_stub()
        with_img_stub(stub, function()
          local image = Img.new { bufnr = 0 }
          image:update { src = PNG .. 'SAME', row = 0, col = 0, width = 4, height = 2 }

          image:update { row = 1 }

          local kinds = vim.tbl_map(function(call) return call.kind end, calls)
          assert.deep_equal(kinds, { 'set', 'update' })

          image:delete()
        end)
      end)
    end)

    it('forwards zindex, including when it changes after mount', function()
      with_buf({}, function()
        local stub, calls = recording_stub()
        with_img_stub(stub, function()
          local image = Img.new { bufnr = 0 }
          image:update { src = PNG, row = 0, col = 0, width = 4, height = 2, zindex = 5 }
          assert.deep_equal(calls[1].opts.zindex, 5)

          image:update { zindex = 9 }
          assert.deep_equal(calls[#calls].opts.zindex, 9)

          image:delete()
        end)
      end)
    end)

    it('places one image per window showing the buffer', function()
      with_buf({}, function()
        local stub, calls = recording_stub()
        with_img_stub(stub, function()
          local image = Img.new { bufnr = 0 }
          image:update { src = PNG, row = 0, col = 0, width = 4, height = 2 }
          assert.deep_equal(#calls_of(calls, 'set'), 1)

          local win2 = vim.api.nvim_open_win(0, false, { split = 'right', win = 0 })
          image:update {}

          assert.deep_equal(#calls_of(calls, 'set'), 2)
          assert.deep_equal(#calls_of(calls, 'update'), 1)

          vim.api.nvim_win_close(win2, true)
          image:delete()
        end)
      end)
    end)

    it('deletes the placement for a window that stops showing the buffer', function()
      with_buf({}, function()
        local stub, calls = recording_stub()
        with_img_stub(stub, function()
          local image = Img.new { bufnr = 0 }
          image:update { src = PNG, row = 0, col = 0, width = 4, height = 2 }

          local win2 = vim.api.nvim_open_win(0, false, { split = 'right', win = 0 })
          image:update {}
          vim.api.nvim_win_close(win2, true)
          image:update {}

          assert.deep_equal(#calls_of(calls, 'del'), 1)

          image:delete()
        end)
      end)
    end)

    it('reads image bytes from a file path', function()
      local path = vim.fn.tempname()
      local f = assert(io.open(path, 'wb'))
      f:write 'FILEBYTES'
      f:close()

      local ok, err = pcall(function()
        with_buf({}, function()
          local stub, calls = recording_stub()
          with_img_stub(stub, function()
            local image = Img.new { bufnr = 0 }
            local bytes, read_err = image:update {
              src = path,
              row = 0,
              col = 0,
              width = 4,
              height = 2,
            }

            assert.deep_equal(bytes, 'FILEBYTES')
            assert.is_nil(read_err)
            assert.deep_equal(calls[1].data, 'FILEBYTES')

            image:delete()
          end)
        end)
      end)
      os.remove(path)
      if not ok then error(err) end
    end)

    it('removes the placement and reports an error when reading fails', function()
      local path = vim.fn.tempname()
      local f = assert(io.open(path, 'wb'))
      f:write 'FILEBYTES'
      f:close()

      local saved_readblob = vim.fn.readblob
      local ok, err = pcall(function()
        vim.fn.readblob = function() error 'boom' end
        with_buf({}, function()
          local stub, calls = recording_stub()
          with_img_stub(stub, function()
            local image = Img.new { bufnr = 0 }
            image:update { src = PNG, row = 0, col = 0, width = 4, height = 2 }
            assert.deep_equal(#calls, 1)

            local bytes, read_err = image:update { src = path }

            assert.is_nil(bytes)
            assert.ok(read_err)
            assert.deep_equal(calls[#calls].kind, 'del')

            image:delete()
          end)
        end)
      end)
      vim.fn.readblob = saved_readblob
      os.remove(path)
      if not ok then error(err) end
    end)

    it('stops painting after delete', function()
      with_buf({}, function()
        local stub, calls = recording_stub()
        with_img_stub(stub, function()
          local image = Img.new { bufnr = 0 }
          image:update { src = PNG, row = 0, col = 0, width = 4, height = 2 }
          image:delete()

          local count = #calls
          image:update { src = PNG .. 'OTHER', row = 1 }

          assert.deep_equal(calls[count].kind, 'del')
          assert.deep_equal(#calls, count)
        end)
      end)
    end)

    it('removes its autocmds on delete', function()
      with_buf({}, function()
        local created = {} --- @type integer[]
        local real_create = vim.api.nvim_create_autocmd
        vim.api.nvim_create_autocmd = function(event, opts)
          local id = real_create(event, opts)
          table.insert(created, id)
          return id
        end

        local ok, err = pcall(function()
          local image = Img.new { bufnr = 0 }
          image:delete()
        end)
        vim.api.nvim_create_autocmd = real_create
        if not ok then error(err) end

        for _, id in ipairs(created) do
          local live = false
          for _, event in ipairs { 'WinScrolled', 'BufDelete' } do
            for _, autocmd in ipairs(vim.api.nvim_get_autocmds { event = event }) do
              if autocmd.id == id then live = true end
            end
          end
          assert.equal(live, false, 'autocmd ' .. id .. ' leaked past delete')
        end
      end)
    end)
  end)

  describe('placements', function()
    it('anchors a window image to the window text area', function()
      with_buf({ 'one', 'two', 'three' }, function()
        local win = vim.api.nvim_get_current_win()
        local origin = vim.fn.screenpos(win, 1, 1)
        local stub, calls = recording_stub()

        with_img_stub(stub, function()
          local image = Img.window { win = win }
          image:update { src = PNG, row = 1, col = 2, width = 4, height = 2 }

          assert.deep_equal(calls[1].kind, 'set')
          assert.deep_equal(calls[1].opts.row, origin.row + 1)
          assert.deep_equal(calls[1].opts.col, origin.col + 2)
          image:delete()
        end)
      end)
    end)

    it('keeps a window image fixed when the window scrolls', function()
      with_buf({ 'one', 'two', 'three', 'four', 'five' }, function()
        local win = vim.api.nvim_get_current_win()
        local stub, calls = recording_stub()

        with_img_stub(stub, function()
          local image = Img.window { win = win }
          image:update { src = PNG, row = 0, col = 0, width = 2, height = 1 }
          local placed = calls[1].opts

          vim.api.nvim_win_set_cursor(win, { 5, 0 })
          vim.cmd 'normal! zt'
          image:update {}

          local last = calls[#calls]
          assert.deep_equal(last.kind, 'update')
          assert.deep_equal(last.opts.row, placed.row)
          assert.deep_equal(last.opts.col, placed.col)
          image:delete()
        end)
      end)
    end)

    it('rejects a window image that does not fit when clip is fit', function()
      with_buf({ 'one' }, function()
        local win = vim.api.nvim_get_current_win()
        local stub, calls = recording_stub()

        with_img_stub(stub, function()
          local image = Img.window { win = win }
          image:update { src = PNG, row = 100, col = 0, width = 2, height = 1, clip = 'fit' }
          assert.deep_equal(#calls, 0)

          image:update { row = 0 }
          assert.deep_equal(calls[1].kind, 'set')
          image:delete()
        end)
      end)
    end)

    it('rejects a buffer image that spills out of its window when clip is fit', function()
      with_buf({ 'one' }, function()
        local stub, calls = recording_stub()

        with_img_stub(stub, function()
          local image = Img.buffer { bufnr = 0 }
          image:update { src = PNG, row = 0, col = 0, width = 2, height = 1, clip = 'fit' }
          assert.deep_equal(calls[1].kind, 'set')

          image:update { height = 100 }
          assert.deep_equal(calls[#calls].kind, 'del')
          image:delete()
        end)
      end)
    end)

    it('anchors an editor image to the screen grid and keeps it across tabs', function()
      with_buf({}, function()
        local stub, calls = recording_stub()

        with_img_stub(stub, function()
          local image = Img.editor {}
          image:update { src = PNG, row = 3, col = 5, width = 4, height = 2 }

          assert.deep_equal(calls[1].kind, 'set')
          assert.deep_equal(calls[1].opts.row, 4)
          assert.deep_equal(calls[1].opts.col, 6)

          vim.cmd 'tabnew'
          image:update {}
          assert.deep_equal(calls[#calls].kind, 'update', 'the editor image stays on the grid')
          vim.cmd 'tabclose'

          image:delete()
        end)
      end)
    end)

    it('deletes a window image when its window closes', function()
      with_buf({}, function()
        local stub, calls = recording_stub()
        local win = vim.api.nvim_open_win(0, false, { split = 'right', win = 0 })

        with_img_stub(stub, function()
          local image = Img.window { win = win }
          image:update { src = PNG, row = 0, col = 0, width = 2, height = 1 }
          assert.deep_equal(calls[1].kind, 'set')

          vim.api.nvim_win_close(win, true)
          assert.deep_equal(calls[#calls].kind, 'del')
        end)
      end)
    end)
  end)
end)
