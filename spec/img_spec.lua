--- @diagnostic disable: assign-type-mismatch
--- @diagnostic disable: duplicate-set-field
--- @diagnostic disable: missing-fields
--- @diagnostic disable: need-check-nil
--- @diagnostic disable: undefined-field

--- Host-side img tests.

local Img = require 'img'

-- Under `busted --coverage`, luacov's tick interval flushes every 100 hits, but
-- the parent test process exits through Neovim rather than Lua's os.exit, so
-- the final partial batch would be lost without this save.
if package.loaded['luacov.runner'] then
  ---@type { save_stats: fun() }
  local runner = package.loaded['luacov.runner']
  vim.api.nvim_create_autocmd('VimLeavePre', {
    callback = function() runner.save_stats() end,
  })
end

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
        assert.is_false(Img.available())

        vim.ui.img = { set = function() end }
        assert.is_true(Img.available())

        vim.ui.img._supported = function() return false end
        assert.is_false(Img.available())

        vim.ui.img._supported = function() return true end
        assert.is_true(Img.available())

        vim.ui.img._supported = function() error 'probe failed' end
        assert.is_false(Img.available())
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

          assert.are.same(PNG, bytes)
          assert.is_nil(err)
          assert.are.same(1, #calls)
          assert.are.same('set', calls[1].kind)
          assert.are.same(PNG, calls[1].data)
          assert.are.same({ row = 1, col = 1, width = 4, height = 2, zindex = 0 }, calls[1].opts)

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
          assert.are.same(0, #calls)

          image:update { row = 0, col = 0, width = 4, height = 2 }
          assert.are.same(1, #calls)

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
          assert.are.same('set', calls[1].kind)
          assert.are.same(1, calls[1].opts.row)

          image:update { row = 1 }

          assert.are.same(2, #calls)
          assert.are.same('update', calls[2].kind)
          assert.are.same(1, calls[2].id)
          assert.are.same(2, calls[2].opts.row)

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
          assert.are.same(3, #calls)
          assert.are.same('set', calls[2].kind)
          assert.are.same(PNG .. 'FRAME-1', calls[2].data)
          assert.are.same('del', calls[3].kind)
          assert.are.same(1, calls[3].id)
          assert.are.same(calls[1].opts, calls[2].opts)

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
            assert.are.same(1, count, 'exactly one placement alive after frame ' .. i)
          end

          assert.are.same(21, #calls_of(calls, 'set'))
          assert.are.same(20, #calls_of(calls, 'del'))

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
          assert.are.same({ 'set', 'update' }, kinds)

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
          assert.are.same(5, calls[1].opts.zindex)

          image:update { zindex = 9 }
          assert.are.same(9, calls[#calls].opts.zindex)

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
          assert.are.same(1, #calls_of(calls, 'set'))

          local win2 = vim.api.nvim_open_win(0, false, { split = 'right', win = 0 })
          image:update {}

          assert.are.same(2, #calls_of(calls, 'set'))
          assert.are.same(1, #calls_of(calls, 'update'))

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

          assert.are.same(1, #calls_of(calls, 'del'))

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

            assert.are.same('FILEBYTES', bytes)
            assert.is_nil(read_err)
            assert.are.same('FILEBYTES', calls[1].data)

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
            assert.are.same(1, #calls)

            local bytes, read_err = image:update { src = path }

            assert.is_nil(bytes)
            assert.is_truthy(read_err)
            assert.are.same('del', calls[#calls].kind)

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

          assert.are.same('del', calls[count].kind)
          assert.are.same(count, #calls)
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
          assert.is_false(live, 'autocmd ' .. id .. ' leaked past delete')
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

          assert.are.same('set', calls[1].kind)
          assert.are.same(origin.row + 1, calls[1].opts.row)
          assert.are.same(origin.col + 2, calls[1].opts.col)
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
          assert.are.same('update', last.kind)
          assert.are.same(placed.row, last.opts.row)
          assert.are.same(placed.col, last.opts.col)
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
          assert.are.same(0, #calls)

          image:update { row = 0 }
          assert.are.same('set', calls[1].kind)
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
          assert.are.same('set', calls[1].kind)

          image:update { height = 100 }
          assert.are.same('del', calls[#calls].kind)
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

          assert.are.same('set', calls[1].kind)
          assert.are.same(4, calls[1].opts.row)
          assert.are.same(6, calls[1].opts.col)

          vim.cmd 'tabnew'
          image:update {}
          assert.are.same('update', calls[#calls].kind, 'the editor image stays on the grid')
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
          assert.are.same('set', calls[1].kind)

          vim.api.nvim_win_close(win, true)
          assert.are.same('del', calls[#calls].kind)
        end)
      end)
    end)
  end)
end)
