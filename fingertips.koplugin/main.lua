--[[
FingerTips

While you hold and drag to select text, your fingertip covers the words you
are selecting. FingerTips:

  * shows a magnifier above your finger, like Android's: a zoomed copy of
    the page around the end of the selection, so the words under your
    fingertip stay readable;
  * selects whole words, snapping the end to word boundaries as you drag,
    and lets either end cross the other;
  * shows Android-style handles at both ends of the selection from the
    moment you start;
  * when you lift your finger, replaces KOReader's highlight popup with a
    compact action bar above the selection, built from that same popup's
    buttons, in the order you choose, a set at a time (More shows the next
    set and wraps around);
  * lets you drag either handle to adjust the selection: the bar steps aside
    and the magnifier comes back while you drag;
  * scrolls the page when you drag the end to the top or bottom edge.

How it hooks in:
  * Drawing: a ReaderView "view module", painted after the page and its
    highlights on every repaint.
  * State: thin wrappers around this reader's ReaderHighlight instance
    (onHold, onHoldPan, onHoldRelease, clear, onShowHighlightMenu). The
    originals still do all the selecting; FingerTips only draws, and shows
    its bar where KOReader would show its popup.
]]

local Device = require("device")
local Event = require("ui/event")
local Geom = require("ui/geometry")
local Size = require("ui/size")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")
local _ = require("gettext")

local Actions = require("fingertips_actions")
local Arrange = require("fingertips_arrange")
local Bar = require("fingertips_bar")
local Panel = require("fingertips_panel")

local Screen = Device.screen

-- Auto-scroll while the end of the selection is dragged to an edge: the
-- page scrolls in steps, like Android, until the finger leaves the edge.
local EDGE_ZONE = 0.07          -- of the screen height, at top and bottom
local SCROLL_STEP = 1 / 3       -- of the screen height, per step
local SCROLL_FIRST_DELAY = 0.5  -- seconds of holding at the edge before it starts
local SCROLL_INTERVAL = 0.5     -- seconds between steps (e-ink is slow)

-- Outline thickness and corner radius. The outline uses KOReader's own
-- window-frame border, so it is exactly as thick as the frames of
-- KOReader's menus and dialogs; the radius is in Screen:scaleBySize units.
local BORDER = Size.border.window
local RADIUS = Screen:scaleBySize(9)


-- Not is_doc_only: the plugin also loads in the file browser, so its
-- settings are reachable from the home screen, not only while reading.
-- The selection hooks still only run in the reader (onReaderReady).
local FingerTips = WidgetContainer:extend{
    name = "fingertips",
}

function FingerTips:init()
    self.enabled = G_reader_settings:nilOrTrue("fingertips_enabled")
    self.show_menu = G_reader_settings:nilOrTrue("fingertips_menu")
    self.border = BORDER
    self.radius = RADIUS
    self.finger = nil -- screen point of the finger
    self.focus = nil  -- screen point the magnifier centres on (the selection end)
    self.anchor = nil -- screen point of the selection end that stays put
    -- nil: nothing shown; "drag": selecting (magnifier + handles);
    -- "bar": action bar shown (handles); "handle": dragging a handle
    -- (magnifier + handles)
    self.phase = nil
    self.layout = nil -- what to draw
    self.key = nil    -- fingerprint of the layout, to skip redundant refreshes
    self.bar = nil
    self.scroll_dir = 0    -- -1 up, 1 down, 0 not auto-scrolling
    self.scroll_active = false
    self.scroll_timer = nil
    self.handle_dx = 0     -- sideways offset while a handle is dragged
    self.ui.menu:registerToMainMenu(self)
end

