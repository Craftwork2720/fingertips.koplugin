# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A KOReader plugin (pure Lua, no build step) that makes touch text selection feel like Android's: a magnifier floats above the finger, the selection snaps to whole words with draggable teardrop handles, edge dragging auto-scrolls, and KOReader's highlight popup is replaced by a compact action bar. The plugin folder is [fingertips.koplugin/](fingertips.koplugin/); the repo root also holds README, LICENSE and demo GIFs.

## Build, test, run

There is **no build, lint, or automated test setup** in the repo. Lua files are loaded by KOReader directly.

- **Run:** copy the `fingertips.koplugin` folder into KOReader's `plugins/` folder (on Kobo: `.adds/koreader/plugins/`) and restart KOReader. The folder name and the `name` in `_meta.lua` must stay `fingertips` / match; renaming breaks loading.
- **Release:** README directs users to `fingertips.koplugin.zip` from GitHub Releases; the zip must contain the `fingertips.koplugin` folder itself, not its contents.
- **Local testing:** `.gitignore` reserves `emulator/` for a local KOReader desktop build and scripted demo/screenshot setup — it is not committed and may be absent.
- **Logging:** debug output goes through KOReader's `logger`; messages are prefixed `FingerTips:` (e.g. paint timing, failed popup buttons, paint errors). That's the place to look when debugging on-device.
- **Target environment:** developed on Kobo Clara BW, KOReader 2026.07.02, EPUB (crengine). PDF/DjVu use a different box path (page boxes converted via `pageToScreenTransform`); untested, keep that branch in mind when changing geometry.

## Architecture

Four modules plus the entry point, all under [fingertips.koplugin/](fingertips.koplugin/):

### [main.lua](fingertips.koplugin/main.lua) — plugin, state machine, hooks

- Extends `WidgetContainer`, not `is_doc_only`: it loads in the file browser too so settings are reachable from the home screen. Reader-only work starts in `onReaderReady`.
- **Wraps the live `ReaderHighlight` instance, not its class** (`wrapHighlight()`), guarded by `hl._fingertips_wrapped`. It replaces `onHold`, `onHoldPan`, `onHoldRelease`, `clear`, `onShowHighlightMenu` on that instance and calls the originals. KOReader still does all selection; FingerTips only draws and swaps the popup for its bar. Do not wrap the class — this is what keeps the change scoped to the open book.
- **Word snapping** (`anchorFromWord`, `snapToWord`, `snapEdge`): the long-press word's start is made the selection anchor (crengine only, via `getWordFromPosition(..., true)` so it doesn't redraw), and every pan is replaced by the far edge of the word under the finger relative to that anchor. That is what keeps whole words selected and lets either end cross the other. `hold_pos` is rewritten to the word start, so KOReader's own selection starts from there. PDF/DjVu skip snapping and auto-scroll but keep the magnifier, precise tracking and handles.
- **Auto-scroll** (`updateAutoScroll`, `scrollStep`, `autoScrollTick`): when the drag reaches the top/bottom edge band, a timer scrolls in steps. It mirrors KOReader's corner-scroll code: switch to scroll mode for single-page documents, `rolling:_gotoPos`, then shift `hold_pos.y` and the screen-space anchor by the same delta so the fixed end stays on its text. `scroll_anchor_xp` is the xpointer of the end that must stay put (for the stop handle, `pos0`; for the start handle, `pos1`). On release, KOReader's `clear()` restores page mode through `restore_page_mode_func`, like its own corner scrolling. `allow_corner_scroll` is disabled while the plugin is enabled so the two mechanisms don't fight; the menu toggle restores it.
- **Phases:** `nil` → `"drag"` → `"bar"` → `"handle"`. `update()` recomputes layout and dirty regions; `paintTo()` is the `ReaderView` view module that draws after the page and highlights.
- **Layout fingerprinting:** `Panel.computeLayout` returns a `key`; unchanged keys skip `UIManager:setDirty`. Only the union of old and new regions is refreshed (e-ink flashing is costly). Keep this pattern when adding drawn elements.
- The bar is positioned by `barPosition`; its gap is the start/stop handle extent (`hg.gap + hg.r`) plus air, so it never covers a handle.
- Menu (`addToMainMenu`) lives under Tools. Settings persist in **global** `G_reader_settings` (not per-book): `fingertips_enabled`, `fingertips_menu`.

### [fingertips_panel.lua](fingertips.koplugin/fingertips_panel.lua) — geometry and drawing

