--[[
FingerTips

While you hold and drag to select text, your fingertip covers the words you
are selecting. FingerTips:

  * shows a magnifier near the selection for the whole gesture; it follows
    the finger on every movement on fast screens, a few times a second on
    e-ink, or catches up when you pause, as chosen in the menu;
  * selects whole words, snapping the end to word boundaries as you drag,
    and lets either end cross the other;
  * shows Android-style handles at both ends once you lift your finger;
    while you drag one, it steps aside. The handles stay usable through a
    dialog opened from the bar (dictionary, translation) while the selection
    survives;
  * when you lift your finger, replaces KOReader's highlight popup with a
    compact action bar above the selection, built from that same popup's
    buttons, in the order you choose, a set at a time (More shows the next
    set and wraps around);
  * lets you drag either handle to adjust the selection: the bar steps aside
    and the magnifier comes back while you drag;
  * leaves selecting across pages to KOReader's own corner dragging.

How it hooks in:
  * Drawing: a ReaderView "view module", painted after the page and its
    highlights on every repaint.
  * State: thin wrappers around this reader's ReaderHighlight instance
    (onHold, onHoldPan, onHoldRelease, clear, onShowHighlightMenu). The
    originals still do all the selecting; FingerTips only draws, and shows
    its bar where KOReader would show its popup.
]]

local Device = require("device")
local Geom = require("ui/geometry")
local BD = require("ui/bidi")
local Size = require("ui/size")
local UIManager = require("ui/uimanager")
local Widget = require("ui/widget/widget")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")
local _ = require("gettext")
local T = require("ffi/util").template

local Actions = require("fingertips_actions")
local Arrange = require("fingertips_arrange")
local Bar = require("fingertips_bar")
local Panel = require("fingertips_panel")

local Screen = Device.screen

-- The plugin item is added to Tools with sorting_hint, which would put it
-- after "More tools". Add its id to the Tools order right after "profiles"
-- so it sits under Profiles instead. The order modules are plain tables;
-- the menu sorter reads the same cached ones.
local function placeMenuAfterProfiles()
    -- Only the reader menu gets the item now, so only that order is touched.
    -- (The file browser order lists menu ids; an id with no item logs a
    -- "menu id not found" warning each time its menu is built.)
    local ok, order = pcall(require, "ui/elements/reader_menu_order")
    local tools = ok and type(order) == "table" and order.tools
    if type(tools) == "table" then
        local present = false
        for _, id in ipairs(tools) do
            if id == "fingertips" then present = true; break end
        end
        if not present then
            for i, id in ipairs(tools) do
                if id == "profiles" then
                    table.insert(tools, i + 1, "fingertips")
                    break
                end
            end
        end
    end
end

-- KOReader's across-pages selection triggers in a corner: the top one for the
-- previous page, the bottom one for the next, each mirrored with the UI and
-- with inverse reading order. Test exactly those two, as ReaderHighlight
-- does; treating every corner as one parks the overlay for no reason.
local function inCorner(pos, view)
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local mirrored = BD.mirroredUILayout()
    if view and view.inverse_reading_order then mirrored = not mirrored end
    if mirrored then
        return (pos.y < sh / 8 and pos.x > sw * 7 / 8)
            or (pos.y > sh * 7 / 8 and pos.x < sw / 8)
    end
    return (pos.y < sh / 8 and pos.x < sw / 8)
        or (pos.y > sh * 7 / 8 and pos.x > sw * 7 / 8)
end

-- Outline thickness and corner radius. The outline uses KOReader's own
-- window-frame border, so it is exactly as thick as the frames of
-- KOReader's menus and dialogs; the radius is in Screen:scaleBySize units.
local BORDER = Size.border.window
local RADIUS = Screen:scaleBySize(9)

-- How the magnifier follows the finger (both settable in the menu).
--   "pause": it stays put while the selection changes and catches up to the
--            selection end after the finger rests for a moment.
--   "live":  it follows the finger, either on every movement (fast screens)
--            or at a limited rate so e-ink is not repainted too often.
-- Phones, tablets and desktops repaint fast enough for every movement; e-ink
-- cannot, so there it defaults to 2 refreshes a second. The SDL emulator
-- reports an e-ink screen (it emulates one) but runs on a fast display.
local function fast_screen()
    if not Device:hasEinkScreen() then return true end
    if type(Device.isEmulator) == "function" and Device:isEmulator() then return true end
    if type(Device.isDesktop) == "function" and Device:isDesktop() then return true end
    return false
end
local FAST_SCREEN = fast_screen()
local LOUPE_DELAY = 0.5           -- pause mode default, in seconds
local LOUPE_PAUSE_CHOICES = { 0.3, 0.5, 1 }
-- 0 means every movement; otherwise the minimum gap between moves, in seconds.
local LOUPE_LIVE = FAST_SCREEN and 0 or 0.5
local LOUPE_LIVE_CHOICES = { 0, 0.2, 0.3, 0.5 }

