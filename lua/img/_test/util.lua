---@diagnostic disable: global-in-non-module

--- Helpers shared by the child-nvim specs.
---
--- Each `exec_func` closure is a separate child-side chunk, `string.dump`'d
--- with no upvalues. Nothing survives between calls except child globals, so
--- the helpers here are `require`d from inside each closure body.
--- @class img._test.util
local M = {}

--- Create a scratch buffer, optionally with lines, optionally focused.
--- @param opts? { focus?: boolean, lines?: string[], listed?: boolean }
--- @return integer bufnr
function M.scratch_buf(opts)
  opts = opts or {}
  local bufnr = vim.api.nvim_create_buf(not not opts.listed, true)
  if not opts.listed then
    vim.bo[bufnr].buftype = 'nofile'
    vim.bo[bufnr].bufhidden = 'wipe'
    vim.bo[bufnr].buflisted = false
  end
  ---@diagnostic disable-next-line: need-check-nil
  if opts.lines then vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, opts.lines) end
  ---@diagnostic disable-next-line: need-check-nil
  if opts.focus then vim.api.nvim_set_current_buf(bufnr) end
  return bufnr
end

--- Flush scheduled work.
---
--- A plain `vim.wait(ms, function() return false end)` always burns its full
--- timeout. The work being flushed here is `vim.schedule`'d, and scheduled
--- callbacks run FIFO, so queueing a sentinel after the drain call means the
--- sentinel cannot run until all previously scheduled work has run. `ms` is
--- only a safety cap.
--- @param ms? integer  timeout cap (default 1000)
function M.drain(ms)
  local done = false
  vim.schedule(function() done = true end)
  vim.wait(ms or 1000, function() return done end, 1)
end

return M