- Pure-ish geometry: `computeLayout`, `computeLoupe`, `handleGeometry`, `averageLineHeight`, plus magnifier constants `ZOOM`, `MAG_LINES`, `MAG_ASPECT` and `ARC_STEPS`.
- `handleGeometry` places Android-style teardrops: a knob plus a tapered tail reaching the selection edge (start above the first line, stop below the last). `handleAt` in `main.lua` hit-tests along the tip→knob segment.
- `paint()` draws the magnifier first (it must copy the page, not this frame's handles), then the handles. The magnifier is a nearest-neighbour scale of a small screen area into a rounded bubble, composited pixel-by-pixel through ffi; the bubble is above the finger, below it when there's no room. `computeLoupe` clamps the bubble and source to the screen.
- Buffer formats: any whole number of bytes per pixel is supported (`bb:getBytesPerPixel()`); 1-byte grey and 4-byte RGB have fast paths, 2/3-byte formats use byte loops, and the border uses a black pixel sampled from a 1×1 buffer of the same type. A buffer with half a byte per pixel (BB4) is skipped with a log line.
- Performance-sensitive (milliseconds logged per paint) and memory-sensitive (buffers are explicitly `free()`d). Keep the inner loops allocation-free.
- All screen sizing goes through `Screen:scaleBySize` so it scales across devices. `BORDER` in `main.lua` is KOReader's own `Size.border.window` (already in pixels) so the magnifier outline and bar frame match KOReader's window frames; `RADIUS` is in `scaleBySize` units. Anything passed to `Panel`/`Bar` is already-scaled pixels, not scale units.

### [fingertips_bar.lua](fingertips.koplugin/fingertips_bar.lua) — the action bar

- An `InputContainer` shown as a **full-screen transparent layer** so it also sees touches outside the bar. Touches inside the bar return `false` (let buttons handle them); touches outside are routed: tap → close selection, long-press → start a new selection there, pan on a handle → `beginHandleDrag`/`moveHandle`/`endHandleDrag` on the plugin, with the bar hidden and the magnifier restored meanwhile. `moveHandle` receives the raw touch point plus the grab's `dx`, so the magnifier follows the finger while the selection edge keeps its sideways offset.
- Splits actions into sets (`Actions.perSet`); every non-final set ends with `More`, which wraps around. Sets are rebuilt on handle drag end because which conditional actions apply may have changed.
- Sets `hl.highlight_dialog = bar` so KOReader's own highlight actions close this bar when they finish; `onBarClosed` restores state.
- All sets are built once to measure the widest, so the bar doesn't jump when switching sets.

### [fingertips_actions.lua](fingertips.koplugin/fingertips_actions.lua) — action list

- Actions are **exactly KOReader's highlight popup buttons**, including ones added by other plugins: built from `hl._highlight_buttons` in `orderedPairs` order by invoking each button factory. Never hardcode an action list.
- User arrangement persists in `G_reader_settings` as button ids (e.g. `"03_copy"`): `fingertips_bar_order`, `fingertips_bar_hidden`, and `fingertips_bar_rows` (1 or 2 rows per set).
- Buttons with `show_in_highlight_dialog_func` are conditional; they only appear when the function returns true for the current selection. `Actions.save` preserves ids that are unavailable in the current document (e.g. View HTML while a PDF is open) at the end of their list.
- Button construction and conditional checks are wrapped in `pcall` and logged — a broken third-party button must not break selection.

### [fingertips_arrange.lua](fingertips.koplugin/fingertips_arrange.lua) — "Customize menu" screen

- Full-screen settings widget opened over the main menu with `"flashui"` (the menu stays underneath, and e-ink would otherwise not repaint it). Lists actions grouped by set, then hidden ones; tap a row to select, the checkbox zone toggles, Move up/down reorders. Rows/headings/fonts shrink to fit the list.
- Writes through `Actions.save` / `Actions.setRows`, then rebuilds itself. It needs an open book (`self.ui.highlight`); the menu greys it out otherwise and says so in the label.
- Hit-testing is manual against stored y-ranges and a checkbox x-boundary (`self.hit`), not child widgets.

## Conventions that matter

- Every user-facing string is wrapped in `_()` (gettext); translated strings should keep placeholders via `T(...)`.
- Failures are contained: `pcall` around painting and third-party button construction, with `logger.warn` and graceful fallback. The plugin must never take the reader down.
- Use `UIManager:setDirty` with a specific region and `"ui"` refresh for incremental redraws; reserve `"flashui"` for screens that sit over a static menu (e-ink full refresh).
- The plugin also runs outside the reader: guard on `self.ui.highlight` (and `self.ui.rolling` for crengine-only paths) rather than assuming a document is open.
- README documents the user-facing behaviour, install, and settings names; keep it in sync when the menu or interaction changes.
