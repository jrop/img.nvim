# Features

## Placement

- A plugin shows an image at a buffer position, in every window that shows the
  buffer (consumer: startup.nvim; owner: jrop).
- The image stays with its text as lines and characters are added or removed
  around it, whether the plugin names a row and column or an extmark of its
  own (consumer: startup.nvim; owner: jrop).
- A plugin shows an image at a fixed offset inside one window's text area
  (consumers: minimap.nvim, the canvas.nvim demos; owner: jrop).
- A plugin shows an image at a fixed offset on the editor screen, across tab
  switches (consumer: the canvas.nvim smear demo; owner: jrop).
- An image never paints outside the window it belongs to, and stays under
  floating windows unless the plugin asks it not to (consumers: startup.nvim,
  minimap.nvim; owner: jrop).
- Images stack in a chosen order among themselves and against text (consumers:
  the canvas.nvim demos; owner: jrop).
- In a terminal that shows Unicode placeholders, a plugin shows an image in
  text it puts in the buffer, so the terminal moves the image with the text
  and hides it under floats.

## Sources

- A plugin supplies pixels as PNG bytes, raw RGBA, or a PNG file path
  (consumers: startup.nvim, canvas.nvim; owner: jrop).
- A plugin learns the terminal's cell size in pixels, so its image shows one
  image pixel per screen pixel (consumers: startup.nvim, canvas.nvim; owner:
  jrop).

## Terminals

- Images work in kitty-protocol terminals, over SSH, and inside tmux (owner:
  jrop).
- Images come back after a terminal resize clears the screen (Ghostty deletes
  the images it showed when it clears).
- In a terminal that shows Unicode placeholders, images come back after
  Neovim clears the whole screen, by `<C-l>`, `:redraw!`, or at startup
  (Ghostty frees an image's pixels with its placements on a clear: a buffer
  image never showed on 0.11, where the TUI's startup clear came after the
  upload, and `<C-l>` on 0.13 sent a clear and no put).
- An animated image does not flicker between frames (deleting the old frame
  before showing the new one painted a blank frame, and new pixels under a
  virtual image's old id blanked on every refresh).
- On Neovim 0.12 and later, a buffer image moves on the same frame as its text
  (a pass after the redraw left the image one event-loop turn behind, and a
  held `<C-e>` left it behind until the keys stopped).

## Kept on purpose

- A buffer `row` and `col` stay accepted alongside a caller's extmark, and are
  turned into an extmark the library owns and deletes. Proposed: make the
  caller always own the extmark. Kept, because an extmark the caller gives is
  only information to the library, while one the library creates is the
  library's to clean up, and this lets the library accept other forms of buffer
  anchor (jrop, 2026-12-11).
