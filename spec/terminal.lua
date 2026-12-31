--- A fake kitty terminal for the specs.
---
--- It parses the bytes img sends into the state a real terminal would hold:
--- uploaded images and where each placement shows which part of one. Specs then
--- assert what is on screen rather than which escape sequences were written, so
--- they survive changes to how a message is encoded.
---
--- Like a real terminal, it reads `t=f` and `t=t` uploads from disk and deletes a
--- `t=t` file once read.

local Kitty = require 'img.kitty'
local Tty = require 'img.tty'
local types = require 'img.types'
--- @type table
local ffi = require 'ffi'

ffi.cdef [[
  int spec_zlib_uncompress(uint8_t *dest, unsigned long *destLen,
                           const uint8_t *source, unsigned long sourceLen)
    __asm__("uncompress");
]]
--- The host's zlib, found by the names `img.kitty` tries, or nil when the host has none.
--- @type ffi.namespace*?
local zlib
for _, name in ipairs { 'z', 'libz.so.1' } do
  --- @type boolean, table
  local ok, lib = pcall(ffi.load, name)
  if ok then
    zlib = lib
    break
  end
end

--- @param bytes string
--- @param size integer The decompressed size, which raw pixels always state.
--- @return string
local function inflate(bytes, size)
  assert(zlib, 'a compressed upload needs the host zlib to inflate it')
  --- @type table
  local out = ffi.new('uint8_t[?]', size)
  --- @type integer[]
  local len = ffi.new('unsigned long[1]', size)
  assert(zlib.spec_zlib_uncompress(out, len, bytes, #bytes) == 0, 'corrupt zlib payload')
  return ffi.string(out, len[0])
end

--- @class spec.TerminalImage
--- @field format integer The `f` key: 100 for PNG, 32 for RGBA.
--- @field medium string The `t` key: d, f, or t.
--- @field width? integer The `s` key, for raw pixels.
--- @field height? integer The `v` key, for raw pixels.
--- @field compressed boolean Whether the payload was zlib-compressed (`o=z`).
--- @field data string The decoded pixel bytes.
--- @field path? string The file a `t=f` or `t=t` upload named.

--- @class spec.TerminalShown: spec.TerminalPlacement
--- @field data string The pixel bytes of the image.

--- @class spec.TerminalPlacement
--- @field image integer
--- @field row integer 1-based screen row, from the cursor position before the put.
--- @field col integer
--- @field cols integer
--- @field rows integer
--- @field x integer Source rectangle, in source pixels.
--- @field y integer
--- @field w integer
--- @field h integer
--- @field z integer

--- The tmux between Neovim and the terminal, as far as img can see it: one pane's
--- `allow-passthrough` option and the `tmux` CLI answers about that pane.
--- @class spec.Tmux
--- @field pane string The pane id, as in `$TMUX_PANE`.
--- @field top integer `#{pane_top}`.
--- @field left integer `#{pane_left}`.
--- @field status string `#{status}`: on, off, or a number of status lines.
--- @field status_position string `#{status-position}`: top or bottom.
--- @field option? string The pane's own `allow-passthrough`; nil when unset.
--- @field inherited string The value the pane inherits when it has none of its own.
--- @field calls string[][] Every `tmux` command run, without the leading `tmux`.

--- @class spec.Terminal
--- @field images table<integer, spec.TerminalImage>
--- @field placements table<string, spec.TerminalPlacement> Keyed by "image:placement".
--- @field virtual table<integer, { cols: integer, rows: integer }> Virtual placements for Unicode placeholders, by image.
--- @field writes string[] Every write, in order.
--- @field uploads integer Completed uploads, counting re-uploads of the same pixels.
--- @field reply? string What the terminal answers a query with; nil stays silent.
--- @field files boolean Whether it reads pixels from files; without, it ignores uploads and queries that name one.
--- @field placeholders boolean Whether it answers a feature query for Unicode placeholders, as kitty 0.50 does; without, it answers that query like any other, as Ghostty does.
--- @field tmux? spec.Tmux Set when Neovim runs inside tmux.
--- @field pending? { keys: table<string, string>, payload: string[] } A chunked upload in progress.
local Terminal = {}
Terminal.__index = Terminal

--- @param reply? string
--- @return spec.Terminal
function Terminal.new(reply)
  return setmetatable({
    images = {},
    placements = {},
    virtual = {},
    writes = {},
    uploads = 0,
    pending = nil,
    reply = reply,
    files = true,
    placeholders = false,
  }, Terminal)
end

--- @param control string
--- @return table<string, string>
local function parse_control(control)
  local keys = {}
  for key, value in control:gmatch '(%a)=([^,]*)' do
    keys[key] = value
  end
  return keys
end

--- @param path string
--- @return string
local function read(path)
  local f = assert(io.open(path, 'rb'), 'terminal cannot read ' .. path)
  local data = f:read '*a'
  f:close()
  return data
end

--- @param value? string
--- @return integer
local function int(value) return types.check(tonumber(value), 'integer', 'a number key') end

--- @param keys table<string, string>
--- @param payload string
function Terminal:_transmit(keys, payload)
  -- Only the first chunk carries the keys; later chunks only carry `m`.
  if keys.a then self.pending = { keys = keys, payload = {} } end
  local pending = assert(self.pending, 'chunk without a first chunk')
  table.insert(pending.payload, payload)
  if keys.m == '1' then return end
  self.pending = nil

  local first = pending.keys
  if not self.files and (first.t or 'd') ~= 'd' then return end
  local decoded = vim.base64.decode(table.concat(pending.payload))
  --- @type spec.TerminalImage
  local image = {
    format = int(first.f),
    medium = first.t or 'd',
    width = first.s and int(first.s),
    height = first.v and int(first.v),
    compressed = first.o == 'z',
    data = decoded,
  }
  if image.medium ~= 'd' then
    image.path = decoded
    image.data = read(decoded)
    if image.medium == 't' then os.remove(decoded) end
  elseif image.compressed then
    image.data = inflate(decoded, int(first.s) * int(first.v) * 4)
  end
  -- New pixels under an id replace the image, and kitty drops its placements.
  local id = int(first.i)
  if self.images[id] then self:_delete { d = 'I', i = first.i } end
  self.images[id] = image
  self.uploads = self.uploads + 1
end

--- @param keys table<string, string>
--- @param cursor { row: integer, col: integer }
function Terminal:_put(keys, cursor)
  local id = int(keys.i)
  -- A real terminal ignores such a put, which would hide an ordering bug.
  if not self.images[id] then error('put for image ' .. id .. ' that was never uploaded') end
  if keys.U == '1' then
    self.virtual[id] = { cols = int(keys.c), rows = int(keys.r) }
    return
  end
  self.placements[assert(keys.i) .. ':' .. assert(keys.p)] = {
    image = id,
    row = cursor.row,
    col = cursor.col,
    cols = int(keys.c),
    rows = int(keys.r),
    x = int(keys.x),
    y = int(keys.y),
    w = int(keys.w),
    h = int(keys.h),
    z = int(keys.z),
  }
end

--- @param keys table<string, string>
function Terminal:_delete(keys)
  local id = assert(keys.i)
  if keys.d == 'I' then
    self.images[int(id)] = nil
    self.virtual[int(id)] = nil
    for key in pairs(self.placements) do
      if vim.startswith(key, id .. ':') then self.placements[key] = nil end
    end
    return
  end
  assert(keys.d == 'i' and keys.p, 'unexpected delete ' .. vim.inspect(keys))
  self.placements[id .. ':' .. keys.p] = nil
end

--- Clear the screen the way Ghostty does: every visible placement goes, and an
--- image left with no placement goes with it, pixels included, so a later put of
--- its id finds nothing. Kitty and Ghostty both leave virtual placements out of
--- every clear, so an image with one keeps its pixels. Images without a
--- placement survive.
function Terminal:_clear()
  for _, placement in pairs(self.placements) do
    if not self.virtual[placement.image] then self.images[placement.image] = nil end
  end
  self.placements = {}
end

--- What tmux forwards to the terminal from one write: the payloads of its
--- passthrough sequences, with their doubled ESCs undone. tmux consumes
--- everything else itself, and forwards nothing while passthrough is off.
--- @param tmux spec.Tmux
--- @param s string
--- @return string
local function passthrough(tmux, s)
  if (tmux.option or tmux.inherited) == 'off' then return '' end
  local out = {}
  local at = 1
  while true do
    local start = s:find('\027Ptmux;', at, true)
    if not start then break end
    local i = start + 7
    -- An escaped ESC is doubled, so a lone ESC before a backslash ends the sequence.
    while i <= #s do
      local c, n = s:sub(i, i), s:sub(i + 1, i + 1)
      if c == '\027' and n == '\027' then
        table.insert(out, '\027')
        i = i + 2
      elseif c == '\027' and n == '\\' then
        break
      else
        table.insert(out, c)
        i = i + 1
      end
    end
    at = i + 2
  end
  return table.concat(out)
end

--- Answer one `tmux` command the way tmux would for this pane.
--- @param tmux spec.Tmux
--- @param args string[] The command without the leading `tmux`.
--- @return { code: integer, stdout: string }
local function run_tmux(tmux, args)
  table.insert(tmux.calls, args)
  local cmd = table.concat(args, ' ')
  local target = ' -t ' .. tmux.pane .. ' allow-passthrough'
  if cmd == 'show -pv' .. target then return { code = 0, stdout = (tmux.option or '') .. '\n' } end
  if cmd == 'show -Apv' .. target then
    return { code = 0, stdout = (tmux.option or tmux.inherited) .. '\n' }
  end
  if cmd == 'set -pu' .. target then
    tmux.option = nil
    return { code = 0, stdout = '' }
  end
  local value = cmd:match('^set %-p' .. vim.pesc(target) .. ' (%a+)$')
  if value then
    tmux.option = value
    return { code = 0, stdout = '' }
  end
  if args[1] == 'display' and args[2] == '-p' and args[4] == tmux.pane then
    local out = (args[5] or '')
      :gsub('#{pane_top}', tostring(tmux.top))
      :gsub('#{pane_left}', tostring(tmux.left))
      :gsub('#{status}', tmux.status)
      :gsub('#{status%-position}', tmux.status_position)
    return { code = 0, stdout = out .. '\n' }
  end
  error('fake tmux does not know: tmux ' .. cmd)
end

--- Feed one write to the terminal.
---
--- A put is one write that moves the cursor and then sends the command, so the
--- cursor position in the same write is where the put lands.
--- @param s string
function Terminal:write(s)
  table.insert(self.writes, s)
  if self.tmux then s = passthrough(self.tmux, s) end
  if s:find('\027[2J', 1, true) then self:_clear() end
  local row, col = s:match '\027%[(%d+);(%d+)H'
  local cursor = { row = row and int(row) or 1, col = col and int(col) or 1 }
  for control, payload in s:gmatch '\027_G([^;\027]*);?([^\027]*)\027\\' do
    local keys = parse_control(control)
    local action = keys.a or 't'
    if action == 't' then
      self:_transmit(keys, payload)
    elseif action == 'p' then
      self:_put(keys, cursor)
    elseif action == 'd' then
      self:_delete(keys)
    elseif
      action == 'q'
      and self.reply
      and not self.tmux
      and (self.files or (keys.t or 'd') == 'd')
    then
      -- Neovim reports a terminal's reply through TermResponse, after the write
      -- returns, and strips the reply's closing ESC \ first. tmux keeps the
      -- reply to itself, even for a query it passed through.
      local features = self.placeholders and keys.e == 'T' and keys.U == '1' and ',e=T,U=1' or ''
      local sequence = ('\027_Gi=%s%s;%s'):format(keys.i, features, self.reply)
      vim.schedule(
        function()
          vim.api.nvim_exec_autocmds('TermResponse', { data = { sequence = sequence } })
        end
      )
    end
  end
end

--- Every placement, sorted top to bottom, then left to right, with its image.
--- @return spec.TerminalShown[]
function Terminal:visible()
  local list = {}
  for _, placement in pairs(self.placements) do
    table.insert(
      list,
      vim.tbl_extend('force', placement, { data = assert(self.images[placement.image]).data })
    )
  end
  table.sort(list, function(a, b)
    if a.row ~= b.row then return a.row < b.row end
    return a.col < b.col
  end)
  return list
end

--- Route img's writes into a fresh terminal while `f` runs.
---
--- `remote` sets the SSH variables img reads to decide whether the terminal can
--- read its files, so a spec never depends on the shell that runs the suite.
--- `window` is the size the terminal reports for its window, in cells and in
--- pixels; without it, Neovim's output is not a terminal at all, which is also
--- what the suite would see if it asked for real.
--- `tmux` puts Neovim inside a tmux pane whose CLI answers from that table;
--- without it, `$TMUX` is cleared, so a suite run from tmux still talks to the
--- terminal directly.
--- `program` is `$TERM_PROGRAM`, cleared without it, so a suite run from Ghostty
--- does not count as Ghostty.
--- @param opts { remote: boolean, reply?: string, files?: boolean, placeholders?: boolean, program?: string, tmux?: spec.Tmux, window?: img.tty.Window }
--- @param f fun(term: spec.Terminal)
function Terminal.with(opts, f)
  local term = Terminal.new(opts.reply)
  term.tmux = opts.tmux
  term.files = opts.files ~= false
  term.placeholders = opts.placeholders == true
  local saved_send, saved_system = vim.api.nvim_ui_send, vim.system
  local saved_window = Tty._window
  Kitty._reads_files, Kitty._supported, Kitty._placeholders = nil, nil, nil
  require('img')._warned = false
  Tty._window = function() return opts.window end
  local env_keys = { 'SSH_CONNECTION', 'SSH_TTY', 'TMUX', 'TMUX_PANE', 'TERM_PROGRAM' }
  local saved_env = {}
  for _, key in ipairs(env_keys) do
    saved_env[key] = vim.env[key]
  end

  vim.api.nvim_ui_send = function(s) term:write(s) end
  vim.env.SSH_CONNECTION = opts.remote and '10.0.0.1 2222 10.0.0.2 22' or nil
  vim.env.SSH_TTY = nil
  vim.env.TMUX = opts.tmux and '/tmp/tmux-501/default,1234,0' or nil
  vim.env.TMUX_PANE = opts.tmux and opts.tmux.pane or nil
  vim.env.TERM_PROGRAM = opts.program
  if opts.tmux then
    local tmux = opts.tmux
    vim.system = function(cmd)
      assert(cmd[1] == 'tmux', 'only tmux is faked: ' .. table.concat(cmd, ' '))
      local result = run_tmux(tmux, vim.list_slice(cmd, 2))
      --- @diagnostic disable-next-line: unchecked-cast A fake: img only waits for the process.
      return { wait = function() return result end } --[[@as vim.SystemObj]]
    end
  end

  local ok, err = pcall(f, term)
  vim.api.nvim_ui_send, vim.system = saved_send, saved_system
  Tty._window = saved_window
  for _, key in ipairs(env_keys) do
    vim.env[key] = saved_env[key]
  end
  if not ok then error(err, 0) end
end

--- A fake tmux pane with passthrough off, as tmux ships it.
--- @param pane string
--- @return spec.Tmux
function Terminal.tmux_pane(pane)
  return {
    pane = pane,
    top = 5,
    left = 10,
    status = 'on',
    status_position = 'bottom',
    inherited = 'off',
    calls = {},
  }
end

return Terminal
