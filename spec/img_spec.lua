--- @diagnostic disable: need-check-nil
--- @diagnostic disable: undefined-field

--- Host-side img tests.

local Img = require 'img'
local Kitty = require 'img.kitty'
local Terminal = dofile 'spec/terminal.lua'
local Test = require 'nvl.test'
local describe, it = Test.describe, Test.it
local assert = Test.assert
--- @type fun(): img
local load_copy = dofile 'spec/load_copy.lua'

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

--------------------------------------------------------------------------------
-- TESTS
--------------------------------------------------------------------------------

--- @param n integer
--- @return string
local function be32(n)
  return string.char(
    math.floor(n / 2 ^ 24) % 256,
    math.floor(n / 2 ^ 16) % 256,
    math.floor(n / 2 ^ 8) % 256,
    n % 256
  )
end

--- The bytes img inspects in a PNG: the signature and the IHDR size, followed by
--- `tag` so two fixtures with the same size still differ.
--- @param width integer
--- @param height integer
--- @param tag? string
--- @return string
local function png(width, height, tag)
  return '\137PNG\r\n\26\n\0\0\0\13IHDR' .. be32(width) .. be32(height) .. (tag or '')
end

--- @param path string
--- @param bytes string
local function write_file(path, bytes)
  local f = assert(io.open(path, 'wb'))
  f:write(bytes)
  f:close()
end

describe('img sources', function()
  it('reads a PNG source size from its header', function()
    local source = Img.png(png(400, 300))
    assert.equal(source.kind, 'png')
    assert.equal(source.width, 400)
    assert.equal(source.height, 300)
  end)

  it('rejects PNG bytes without the PNG signature or header', function()
    assert.raises(function() Img.png 'GIF89a' end, 'img.png: not a PNG')
    assert.raises(function() Img.png '\137PNG\r\n\26\n' end, 'img.png: not a PNG')
  end)

  it('takes an RGBA source size from the caller and checks it against the bytes', function()
    local source = Img.rgba(string.rep('\1\2\3\4', 6), 3, 2)
    assert.equal(source.kind, 'rgba')
    assert.equal(source.width, 3)
    assert.equal(source.height, 2)

    assert.raises(
      function() Img.rgba(string.rep('\1\2\3\4', 5), 3, 2) end,
      'img.rgba: 20 bytes is not 3x2 RGBA (24 bytes)'
    )
  end)

  it('reads a PNG file source size from its header, without loading the pixels', function()
    local path = vim.fn.tempname()
    write_file(path, png(64, 32, 'PIXELS'))

    local source = Img.file(path)
    assert.equal(source.kind, 'file')
    assert.equal(source.path, path)
    assert.equal(source.width, 64)
    assert.equal(source.height, 32)
    assert.is_nil(source.bytes)
    os.remove(path)
  end)

  it('rejects a missing file and a file that is not a PNG', function()
    local path = vim.fn.tempname()
    assert.raises(function() Img.file(path) end, 'img.file: cannot read ' .. path)

    write_file(path, 'GIF89a')
    assert.raises(function() Img.file(path) end, 'img.file: not a PNG')
    os.remove(path)
  end)
end)

