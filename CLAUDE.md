# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A KOReader plugin (pure Lua, no build step) that makes touch text selection feel like Android's: a magnifier floats near the selection's end, the selection snaps to whole words with draggable Android-style handles, and KOReader's highlight popup is replaced by a compact action bar. The plugin folder is [fingertips.koplugin/](fingertips.koplugin/); the repo root also holds README, LICENSE and demo GIFs.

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

- Extends `WidgetContainer`, not `is_doc_only`, so the plugin itself still loads in the file browser, but it adds no menu there: `addToMainMenu` returns early unless `self.ui.highlight` exists (i.e. a book is open). Reader-only work starts in `onReaderReady`.
- **Wraps the live `ReaderHighlight` instance, not its class** (`wrapHighlight()`), guarded by `hl._fingertips_wrapped`. It replaces `onHold`, `onHoldPan`, `onHoldRelease`, `clear`, `onShowHighlightMenu` on that instance and calls the originals. KOReader still does all selection; FingerTips only draws and swaps the popup for its bar. Do not wrap the class — this is what keeps the change scoped to the open book.
- **Word snapping** (`anchorFromWord`, `snapToWord`, `snapSide`): the long-press word's start is made the selection anchor (crengine only, via `getWordFromPosition(..., true)` so it doesn't redraw), and every pan is replaced by the far edge of the word under the finger relative to that anchor. That is what keeps whole words selected and lets either end cross the other. `hold_pos` is rewritten to the word start, so KOReader's own selection starts from there; `snapToWord` reads the anchor back from `hold_pos` so it stays right after KOReader adjusts it. A word hyphenated onto the next line comes back from `getWordFromPosition` as one box spanning both lines, whose midpoint is in the gutter between them; `snapToWord` re-fetches its per-line segments with `getScreenBoxesFromPositions` and uses the last segment for a forward drag, the first for a backward one, so the point always lands on a real line. Points in the left/right page margins (from `getPageMargins()`) bypass snapping, so crengine clamps to the line end/start as in stock KOReader, instead of pulling in a word from the next line. PDF/DjVu skip snapping but keep the magnifier, precise tracking and handles.
- **Across pages stays KOReader's**: do not disable `allow_corner_scroll` or scroll the page yourself. `inCorner()` mirrors KOReader's 1/8-screen corner test; `snapToWord` passes corner points through unsnapped so KOReader can detect them, and while a corner scroll is active the overlay is hidden (phase saved aside) because KOReader leaves the selection boxes stale until the finger leaves the corner.
- **Phases:** `nil` → `"drag"` → `"bar"` → `"handle"`. `update()` recomputes layout and dirty regions; `paintTo()` is the `ReaderView` view module that draws after the page and highlights.
- **Layout fingerprinting:** `Panel.computeLayout` returns a `key`; unchanged keys skip `UIManager:setDirty`. Only the union of old and new regions is refreshed (e-ink flashing is costly). Keep this pattern when adding drawn elements.
- The bar is positioned by `barPosition`; both handles sit below their lines, so above the selection it needs little air and below it must clear the stop handle.
- Menu (`addToMainMenu`) lives under Tools and is added only while reading (`self.ui.highlight` guard). `placeMenuAfterProfiles()` adds the item id to the `tools` list of `ui/elements/reader_menu_order` right after `profiles`, so it sits there instead of after "More tools"; a user-provided `reader_menu_order.lua` in the settings dir overrides that and sends the item back to the end. Do not patch the file manager order too: with no item there, its sorter would log a "menu id not found" warning on every build. Settings persist in **global** `G_reader_settings` (not per-book): `fingertips_enabled`, `fingertips_menu`, `fingertips_loupe`, `fingertips_loupe_follow` (`"pause"`/`"live"`, default `"live"`), `fingertips_loupe_delay` (seconds, pause mode) and `fingertips_loupe_live` (seconds between moves, live mode; 0 = every movement; default 0.5 on e-ink, 0 on fast screens). `show_loupe` gates the magnifier only; selecting and the handles are unaffected.

### [fingertips_panel.lua](fingertips.koplugin/fingertips_panel.lua) — geometry and drawing

