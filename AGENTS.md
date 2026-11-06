# img.nvim - Agent Development Guide

## Project

Neovim image placement in plain Lua:

- **`lua/img.lua`** translates a buffer-, window-, or editor-anchored image
  (0-based row/col plus a screen-cell box) into `vim.ui.img` placements.
- **`lua/img/placement.lua`** supplies the three slot resolvers.

The canvas, color, font, and math modules moved to the separate `canvas.nvim`
project, which lives in a sibling checkout at `../canvas.nvim`. This repository
does not require canvas, and canvas does not require this repository; only the
combined demo in canvas.nvim uses both.

The repository is a library, not a plugin; it is meant to be vendored.

## Commands

All tasks use `mise`:

- `mise run fmt` — format with stylua
- `mise run fmt:check` — check formatting
- `mise run lint` — type-check with `emmylua_check` (warnings are errors)
- `mise run test` — run busted against Neovim nightly (the only version with
  `vim.ui.img`)
- `mise run test:all` — currently nightly only
- `mise run test:coverage` — test with luacov
- `mise run ci` — `fmt:check` → `lint` → `test:all`

Run one spec file directly after `mise run test:prepare`:

```sh
eval $(nvimv env nightly)
busted spec/img_spec.lua
```

## Architecture

- **`lua/img.lua`** — placement facade: `available`, `buffer`, `window`,
  `editor`, `new`, `update`, `delete`.
- **`lua/img/placement.lua`** — `buffer`, `window`, and `editor` slot resolvers.
  They return screen cells; the facade owns the placement map and drawing loop.
- **`spec/img_spec.lua`** — host-side placement calls, partial updates, source
  resolution, window/editor anchors, clipping, and lifecycle tests.
- **`spec/img_viewport_spec.lua`** — child-nvim tests for real window geometry,
  `WinScrolled`, tab switches, window placements, and buffer-wipe cleanup.
- **`lua/img/_test/`** — child-nvim RPC harness and helpers.
- **`library/busted`** — a git submodule of LuaCATS/busted, providing busted type
  stubs for the Lua language server (stylua-ignored). Initialize it after cloning
  with `git submodule update --init --recursive`.

The canvas, PNG encoder, bitmap text, and camera math live in `canvas.nvim`.
The combined demo lives in that repository under `examples/canvas.lua`; it uses
this repository as a development dependency for placement. The dependency points
one way only: this repository's tests never locate or load canvas.nvim, and they
never load a downstream consumer.

## Test environment

The host (busted runner) nvim does not dispatch `WinScrolled`, so the viewport
spec runs in a child `nvim --headless --embed` via `lua/img/_test/nvim.lua`.
The child has a real event loop driven by RPC, so viewport autocmds fire
naturally.

Two scheduling details shape those tests:

1. `screenpos` is only valid on an RPC round-trip after the buffer is created.
2. `WinScrolled` callbacks run on the round-trip after the one that scrolls.

Assertions therefore read state in a chunk distinct from the one that caused
the move. Every `exec_func` closure is `string.dump`'d with no upvalues, so
shared state lives in child globals.

The whole suite is self-contained. There is no search for a sibling checkout
and no optional describe that disappears on a fresh clone.

## Conventions

- LuaJIT; do **not** use goto.
- Stylua: single quotes, no call parentheses for simple statements, 2-space
  indent, 100-column width, sorted requires.
- 0-based `row`/`col` input for `img`, matching extmarks and the Neovim buffer
  API. The meaning of the cell depends on the placement: a buffer position, a
  window text-area offset, or an editor-grid offset.
- `img`'s `update` is a partial merge: omitted fields stay unchanged. Removing
  an image is `delete()`, not an update with an empty source.
- `img` owns the placement-to-window map and the viewport autocmds, so callers
  only state the current cell and box.
- Keep the package boundary: do not add canvas, color, font, or math modules
  here. `img` consumes PNG bytes or a path; it never renders them.
