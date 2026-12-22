local M = {}

--- The source of the types module that the calling build script writes: a
--- checker for each class that a check through that module names. Only
--- `nvl build` implements it, so a script returns its result:
---
--- ```lua
--- -- lua/<name>/types.build.lua
--- return require('img.vendor.nvl.types').generate()
--- ```
--- @return string
function M.generate() error('img.vendor.nvl.types.generate runs only inside nvl build', 2) end

return M