- Pure-ish geometry: `computeLayout`, `computeLoupe`, `handleGeometry`, `averageLineHeight`, plus magnifier constants `ZOOM` (1.05), `MAG_LINES` (2.86), `MAG_ASPECT` (4.0), `LEAD` (0.35), `FINGER_GAP` (30) and `ARC_STEPS`.
- `handleGeometry` places Android/Material-style handles: a round body with one square corner, both below their line, the corner pointing into the selection (start's corner top-right, stop's top-left). `handleAt` in `main.lua` hit-tests the circle plus that square and also returns the vertical offset from the touch to the edge line, so a dragged handle keeps its grip offset instead of pulling the selection under the finger.
- `paint()` builds the magnifier from the page **before** drawing the handles (so its copy doesn't include them), draws the handles, then blits the magnifier on top: it's a floating UI element and must not sit under the handles. The magnifier is a wide, short nearest-neighbour scale of a small screen area into a rounded bubble, composited pixel-by-pixel through ffi. `computeLoupe` clamps the bubble and source to the screen; it goes above the selection's end, below only when there's no room, with at least `FINGER_GAP` screen units so the finger doesn't cover it even with small fonts. The source is offset by `LEAD` so the selection end sits about 35% from the left in LTR, mirrored (65%) for RTL; the bubble is shifted by the same `LEAD`, so the selection edge in the magnifier sits directly above the edge in the page, with most of the bubble showing the text still ahead. `isRTL()` in `main.lua` detects RTL from the selected text's UTF-8 lead bytes D6–DF and passes `rtl` down.
- **The magnifier follows in one of two modes** (menu: "Magnifier follow"), shown for the whole gesture and hidden only on release (no mid-gesture blinking). Default `"live"`: on a fast screen (`FAST_SCREEN`, see below) `self.loupe_live` is 0 and `scheduleLoupe` copies the live `focus` into `loupe_focus` straight away, letting `panTo`'s single `update()` after the pan paint it (do not repaint inside `scheduleLoupe`, or each movement paints twice); on e-ink it is 0.5 s (2 refreshes/s), and `panTo` throttles the tick to once per `self.loupe_live` seconds by leaving an already pending tick alone (a debounce would never fire while the finger keeps moving). `"pause"`: it stays put while the finger moves, and `panTo` schedules `onLoupeTick` after `self.loupe_delay`; when it fires, it copies the live `focus` into `loupe_focus` and both the bubble position and its content update once — a single jump per pause. Either way, the tick reads the live `focus` at fire time, so it always lands on the latest selection end. `hideLoupe` on release/clear/bar. `FAST_SCREEN` is true when the device is not e-ink, is the SDL emulator (it reports e-ink but runs on a desktop), or is a desktop build — phones, tablets and desktops get smooth following by default.
- During phase `drag` (the first selection) `update()` passes `no_handles`, so neither handle is drawn; only the paused magnifier can show. Phase `handle` passes `hide_handle`, choosing the moving end from `focus` (first/last line, or the nearer corner on a single line) so only that one is skipped and the fixed end's stays. Phase `bar` draws both again immediately after release. `Panel.computeLayout` returns nil when neither handles nor magnifier are wanted.
- **The bubble's position and content both come from `loupe_focus`**, never the live finger: between ticks the layout key stays the same even if the finger moves, so e-ink doesn't refresh until the magnifier catches up (after the pause, or at the live rate). Keep this pattern.
- Buffer formats: any whole number of bytes per pixel is supported (`bb:getBytesPerPixel()`); 1-byte grey and 4-byte RGB have fast paths, 2/3-byte formats use byte loops, and the border uses a black pixel sampled from a 1×1 buffer of the same type. A buffer with half a byte per pixel (BB4) is skipped with a log line.
- Performance-sensitive (milliseconds logged per paint) and memory-sensitive (buffers are explicitly `free()`d). Keep the inner loops allocation-free.
- All screen sizing goes through `Screen:scaleBySize` so it scales across devices. `BORDER` in `main.lua` is KOReader's own `Size.border.window` (already in pixels) so the magnifier outline and bar frame match KOReader's window frames; `RADIUS` is in `scaleBySize` units. Anything passed to `Panel`/`Bar` is already-scaled pixels, not scale units.

### [fingertips_bar.lua](fingertips.koplugin/fingertips_bar.lua) — the action bar

- An `InputContainer` shown as a **full-screen transparent layer** so it also sees touches outside the bar. Touches inside the bar return `false` (let buttons handle them); touches outside are routed: tap → close selection, long-press → start a new selection there, pan on a handle → `beginHandleDrag`/`moveHandle`/`endHandleDrag` on the plugin, with the bar hidden and the magnifier restored meanwhile. `moveHandle` gets the raw touch point plus the grab's `dx, dy` from `handleAt`, so the selection edge keeps the offset it was grabbed with (Android-style) instead of sitting under the finger.
- Splits actions into sets (`Actions.perSet`); every non-final set ends with `More`, which wraps around. Sets are rebuilt on handle drag end because which conditional actions apply may have changed.
- Sets `hl.highlight_dialog = bar` so KOReader's own highlight actions close this bar when they finish; `onBarClosed` restores state.
- All sets are built once to measure the widest, so the bar doesn't jump when switching sets. The frame has a small scaled padding: the buttons' own white backgrounds are square, and without the inset they paint over the rounded border's inner corners.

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
