# FingerTips

> **This is a vibecoded, heavily modified fork of [FingerTips](https://github.com/ironicsans/fingertips.koplugin) by David Friedman.** The aim was to make selecting text in KOReader feel more like Android.

A KOReader plugin that makes selecting text work more like it does on a phone. When you long-press and drag to highlight, your fingertip normally covers the words you're selecting. You can't even tell if you've selected the right words. And then when you let go, a pop-up with action options covers up your selection again. FingerTips solves both those problems.

- During selection a **magnifier** floats near the selection, showing the words under your fingertip. It follows your finger — every movement on phones, tablets and desktops, a couple of times a second on e-ink — or you can make it stay put and catch up when you pause (see Settings). **Handles** appear once you lift your finger.
- The selection **snaps to whole words**, like Android's, and either end can be dragged past the other.
- **Android-style handles** at both ends let you adjust the selection after you lift your finger.
- Dragging to the **next or previous page** stays KOReader's own: drag into the corner, as usual.
- KOReader's highlight popup is replaced by a **compact menu** that sits clear of the selection instead of on top of it, with the actions you choose — or you can turn that off and keep the highlight menu you already use.

| Without FingerTips | With FingerTips |
|:---:|:---:|
| ![Without FingerTips: a finger drags across a passage and hides the words being selected, then KOReader's popup appears on top of the highlight](images/without_fingertips.gif) | ![With FingerTips: the same passage, with the selection aid floating above the finger while it drags, and a compact popup above the highlight after lifting](images/with_fingertips.gif) |

Without FingerTips, your finger hides what you're selecting, and then the popup covers your highlight. With FingerTips, a magnifier shows what's under your finger, and the popup stays clear of the selection.

## Tested on

Developed and tested on a **Kobo Clara BW** running **KOReader 2026.07.02**, with EPUB books.

Reports from other devices are welcome. This is an early version, and I have a feeling this one may not be smooth for everyone, so feedback of any kind is appreciated.

## Install or update

1. Download `fingertips.koplugin.zip` from the [Releases](../../releases) page and unzip it. You should have a folder named `fingertips.koplugin`.
2. Connect your e-reader to a computer with USB.
3. Copy into or replace the `fingertips.koplugin` folder in KOReader's `plugins` folder. On a Kobo that is `.adds/koreader/plugins/`. The `.adds` folder is hidden: on a Mac, press **Cmd+Shift+.** in Finder to show it.
4. Eject the device and restart KOReader.

To uninstall, delete the folder.

## Using it

### Selecting

Long-press a word and, without lifting, drag.

- A **magnifier** is shown near the selection for the whole gesture: a wide, short strip showing mostly the text ahead, in the book's reading direction (including right-to-left). The selection edge in the strip sits directly above the edge in the page, for a continuous feel. It follows the moving finger — on phones, tablets and desktops every movement; on e-ink in steps a couple of times a second, often enough to keep up and rare enough not to smear. Under **Magnifier follow** you can instead have it stay put and catch up when you pause. No handles are drawn during this first selection; they appear when you lift your finger.
- The selection **covers whole words** as you drag; moving to another line extends it to the end of the word under your finger. Dragging into the left or right margin selects up to the line edge, as in KOReader itself, instead of pulling in a word from the next line.
- Drag **backwards** (up or to the left) to extend the selection the other way. Either end can be dragged past the other.
- **Onto the next page:** drag into the bottom-right corner (or top-left), as in KOReader without the plugin.
- A long-press on a single word without dragging still opens the dictionary, as usual.

### After you lift your finger

- **Android-style handles** (a round body with a square corner) sit below both ends of the selection. **Drag either handle** to adjust the selection: the handle at the moving end hides while you move it (the magnifier shows the edge when you pause) and comes back as soon as you let go, with the popup. The selection edge stays at the handle rather than under your finger, so the selected line stays visible. The grab area is generous, so a quick, imprecise touch still catches the handle. A lookup opened from the menu (dictionary, translation) leaves the selection and menu in place: its window is on top while it is open, and the handles can be dragged again as soon as it closes. Nothing clears the selection from under your finger; it stays with its handles until you tap elsewhere, as does the text you just copied.
- A **compact menu** appears on the side where your selection gesture ended — below if you dragged down, above if you dragged up; for a single line, on the side with more room. It has the same buttons as KOReader's own highlight popup, including buttons that other plugins add. (You can turn this off under **Use FingerTips menu** and keep your usual menu.)
- It shows a few actions at a time. The **›** button shows the next set, and from the last set it wraps around to the first. You can also **swipe left or right on the bar** to page through the sets.
- **Tap elsewhere** to close the popup and drop the selection, as usual. **Long-press elsewhere** to start a new selection.

### Settings

Top menu → Tools tab (wrench icon) → FingerTips (just below Profiles). These settings are shown while you're reading a book (not on the home screen), because that's where they apply:

- **FingerTips on**: the main on/off switch. When it's off, selecting text works exactly as it does without the plugin.
- **Use FingerTips menu**: keep this on to use FingerTips' compact menu near the selection. Turn it off if you'd rather keep the highlight menu you already use: KOReader's own, or another plugin's. FingerTips still works for selecting text, but when you lift your finger your usual menu appears.
- **Magnifier**: keep this on for the zoomed preview while you select. Turn it off to leave it out; selecting and the handles work the same.
- **Magnifier follow**: **Live** (default) makes the magnifier follow your finger while you drag, moving a few times a second. **On pause** keeps it where it is and moves it to the selection end when your finger rests — the calmest on e-ink.
  - **Pause before catching up** (On pause): how long your finger has to rest first: 0.3 s, 0.5 s, or 1 s.
  - **Live refresh rate** (Live): **Every movement** on a fast screen, or 5, 3, or 2 times per second. The default is **every movement** on phones, tablets and desktops, and **2 per second** on e-ink; fewer refreshes mean less ghosting on e-ink but a laggier strip.
- **Customize menu**: choose which actions appear and in what order. (Available while you're reading a book, when **Use FingerTips menu** is on.)
  - **One row per set** shows 3 actions plus the **›** button; **Two rows per set** shows 7 plus **›**.
  - You can move your most-used actions to the first set for easy access. Tap an action to pick it, then use **Move up** and **Move down**. Tap its box to put it in the menu or take it out entirely.
  - The list is grouped the way the menu shows it: first set, second set, and so on. Actions you've taken off are listed last.

![The Customize menu screen: switching from two rows per set to one, then moving an action up](images/settings.gif)

## Where it works

Tested on the device while reading **EPUB** books. PDFs, comics and other fixed-layout documents haven't been tested yet.

## Credits

Original FingerTips by David Friedman, working with [Claude](https://claude.com/claude-code), Anthropic's AI model. This fork's selection rework is also vibecoded with Claude; see the note at the top.

## License

[AGPL-3.0](LICENSE), the same license as KOReader.
