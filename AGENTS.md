# img.nvim - Agent Development Guide

## Project

Neovim image placement in plain Lua:

- **`lua/img.lua`** translates a buffer-, window-, or editor-anchored image
  (0-based row/col plus a screen-cell box) into kitty graphics placements.
- **`lua/img/placement.lua`** supplies the three slot resolvers, which crop a
  box to the region it may paint in.
- **`lua/img/kitty.lua`** writes the protocol's messages to the terminal.
- **`lua/img/source.lua`** checks the pixels a caller names.
- **`lua/img/tty.lua`** reads the terminal's cell size in pixels.

It supports Neovim 0.10 and newer, and talks to the terminal itself rather than
through `vim.ui.img`, so it can crop: an image partly scrolled out of a window
shows the part still inside it.

The canvas, color, font, and math modules moved to the separate `canvas.nvim`
project, which lives in a sibling checkout at `../canvas.nvim`. This repository
does not require canvas, and canvas does not require this repository; only the
combined demo in canvas.nvim uses both.

The repository is a library, not a plugin; it is meant to be vendored.

## Commands

The scripts are in `nvelope.json`, and [mise](https://mise.jdx.dev) installs the
tools they use, `nvl` included:

- `nvl run fmt` — format with `nvl fmt`
- `nvl run fmt:check` — check formatting
- `nvl run lint` — type-check with `nvl check`
- `nvl run test` — run the specs against the Neovim that `mise.toml` pins
- `nvl run test:all` — run the specs against 0.10.4, 0.11.7, 0.12.6,
  0.13.0, and nightly
- `nvl run test:coverage` — run the specs with line coverage of `lua/`
- `nvl run --neovim <version> test` — run the specs against one
  Neovim version, which `nvl` installs first
- `nvl run ci` — `fmt:check` → `lint` → `test:all`

`nvl test` runs the specs, each file in a Neovim of its own, so the suite needs no
Lua, luarocks, or busted install. Run one spec file, or narrow by case name, with:

```sh
nvl run --neovim nightly test -- spec/img_spec.lua
nvl run --neovim nightly test -- --filter 'tab switch'
```

## Branches and releases

- `src` holds what people write. Work there, and open pull requests against it.
- Git ignores what `nvl` makes, i.e., `lua/img/types.lua`. Run
  `nvl install` after a clone, a pull, or a switch of branches.
- `master` holds the releases, which is what users install. Each of its commits is
  a complete copy that `nvl publish` makes: Lua 5.1, with the vendored and generated
  files, and without the specs. Never commit to it by hand.
- The source uses syntax that only the LuaJIT of Neovim 0.13 and later loads: `const`,
  `?.`, `??`, `continue`, `+=`, ternaries (`a ? b : c`), and short functions (`x -> x.id`).
  A release is plain Lua, so `nvl run test:all` tests that on the older versions, with
  `--lower`. Three rules are easy to miss:
  - Nothing below a `const` in its block can declare its name again, not even a
    parameter. If something does, keep the `local`.
  - A short function returns its value. Write `|| -> do close() end` for a callback of
    one statement that must return nothing, and `function` for a longer one.
  - A method call in the middle of a ternary needs parentheses: `a ? (b:c()) : d`.
- `nvl publish <version> --dry-run` shows a release, and without `--dry-run` makes the
  commit and its tags. It does not push. Only the maintainer releases.

## Architecture

- **`lua/img.lua`** — placement facade: `available`, `cell_size`, `png`, `rgba`, `file`,
  `buffer`, `window`, `editor`, `update`, `delete`, and `placeholders` and
  `virtual` for images shown through Unicode placeholder cells the caller writes. It owns the
  slot-to-placement map, uploads a source once per change, and puts on every
  projection.
- **`lua/img/placement.lua`** — `buffer`, `window`, and `editor` slot resolvers.
  Each takes an `img.Box`, finds where the whole image would be on screen and
  the region it may paint in, and returns their overlap with the matching
  source rectangle. With `under_floats`, it also subtracts the floats stacked
  above the image's window, so one box can become several pieces. Resolvers
  return the pieces grouped by window (or `editor`), and the facade numbers
  them, so a piece that stays keeps its placement.
- **`lua/img/kitty.lua`** — the protocol messages (upload, put, delete, query)
  and the one write path to the terminal. It also picks how pixels travel: as a
  file the terminal reads when it is local, or as base64 over SSH, with raw
  pixels zlib-compressed through the system zlib. Image ids count up from a
  random start, so vendored copies do not collide. Inside tmux,
  it wraps each write for passthrough, offsets puts by the pane's position, and
  sets and restores the pane's `allow-passthrough`.
- **`lua/img/tty.lua`** — the terminal window's geometry: `cell_size`, read
  from the window size the kernel holds (`ioctl(TIOCGWINSZ)` through the FFI).
  Neovim's UI keeps CSI 16 t replies to itself, so `TermResponse` never sees
  them. `_window` is the one system call, which the specs replace.
- **`lua/img/source.lua`** — the `img.Source` constructors, which check the
  bytes and record the pixel size that cropping needs.
- **`examples/img.lua`** — a runnable demo (`:luafile %`) of a buffer image
  that crops on scroll and an animated window badge, using inline RGBA.
- **`examples/minimap.lua`** — a runnable code minimap of its own source, drawn
  as a window image from treesitter highlight colors.
- **`spec/terminal.lua`** — a fake kitty terminal. It parses what img writes
  into uploaded images and placements, so specs assert what is on screen. With
  `Terminal.with { window = { rows, cols, width, height } }`, it reports that
  window size in cells and pixels; without `window`, Neovim's output is not a
  terminal. With `Terminal.with { tmux = Terminal.tmux_pane(id) }`, it also
  stands in for one tmux pane: the `tmux` CLI's answers, passthrough unwrapping, and the pane's
  `allow-passthrough` option.
- **`spec/img_spec.lua`** — host-side sources, uploads, cropping, partial
  updates, window/editor anchors, the terminal probe, and lifecycle tests.
- **`spec/img_copies_spec.lua`** — child-nvim tests that load img twice, as two
  plugins that vendor it do. Every handler and decoration provider must belong
  to one copy, so name none of them with a fixed string.
- **`spec/img_viewport_spec.lua`** — child-nvim tests for real window geometry,
  the pass after each redraw, cropping on a real scroll, terminal resizes, tab switches, window placements, and
  buffer-wipe cleanup.
- **`nvl.test`** — the spec API and the assertions, which `nvl` supplies while it
  runs the specs. `describe`, `it`, and `assert` are locals, not busted globals.
  `assert.deep_equal` takes `(got, want)`.

The canvas, PNG encoder, bitmap text, and camera math live in `canvas.nvim`.
The combined demo lives in that repository under `examples/canvas.lua`; it uses
this repository as a development dependency for placement. The dependency points
one way only: this repository's tests never locate or load canvas.nvim, and they
never load a downstream consumer.

## Test environment

`img` projects every image in one pass after each redraw, and the host (test
runner) nvim never redraws. So any spec that depends on the pass running by
itself, rather than on an explicit `update`, belongs in the viewport spec. That
spec runs in a child `nvim --headless --embed` via the vendored `test.Nvim`
harness, which redraws its screen and has a real event loop driven by RPC.

Two scheduling details shape those tests:

1. `screenpos` is only valid on an RPC round-trip after the buffer is created.
2. The child redraws, and so runs the pass, on the round-trip after the one
   that moved the text, unless that chunk calls `redraw` itself. The child's
   terminal stubs `nvim_ui_send` on every version, so the pass runs at the end
   of the redraw, and again on the next event-loop turn, as it does on 0.12 and
   later. A child with no UI attached never settles a new float's position, so
   a spec cannot show that second pass correcting one.

Assertions therefore read state in a chunk distinct from the one that caused
the move. Every `Nvim:run` closure is `string.dump`'d with no upvalues, so
shared state lives in child globals.

The whole suite is self-contained. There is no search for a sibling checkout
and no optional describe that disappears on a fresh clone.

## Conventions

- LuaJIT; do **not** use goto.
- `nvl fmt`: single quotes, no call parentheses for simple statements, 2-space
  indent, 100-column width, sorted requires.
- 0-based `row`/`col` input for `img`, matching extmarks and the Neovim buffer
  API. The meaning of the cell depends on the placement: a buffer position, a
  window text-area offset, or an editor-grid offset.
- `img`'s `update` is a partial merge: omitted fields stay unchanged. Removing
  an image is `delete()`, not an update with an empty source.
- `img` owns the placement-to-window map and the pass after each redraw, so callers
  only state the current cell and box.
- Keep the package boundary: do not add canvas, color, font, or math modules
  here. `img` consumes PNG bytes, raw RGBA, or a PNG path; it never renders or
  decodes them.
- The specs set `SSH_CONNECTION`, `TMUX`, and `TMUX_PANE` through
  `Terminal.with`, so no spec depends on the shell that runs the suite, even one
  inside tmux.