describe('img with a terminal that does not read files', function()
  if vim.fn.has 'nvim-0.12' == 0 then return end

  --- @type { says: string, source: fun(path: string): img.Source }[]
  local cases = {
    { says = 'a file source', source = function(path) return Img.file(path) end },
    {
      says = 'an RGBA source',
      source = function() return Img.rgba(string.rep('\1\2\3\4', 6), 3, 2) end,
    },
  }
  for _, case in ipairs(cases) do
    it('sends ' .. case.says .. ' as base64 once the probe finds that out', function()
      local path = vim.fn.tempname()
      write_file(path, png(40, 20, 'FROM-DISK'))
      with_buf({}, function()
        Terminal.with({ remote = false, reply = 'OK', files = false }, function(term)
          assert.equal(Img.available(), true)
          local image = Img.buffer { bufnr = 0 }
          image:update { src = case.source(path), row = 0, col = 0, width = 3, height = 1 }

          local shown = term:visible()
          assert.equal(#shown, 1)
          assert.equal(term.images[shown[1].image].medium, 'd')
          image:delete()
        end)
      end)
      os.remove(path)
    end)
  end
end)

describe('img available, asked about files', function()
  if vim.fn.has 'nvim-0.12' == 0 then return end

  it('waits no longer for a terminal that never answers about files', function()
    Terminal.with({ remote = false, reply = 'OK', files = false }, function()
      local started = vim.uv.hrtime()
      assert.equal(Img.available(), true)
      assert.ok(
        (vim.uv.hrtime() - started) / 1e6 < 500,
        'it answered without waiting out the second'
      )
    end)
  end)

  it('keeps sending pixels through a file to a terminal that reads one', function()
    with_buf({}, function()
      Terminal.with({ remote = false, reply = 'OK' }, function(term)
        assert.equal(Img.available(), true)
        local image = Img.buffer { bufnr = 0 }
        image:update {
          src = Img.rgba(string.rep('\1\2\3\4', 6), 3, 2),
          row = 0,
          col = 0,
          width = 3,
          height = 1,
        }
        assert.equal(term.images[term:visible()[1].image].medium, 't')
        image:delete()
      end)
    end)
  end)
end)

describe('img available when turned off', function()
  it('reports no graphics without asking the terminal', function()
    vim.g.img = false
    local ok, err = pcall(Terminal.with, { remote = false, reply = 'OK' }, function(term)
      assert.equal(Img.available(), false)
      assert.deep_equal(term.writes, {})
    end)
    vim.g.img = nil
    if not ok then error(err, 0) end
  end)
end)

describe('img settings', function()
  it('rejects a vim.g.img that is not a boolean, such as a Vimscript 0', function()
    vim.g.img = 0
    local ok, err = pcall(Img.available)
    vim.g.img = nil
    assert.equal(ok, false)
    assert.contains(tostring(err), 'vim.g.img: expected boolean, got 0')
  end)

  it('rejects a vim.g.img_placeholders that is not a boolean', function()
    vim.g.img_placeholders = 1
    local ok, err = pcall(Img.placeholders)
    vim.g.img_placeholders = nil
    assert.equal(ok, false)
    assert.contains(tostring(err), 'vim.g.img_placeholders: expected boolean, got 1')
  end)
end)

describe('img available where the terminal cannot be asked', function()
  --- The messages `f` echoes, as `{ text, highlight }` pairs.
  --- @param f fun()
  --- @return [string, (integer|string)?][]
  local function echoes(f)
    local saved = vim.api.nvim_echo
    local got = {} --- @type [string, (integer|string)?][]
    vim.api.nvim_echo = function(chunks)
      vim.list_extend(got, chunks)
      return 0
    end
    local ok, err = pcall(f)
    vim.api.nvim_echo = saved
    if not ok then error(err, 0) end
    return got
  end

  it('assumes graphics work and warns once that it could not ask', function()
    local results = {}
    local warnings = echoes(function()
      Terminal.with(
        { remote = false, reply = 'OK', tmux = Terminal.tmux_pane '%21' },
        function() results = { Img.available(), Img.available() } end
      )
    end)
    assert.deep_equal(results, { true, true })
    assert.equal(#warnings, 1)
    assert.equal(warnings[1][2], 'WarningMsg')
    assert.contains(tostring(warnings[1][1]), 'vim.g.img')
  end)

  it('stays quiet when vim.g.img says graphics work', function()
    vim.g.img = true
    local result
    local ok, warnings = pcall(echoes, function()
      Terminal.with(
        { remote = false, reply = 'OK', tmux = Terminal.tmux_pane '%21' },
        function() result = Img.available() end
      )
    end)
    vim.g.img = nil
    if not ok then error(warnings, 0) end
    assert.equal(result, true)
    assert.deep_equal(warnings, {})
  end)

  it('stays quiet where it asks the terminal', function()
    if vim.fn.has 'nvim-0.12' == 0 then return end
    local warnings = echoes(function()
      Terminal.with(
        { remote = false, reply = 'OK' },
        function() assert.equal(Img.available(), true) end
      )
    end)
    assert.deep_equal(warnings, {})
  end)

  it('warns before Neovim 0.12, whatever the environment says', function()
    if vim.fn.has 'nvim-0.12' == 1 then return end
    local warnings = echoes(function()
      Terminal.with(
        { remote = false, reply = 'OK' },
        function() assert.equal(Img.available(), true) end
      )
    end)
    assert.equal(#warnings, 1)
  end)
end)

describe('img available', function()
  -- Neovim reports a terminal's graphics reply through TermResponse from 0.12 on.
  if vim.fn.has 'nvim-0.12' == 0 then return end

  it('reports a terminal that answers the graphics query with OK', function()
    Terminal.with(
      { remote = false, reply = 'OK' },
      function() assert.equal(Img.available(), true) end
    )
  end)

  it('asks the terminal once, and answers later calls without waiting', function()
    Terminal.with({ remote = false, reply = 'OK' }, function(term)
      --- @return integer
      local function queries()
        return #vim.tbl_filter(function(w) return w:find('a=q', 1, true) ~= nil end, term.writes)
      end
      assert.equal(Img.available(), true)
      local asked = queries()
      assert.ok(asked > 0, 'it asked')
      assert.equal(Img.available(), true)
      assert.equal(queries(), asked)
    end)
  end)

  it('rejects a terminal that answers with an error', function()
    Terminal.with(
      { remote = false, reply = 'EINVAL:unsupported' },
      function() assert.equal(Img.available(), false) end
    )
  end)

  it('rejects a terminal that never answers', function()
    Terminal.with({ remote = false }, function() assert.equal(Img.available(), false) end)
  end)
end)

describe('img virtual', function()
  it('uploads the source once and places it for Unicode placeholders', function()
    Terminal.with({ remote = false }, function(term)
      local image = Img.virtual { src = Img.png(png(40, 20)), cols = 4, rows = 2 }

      assert.equal(term.uploads, 1)
      assert.deep_equal(term.virtual, { [image.id] = { cols = 4, rows = 2 } })
      image:delete()
    end)
  end)

  it('uploads new pixels under a new id, and keeps the old image until a redraw', function()
    Terminal.with({ remote = false }, function(term)
      local image = Img.virtual { src = Img.png(png(40, 20)), cols = 4, rows = 2 }
      local old = image.id

      image:update { src = Img.png(png(40, 20, 'next')) }

      assert.equal(image.id ~= old, true)
      assert.equal(image.fg, image.id % 2 ^ 24)
      assert.equal(term.images[image.id].data, png(40, 20, 'next'))
      assert.equal(term.images[old] ~= nil, true)
      assert.deep_equal(term.virtual[image.id], { cols = 4, rows = 2 })
      image:delete()
    end)
  end)

  it('keeps the image through a screen clear, as kitty and Ghostty do', function()
    Terminal.with({ remote = false }, function(term)
      local image = Img.virtual { src = Img.png(png(40, 20)), cols = 4, rows = 2 }

      term:write '\027[2J'
      vim.api.nvim_exec_autocmds('VimResized', {})

      assert.equal(term.uploads, 1)
      assert.deep_equal(term.virtual, { [image.id] = { cols = 4, rows = 2 } })
      image:delete()
    end)
  end)

  it('places a new size without uploading, and deletes the image', function()
    Terminal.with({ remote = false }, function(term)
      local image = Img.virtual { src = Img.png(png(40, 20)), cols = 4, rows = 2 }

      image:update { cols = 6 }
      assert.equal(term.uploads, 1)
      assert.deep_equal(term.virtual, { [image.id] = { cols = 6, rows = 2 } })

      image:delete()
      assert.deep_equal({ term.images, term.virtual }, { {}, {} })
    end)
  end)

  it('sends nothing for an update with the same pixels and box', function()
    Terminal.with({ remote = false }, function(term)
      local image = Img.virtual { src = Img.png(png(40, 20)), cols = 4, rows = 2 }
      local writes = #term.writes

      image:update { src = Img.png(png(40, 20)), cols = 4, rows = 2 }

      assert.equal(#term.writes, writes)
      image:delete()
    end)
  end)

  --- Run `f` with the next image id stubbed to `id`.
  --- @param id integer
  --- @param f fun()
  local function with_id(id, f)
    local new_id = Kitty.new_id
    Kitty.new_id = function() return id end
    local ok, err = pcall(f)
    Kitty.new_id = new_id
    if not ok then error(err, 0) end
  end

  it('names its id and each cell position in its placeholder lines', function()
    Terminal.with({ remote = false }, function()
      with_id(2 * 2 ^ 24 + 42, function()
        local image = Img.virtual { src = Img.png(png(40, 20)), cols = 2, rows = 2 }
        local p = vim.fn.nr2char(0x10EEEE)
        local d0, d1, d2 = vim.fn.nr2char(0x0305), vim.fn.nr2char(0x030D), vim.fn.nr2char(0x030E)

        assert.equal(image.fg, 42)
        assert.deep_equal(image:lines(), {
          p .. d0 .. d0 .. d2 .. p .. d0 .. d1 .. d2,
          p .. d1 .. d0 .. d2 .. p .. d1 .. d1 .. d2,
        })
        image:delete()
      end)
    end)
  end)

  it('encodes up to VIRTUAL_MAX cells a side, and refuses a larger box', function()
    Terminal.with({ remote = false }, function()
      with_id(42, function()
        local max = Img.VIRTUAL_MAX
        local image = Img.virtual { src = Img.png(png(40, 20)), cols = max, rows = 1 }
        local last = vim.fn.nr2char(0x10EEEE)
          .. vim.fn.nr2char(0x0305)
          .. vim.fn.nr2char(0x1D244)
          .. vim.fn.nr2char(0x0305)

        assert.equal(max, 297)
        assert.equal(vim.endswith(assert(image:lines()[1]), last), true)
        assert.equal(pcall(image.update, image, { rows = max + 1 }), false)
        image:delete()
        assert.equal(
          pcall(Img.virtual, { src = Img.png(png(40, 20)), cols = max + 1, rows = 1 }),
          false
        )
      end)
    end)
  end)
end)

describe('img keepalive', function()
  --- The virtual placements a buffer image's upload gets on a terminal.
  --- @param opts table Terminal.with options.
  --- @return table<integer, { cols: integer, rows: integer }>
  local function virtual_after_upload(opts)
    local virtual = {} --- @type table<integer, { cols: integer, rows: integer }>
    with_buf({ 'a' }, function()
      Terminal.with(opts, function(term)
        local image = Img.buffer { bufnr = 0 }
        image:update { src = Img.png(png(40, 20)), row = 0, col = 0, width = 4, height = 2 }
        virtual = vim.deepcopy(term.virtual)
        image:delete()
      end)
    end)
    return virtual
  end

  it(
    'sends no virtual placement to a terminal not known to show placeholders',
    function() assert.deep_equal(virtual_after_upload { remote = false }, {}) end
  )

  it('keeps each upload with a one-cell virtual placement in Ghostty', function()
    local virtual = virtual_after_upload { remote = false, program = 'ghostty' }
    local _, keep = next(virtual)
    assert.equal(vim.tbl_count(virtual), 1)
    assert.deep_equal(keep, { cols = 1, rows = 1 })
  end)
end)

describe('img placeholders', function()
  local window = { rows = 40, cols = 120, width = 1920, height = 1280 }

  -- Neovim reports a terminal's graphics reply through TermResponse from 0.12 on.
  if vim.fn.has 'nvim-0.12' == 0 then return end

  it('reports a terminal whose feature query answers U=1', function()
    Terminal.with(
      { remote = false, reply = 'OK', placeholders = true, window = window },
      function() assert.equal(Img.placeholders(), true) end
    )
  end)

  it('reports Ghostty, which does not answer the feature query', function()
    Terminal.with(
      { remote = false, reply = 'OK', program = 'ghostty', window = window },
      function() assert.equal(Img.placeholders(), true) end
    )
  end)

  it('rejects a terminal that hides its pixel size, where each row would show a seam', function()
    local hidden = { rows = 42, cols = 135, width = 0, height = 0 }
    Terminal.with(
      { remote = false, reply = 'OK', program = 'ghostty', window = hidden },
      function() assert.equal(Img.placeholders(), false) end
    )
  end)

  it('rejects a terminal that answers the feature query like any other', function()
    Terminal.with(
      { remote = false, reply = 'OK', window = window },
      function() assert.equal(Img.placeholders(), false) end
    )
  end)

  it('rejects a terminal it cannot ask, unless vim.g.img_placeholders says yes', function()
    local tmux = {
      remote = false,
      reply = 'OK',
      placeholders = true,
      window = window,
      tmux = Terminal.tmux_pane '%21',
    }
    local results = {}
    local ok, err = pcall(Terminal.with, tmux, function()
      results[1] = Img.placeholders()
      vim.g.img_placeholders = true
      results[2] = Img.placeholders()
    end)
    vim.g.img_placeholders = nil
    if not ok then error(err, 0) end
    assert.deep_equal(results, { false, true })
  end)

  it('turns placeholders off with vim.g.img_placeholders, without asking', function()
    vim.g.img_placeholders = false
    local ok, err = pcall(
      Terminal.with,
      { remote = false, reply = 'OK', placeholders = true, window = window },
      function(term)
        assert.equal(Img.placeholders(), false)
        assert.deep_equal(term.writes, {})
      end
    )
    vim.g.img_placeholders = nil
    if not ok then error(err, 0) end
  end)
end)

describe('img cell size', function()
  it("divides the terminal window's pixels by its cells", function()
    local window = { rows = 40, cols = 120, width = 1920, height = 1280 }
    Terminal.with(
      { remote = false, window = window },
      function() assert.deep_equal({ Img.cell_size() }, { 16, 32 }) end
    )
  end)

  it('falls back to 8x16 when the terminal does not report its pixels', function()
    local window = { rows = 40, cols = 120, width = 0, height = 0 }
    Terminal.with(
      { remote = false, window = window },
      function() assert.deep_equal({ Img.cell_size() }, { 8, 16 }) end
    )
  end)

  -- A GUI that embeds Neovim, or output redirected to a pipe, leaves no
  -- terminal to ask; neither does Windows, which has no such call.
  it("falls back to 8x16 when Neovim's output is not a terminal", function()
    Terminal.with(
      { remote = false },
      function() assert.deep_equal({ Img.cell_size() }, { 8, 16 }) end
    )
  end)

  -- A font-size change resizes the cells without restarting Neovim, so a
  -- size remembered from an earlier call would draw blurry images afterward.
  it('reports a font-size change on the next call', function()
    local window = { rows = 40, cols = 120, width = 1920, height = 1280 }
    Terminal.with({ remote = false, window = window }, function()
      assert.deep_equal({ Img.cell_size() }, { 16, 32 })
      window.rows, window.cols = 32, 96
      assert.deep_equal({ Img.cell_size() }, { 20, 40 })
    end)
  end)

  -- A second vendored copy runs this module again in the same Lua state, so
  -- its C declarations must not redefine the first copy's.
  it('loads a second copy and still reports the cell size', function()
    --- @type unknown
    local saved = package.loaded['img.tty']
    package.loaded['img.tty'] = nil
    --- @type boolean, unknown
    local ok, second = pcall(require, 'img.tty')
    package.loaded['img.tty'] = saved
    if not ok then error(second) end

    local window = second._window()
    assert.ok(
      window == nil or type(window) == 'table',
      'the second copy asks the kernel for its window'
    )

    local real_window = second._window
    second._window = function() return { rows = 40, cols = 120, width = 1920, height = 1280 } end
    assert.deep_equal({ second.cell_size() }, { 16, 32 })
    second._window = real_window
  end)
end)

describe('img in tmux', function()
  it(
    'turns on passthrough for its pane, wraps every message, and offsets puts by the pane',
    function()
      with_buf({}, function()
        local tmux = Terminal.tmux_pane '%11'
        Terminal.with({ remote = false, tmux = tmux }, function(term)
          local bytes = png(40, 20, 'PIXELS')
          local image = Img.buffer { bufnr = 0 }
          image:update { src = Img.png(bytes), row = 0, col = 0, width = 4, height = 2 }

          assert.equal(tmux.option, 'on')
          local shown = term:visible()
          assert.equal(#shown, 1)
          assert.equal(shown[1].data, bytes)
          assert.deep_equal({ shown[1].row, shown[1].col }, { 1 + tmux.top, 1 + tmux.left })
          image:delete()
        end)
      end)
    end
  )

  --- Show one image inside `tmux`, then run img's exit handler.
  --- @param tmux spec.Tmux
  --- @param before_exit? fun()
  local function show_then_exit(tmux, before_exit)
    with_buf({}, function()
      Terminal.with({ remote = false, tmux = tmux }, function()
        local image = Img.buffer { bufnr = 0 }
        image:update { src = Img.png(png(40, 20)), row = 0, col = 0, width = 4, height = 2 }
        image:delete()
        if before_exit then before_exit() end
        vim.api.nvim_exec_autocmds('VimLeave', {})
      end)
    end)
  end

  it('unsets the pane option on exit when the pane had none of its own', function()
    local tmux = Terminal.tmux_pane '%12'
    show_then_exit(tmux)
    assert.is_nil(tmux.option)
  end)

  it("restores the pane's own value on exit", function()
    local tmux = Terminal.tmux_pane '%13'
    tmux.option = 'off'
    show_then_exit(tmux)
    assert.equal(tmux.option, 'off')
  end)

  it('leaves passthrough alone when the pane already allows it', function()
    local tmux = Terminal.tmux_pane '%14'
    tmux.inherited = 'all'
    show_then_exit(tmux)
    assert.is_nil(tmux.option)
    for _, call in ipairs(tmux.calls) do
      assert.not_equal(call[1], 'set', 'no tmux option was changed')
    end
  end)

  it('keeps a value someone else set while Neovim ran', function()
    local tmux = Terminal.tmux_pane '%15'
    show_then_exit(tmux, function() tmux.option = 'all' end)
    assert.equal(tmux.option, 'all')
  end)

  it('deletes its images on exit before it turns passthrough back off', function()
    with_buf({}, function()
      local tmux = Terminal.tmux_pane '%17'
      Terminal.with({ remote = false, tmux = tmux }, function(term)
        Img.buffer({ bufnr = 0 })
          :update { src = Img.png(png(40, 20)), row = 0, col = 0, width = 4, height = 2 }
        assert.equal(#term:visible(), 1)

        -- Every exit handler runs, in Neovim's order, as on a real exit.
        vim.api.nvim_exec_autocmds('VimLeavePre', {})
        vim.api.nvim_exec_autocmds('VimLeave', {})
        assert.is_nil(tmux.option)
        assert.deep_equal(term.images, {})
      end)
    end)
  end)

  it('assumes the terminal supports graphics, since tmux keeps its reply', function()
    -- The terminal would answer, but tmux keeps the reply, so a query would
    -- always look like a terminal without the protocol.
    Terminal.with({ remote = false, reply = 'OK', tmux = Terminal.tmux_pane '%20' }, function(term)
      assert.equal(Img.available(), true)
      for _, write in ipairs(term.writes) do
        assert.equal(write:find('a=q', 1, true), nil, 'a query went to the terminal')
      end
    end)
  end)

  it('counts a status line at the top in the pane offset', function()
    with_buf({}, function()
      local tmux = Terminal.tmux_pane '%16'
      tmux.status_position = 'top'
      Terminal.with({ remote = false, tmux = tmux }, function(term)
        local image = Img.buffer { bufnr = 0 }
        image:update { src = Img.png(png(40, 20)), row = 0, col = 0, width = 4, height = 2 }
        assert.equal(term:visible()[1].row, 1 + tmux.top + 1)
        image:delete()
      end)
    end)
  end)
end)

describe('img under floats', function()
  --- Whether two screen rectangles share a cell.
  --- @param a { row: integer, col: integer, rows: integer, cols: integer }
  --- @param b { row: integer, col: integer, rows: integer, cols: integer }
  --- @return boolean
  local function overlap(a, b)
    return a.row < b.row + b.rows
      and b.row < a.row + a.rows
      and a.col < b.col + b.cols
      and b.col < a.col + a.cols
  end

  it(
    'leaves out the cells a float covers, each piece showing its own part of the source',
    function()
      with_buf({}, function()
        Terminal.with({ remote = false }, function(term)
          local win = vim.api.nvim_get_current_win()
          local origin = vim.fn.screenpos(win, 1, 1)
          local image = Img.window { win = win }
          -- 10x4 cells over a 100x40 source: 10 pixels per cell each way.
          image:update {
            src = Img.png(png(100, 40)),
            row = 0,
            col = 0,
            width = 10,
            height = 4,
            under_floats = true,
          }

          -- A 4x2 float over the box's top-right corner.
          local float = vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), false, {
            relative = 'win',
            win = win,
            row = 0,
            col = 6,
            width = 4,
            height = 2,
          })
          image:update {}
          local covered = { row = origin.row, col = origin.col + 6, rows = 2, cols = 4 }

          local cells = 0
          for _, piece in ipairs(term:visible()) do
            assert.equal(overlap(piece, covered), false, 'a piece paints over the float')
            cells = cells + piece.rows * piece.cols
            -- Each piece crops the source where it sits in the box.
            assert.deep_equal({ piece.x, piece.y, piece.w, piece.h }, {
              (piece.col - origin.col) * 10,
              (piece.row - origin.row) * 10,
              piece.cols * 10,
              piece.rows * 10,
            })
          end
          assert.equal(cells, 10 * 4 - 4 * 2, 'every uncovered cell is shown once')
          assert.equal(term.uploads, 1, 'the pieces share one upload')

          vim.api.nvim_win_close(float, true)
          image:delete()
        end)
      end)
    end
  )

  --- Open a float on window `win`, given `row`, `col`, and its size.
  --- @param win integer
  --- @param config vim.api.keyset.win_config
  --- @return integer
  local function open_float(win, config)
    return vim.api.nvim_open_win(
      vim.api.nvim_create_buf(false, true),
      false,
      vim.tbl_extend('keep', config, { relative = 'win', win = win })
    )
  end

  --- The number of cells the shown pieces cover.
  --- @param term spec.Terminal
  --- @return integer
  local function shown_cells(term)
    local cells = 0
    for _, piece in ipairs(term:visible()) do
      cells = cells + piece.rows * piece.cols
    end
    return cells
  end

  it("leaves out a float's border and winbar along with its text", function()
    with_buf({}, function()
      Terminal.with({ remote = false }, function(term)
        local win = vim.api.nvim_get_current_win()
        local origin = vim.fn.screenpos(win, 1, 1)
        -- One text row plus a winbar inside a border: 5x4 cells from (0, 5).
        local float =
          open_float(win, { row = 0, col = 5, width = 3, height = 2, border = 'single' })
        vim.wo[float].winbar = 'bar'
        local image = Img.window { win = win }
        image:update {
          src = Img.png(png(100, 40)),
          row = 0,
          col = 0,
          width = 10,
          height = 4,
          under_floats = true,
        }

        local covered = { row = origin.row, col = origin.col + 5, rows = 4, cols = 5 }
        for _, piece in ipairs(term:visible()) do
          assert.equal(overlap(piece, covered), false, 'a piece paints over the float')
        end
        assert.equal(shown_cells(term), 10 * 4 - 4 * 5)
        vim.api.nvim_win_close(float, true)
        image:delete()
      end)
    end)
  end)

  it('inside a float, leaves out only the floats stacked above that float', function()
    with_buf({}, function()
      Terminal.with({ remote = false }, function(term)
        local host = vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), false, {
          relative = 'editor',
          row = 2,
          col = 2,
          width = 20,
          height = 6,
          zindex = 50,
        })
        local origin = vim.fn.screenpos(host, 1, 1)
        -- Both overlap the image's left half; only the higher one covers it.
        local above = open_float(host, { row = 0, col = 0, width = 2, height = 2, zindex = 60 })
        local below = open_float(host, { row = 2, col = 0, width = 2, height = 2, zindex = 40 })

        local image = Img.window { win = host }
        image:update {
          src = Img.png(png(100, 40)),
          row = 0,
          col = 0,
          width = 10,
          height = 4,
          under_floats = true,
        }

        local covered = { row = origin.row, col = origin.col, rows = 2, cols = 2 }
        for _, piece in ipairs(term:visible()) do
          assert.equal(overlap(piece, covered), false, 'a piece paints over the higher float')
        end
        assert.equal(shown_cells(term), 10 * 4 - 2 * 2, 'the lower float covers nothing')
        for _, win in ipairs { above, below, host } do
          vim.api.nvim_win_close(win, true)
        end
      end)
    end)
  end)

  it(
    'leaves out nothing for a hidden float, or for a buffer image a float does not reach',
    function()
      with_buf({ 'one', 'two', 'three', 'four', 'five', 'six' }, function()
        Terminal.with({ remote = false }, function(term)
          local win = vim.api.nvim_get_current_win()
          local hidden = open_float(win, { row = 0, col = 0, width = 4, height = 2, hide = true })
          local elsewhere = open_float(win, { row = 4, col = 0, width = 4, height = 2 })
          local image = Img.buffer { bufnr = 0 }
          image:update {
            src = Img.png(png(100, 40)),
            row = 0,
            col = 0,
            width = 10,
            height = 4,
            under_floats = true,
          }

          assert.equal(#term:visible(), 1)
          assert.equal(shown_cells(term), 10 * 4)
          vim.api.nvim_win_close(hidden, true)
          vim.api.nvim_win_close(elsewhere, true)
          image:delete()
        end)
      end)
    end
  )

  it('leaves out every float from an editor image, which belongs to no window', function()
    with_buf({}, function()
      Terminal.with({ remote = false }, function(term)
        local float = vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), false, {
          relative = 'editor',
          row = 0,
          col = 0,
          width = 4,
          height = 2,
        })
        local image = Img.editor {}
        image:update {
          src = Img.png(png(100, 40)),
          row = 0,
          col = 0,
          width = 10,
          height = 4,
          under_floats = true,
        }

        for _, piece in ipairs(term:visible()) do
          assert.equal(overlap(piece, { row = 1, col = 1, rows = 2, cols = 4 }), false)
        end
        assert.equal(shown_cells(term), 10 * 4 - 4 * 2)
        vim.api.nvim_win_close(float, true)
        image:delete()
      end)
    end)
  end)

  it('stays under floats unless under_floats is false', function()
    with_buf({}, function()
      Terminal.with({ remote = false }, function(term)
        local win = vim.api.nvim_get_current_win()
        local float = open_float(win, { row = 0, col = 6, width = 4, height = 2 })
        local image = Img.window { win = win }

        image:update { src = Img.png(png(100, 40)), row = 0, col = 0, width = 10, height = 4 }
        assert.equal(shown_cells(term), 10 * 4 - 4 * 2)

        image:update { under_floats = false }
        assert.equal(#term:visible(), 1)
        assert.equal(shown_cells(term), 10 * 4)

        vim.api.nvim_win_close(float, true)
        image:delete()
      end)
    end)
  end)
end)

describe('img on a kitty terminal', function()
  it('uploads the image and shows all of it at the projected screen cell', function()
    with_buf({}, function()
      Terminal.with({ remote = false }, function(term)
        local bytes = png(40, 20, 'PIXELS')
        local image = Img.buffer { bufnr = 0 }
        image:update { src = Img.png(bytes), row = 0, col = 0, width = 4, height = 2 }

        local shown = term:visible()
        assert.equal(#shown, 1)
        assert.equal(shown[1].data, bytes)
        assert.deep_equal(
          { shown[1].row, shown[1].col, shown[1].cols, shown[1].rows },
          { 1, 1, 4, 2 }
        )
        assert.deep_equal({ shown[1].x, shown[1].y, shown[1].w, shown[1].h }, { 0, 0, 40, 20 })

        image:delete()
        assert.deep_equal(term:visible(), {})
      end)
    end)
  end)

  it('sends the pixels as chunked base64 when the terminal is remote', function()
    with_buf({}, function()
      Terminal.with({ remote = true }, function(term)
        -- Large enough to need several chunks.
        local bytes = png(40, 20, string.rep('PIXELS', 2000))
        local image = Img.buffer { bufnr = 0 }
        image:update { src = Img.png(bytes), row = 0, col = 0, width = 4, height = 2 }

        local shown = term:visible()
        assert.equal(#shown, 1)
        assert.equal(shown[1].data, bytes)
        assert.equal(term.images[shown[1].image].medium, 'd')
        image:delete()
      end)
    end)
  end)

  it('moves the image with a new put, without uploading it again', function()
    with_buf({ 'one', 'two', 'three' }, function()
      Terminal.with({ remote = false }, function(term)
        local image = Img.buffer { bufnr = 0 }
        image:update { src = Img.png(png(40, 20)), row = 0, col = 0, width = 4, height = 2 }
        image:update { row = 1 }

        local shown = term:visible()
        assert.equal(#shown, 1)
        assert.equal(shown[1].row, 2)
        assert.equal(term.uploads, 1)
        image:delete()
      end)
    end)
  end)

  it('shows new pixels under a new upload before deleting the old one', function()
    with_buf({}, function()
      Terminal.with({ remote = false }, function(term)
        local image = Img.buffer { bufnr = 0 }
        image:update {
          src = Img.png(png(40, 20, 'FRAME-0')),
          row = 0,
          col = 0,
          width = 4,
          height = 2,
        }
        local old_id = term:visible()[1].image

        -- Deleting the old image first would let the terminal paint one frame
        -- with nothing there, which reads as a flicker during animation.
        local before = #term.writes
        image:update { src = Img.png(png(40, 20, 'FRAME-1')) }
        local writes = vim.list_slice(term.writes, before + 1)
        local put_at, delete_at
        for at, w in ipairs(writes) do
          if w:find('a=p', 1, true) then put_at = put_at or at end
          if w:find('d=I', 1, true) and w:find('i=' .. old_id .. '[,;\27]') then delete_at = at end
        end
        assert.ok(
          put_at and delete_at and put_at < delete_at,
          'the new put precedes the old delete'
        )

        local shown = term:visible()
        assert.equal(#shown, 1)
        assert.equal(shown[1].data, png(40, 20, 'FRAME-1'))
        assert.is_nil(term.images[old_id])
        image:delete()
      end)
    end)
  end)

  it('does not upload again when a new source holds the same bytes', function()
    with_buf({}, function()
      Terminal.with({ remote = false }, function(term)
        local image = Img.buffer { bufnr = 0 }
        image:update { src = Img.png(png(40, 20, 'SAME')), row = 0, col = 0, width = 4, height = 2 }
        image:update { src = Img.png(png(40, 20, 'SAME')) }

        assert.equal(term.uploads, 1)
        assert.equal(#term:visible(), 1)
        image:delete()
      end)
    end)
  end)

  it('uploads a file source again only after the file changes', function()
    local path = vim.fn.tempname()
    write_file(path, png(40, 20, 'BEFORE'))

    with_buf({}, function()
      Terminal.with({ remote = false }, function(term)
        local image = Img.buffer { bufnr = 0 }
        image:update { src = Img.file(path), row = 0, col = 0, width = 4, height = 2 }
        image:update { src = Img.file(path) }
        assert.equal(term.uploads, 1)

        -- A different size, so the change shows even when the clock has not ticked.
        write_file(path, png(40, 20, 'AFTER, LONGER'))
        image:update { src = Img.file(path) }
        assert.equal(term.uploads, 2)
        assert.equal(term:visible()[1].data, png(40, 20, 'AFTER, LONGER'))
        image:delete()
      end)
    end)
    os.remove(path)
  end)

  it('uploads once for every window showing the buffer, and puts once per window', function()
    with_buf({}, function()
      Terminal.with({ remote = false }, function(term)
        local image = Img.buffer { bufnr = 0 }
        image:update { src = Img.png(png(40, 20)), row = 0, col = 0, width = 4, height = 2 }

        local win2 = vim.api.nvim_open_win(0, false, { split = 'right', win = 0 })
        image:update {}
        assert.equal(term.uploads, 1)
        assert.equal(#term:visible(), 2)

        vim.api.nvim_win_close(win2, true)
        image:update {}
        assert.equal(#term:visible(), 1)
        assert.equal(term.uploads, 1)
        image:delete()
      end)
    end)
  end)

  it('crops the rows of a buffer image that scrolled above the window', function()
    local lines = {}
    for i = 1, 20 do
      lines[i] = 'line ' .. i
    end
    with_buf(lines, function()
      Terminal.with({ remote = false }, function(term)
        local win = vim.api.nvim_get_current_win()
        local image = Img.buffer { bufnr = 0 }
        image:update { src = Img.png(png(40, 40)), row = 0, col = 0, width = 4, height = 4 }

        -- Two of the image's four rows are now above the window's first line.
        vim.fn.winrestview { topline = 3, lnum = 3 }
        image:update {}

        local top = vim.fn.screenpos(win, 3, 1)
        local shown = term:visible()
        assert.equal(#shown, 1)
        assert.deep_equal(
          { shown[1].row, shown[1].col, shown[1].cols, shown[1].rows },
          { top.row, top.col, 4, 2 }
        )
        assert.deep_equal({ shown[1].x, shown[1].y, shown[1].w, shown[1].h }, { 0, 20, 40, 20 })
        image:delete()
      end)
    end)
  end)

  it('crops a buffer image at the bottom of its window instead of painting past it', function()
    with_buf({ '1', '2', '3', '4', '5', '6', '7', '8' }, function()
      Terminal.with({ remote = false }, function(term)
        local win = vim.api.nvim_get_current_win()
        --- @diagnostic disable-next-line: deprecated -- nvim_win_resize needs Neovim 0.13
        vim.api.nvim_win_set_height(win, 5)
        local image = Img.buffer { bufnr = 0 }
        -- Line 4 is the window's fourth row, so two of the four rows fit.
        image:update { src = Img.png(png(40, 40)), row = 3, col = 0, width = 4, height = 4 }

        local shown = term:visible()
        assert.equal(#shown, 1)
        assert.deep_equal(
          { shown[1].row, shown[1].rows, shown[1].y, shown[1].h },
          { vim.fn.screenpos(win, 4, 1).row, 2, 0, 20 }
        )
        image:delete()
      end)
    end)
  end)

  it('crops the columns of a buffer image scrolled off the left edge', function()
    with_buf({ string.rep('x', 200) }, function()
      Terminal.with({ remote = false }, function(term)
        local win = vim.api.nvim_get_current_win()
        vim.wo[win].wrap = false
        local image = Img.buffer { bufnr = 0 }
        image:update { src = Img.png(png(40, 40)), row = 0, col = 0, width = 4, height = 4 }

        vim.fn.winrestview { leftcol = 2, col = 10 }
        image:update {}

        local origin = vim.fn.screenpos(win, 1, 3)
        local shown = term:visible()
        assert.equal(#shown, 1)
        assert.deep_equal(
          { shown[1].col, shown[1].cols, shown[1].x, shown[1].w },
          { origin.col, 2, 20, 20 }
        )
        image:delete()
      end)
    end)
  end)

  it('does not paint until both a source and a box are present', function()
    with_buf({}, function()
      Terminal.with({ remote = false }, function(term)
        local image = Img.buffer { bufnr = 0 }
        image:update { src = Img.png(png(40, 20)) }
        assert.equal(#term.writes, 0)

        image:update { row = 0, col = 0, width = 4, height = 2 }
        assert.equal(#term:visible(), 1)
        image:delete()
      end)
    end)
  end)

  it('keeps exactly one image alive across sustained frame updates', function()
    with_buf({}, function()
      Terminal.with({ remote = false }, function(term)
        local image = Img.buffer { bufnr = 0 }
        image:update {
          src = Img.png(png(40, 20, 'FRAME-0')),
          row = 0,
          col = 0,
          width = 4,
          height = 2,
        }
        for i = 1, 20 do
          image:update { src = Img.png(png(40, 20, 'FRAME-' .. i)) }
          assert.equal(vim.tbl_count(term.images), 1, 'one image alive after frame ' .. i)
        end
        assert.equal(term:visible()[1].data, png(40, 20, 'FRAME-20'))
        image:delete()
      end)
    end)
  end)

  it('stacks by zindex, including when it changes after mount', function()
    with_buf({}, function()
      Terminal.with({ remote = false }, function(term)
        local image = Img.buffer { bufnr = 0 }
        image:update {
          src = Img.png(png(40, 20)),
          row = 0,
          col = 0,
          width = 4,
          height = 2,
          zindex = 5,
        }
        assert.equal(term:visible()[1].z, 5)

        image:update { zindex = 9 }
        assert.equal(term:visible()[1].z, 9)
        image:delete()
      end)
    end)
  end)

  it('stops painting after delete', function()
    with_buf({}, function()
      Terminal.with({ remote = false }, function(term)
        local image = Img.buffer { bufnr = 0 }
        image:update { src = Img.png(png(40, 20)), row = 0, col = 0, width = 4, height = 2 }
        image:delete()

        local count = #term.writes
        image:update { src = Img.png(png(40, 20, 'OTHER')), row = 1 }
        assert.equal(#term.writes, count)
        assert.deep_equal(term.images, {})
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
      local ok, err = pcall(function() Img.buffer({ bufnr = 0 }):delete() end)
      vim.api.nvim_create_autocmd = real_create
      if not ok then error(err) end

      assert.ok(#created > 0, 'the image listens for events')
      for _, id in ipairs(created) do
        for _, autocmd in ipairs(vim.api.nvim_get_autocmds {}) do
          assert.not_equal(autocmd.id, id, 'autocmd ' .. id .. ' leaked past delete')
        end
      end
    end)
  end)

  it('anchors a window image to the window text area', function()
    with_buf({ 'one', 'two', 'three' }, function()
      Terminal.with({ remote = false }, function(term)
        local win = vim.api.nvim_get_current_win()
        local origin = vim.fn.screenpos(win, 1, 1)
        local image = Img.window { win = win }
        image:update { src = Img.png(png(40, 20)), row = 1, col = 2, width = 4, height = 2 }

        local shown = term:visible()
        assert.deep_equal({ shown[1].row, shown[1].col }, { origin.row + 1, origin.col + 2 })
        image:delete()
      end)
    end)
  end)

  it('keeps a window image fixed when the window scrolls', function()
    with_buf({ 'one', 'two', 'three', 'four', 'five' }, function()
      Terminal.with({ remote = false }, function(term)
        local win = vim.api.nvim_get_current_win()
        local image = Img.window { win = win }
        image:update { src = Img.png(png(40, 20)), row = 0, col = 0, width = 2, height = 1 }
        local placed = term:visible()[1]

        vim.api.nvim_win_set_cursor(win, { 5, 0 })
        vim.cmd 'normal! zt'
        image:update {}

        local moved = term:visible()[1]
        assert.deep_equal({ moved.row, moved.col }, { placed.row, placed.col })
        image:delete()
      end)
    end)
  end)

  it('crops a window image at the edge of the window text area', function()
    with_buf({ 'one' }, function()
      Terminal.with({ remote = false }, function(term)
        local win = vim.api.nvim_get_current_win()
        local height = vim.api.nvim_win_get_height(win)
        local image = Img.window { win = win }
        -- The last text row plus three rows below the window.
        image:update {
          src = Img.png(png(40, 40)),
          row = height - 1,
          col = 0,
          width = 4,
          height = 4,
        }

        local shown = term:visible()
        assert.equal(#shown, 1)
        assert.deep_equal({ shown[1].rows, shown[1].y, shown[1].h }, { 1, 0, 10 })

        image:update { row = height }
        assert.deep_equal(term:visible(), {})
        image:delete()
      end)
    end)
  end)

  it('anchors an editor image to the screen grid and keeps it across tabs', function()
    with_buf({}, function()
      Terminal.with({ remote = false }, function(term)
        local image = Img.editor {}
        image:update { src = Img.png(png(40, 20)), row = 3, col = 5, width = 4, height = 2 }
        assert.deep_equal({ term:visible()[1].row, term:visible()[1].col }, { 4, 6 })

        vim.cmd 'tabnew'
        image:update {}
        assert.equal(#term:visible(), 1, 'the editor image stays on the grid')
        vim.cmd 'tabclose'
        image:delete()
      end)
    end)
  end)

  it('deletes a window image when its window closes', function()
    with_buf({}, function()
      Terminal.with({ remote = false }, function(term)
        local win = vim.api.nvim_open_win(0, false, { split = 'right', win = 0 })
        local image = Img.window { win = win }
        image:update { src = Img.png(png(40, 20)), row = 0, col = 0, width = 2, height = 1 }
        assert.equal(#term:visible(), 1)

        vim.api.nvim_win_close(win, true)
        assert.deep_equal(term.images, {})
      end)
    end)
  end)

  it('deletes every image on exit', function()
    with_buf({}, function()
      Terminal.with({ remote = false }, function(term)
        Img.buffer({ bufnr = 0 })
          :update { src = Img.png(png(40, 20)), row = 0, col = 0, width = 4, height = 2 }
        Img.window({ win = 0 })
          :update { src = Img.png(png(40, 20, 'OTHER')), row = 2, col = 0, width = 2, height = 1 }
        assert.equal(#term:visible(), 2)

        vim.api.nvim_exec_autocmds('VimLeavePre', {})
        assert.deep_equal(term.images, {})
        assert.deep_equal(term.placements, {})
      end)
    end)
  end)

  it('keeps the images of two copies of the library apart', function()
    with_buf({ 'one', 'two' }, function()
      Terminal.with({ remote = false }, function(term)
        local first = Img.buffer { bufnr = 0 }
        first:update {
          src = Img.png(png(40, 20, 'FIRST')),
          row = 0,
          col = 0,
          width = 4,
          height = 1,
        }
        local Copy = load_copy()
        local second = Copy.buffer { bufnr = 0 }
        second:update {
          src = Copy.png(png(40, 20, 'SECOND')),
          row = 1,
          col = 0,
          width = 4,
          height = 1,
        }

        local shown = vim.tbl_map(function(p) return p.data end, term:visible())
        assert.deep_equal(shown, { png(40, 20, 'FIRST'), png(40, 20, 'SECOND') })
        first:delete()
        second:delete()
      end)
    end)
  end)

  it('compresses raw pixels sent to a remote terminal', function()
    with_buf({}, function()
      Terminal.with({ remote = true }, function(term)
        local bytes = string.rep('\10\20\30\255', 40 * 20)
        local image = Img.buffer { bufnr = 0 }
        image:update { src = Img.rgba(bytes, 40, 20), row = 0, col = 0, width = 4, height = 2 }

        local shown = term:visible()
        assert.equal(shown[1].data, bytes)
        local uploaded = term.images[shown[1].image]
        assert.deep_equal({ uploaded.medium, uploaded.compressed }, { 'd', true })
        image:delete()
      end)
    end)
  end)

  it('uploads an RGBA source as raw pixels with its size', function()
    with_buf({}, function()
      Terminal.with({ remote = false }, function(term)
        local bytes = string.rep('\10\20\30\255', 6)
        local image = Img.buffer { bufnr = 0 }
        image:update { src = Img.rgba(bytes, 3, 2), row = 0, col = 0, width = 3, height = 1 }

        local shown = term:visible()
        assert.equal(#shown, 1)
        assert.equal(shown[1].data, bytes)
        local uploaded = term.images[shown[1].image]
        assert.deep_equal({ uploaded.format, uploaded.width, uploaded.height }, { 32, 3, 2 })
        image:delete()
      end)
    end)
  end)

  for _, case in ipairs {
    { remote = false, medium = 'f', says = 'lets a local terminal read a file source itself' },
    { remote = true, medium = 'd', says = 'sends a file source as base64 to a remote terminal' },
  } do
    it(case.says, function()
      local path = vim.fn.tempname()
      local bytes = png(40, 20, 'FROM-DISK')
      write_file(path, bytes)

      with_buf({}, function()
        Terminal.with({ remote = case.remote }, function(term)
          local image = Img.buffer { bufnr = 0 }
          image:update { src = Img.file(path), row = 0, col = 0, width = 4, height = 2 }

          local shown = term:visible()
          assert.equal(#shown, 1)
          assert.equal(shown[1].data, bytes)
          assert.equal(term.images[shown[1].image].medium, case.medium)
          image:delete()
        end)
      end)
      -- The terminal reads a `t=f` file but never deletes it.
      assert.equal(vim.uv.fs_stat(path) ~= nil, true)
      os.remove(path)
    end)
  end
end)

describe('img options', function()
  --- An options table built loosely, since each case passes a bad one.
  --- @param t table
  --- @return table
  local function loose(t) return t end

  --- @type { call: string, run: fun(opts: table) }[]
  local cases = {
    { call = 'img.buffer', run = function(opts) Img.buffer(opts) end },
    { call = 'img.window', run = function(opts) Img.window(opts) end },
    { call = 'img.editor', run = function(opts) Img.editor(opts) end },
  }
  for _, case in ipairs(cases) do
    it(('%s rejects an option it does not know'):format(case.call), function()
      with_buf({}, function()
        assert.raises(
          function() case.run(loose { bufnr = 0, buffer = 0 }) end,
          case.call .. ' opts: .buffer: unexpected key'
        )
      end)
    end)
  end

  it('image:update rejects an option it does not know', function()
    with_buf({}, function()
      local image = Img.buffer { bufnr = 0 }
      local ok, err = pcall(image.update, image, loose { row = 0, colum = 0 })
      image:delete()
      assert.equal(ok, false)
      assert.contains(tostring(err), 'image:update opts: .colum: unexpected key')
    end)
  end)

  it('image:update rejects a width that is not an integer', function()
    with_buf({}, function()
      local image = Img.buffer { bufnr = 0 }
      local ok, err = pcall(image.update, image, loose { width = '3' })
      image:delete()
      assert.equal(ok, false)
      assert.contains(tostring(err), 'image:update opts: .width: expected integer, got "3"')
    end)
  end)

  it('img.virtual rejects a source that is not one', function()
    Terminal.with({ remote = false }, function()
      assert.raises(
        function() Img.virtual(loose { src = 'pixels', cols = 4, rows = 2 }) end,
        'img.virtual opts: .src: expected img.Source'
      )
    end)
  end)

  it('virtual:update rejects an option it does not know', function()
    Terminal.with({ remote = false }, function()
      local image = Img.virtual { src = Img.png(png(40, 20)), cols = 4, rows = 2 }
      local ok, err = pcall(image.update, image, loose { columns = 6 })
      image:delete()
      assert.equal(ok, false)
      assert.contains(tostring(err), 'virtual:update opts: .columns: unexpected key')
    end)
  end)
end)