-- KOReader closes hl.highlight_dialog when an action finishes, and several
-- actions (Dictionary, Translate, Search, the note editor) ask it to keep
-- the selection. This stand-in takes those closes instead of the bar, so the
-- bar and its handles stay alive as long as the selection does. While the
-- action's own dialog is on top it receives every touch anyway, so the bar
-- sits idle underneath and works again the moment that dialog closes.
local HighlightDialogProxy = Widget:extend{
    name = "fingertips_dialog_proxy",
}

function HighlightDialogProxy:onCloseWidget()
    if self.plugin then self.plugin:onDialogProxyClosed() end
end


-- Not is_doc_only: the plugin also loads in the file browser, so its
-- settings are reachable from the home screen, not only while reading.
-- The selection hooks still only run in the reader (onReaderReady).
local FingerTips = WidgetContainer:extend{
    name = "fingertips",
}

function FingerTips:init()
    self.enabled = G_reader_settings:nilOrTrue("fingertips_enabled")
    self.show_menu = G_reader_settings:nilOrTrue("fingertips_menu")
    self.show_loupe = G_reader_settings:nilOrTrue("fingertips_loupe")
    -- "pause" or "live"; both are offered in the menu. Live is the default,
    -- every movement on a fast screen and 2 refreshes a second on e-ink. The
    -- timings are only used by their own mode, so each has its own value.
    self.loupe_follow = G_reader_settings:readSetting("fingertips_loupe_follow")
        or "live"
    if self.loupe_follow ~= "live" then self.loupe_follow = "pause" end
    self.loupe_delay = tonumber(G_reader_settings:readSetting("fingertips_loupe_delay"))
        or LOUPE_DELAY
    self.loupe_live = tonumber(G_reader_settings:readSetting("fingertips_loupe_live"))
        or LOUPE_LIVE
    self.border = BORDER
    self.radius = RADIUS
    self.focus = nil  -- screen point the magnifier centres on (the selection end)
    self.loupe_visible = false
    self.loupe_timer = nil
    self.loupe_pending = false -- a live-mode refresh is already scheduled
    self.loupe_focus = nil -- the point the pane shows and sits at
    self.line_h = nil -- average line height of the last selection (heuristics)
    -- nil: nothing shown; "drag": selecting (magnifier + handles);
    -- "bar": action bar shown (handles); "handle": dragging a handle
    -- (magnifier + handles)
    self.phase = nil
    self.parked_phase = nil -- phase set aside while KOReader scrolls pages
    self.drag_which = nil   -- the handle being dragged
    self.layout = nil -- what to draw
    self.key = nil    -- fingerprint of the layout, to skip redundant refreshes
    self.bar = nil
    self.dialog_proxy = nil -- what hl.highlight_dialog points at while the bar is up
    self.keep_selection = false -- an action kept the selection on purpose
    self.end_pos = nil -- where the selection gesture last ended (for "auto")
    self.handle_dx = 0     -- sideways offset while a handle is dragged
    self.handle_dy = 0     -- vertical offset: the edge stays off the finger
    placeMenuAfterProfiles()
    self.ui.menu:registerToMainMenu(self)
end

function FingerTips:onReaderReady()
    self.ui.view:registerViewModule("fingertips", self)
    self:wrapHighlight()
end

-- The reader is closing (book switch or exit): drop timers and the bar
-- before the document goes away. Received as a module event from ReaderUI.
function FingerTips:onCloseDocument()
    self:closeBar()
    self:hideLoupe()
    self.phase = nil
    self.parked_phase = nil
    self.drag_which = nil
    self.layout = nil
    self.key = nil
end

