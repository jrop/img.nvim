--- Load a second copy of img, as a second plugin that vendors it would.
--- @return img
return function()
  local saved = {} --- @type table<string, unknown>
  for name, value in pairs(package.loaded --[[@as table<string, unknown>]]) do
    if name == 'img' or name:match '^img%.' then
      saved[name], package.loaded[name] = value, nil
    end
  end
  local copy = require 'img'
  for name in pairs(package.loaded) do
    if name == 'img' or name:match '^img%.' then package.loaded[name] = nil end
  end
  for name, value in pairs(saved) do
    package.loaded[name] = value
  end
  return copy
end
