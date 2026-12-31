--- @diagnostic disable: undefined-field

--- Two copies of img in one Neovim, as two plugins that vendor it load them.
--- Each case runs in a child nvim, so no copy outlives its case.
local Test = require 'nvl.test'
local describe, it = Test.describe, Test.it
local before_each, after_each = Test.before_each, Test.after_each
local assert = Test.assert
local Nvim = require('nvl.test.neovim').Nvim

describe('two copies of img', function()
  --- @type nvl.test.Nvim
  local nv

  before_each(function()
    nv = Nvim.start { rows = 20, columns = 60 }
    nv:run(function(...)
      --- @type string
      local spec_dir = ...
      _G.Terminal = dofile(spec_dir .. '/terminal.lua')
      --- @type fun(): img
      _G.load_copy = dofile(spec_dir .. '/load_copy.lua')
      _G.term = _G.Terminal.new()
      vim.api.nvim_ui_send = function(s) _G.term:write(s) end
      vim.env.SSH_CONNECTION, vim.env.SSH_TTY = nil, nil
      vim.env.TMUX, vim.env.TMUX_PANE = nil, nil
      vim.env.TERM_PROGRAM = nil

      local lines = {}
      for i = 1, 60 do
        lines[i] = 'line ' .. i
      end
      vim.api.nvim_buf_set_lines(0, 0, -1, false, lines)

      --- Show a 40x20 PNG at a 0-based buffer row, with one copy of img.
      --- @param Img img
      --- @param row integer
      function _G.show(Img, row)
        local png = '\137PNG\r\n\26\n\0\0\0\13IHDR\0\0\0\40\0\0\0\20'
        local image = Img.buffer { bufnr = 0 }
        image:update { src = Img.png(png), row = row, col = 0, width = 4, height = 1 }
        return image
      end
    end, vim.fn.getcwd() .. '/spec')
  end)
  after_each(function() nv:stop() end)

  --- @return integer[]
  local function visible_rows()
    return nv:run(function()
      return vim.tbl_map(function(p) return p.row end, _G.term:visible())
    end)
  end

  it('both move their images with a scroll', function()
    nv:run(function()
      _G.show(require 'img', 4)
      _G.show(_G.load_copy(), 6)
    end)
    assert.deep_equal(visible_rows(), { 5, 7 })

    nv:input '<C-e>'
    nv:drain()
    assert.deep_equal(visible_rows(), { 4, 6 })
  end)

  it('both delete their images on exit', function()
    nv:run(function()
      _G.show(require 'img', 4)
      _G.show(_G.load_copy(), 6)
      vim.api.nvim_exec_autocmds('VimLeavePre', {})
    end)
    assert.deep_equal(nv:run(function() return vim.tbl_count(_G.term.images) end), 0)
  end)

  it('both upload their pixels again after a terminal resize', function()
    nv:run(function()
      _G.first = _G.show(require 'img', 4)
      _G.second = _G.show(_G.load_copy(), 6)
      vim.api.nvim_exec_autocmds('VimResized', {})
      _G.first:update()
      _G.second:update()
    end)
    assert.equal(nv:run(function() return _G.term.uploads end), 4)
  end)

  it('both delete their images in tmux before passthrough goes back off', function()
    local after_exit = nv:run(function()
      local Terminal = _G.Terminal --- @type spec.Terminal
      local tmux = Terminal.tmux_pane '%1'
      local left
      Terminal.with({ remote = false, tmux = tmux }, function(term)
        _G.show(require 'img', 4)
        _G.show(_G.load_copy(), 6)
        vim.api.nvim_exec_autocmds('VimLeavePre', {})
        vim.api.nvim_exec_autocmds('VimLeave', {})
        left = vim.tbl_count(term.images)
      end)
      return { images = left, passthrough = tmux.option or 'unset' }
    end)
    assert.deep_equal(after_exit, { images = 0, passthrough = 'unset' })
  end)
end)
