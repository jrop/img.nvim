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
- `mise run test` — run the specs against Neovim nightly (the only version with
  `vim.ui.img`)
- `mise run test:version [--coverage] <version>` — run the specs against one
  Neovim version, which mise installs first (`nightly` is refreshed when its tag
  moves)
- `mise run test:coverage` — run the nightly specs with line coverage
- `mise run ci` — `fmt:check` → `lint` → `test`

The specs run on test.nvim's own runner, so the suite needs no Lua, luarocks,
or busted install. Run one spec file, or narrow by case name, by invoking the
vendored file directly:

```sh
mise exec vfox:jdx/vfox-neovim@nightly -- nvim --clean -l lua/img/vendor/test.lua spec/img_spec.lua
mise exec vfox:jdx/vfox-neovim@nightly -- nvim --clean -l lua/img/vendor/test.lua --filter 'tab switch'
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
- **`lua/img/vendor/test.lua`** — test.nvim (spec API, assertions, child-nvim
  RPC harness, runner, and coverage), vendored by `nvim-bundle` from
  `nvim-bundle.json`. The file is generated and stylua-ignored, so change the
  pin and run `nvim-bundle install` rather than editing it. Specs import the
  spec API from it, i.e., `describe`, `it`, and `assert` are locals, not
  busted globals. Its `assert.deep_equal` takes `(got, want)`.

The canvas, PNG encoder, bitmap text, and camera math live in `canvas.nvim`.
The combined demo lives in that repository under `examples/canvas.lua`; it uses
this repository as a development dependency for placement. The dependency points
one way only: this repository's tests never locate or load canvas.nvim, and they
never load a downstream consumer.

## Test environment

The host (test runner) nvim does not dispatch `WinScrolled`, so the viewport
spec runs in a child `nvim --headless --embed` via the vendored `test.Nvim`
harness. The child has a real event loop driven by RPC, so viewport autocmds fire
naturally.

Two scheduling details shape those tests:

1. `screenpos` is only valid on an RPC round-trip after the buffer is created.
2. `WinScrolled` callbacks run on the round-trip after the one that scrolls.

Assertions therefore read state in a chunk distinct from the one that caused
the move. Every `Nvim:run` closure is `string.dump`'d with no upvalues, so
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