function FingerTips:onReaderReady()
    self.ui.view:registerViewModule("fingertips", self)
    self:wrapHighlight()
    -- The plugin scrolls at the edges itself; KOReader's corner scrolling
    -- would fight it. When the plugin is off, KOReader's own behaviour stays.
    if self.enabled and self.ui.highlight then
        self.ui.highlight.allow_corner_scroll = false
    end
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
        if plugin.enabled and ges and ges.pos and not ges.from_keyselection then
            this.allow_corner_scroll = false -- FingerTips scrolls at the edges itself
            plugin.finger = { x = ges.pos.x, y = ges.pos.y }
            plugin.focus = plugin.finger
            plugin.anchor = nil
            plugin.scroll_anchor_xp = nil
            plugin.handle_dx = 0
            if this.hold_pos and this.selected_text then
                -- Anchor the selection at the start of the long-pressed
                -- word, as Android does, so dragging keeps the whole word.
                plugin:anchorFromWord(this)
                plugin.scroll_anchor_xp = this.selected_text_start_xpointer
                plugin.phase = "drag"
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
        plugin.finger = { x = ges.pos.x, y = ges.pos.y }
        plugin:updateAutoScroll(ges.pos)
        return plugin:panTo(ges.pos)
    end

    local orig_onHoldRelease = hl.onHoldRelease
    hl.onHoldRelease = function(this, ...)
        plugin:stopAutoScroll()
        -- Finger lifted: drop the magnifier before whatever comes next.
        if plugin.phase == "drag" or plugin.phase == "handle" then
            plugin.phase = nil
            plugin.focus = nil
            plugin:update()
        end
        return orig_onHoldRelease(this, ...)
    end

    local orig_clear = hl.clear
    hl.clear = function(this, ...)
        plugin:stopAutoScroll()
        local ret = orig_clear(this, ...)
        plugin:closeBar()
        plugin.phase = nil
        plugin.focus = nil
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
    local sel = hl.selected_text
    if not (hl.hold_pos and sel and sel.sboxes and #sel.sboxes > 0) then
        return nil
    end
    local sboxes = sel.sboxes
    -- A long-pressed word comes with a single box, which for a word that
    -- wraps (Some-|where) covers both lines and the space between: ask
    -- crengine for that word's boxes line by line instead.
    if #sboxes == 1 and self.ui.rolling and type(sel.pos0) == "string" and type(sel.pos1) == "string" then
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
    return lines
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
    self.anchor = { x = ax, y = ay }
end

-- Which edge of the word under the dragged point to snap to: the one away
-- from the fixed end, so the selection always covers whole words.
local function snapEdge(box, anchor)
    local end_edge
    if anchor.y < box.y then
        end_edge = true -- the fixed end is above: dragging down
    elseif anchor.y > box.y + box.h then
        end_edge = false -- the fixed end is below: dragging up
    elseif anchor.x < box.x then
        end_edge = true
    elseif anchor.x > box.x + box.w then
        end_edge = false
    else -- the fixed end is in this word: take the far edge
        end_edge = anchor.x < box.x + box.w / 2
    end
    local x = end_edge and (box.x + box.w - 1) or (box.x + 1)
    return x, box.y + box.h / 2
end

-- The point KOReader should get: the edge of the word at pos, in the
-- direction away from the fixed end of the selection.
function FingerTips:snapToWord(pos)
    if not (self.ui.rolling and self.ui.document and self.ui.view and self.anchor) then
        return pos
    end
    local page_pos = self.ui.view:screenToPageTransform(
        Geom:new{ x = pos.x, y = pos.y, w = 0, h = 0 })
    if not page_pos then return pos end
    local ok, word = pcall(self.ui.document.getWordFromPosition,
        self.ui.document, page_pos, true)
    if not (ok and word and word.sbox) then return pos end
    local box = self.ui.view:pageToScreenTransform(page_pos.page, word.sbox)
    if not (box and box.w > 0 and box.h > 0) then return pos end
    local x, y = snapEdge(box, self.anchor)
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    x = math.max(0, math.min(sw - 1, x))
    y = math.max(0, math.min(sh - 1, y))
    return Geom:new{ x = x, y = y, w = 0, h = 0 }
end

-- Hands a snapped point to KOReader and moves the magnifier to it.
function FingerTips:panTo(pos)
    local snapped = self:snapToWord(pos)
    self.focus = { x = snapped.x, y = snapped.y }
    if not self.finger then self.finger = { x = pos.x, y = pos.y } end
    local ret
    if self._doPan then ret = self._doPan({ ges = "hold_pan", pos = snapped }) end
    self:update()
    return ret
end

---------------------------------------------------------------------------
-- Auto-scroll
---------------------------------------------------------------------------

local function edgeDirection(pos)
    local sh = Screen:getHeight()
    local zone = math.max(Screen:scaleBySize(30), math.floor(sh * EDGE_ZONE))
    if pos.y < zone then return -1 end
    if pos.y > sh - zone then return 1 end
    return 0
end

function FingerTips:updateAutoScroll(pos)
    local dir = pos and edgeDirection(pos) or 0
    if dir ~= 0 and self.ui.rolling and self.ui.document then
        self.scroll_dir = dir
        if not self.scroll_active then
            self.scroll_active = true
            if not self.scroll_timer then
                self.scroll_timer = function() self:autoScrollTick() end
            end
            UIManager:scheduleIn(SCROLL_FIRST_DELAY, self.scroll_timer)
        end
    else
        self:stopAutoScroll()
    end
end

function FingerTips:stopAutoScroll()
    self.scroll_active = false
    self.scroll_dir = 0
    if self.scroll_timer then UIManager:unschedule(self.scroll_timer) end
end

-- One step, after KOReader's own corner-scroll code: in single-page mode it
-- switches to scroll mode, moves the page, and shifts the selection's fixed
-- end by the same amount so it stays on the same text.
function FingerTips:scrollStep(dir)
    local hl = self.ui.highlight
    local doc = self.ui.document
    local rolling = self.ui.rolling
    local hl_xp = self.scroll_anchor_xp or (hl and hl.selected_text_start_xpointer)
    if not (doc and rolling and hl_xp and hl.hold_pos) then return false end
    if doc:getVisiblePageCount() ~= 1 then return false end
    local orig_y = doc:getScreenPositionFromXPointer(hl_xp)
    if not orig_y then return false end
    if self.ui.view.view_mode ~= "scroll" then
        local restore_xpointer = doc:getXPointer()
        if not hl.restore_page_mode_func then
            hl.restore_page_mode_func = function()
                self.ui:handleEvent(Event:new("SetViewMode", "page"))
                rolling:onGotoXPointer(restore_xpointer, hl_xp)
            end
        end
        self.ui:handleEvent(Event:new("SetViewMode", "scroll"))
    end
    rolling:_gotoPos(doc:getCurrentPos() + dir * math.floor(Screen:getHeight() * SCROLL_STEP))
    local new_y = doc:getScreenPositionFromXPointer(hl_xp)
    if not new_y then return false end
    local delta = new_y - orig_y
    hl.hold_pos.y = hl.hold_pos.y + delta
    if self.anchor then self.anchor.y = self.anchor.y + delta end
    UIManager:setDirty(hl.dialog, "ui")
    return true
end

function FingerTips:autoScrollTick()
    if not self.scroll_active then return end
    if not (self.phase == "drag" or self.phase == "handle") or self.scroll_dir == 0 then
        self:stopAutoScroll()
        return
    end
    if self:scrollStep(self.scroll_dir) and self.finger then
        local x = self.finger.x + (self.phase == "handle" and (self.handle_dx or 0) or 0)
        self:panTo(Geom:new{ x = x, y = self.finger.y, w = 0, h = 0 })
    end
    if self.scroll_active then
        UIManager:scheduleIn(SCROLL_INTERVAL, self.scroll_timer)
    end
end

-- Recompute what to show for the current phase and selection, and ask for a
-- refresh of the affected area only if something actually changed.
function FingerTips:update()
    local layout
    if self.enabled and self.phase then
        local lines = self:getLineBoxes()
        if lines then
            local magnify = self.phase == "drag" or self.phase == "handle"
            layout = Panel.computeLayout(lines, {
                border = self.border,
                radius = self.radius,
                focus = magnify and self.focus or nil,
                finger = magnify and self.finger or nil,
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
    hl.highlight_dialog = bar -- so KOReader's own actions close it when done
    UIManager:show(bar, "ui", bar.bar_rect)
    return true
end

function FingerTips:closeBar()
    if self.bar then
        UIManager:close(self.bar) -- onBarClosed() does the rest
    end
end

function FingerTips:onBarClosed(bar)
    if self.bar ~= bar then return end
    self.bar = nil
    local hl = self.ui.highlight
    if hl.highlight_dialog == bar then hl.highlight_dialog = nil end
    if self.phase == "bar" or self.phase == "handle" then
        self.phase = nil
        self:update()
    end
end

-- Where the bar goes: above the selection, clear of the handles; below it
-- if there's no room above; centred over it, kept on screen.
function FingerTips:barPosition(w, h)
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local margin = Screen:scaleBySize(6)
    local lines = self:getLineBoxes()
    if not lines then
        return math.floor((sw - w) / 2), math.floor((sh - h) / 2)
    end
    local hg = Panel.handleGeometry(lines)
    -- Keep the bar clear of the handle on that side, then a little air.
    local gap = hg.gap + hg.r + Screen:scaleBySize(6)
    local top = lines[1].y
    local bottom = lines[#lines].y + lines[#lines].h
    local left, right = math.huge, -math.huge
    for _, l in ipairs(lines) do
        left = math.min(left, l.x)
        right = math.max(right, l.x + l.w)
    end
    local y
    if top - gap - h >= 0 then
        y = top - gap - h
    elseif bottom + gap + h <= sh then
        y = bottom + gap
    elseif top > sh - bottom then
        y = 0
    else
        y = sh - h
    end
    local x = math.floor((left + right - w) / 2)
    x = math.max(margin, math.min(sw - margin - w, x))
    return x, math.floor(y)
end

---------------------------------------------------------------------------
-- Handles
---------------------------------------------------------------------------

local function distanceToSegment(px, py, x1, y1, x2, y2)
    local dx, dy = x2 - x1, y2 - y1
    local len2 = dx * dx + dy * dy
    local t = 0
    if len2 > 0 then
        t = ((px - x1) * dx + (py - y1) * dy) / len2
        t = math.max(0, math.min(1, t))
    end
    local qx, qy = x1 + t * dx, y1 + t * dy
    return math.sqrt((px - qx) ^ 2 + (py - qy) ^ 2)
end

-- The handle under pos, if any: { which = "start"|"stop", dx }, where dx
-- leads from pos to the selection edge that handle marks.
function FingerTips:handleAt(pos)
    local layout = self.layout
    if not (layout and layout.handles and pos) then return nil end
    local hg = layout.handles
    local reach = math.max(Screen:scaleBySize(30), hg.r * 2.5)
    local best, best_d
    for _, which in ipairs({ "start", "stop" }) do
        local hd = hg[which]
        -- Anywhere along the teardrop: the knob, its tail, or the edge.
        local d = distanceToSegment(pos.x, pos.y, hd.tip_x, hd.tip_y, hd.knob_x, hd.knob_y)
        if d <= reach and (not best_d or d < best_d) then
            best, best_d = which, d
        end
    end
    if not best then return nil end
    local hd = hg[best]
    local ex = best == "start" and hd.tip_x + 1 or hd.tip_x - 1
    return { which = best, dx = ex - pos.x, touch_pos = pos }
end

-- Dragging one handle means the other end stays put: make that end the
-- point KOReader extends the selection from, as if the hold started there.
function FingerTips:beginHandleDrag(which, touch_pos)
    local hl = self.ui.highlight
    local lines = self:getLineBoxes()
    if not lines then return end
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
    self.anchor = { x = ax, y = ay }
    -- Auto-scroll keeps the end that stays put on the same text: for the
    -- stop handle that is the selection's start, for the start handle its end.
    self.scroll_anchor_xp = nil
    local sel = hl.selected_text
    if sel then
        local xp = which == "stop" and sel.pos0 or sel.pos1
        if type(xp) == "string" then self.scroll_anchor_xp = xp end
    end
    -- The magnifier comes back on the end being dragged, under the finger.
    self.focus = { x = fx, y = fy }
    self.finger = touch_pos and { x = touch_pos.x, y = touch_pos.y } or { x = fx, y = fy }
    self.handle_dx = 0
    self.phase = "handle"
    self:update()
end

function FingerTips:moveHandle(pos, dx)
    if not pos then return end
    self.finger = { x = pos.x, y = pos.y }
    self.handle_dx = dx or 0
    self:updateAutoScroll(pos)
    -- Sideways, the handle keeps its offset from the finger (Android does
    -- the same); up and down it follows the finger exactly.
    self:panTo(Geom:new{ x = pos.x + self.handle_dx, y = pos.y, w = 0, h = 0 })
end

function FingerTips:endHandleDrag()
    self:stopAutoScroll()
    -- KOReader's long-hold timer is restarted by every selection change;
    -- stop it, as a normal release would.
    local hl = self.ui.highlight
    if hl._resetHoldTimer then pcall(hl._resetHoldTimer, hl, true) end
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
                    local hl = self.ui.highlight
                    if not self.enabled then
                        self:stopAutoScroll()
                        self:closeBar()
                        self.phase = nil
                        self:update()
                        if hl then
                            -- Hand corner scrolling back to KOReader.
                            if hl.restore_page_mode_func then
                                hl.restore_page_mode_func()
                                hl.restore_page_mode_func = nil
                            end
                            hl.allow_corner_scroll = G_reader_settings:nilOrTrue("highlight_corner_scroll")
                        end
                    elseif hl then
                        hl.allow_corner_scroll = false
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