function FingerTips:wrapHighlight()
    local hl = self.ui.highlight
    if not hl or hl._fingertips_wrapped then return end
    hl._fingertips_wrapped = true
    local plugin = self

    -- Wrapping the instance (not the class) keeps this local to the open
    -- book, and the touch zones call hl:onHold() etc., so they reach us.
    local orig_onHold = hl.onHold
    hl.onHold = function(this, arg, ges, ...)
        local ret = orig_onHold(this, arg, ges, ...)
        plugin.parked_phase = nil
        plugin.keep_selection = false
        if plugin.enabled and ges and ges.pos and not ges.from_keyselection then
            plugin.focus = { x = ges.pos.x, y = ges.pos.y }
            plugin.end_pos = { x = ges.pos.x, y = ges.pos.y }
            plugin.handle_dx = 0
            plugin.handle_dy = 0
            if this.hold_pos and this.selected_text then
                -- Anchor the selection at the start of the long-pressed
                -- word, as Android does, so dragging keeps the whole word.
                plugin:anchorFromWord(this)
                plugin.phase = "drag"
                plugin:showLoupeNow() -- still holding: the zoom is readable
            else
                plugin:hideLoupe()
            end
        end
        plugin:update()
        return ret
    end

    -- The original, called with the points we have snapped to word edges
    -- (the wrapper below would recurse).
    local orig_onHoldPan = hl.onHoldPan
    plugin._doPan = function(ges)
        return orig_onHoldPan(hl, nil, ges)
    end

    hl.onHoldPan = function(this, arg, ges, ...)
        if not (plugin.enabled and ges and ges.pos and this.hold_pos)
                or ges.from_keyselection then
            return orig_onHoldPan(this, arg, ges, ...)
        end
        return plugin:panTo(ges.pos)
    end

    -- Translate extends the selected xpointers to the whole sentence for a
    -- better lookup, replacing selected_text with a table that has only the
    -- text and xpointers — no sboxes. The screen still shows the original
    -- selection, so keep its boxes: without them getLineBoxes()/handleAt()
    -- find nothing and the handles would stop responding after the
    -- translator window closes.
    local orig_translate = hl.translate
    hl.translate = function(this, ...)
        local boxes = this.selected_text and this.selected_text.sboxes
        local ret = orig_translate(this, ...)
        if boxes and this.selected_text and not this.selected_text.sboxes then
            this.selected_text.sboxes = boxes
        end
        return ret
    end

    local orig_onHoldRelease = hl.onHoldRelease
    hl.onHoldRelease = function(this, ...)
        plugin.parked_phase = nil
        plugin:hideLoupe()
        -- Finger lifted: drop the magnifier before whatever comes next.
        if plugin.phase == "drag" or plugin.phase == "handle" then
            plugin.phase = nil
            plugin.focus = nil
            plugin:update()
        end
        return orig_onHoldRelease(this, ...)
    end

    local orig_clear = hl.clear
    hl.clear = function(this, clear_id, ...)
        if clear_id then
            if clear_id ~= this.clear_id then
                -- A stale delayed clear: KOReader ignores these too, so it
                -- must not take our bar down either.
                return true
            end
            if plugin.keep_selection and plugin.bar then
                -- The live delayed clear (0.5 s) that KOReader schedules after
                -- a lookup or a copy. The action kept the selection on purpose
                -- and the bar still offers its handles, so keep it until the
                -- user dismisses it. Invalidate the id the way clear() would,
                -- but without clearing.
                this.clear_id = nil
                return true
            end
        end
        plugin.parked_phase = nil
        plugin.keep_selection = false
        plugin:hideLoupe()
        local ret = orig_clear(this, clear_id, ...)
        plugin:closeBar()
        plugin.phase = nil
        plugin.focus = nil
        plugin.line_h = nil
        plugin:update()
        return ret
    end

    -- Where KOReader would open its popup for a new selection, show the bar.
    -- (With an index, it's the popup for an existing highlight: left alone.)
    local orig_onShowHighlightMenu = hl.onShowHighlightMenu
    hl.onShowHighlightMenu = function(this, index, ...)
        if index == nil and plugin.enabled and plugin.show_menu and this.selected_text and this.hold_pos then
            local ok, shown = pcall(plugin.showBar, plugin)
            if ok and shown then return true end
            if not ok then
                logger.warn("FingerTips: could not show the action bar:", shown)
                plugin:closeBar()
                plugin:hideLoupe()
                plugin.phase = nil
                plugin:update()
            end
        end
        return orig_onShowHighlightMenu(this, index, ...)
    end
end

-- Screen rectangles of the current selection, one per line, top to bottom.
function FingerTips:getLineBoxes()
    local hl = self.ui.highlight
    local sel = hl and hl.selected_text
    if not (hl and hl.hold_pos and sel) then
        return nil
    end
    local sboxes = sel.sboxes
    if (not sboxes or #sboxes == 0)
            and self.ui.rolling and type(sel.pos0) == "string" and type(sel.pos1) == "string" then
        -- Some code replaces selected_text with only the text and xpointers
        -- (Translate does): rebuild the boxes instead of losing the handles.
        local doc = self.ui.document
        if doc then
            local ok, per_line = pcall(doc.getScreenBoxesFromPositions,
                doc, sel.pos0, sel.pos1, true)
            if ok and per_line and #per_line > 0 then sboxes = per_line end
        end
    end
    if not (sboxes and #sboxes > 0) then return nil end
    -- A long-pressed word comes with a single box, which for a word that
    -- wraps (Some-|where) covers both lines and the space between: ask
    -- crengine for that word's boxes line by line instead. A word on one
    -- line needs no extra query; its box is about one line high.
    if #sboxes == 1 and self.ui.rolling
            and type(sel.pos0) == "string" and type(sel.pos1) == "string"
            and self:boxLooksWrapped(sboxes[1]) then
        local doc = self.ui.document
        local ok, per_line = pcall(doc.getScreenBoxesFromPositions, doc, sel.pos0, sel.pos1, true)
        if ok and per_line and #per_line > 0 then sboxes = per_line end
    end
    local boxes = {}
    for i = 1, #sboxes do
        -- sboxes are already screen boxes with crengine (EPUB...), and page
        -- boxes with PDF/DjVu; this converts the latter and passes the former.
        local r = self.ui.view:pageToScreenTransform(hl.hold_pos.page, sboxes[i])
        if r and r.w > 0 and r.h > 0 then
            table.insert(boxes, Geom:new{ x = r.x, y = r.y, w = r.w, h = r.h })
        end
    end
    if #boxes == 0 then return nil end

    -- A line can come back as several segments (inline styles, links...):
    -- merge segments that share a line into one box.
    table.sort(boxes, function(a, b)
        if a.y ~= b.y then return a.y < b.y end
        return a.x < b.x
    end)
    local lines = {}
    for i = 1, #boxes do
        local b = boxes[i]
        local last = lines[#lines]
        local b_mid = b.y + b.h / 2
        if last and b_mid > last.y and b_mid < last.y + last.h then
            lines[#lines] = last:combine(b)
        else
            table.insert(lines, b)
        end
    end
    -- Keep a typical line height around: snapToWord and the wrapped-word
    -- check above use it to avoid an extra crengine query per movement.
    self.line_h = Panel.averageLineHeight(lines)
    return lines
end

-- A box noticeably taller than one line means the word wraps onto the next
-- line (crengine then returns a single box covering both). Until a line
-- height is known, assume it might: that costs one extra query per gesture.
function FingerTips:boxLooksWrapped(box)
    return box ~= nil and (self.line_h == nil or box.h > self.line_h * 1.5)
end

-- Anchor the selection at the start of the long-pressed word, the way
-- Android does, so the whole word stays selected while dragging.
function FingerTips:anchorFromWord(hl)
    if not (self.ui.rolling and hl.selected_text and hl.selected_text.sboxes) then return end
    local sb = hl.selected_text.sboxes[1]
    if not sb then return end
    local r = self.ui.view:pageToScreenTransform(hl.hold_pos.page, sb)
    if not (r and r.w > 0 and r.h > 0) then return end
    local ax = math.floor(r.x + 1)
    local ay = math.floor(r.y + r.h / 2)
    local p = self.ui.view:screenToPageTransform(Geom:new{ x = ax, y = ay, w = 0, h = 0 })
    if p then hl.hold_pos = p end
end

-- Which side of the word to extend to: the far one from the fixed end.
local function snapSide(box, anchor)
    if anchor.y < box.y then
        return true -- the fixed end is above: dragging down
    elseif anchor.y > box.y + box.h then
        return false -- the fixed end is below: dragging up
    elseif anchor.x < box.x then
        return true
    elseif anchor.x > box.x + box.w then
        return false
    else -- the fixed end is in this word: take the far edge
        return anchor.x < box.x + box.w / 2
    end
end

-- The point KOReader should get: the edge of the word at pos, in the
-- direction away from the fixed end of the selection.
function FingerTips:snapToWord(pos)
    if not (self.ui.rolling and self.ui.document and self.ui.view) then
        return pos
    end
    local hl = self.ui.highlight
    -- In the page margins, leave the point alone: crengine then stops at the
    -- end/start of the line, as it does without the plugin, instead of
    -- snapping to a word on the next line.
    local doc = self.ui.document
    if type(doc.getPageMargins) == "function" then
        local ok, m = pcall(doc.getPageMargins, doc)
        if ok and type(m) == "table" then
            -- crengine reports the margins from the screen edges.
            local screen_w = Screen:getWidth()
            if pos.x < (m.left or 0) or pos.x > screen_w - (m.right or 0) then
                return pos
            end
        end
    end
    local anchor = hl and hl.hold_pos
    if not anchor then return pos end
    local page_pos = self.ui.view:screenToPageTransform(
        Geom:new{ x = pos.x, y = pos.y, w = 0, h = 0 })
    if not page_pos then return pos end
    local ok, word = pcall(self.ui.document.getWordFromPosition,
        self.ui.document, page_pos, true)
    if not (ok and word and word.sbox) then return pos end
    local box = self.ui.view:pageToScreenTransform(page_pos.page, word.sbox)
    if not (box and box.w > 0 and box.h > 0) then return pos end
    local end_edge = snapSide(box, anchor)
    -- A word hyphenated across lines has a single bounding box spanning both;
    -- its midpoint falls in the gutter between them, where KOReader can't
    -- resolve a position. Use the real segment on the end line instead: the
    -- last one when extending forward, the first when extending backward.
    -- Skip the extra query for ordinary one-line words.
    local use = box
    if self:boxLooksWrapped(box)
            and type(word.pos0) == "string" and type(word.pos1) == "string" then
        local ok_seg, segs = pcall(doc.getScreenBoxesFromPositions,
            doc, word.pos0, word.pos1, true)
        if ok_seg and type(segs) == "table" and #segs > 0 then
            local first, last
            for i = 1, #segs do
                local r = self.ui.view:pageToScreenTransform(page_pos.page, segs[i])
                if r and r.w > 0 and r.h > 0 then
                    if not first or r.y < first.y then first = r end
                    if not last or r.y > last.y then last = r end
                end
            end
            if end_edge and last then
                use = last
            elseif not end_edge and first then
                use = first
            end
        end
    end
    local x = end_edge and (use.x + use.w - 1) or (use.x + 1)
    local y = use.y + use.h / 2
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    x = math.max(0, math.min(sw - 1, x))
    y = math.max(0, math.min(sh - 1, y))
    return Geom:new{ x = x, y = y, w = 0, h = 0 }
end

-- The magnifier stays visible for the whole gesture, near the selection.
-- How it follows is the user's choice:
--   "pause": it does not move while the finger moves; when the finger rests
--            for self.loupe_delay it comes over to the selection end and
--            refreshes there. No mid-gesture blinking.
--   "live":  it follows the moving finger, but moves and refreshes at most
--            once every self.loupe_live seconds, so e-ink is not redrawn on
--            every touch event.
function FingerTips:showLoupeNow()
    if not (self.show_loupe and self.focus) then
        self.loupe_visible = false
        return
    end
    self.loupe_focus = { x = self.focus.x, y = self.focus.y }
    self.loupe_visible = true
    if self.loupe_timer then UIManager:unschedule(self.loupe_timer) end
    self.loupe_pending = false
end

function FingerTips:hideLoupe()
    self.loupe_visible = false
    self.loupe_focus = nil
    if self.loupe_timer then UIManager:unschedule(self.loupe_timer) end
    self.loupe_pending = false
end

function FingerTips:scheduleLoupe()
    if not self.show_loupe then return end
    if not self.loupe_timer then
        self.loupe_timer = function() self:onLoupeTick() end
    end
    if self.loupe_follow == "live" then
        if self.loupe_live <= 0 then
            -- Fast screen: follow every movement. Don't repaint here: panTo
            -- applies the pan and then calls update(), which will place the
            -- bubble with the new selection and one refresh.
            self.loupe_focus = { x = self.focus.x, y = self.focus.y }
            self.loupe_visible = true
            return
        end
        -- Throttle, not debounce: leave an already pending tick alone, so a
        -- steadily moving finger still gets refreshes at the chosen rate.
        if self.loupe_pending then return end
        self.loupe_pending = true
        UIManager:scheduleIn(self.loupe_live, self.loupe_timer)
    else
        UIManager:unschedule(self.loupe_timer)
        UIManager:scheduleIn(self.loupe_delay, self.loupe_timer)
    end
end

function FingerTips:onLoupeTick()
    self.loupe_pending = false
    if self.show_loupe and (self.phase == "drag" or self.phase == "handle")
            and self.focus then
        self.loupe_focus = { x = self.focus.x, y = self.focus.y }
        self.loupe_visible = true
        self:update()
    end
end

function FingerTips:setLoupeFollow(mode)
    self.loupe_follow = mode
    G_reader_settings:saveSetting("fingertips_loupe_follow", mode)
    -- Take effect at once, even mid-gesture: drop a pending catch-up.
    if self.loupe_timer then UIManager:unschedule(self.loupe_timer) end
    self.loupe_pending = false
end

function FingerTips:setLoupeTiming(kind, seconds)
    if kind == "live" then
        self.loupe_live = seconds
        G_reader_settings:saveSetting("fingertips_loupe_live", seconds)
    else
        self.loupe_delay = seconds
        G_reader_settings:saveSetting("fingertips_loupe_delay", seconds)
    end
    if self.loupe_timer then UIManager:unschedule(self.loupe_timer) end
    self.loupe_pending = false
end

-- KOReader scrolls across pages when a drag reaches the corner it uses for
-- that; while it does, its selection boxes are stale, so take our overlay
-- out of the way and hand it the raw finger point.
function FingerTips:parkForCornerScroll()
    if not self.phase then return end
    self.parked_phase = self.parked_phase or self.phase
    self:hideLoupe()
    self.phase = nil
    self:update()
end

function FingerTips:unparkAfterCornerScroll()
    if not self.parked_phase then return end
    self.phase = self.parked_phase
    self.parked_phase = nil
end

-- Hands a point to KOReader; the magnifier catches up according to the
-- follow mode. Both the first selection and handle drags come through here,
-- so across-page corner scrolling is handled the same in both. Handles drag
-- the selection edge with an offset, so their corner is the finger's, not
-- the shifted edge's: corner_pos.
function FingerTips:panTo(pos, corner_pos)
    if not pos then return end
    local hl = self.ui.highlight
    local check = corner_pos or pos
    if hl and hl.allow_corner_scroll and hl.allow_hold_pan_corner_scroll
            and inCorner(check, self.ui.view) then
        self:parkForCornerScroll()
        local ret
        if self._doPan then ret = self._doPan({ ges = "hold_pan", pos = check }) end
        self:update()
        return ret
    end
    self:unparkAfterCornerScroll()
    local snapped = self:snapToWord(pos)
    local changed = not self.focus
        or self.focus.x ~= snapped.x or self.focus.y ~= snapped.y
    self.focus = { x = snapped.x, y = snapped.y }
    self.end_pos = { x = snapped.x, y = snapped.y } -- the moving end, for "auto"
    if changed then
        self:scheduleLoupe()
    end
    local ret
    if self._doPan then ret = self._doPan({ ges = "hold_pan", pos = snapped }) end
    self:update()
    return ret
end

-- Hebrew, Arabic, Syriac, Thaana and NKo start with UTF-8 lead bytes
-- D6..DF. Any such character in the selection means the text reads RTL.
function FingerTips:isRTL()
    local sel = self.ui.highlight and self.ui.highlight.selected_text
    local text = sel and sel.text
    return text ~= nil and text:find("[\214-\223]") ~= nil
end

-- Recompute what to show for the current phase and selection, and ask for a
-- refresh of the affected area only if something actually changed.
function FingerTips:update()
    local layout
    if self.enabled and self.phase then
        local lines = self:getLineBoxes()
        if lines then
            local magnify = self.phase == "drag" or self.phase == "handle"
            -- The handles only show once a selection exists (phase "bar").
            -- While the first selection is dragged there are none; while a
            -- handle is dragged, the one being moved hides (beginHandleDrag
            -- recorded which) and the fixed end's stays. On release both
            -- come back at once.
            local hide_handle = self.phase == "handle" and self.drag_which or nil
            layout = Panel.computeLayout(lines, {
                border = self.border,
                radius = self.radius,
                focus = magnify and self.show_loupe and self.loupe_visible
                    and self.loupe_focus or nil,
                rtl = magnify and self:isRTL() or false,
                no_handles = self.phase == "drag",
                hide_handle = hide_handle,
            })
        end
    end
    if layout and self.layout and layout.key == self.key then return end
    local old = self.layout
    self.layout, self.key = layout, layout and layout.key
    local dirty = layout and layout.region
    if old then dirty = dirty and dirty:combine(old.region) or old.region end
    if dirty then
        UIManager:setDirty(self.ui.highlight.dialog, "ui", dirty)
    end
end

-- Called by ReaderView after it has drawn the page and the highlights.
function FingerTips:paintTo(bb, x, y)
    if not self.layout then return end
    local ok, err = pcall(Panel.paint, bb, x, y, self.layout)
    if not ok then logger.warn("FingerTips: paint failed:", err) end
end

---------------------------------------------------------------------------
-- Action bar
---------------------------------------------------------------------------

function FingerTips:showBar()
    local hl = self.ui.highlight
    if not self:getLineBoxes() then return false end
    local actions = Actions.forBar(hl)
    if #actions == 0 then return false end
    self:closeBar()
    self:hideLoupe()
    self.phase = "bar"
    self:update()
    local bar = Bar:new{
        plugin = self,
        hl = hl,
        actions = actions,
        rows = Actions.rows(),
        border = self.border,
        radius = self.radius,
    }
    self.bar = bar
    -- KOReader closes hl.highlight_dialog after an action (with or without
    -- keeping the selection). Give it this stand-in, so those closes never
    -- take our bar away: while the action's dialog is on top it gets the
    -- touches anyway, and our bar is back in charge once it closes.
    self.dialog_proxy = HighlightDialogProxy:new{ plugin = self }
    hl.highlight_dialog = self.dialog_proxy
    UIManager:show(bar, "ui", bar.bar_rect)
    return true
end

function FingerTips:closeBar()
    if self.bar then
        UIManager:close(self.bar) -- onBarClosed() does the rest
    end
end

function FingerTips:onDialogProxyClosed()
    -- KOReader closed the highlight popup. If it kept the selection (actions
    -- such as Dictionary and Copy pass keep_highlight), the bar is still up
    -- and the user can go on using the handles: don't let the delayed clear
    -- take the selection away from them.
    if self.bar then self.keep_selection = true end
end

-- The bar lives exactly as long as the selection: actions that keep the
-- selection only close our stand-in (see showBar), so their dialogs come and
-- go while the bar waits underneath. It is closed here when we close it
-- ourselves (clear, disable, menu off) or the document closes.
function FingerTips:onBarClosed(bar)
    if self.bar ~= bar then return end
    self.bar = nil
    self.keep_selection = false
    local hl = self.ui and self.ui.highlight
    if hl and hl.highlight_dialog == self.dialog_proxy then
        hl.highlight_dialog = nil
    end
    self.dialog_proxy = nil
    if self.phase == "bar" or self.phase == "handle" then
        self:hideLoupe()
        self.phase = nil
        self:update()
    end
end

-- Where the bar goes: on the side where the selection gesture ended (below
-- when the finger dragged down, above when it dragged up), near the finger;
-- a single-line selection has no such side, so it takes the roomier one.
-- Either way it stays clear of the handles, centred over the selection and on
-- screen.
function FingerTips:barPosition(w, h)
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local margin = Screen:scaleBySize(6)
    local lines = self:getLineBoxes()
    if not lines then
        return math.floor((sw - w) / 2), math.floor((sh - h) / 2)
    end
    local hg = Panel.handleGeometry(lines)
    -- Both handles sit below their lines, so above the selection the bar
    -- needs little air; below it, it has to clear the stop handle.
    local gap_above = Screen:scaleBySize(8)
    local gap_below = hg.depth + Screen:scaleBySize(6)
    local top = lines[1].y
    local bottom = lines[#lines].y + lines[#lines].h
    local left, right = math.huge, -math.huge
    for _, l in ipairs(lines) do
        left = math.min(left, l.x)
        right = math.max(right, l.x + l.w)
    end
    local above_y = top - gap_above - h
    local below_y = bottom + gap_below
    local above_fits = above_y >= 0
    local below_fits = below_y + h <= sh
    local function fallback_y()
        -- Neither side has room: hug the top or bottom, whichever is farther
        -- from the selection.
        return top > sh - bottom and 0 or sh - h
    end
    local prefer_above
    if #lines > 1 and self.end_pos then
        -- The moving end is at the first or last selected line: put the bar
        -- on that side, near the finger.
        local mid = (top + bottom) / 2
        prefer_above = self.end_pos.y < mid
    else
        -- One line, or no recorded end: use the roomier side.
        prefer_above = (top - gap_above) >= (sh - bottom - gap_below)
    end
    local y
    if prefer_above then
        if above_fits then y = above_y
        elseif below_fits then y = below_y
        else y = fallback_y() end
    else
        if below_fits then y = below_y
        elseif above_fits then y = above_y
        else y = fallback_y() end
    end
    local x = math.floor((left + right - w) / 2)
    x = math.max(margin, math.min(sw - margin - w, x))
    return x, math.floor(y)
end

---------------------------------------------------------------------------
-- Handles
---------------------------------------------------------------------------

-- Distance from pos to one Android-style handle: its round body (a circle)
-- or the square corner reaching into the selection.
local function distanceToHandle(pos, hd)
    local dx, dy = pos.x - hd.center_x, pos.y - hd.center_y
    local d_circle = math.sqrt(dx * dx + dy * dy) - hd.r
    if d_circle < 0 then d_circle = 0 end
    local x0 = math.min(hd.center_x, hd.corner_x)
    local x1 = math.max(hd.center_x, hd.corner_x)
    local y0 = math.min(hd.center_y, hd.corner_y)
    local y1 = math.max(hd.center_y, hd.corner_y)
    local ddx = math.max(x0 - pos.x, 0, pos.x - x1)
    local ddy = math.max(y0 - pos.y, 0, pos.y - y1)
    return math.min(d_circle, math.sqrt(ddx * ddx + ddy * ddy))
end

-- The handle under pos, if any: { which = "start"|"stop", dx, dy }, where
-- (dx, dy) leads from pos to the end of the selection that handle marks.
-- Keeping that offset while dragging is what keeps the finger off the text.
function FingerTips:handleAt(pos)
    local layout = self.layout
    if not (layout and layout.handles and pos) then return nil end
    local hg = layout.handles
    local lines = self:getLineBoxes()
    if not lines then return nil end
    -- A generous reach: a quick, imprecise grab should still catch the
    -- handle instead of falling through to the page.
    local reach = math.max(Screen:scaleBySize(18), hg.r)
    local best, best_d
    for _, which in ipairs({ "start", "stop" }) do
        local hd = hg[which]
        local d = distanceToHandle(pos, hd)
        if d <= reach and (not best_d or d < best_d) then
            best, best_d = which, d
        end
    end
    if not best then return nil end
    local hd = hg[best]
    local ex = best == "start" and hd.corner_x + 1 or hd.corner_x - 1
    local ey = best == "start"
        and (lines[1].y + lines[1].h / 2)
        or (lines[#lines].y + lines[#lines].h / 2)
    return { which = best, dx = ex - pos.x, dy = ey - pos.y }
end

-- Dragging one handle means the other end stays put: make that end the
-- point KOReader extends the selection from, as if the hold started there.
-- Returns false when there is no selection to work with.
function FingerTips:beginHandleDrag(which)
    local hl = self.ui.highlight
    local lines = self:getLineBoxes()
    if not lines then return false end
    local ax, ay, fx, fy
    if which == "stop" then
        local l = lines[1]
        ax, ay = l.x + 1, l.y + l.h / 2
        local e = lines[#lines]
        fx, fy = e.x + e.w - 1, e.y + e.h / 2
    else
        local l = lines[#lines]
        ax, ay = l.x + l.w - 1, l.y + l.h / 2
        local e = lines[1]
        fx, fy = e.x + 1, e.y + e.h / 2
    end
    local anchor = self.ui.view:screenToPageTransform(
        Geom:new{ x = math.floor(ax), y = math.floor(ay), w = 0, h = 0 })
    if anchor then hl.hold_pos = anchor end
    -- Remember which one moved: update() hides exactly that handle, however
    -- wildly focus jumps during a fast drag.
    self.drag_which = which
    -- The magnifier comes back on the end being dragged, below it.
    self.focus = { x = fx, y = fy }
    self.end_pos = { x = fx, y = fy } -- the end in use, for "auto"
    self.handle_dx = 0
    self.handle_dy = 0
    self.phase = "handle"
    self:showLoupeNow() -- the finger just landed on the handle
    self:update()
    return true
end

function FingerTips:moveHandle(pos, dx, dy)
    if not pos then return end
    self.handle_dx = dx or 0
    self.handle_dy = dy or 0
    -- The handle keeps the offset it was grabbed with, like Android: the
    -- selection edge stays at the handle, off the finger, so the finger
    -- doesn't cover the text being selected. The finger's own point is what
    -- decides whether this drag reaches a corner for across-page scrolling.
    self:panTo(Geom:new{
        x = pos.x + self.handle_dx,
        y = pos.y + self.handle_dy,
        w = 0, h = 0,
    }, pos)
end

function FingerTips:endHandleDrag()
    -- KOReader's long-hold timer is restarted by every selection change;
    -- stop it, as a normal release would.
    local hl = self.ui.highlight
    if hl._resetHoldTimer then pcall(hl._resetHoldTimer, hl, true) end
    self:hideLoupe()
    self.parked_phase = nil
    self.drag_which = nil
    self.phase = "bar"
    self.focus = nil
    self:update()
end

---------------------------------------------------------------------------
-- Menu
---------------------------------------------------------------------------

function FingerTips:showArrange()
    -- Opened from the menu, which stays open underneath: refresh the whole
    -- screen, or e-ink only redraws the menu row that was tapped.
    UIManager:show(Arrange:new{ hl = self.ui.highlight }, "flashui")
end

function FingerTips:addToMainMenu(menu_items)
    -- Reading-only settings: leave the file browser's menu alone.
    if not self.ui.highlight then return end
    local pause_choices = {}
    for i = 1, #LOUPE_PAUSE_CHOICES do
        local v = LOUPE_PAUSE_CHOICES[i]
        pause_choices[#pause_choices + 1] = {
            text = T(_("%1 s"), v),
            radio = true,
            checked_func = function() return self.loupe_delay == v end,
            callback = function() self:setLoupeTiming("pause", v) end,
        }
    end
    local live_choices = {}
    for i = 1, #LOUPE_LIVE_CHOICES do
        local v = LOUPE_LIVE_CHOICES[i]
        local item = {
            radio = true,
            checked_func = function() return self.loupe_live == v end,
            callback = function() self:setLoupeTiming("live", v) end,
        }
        if v > 0 then
            item.text = T(_("%1 per second"), math.floor(1 / v + 0.5))
        else
            item.text = _("Every movement")
            item.help_text = _("Moves with your finger on every change. Smooth on phones, tablets and desktops; heavy on e-ink.")
        end
        live_choices[#live_choices + 1] = item
    end
    menu_items.fingertips = {
        text = _("FingerTips"),
        sorting_hint = "tools",
        sub_item_table = {
            {
                text = _("FingerTips on"),
                help_text = _("Off: text selection works as it does without FingerTips."),
                checked_func = function() return self.enabled end,
                callback = function()
                    self.enabled = not self.enabled
                    G_reader_settings:saveSetting("fingertips_enabled", self.enabled)
                    if not self.enabled then
                        self:closeBar()
                        self:hideLoupe()
                        self.phase = nil
                        self.parked_phase = nil
                        self.drag_which = nil
                        self:update()
                    end
                end,
                separator = true,
            },
            {
                text = _("Use FingerTips menu"),
                help_text = _("Off: FingerTips shows the magnifier but leaves your highlight menu alone, so another plugin's menu shows instead."),
                enabled_func = function() return self.enabled end,
                checked_func = function() return self.show_menu end,
                callback = function()
                    self.show_menu = not self.show_menu
                    G_reader_settings:saveSetting("fingertips_menu", self.show_menu)
                    if not self.show_menu then
                        self:closeBar()
                    end
                end,
            },
            {
                text = _("Magnifier"),
                help_text = _("Off: the zoomed preview is not shown; selecting and the handles are unchanged."),
                enabled_func = function() return self.enabled end,
                checked_func = function() return self.show_loupe end,
                callback = function()
                    self.show_loupe = not self.show_loupe
                    G_reader_settings:saveSetting("fingertips_loupe", self.show_loupe)
                    if not self.show_loupe then
                        self:hideLoupe()
                        self:update()
                    end
                end,
                separator = true,
            },
            {
                text = _("Magnifier follow"),
                help_text = _("How the magnifier tracks your finger while you drag."),
                enabled_func = function() return self.enabled and self.show_loupe end,
                sub_item_table = {
                    {
                        text = _("On pause"),
                        help_text = _("The magnifier stays where it is and moves to the selection end when your finger rests."),
                        radio = true,
                        checked_func = function() return self.loupe_follow == "pause" end,
                        callback = function() self:setLoupeFollow("pause") end,
                    },
                    {
                        text = _("Live"),
                        help_text = _("The magnifier follows your finger, moving a few times a second instead of on every movement."),
                        radio = true,
                        checked_func = function() return self.loupe_follow == "live" end,
                        callback = function() self:setLoupeFollow("live") end,
                    },
                },
            },
            {
                -- Only used by "On pause"; greyed in "Live" to show where it
                -- applies without hiding the whole setting.
                text = _("Pause before catching up"),
                enabled_func = function()
                    return self.enabled and self.show_loupe
                        and self.loupe_follow == "pause"
                end,
                sub_item_table = pause_choices,
            },
            {
                -- Only used by "Live".
                text = _("Live refresh rate"),
                enabled_func = function()
                    return self.enabled and self.show_loupe
                        and self.loupe_follow == "live"
                end,
                sub_item_table = live_choices,
            },
            {
                -- Off a book (e.g. the file browser) the action list can't be
                -- built, so this is greyed. Say why in the label itself, not
                -- only in the long-press help, so the greying isn't a mystery.
                -- When it's greyed because the menu toggle above is off, that
                -- toggle is the explanation, so leave the label plain.
                text_func = function()
                    if self.enabled and self.show_menu and self.ui.highlight == nil then
                        return _("Customize menu (only with book open)")
                    end
                    return _("Customize menu")
                end,
                help_text = _("Available while you're reading a book: the list of actions comes from the open book."),
                enabled_func = function()
                    return self.enabled and self.show_menu and self.ui.highlight ~= nil
                end,
                keep_menu_open = true,
                callback = function() self:showArrange() end,
            },
        },
    }
end

return FingerTips
