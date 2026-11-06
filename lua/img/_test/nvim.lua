---@diagnostic disable: global-in-non-module

--- Nvim remote-control helper for the child-nvim specs.
---
--- Spawns `nvim --headless --embed` with RPC on stdio. The child has a real
--- event loop driven by RPC, so viewport autocmds (`WinScrolled`,
--- `WinResized`, `TabNew`, ...) fire naturally there even though the host
--- busted runner never dispatches them.
---
--- Each `exec_func` closure is serialized with `string.dump`, so upvalues are
--- NOT preserved. Shared state lives in child globals.
--- @class img._test.Nvim
--- @field jobid integer
--- @field chan integer
local Nvim = {}
Nvim.__index = Nvim

--- @param opts? { columns?: integer, rows?: integer, rtp?: string }
--- @return img._test.Nvim
function Nvim.start(opts)
  opts = opts or {}
  --- @cast opts { columns?: integer, rows?: integer, rtp?: string }
  --- @type img._test.Nvim
  local self = setmetatable({}, Nvim)

  --- @type string[]
  local argv = { vim.v.argv[1], '--headless', '--embed', '-n', '-u', 'NORC' }
  if opts.columns then
    vim.list_extend(argv, { '--cmd', ('set columns=%d'):format(opts.columns) })
  end
  if opts.rows then vim.list_extend(argv, { '--cmd', ('set lines=%d'):format(opts.rows) }) end

  local jobid = vim.fn.jobstart(argv, {
    rpc = true,
    env = { NVIM_TEST = 'true' },
  })
  if jobid <= 0 then error('jobstart failed: ' .. jobid, 2) end
  self.jobid = jobid
  -- With rpc=true the job-id IS the channel-id.
  self.chan = jobid

  if
    not vim.wait(
      1000,
      function() return pcall(vim.rpcrequest, self.chan, 'nvim_get_api_info') end,
      10
    )
  then
    vim.fn.jobstop(jobid)
    error('child nvim never became ready', 2)
  end

  -- Repo root, so `require 'img'` resolves inside the child.
  local rtp = opts.rtp or vim.fn.getcwd()
  self:request('nvim_command', 'set rtp+=' .. vim.fn.escape(rtp, ' '))

  return self
end

--- @param method string
--- @param ... any
function Nvim:request(method, ...) return vim.rpcrequest(self.chan, method, ...) end

--- @param method string
--- @param ... any
function Nvim:notify(method, ...) vim.rpcnotify(self.chan, method, ...) end

--- Type keys into the child nvim, auto-translating key notation.
--- @param keys string
function Nvim:input(keys)
  local translated = self:request('nvim_replace_termcodes', keys, true, true, true)
  return self:request('nvim_input', translated)
end

--- Execute a Lua function inside the child process.
---
--- Dispatches on function arity:
--- - **0 params** — sync: runs via `rpcrequest`, returns the result directly.
---   Use a `function(...)` with `local x = ...` when arguments are needed.
--- - **1 param** — async: receives a `done` callback.
--- @param f function
--- @param cb? fun(results: any)
--- @param ... any
--- @return any
function Nvim:exec_func(f, cb, ...)
  local inf = debug.getinfo(f, 'u')
  local nparams = inf and inf.nparams or 0

  if nparams == 0 then
    return self:request(
      'nvim_exec_lua',
      'local f = ...; return assert(loadstring(f))(select(2, ...))',
      { string.dump(f), ... }
    )
  elseif nparams == 1 then
    _G.assert(
      type(cb) == 'function',
      ('exec_func: async function (arity 1) requires a callback, got %s'):format(type(cb))
    )

    _G.___async_cb_registry = _G.___async_cb_registry or {}
    _G.___async_cb_counter = (_G.___async_cb_counter or 0) + 1
    local cb_id = _G.___async_cb_counter
    _G.___async_cb_registry[cb_id] = function(results)
      _G.___async_cb_registry[cb_id] = nil
      if cb then cb(results) end
    end

    self:notify(
      'nvim_exec_lua',
      [[
        local code, cb_id = ...
        local fn = assert(loadstring(code))
        local done = function(results)
          vim.rpcrequest(
            1,
            'nvim_exec_lua',
            '_G.___async_cb_registry[' .. tostring(cb_id) .. '](...)',
            { results }
          )
        end
        fn(done)
      ]],
      { string.dump(f), cb_id }
    )
    return nil
  else
    error('exec_func: function must have arity 0 (sync) or 1 (async), got ' .. nparams)
  end
end

--- Drain scheduled child work.
--- @param ms? integer  safety cap for the drain (default 1000)
function Nvim:drain(ms)
  self:exec_func(function(...)
    local util = require 'img._test.util'
    util.drain(...)
  end, nil, ms)
end

function Nvim:stop()
  pcall(vim.fn.jobstop, self.jobid)
  self.jobid = -1
end

return Nvim
