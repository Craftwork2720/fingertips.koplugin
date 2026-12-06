--[[
FingerTips: geometry and drawing of the magnifier and the selection handles.

While you drag, the magnifier shows a zoomed copy of the page around the end
of the selection, near it, so the words under your fingertip stay
readable. It is placed from that end, not from the finger, so it moves only
when the selection does — cheaper on e-ink. The handles are teardrops below
their lines at both ends of the selection (the start one below the first
line, the stop one below the last), so the finger grabs them from below.
]]

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Geom = require("ui/geometry")
local ffi = require("ffi")
local logger = require("logger")

local Screen = Device.screen

local Panel = {}

-- The magnifier enlarges the page by ZOOM, and shows about MAG_LINES line
-- heights of it; MAG_ASPECT is the source's width / height. A smaller ZOOM
-- is cheaper to repaint on e-ink.
local ZOOM = 2
local MAG_LINES = 2.2
local MAG_ASPECT = 2.6

local ARC_STEPS = 8 -- segments per rounded corner

local function sign(v)
    if v > 0 then return 1 elseif v < 0 then return -1 end
    return 0
end

-- Outline of a polygon with rounded corners, as a flat {x1, y1, x2, y2...}
-- list. With inset > 0, the outline is pulled inward by that much: corners
-- keep their arc centres, so convex radii shrink and concave ones grow,
-- which keeps the band between the two outlines exactly `inset` wide.
local function roundedPath(corners, radii, inset)
    local n = #corners
    local pts = {}
    for i = 1, n do
        local c = corners[i]
        local p = corners[(i - 2) % n + 1]
        local q = corners[i % n + 1]
        local d1x, d1y = sign(c.x - p.x), sign(c.y - p.y) -- incoming direction
        local d2x, d2y = sign(q.x - c.x), sign(q.y - c.y) -- outgoing direction
        local convex = (d1x * d2y - d1y * d2x) > 0
        -- sum of the inward normals of both edges (a diagonal, inward)
        local nx, ny = -d1y - d2y, d1x + d2x
        local vx, vy = c.x + inset * nx, c.y + inset * ny
        local r = radii[i]
        if inset > 0 then
            r = convex and math.max(0, r - inset) or (r + inset)
        end
        if r <= 0 then
            pts[#pts + 1] = vx
            pts[#pts + 1] = vy
        else
            local s = convex and 1 or -1 -- convex centres inside, concave outside
            local cx, cy = vx + s * r * nx, vy + s * r * ny
            local a1 = math.atan2(vy - d1y * r - cy, vx - d1x * r - cx)
            local a2 = math.atan2(vy + d2y * r - cy, vx + d2x * r - cx)
            local da = a2 - a1
            if da > math.pi then da = da - 2 * math.pi
            elseif da < -math.pi then da = da + 2 * math.pi end
            for k = 0, ARC_STEPS do
                local a = a1 + da * k / ARC_STEPS
                pts[#pts + 1] = cx + r * math.cos(a)
                pts[#pts + 1] = cy + r * math.sin(a)
            end
        end
    end
    return pts
end

-- Sets mask bytes to `value` (default 1) for pixels whose centre is inside
-- the closed path (even-odd rule). The mask covers the screen area
-- (ox, oy, w, h).
local function fillPath(mask, w, h, ox, oy, pts, value)
    value = value or 1
    local n = #pts / 2
    local min_y, max_y = math.huge, -math.huge
    for i = 2, #pts, 2 do
        if pts[i] < min_y then min_y = pts[i] end
        if pts[i] > max_y then max_y = pts[i] end
    end
    local row0 = math.max(0, math.floor(min_y - oy))
    local row1 = math.min(h - 1, math.ceil(max_y - oy))
    local xs = {}
    for row = row0, row1 do
        local y = oy + row + 0.5
        local cnt = 0
        for i = 0, n - 1 do
            local j = (i + 1) % n
            local y1, y2 = pts[2 * i + 2], pts[2 * j + 2]
            if (y1 <= y and y2 > y) or (y2 <= y and y1 > y) then
                local x1, x2 = pts[2 * i + 1], pts[2 * j + 1]
                cnt = cnt + 1
                xs[cnt] = x1 + (y - y1) * (x2 - x1) / (y2 - y1)
            end
        end
        for k = 2, cnt do -- insertion sort, cnt is small
            local v, m = xs[k], k - 1
            while m >= 1 and xs[m] > v do
                xs[m + 1] = xs[m]
                m = m - 1
            end
            xs[m + 1] = v
        end
        local base = row * w
        for k = 1, cnt - 1, 2 do
            local xa = math.max(0, math.ceil(xs[k] - ox - 0.5))
            local xb = math.min(w - 1, math.floor(xs[k + 1] - ox - 0.5))
            for x = xa, xb do
                mask[base + x] = value
            end
        end
    end
end

local function averageLineHeight(lines)
    local h = 0
    for i = 1, #lines do h = h + lines[i].h end
    return h / #lines
end
Panel.averageLineHeight = averageLineHeight

-- The two handles are both "lower" handles, like Android's stop handle: a
-- round knob below the line with a tapered tail reaching its bottom edge.
-- The start one sits below the first line, the stop one below the last.
function Panel.handleGeometry(lines)
    local first, last = lines[1], lines[#lines]
    local line_h = averageLineHeight(lines)
    local r = math.max(3, math.floor(line_h * 0.3 + 0.5))
    local gap = r * 1.6
    local start = {
        tip_x = first.x, tip_y = first.y + first.h,
        knob_x = first.x, knob_y = first.y + first.h + gap,
    }
    local stop = {
        tip_x = last.x + last.w, tip_y = last.y + last.h,
        knob_x = last.x + last.w, knob_y = last.y + last.h + gap,
    }
    local function rect(hd)
        local x0 = math.min(hd.tip_x, hd.knob_x - r)
        local x1 = math.max(hd.tip_x, hd.knob_x + r)
        local y0 = math.min(hd.tip_y, hd.knob_y - r)
        local y1 = math.max(hd.tip_y, hd.knob_y + r)
        return Geom:new{ x = x0 - 1, y = y0 - 1, w = x1 - x0 + 2, h = y1 - y0 + 2 }
    end
    return {
        start = start, stop = stop, r = r, gap = gap,
        region = rect(start):combine(rect(stop)),
    }
end

-- Fills the tapered tail: a triangle from a base 2r wide at the knob centre
-- to a point at the selection edge.
local function paintTail(bb, cx, cy, tip_x, tip_y, r)
    local len = math.abs(tip_y - cy)
    if len < 1 then return end
    local dir = tip_y > cy and 1 or -1
    for i = 0, len - 1 do
        local y = math.floor(cy + dir * i + 0.5)
        local t = i / len
        local half = r * (1 - t)
        if half >= 0.5 then
            local x = math.floor(cx - half + 0.5)
            local w = math.max(1, math.floor(2 * half + 0.5))
            bb:paintRect(x, y, w, 1, Blitbuffer.COLOR_BLACK)
        end
    end
    -- A tiny point at the very edge, so the tail visibly meets the text.
    bb:paintRect(math.floor(tip_x + 0.5), math.floor(tip_y + 0.5), 1, 1, Blitbuffer.COLOR_BLACK)
end

local function drawHandles(bb, hg, dx, dy)
    for _, hd in ipairs({ hg.start, hg.stop }) do
        paintTail(bb, hd.knob_x + dx, hd.knob_y + dy, hd.tip_x + dx, hd.tip_y + dy, hg.r)
        bb:paintCircle(math.floor(hd.knob_x + dx + 0.5), math.floor(hd.knob_y + dy + 0.5),
            hg.r, Blitbuffer.COLOR_BLACK)
    end
end

-- Bytes per pixel, for the buffer formats we can copy directly. Grey e-ink
-- Kobos draw in 8-bit grey, colour ones (and the desktop) in RGB; anything
-- with a whole number of bytes per pixel works.
local function pixelBytes(bb)
    local bpp = bb:getBytesPerPixel()
    if not bpp or bpp < 1 or bpp ~= math.floor(bpp) then return nil end
    return bpp
end

local function newBuffer(w, h, bbtype)
    local ok, bb = pcall(Blitbuffer.new, w, h, bbtype)
    if ok then return bb end
    logger.warn("FingerTips: could not allocate a", w, "x", h, "buffer")
end

--[[
Works out the magnifier's rectangle and the source area it copies.
focus: the screen point at the end of the selection; the bubble sits near
it and shows the text around it. It moves only when the selection changes
(word by word), so e-ink doesn't have to chase the finger.
]]
function Panel.computeLoupe(focus, line_h, border, radius)
    local screen_w, screen_h = Screen:getWidth(), Screen:getHeight()
    local margin = Screen:scaleBySize(6)

    local bw = math.max(1, math.floor(line_h * MAG_LINES * ZOOM * MAG_ASPECT + 0.5))
    local bh = math.max(1, math.floor(line_h * MAG_LINES * ZOOM + 0.5))
    local fit = math.min(1, (screen_w - 2 * margin) / bw, (screen_h - 2 * margin) / bh)
    if fit < 1 then
        bw, bh = math.floor(bw * fit), math.floor(bh * fit)
    end
    local src_w = math.max(1, math.floor(bw / ZOOM + 0.5))
    local src_h = math.max(1, math.floor(bh / ZOOM + 0.5))
    bw, bh = src_w * ZOOM, src_h * ZOOM

    -- Above the selection's end; below it when there's no room above.
    local gap = math.max(Screen:scaleBySize(10), math.floor(line_h * 0.9 + 0.5))
    local bx = math.floor(focus.x - bw / 2 + 0.5)
    bx = math.max(margin, math.min(screen_w - margin - bw, bx))
    local by = math.floor(focus.y - gap - bh + 0.5)
    if by < margin then
        local below = math.floor(focus.y + gap + 0.5)
        if below + bh <= screen_h - margin then
            by = below
        else
            by = math.max(margin, math.min(screen_h - margin - bh, by))
        end
    end

    -- The text around the selection's end, kept on screen.
    local sx = math.floor(focus.x - src_w / 2 + 0.5)
    sx = math.max(0, math.min(screen_w - src_w, sx))
    local sy = math.floor(focus.y - src_h / 2 + 0.5)
    sy = math.max(0, math.min(screen_h - src_h, sy))

    local corners = {
        { x = bx, y = by }, { x = bx + bw, y = by },
        { x = bx + bw, y = by + bh }, { x = bx, y = by + bh },
    }
    local r = math.max(0, math.min(radius, bw / 2, bh / 2))
    local radii = { r, r, r, r }
    local border_px = math.max(1, border)
    return {
        region = Geom:new{ x = bx, y = by, w = bw, h = bh },
        sx = sx, sy = sy, sw = src_w, sh = src_h,
        outer = roundedPath(corners, radii, 0),
        inner = roundedPath(corners, radii, border_px),
        key = string.format("m%d,%d,%d,%d,%d,%d,%d,%d", bx, by, bw, bh, sx, sy, src_w, src_h),
    }
end

--[[
Works out what to draw. lines: screen boxes of the selected lines, top to
bottom. opts: border and radius (pixels, already screen-scaled) and focus
(screen point of the selection's end; the magnifier is left out without it).
All the selected lines keep their handles.
Returns nil when there is nothing to draw.
]]
function Panel.computeLayout(lines, opts)
    local screen_w, screen_h = Screen:getWidth(), Screen:getHeight()
    local layout = { parts = {} }
    local line_h = averageLineHeight(lines)

    layout.handles = Panel.handleGeometry(lines)
    local region = layout.handles.region
    local s, e = layout.handles.start, layout.handles.stop
    table.insert(layout.parts, string.format("h%.1f,%.1f,%.1f,%.1f;%.1f,%.1f,%.1f,%.1f;%d",
        s.tip_x, s.tip_y, s.knob_x, s.knob_y,
        e.tip_x, e.tip_y, e.knob_x, e.knob_y, layout.handles.r))

    if opts.focus then
        local loupe = Panel.computeLoupe(opts.focus, line_h, opts.border, opts.radius)
        if loupe then
            layout.loupe = loupe
            region = region:combine(loupe.region)
            table.insert(layout.parts, loupe.key)
        end
    end

    layout.region = region:intersect(Geom:new{ x = 0, y = 0, w = screen_w, h = screen_h })
    layout.key = table.concat(layout.parts, ";")
    return layout
end

-- Nearest-neighbour copy of a source area of src into dst, scaled to fit.
local function scaleInto(dst, src, sx0, sy0, sw, sh, dw, dh, bpp)
    local sstride, dstride = tonumber(src.stride), tonumber(dst.stride)
    if bpp == 4 then
        local spx = ffi.cast("uint32_t*", src.data)
        local dpx = ffi.cast("uint32_t*", dst.data)
        sstride, dstride = sstride / 4, dstride / 4
        for y = 0, dh - 1 do
            local sy = sy0 + math.floor(y * sh / dh)
            local so = sy * sstride
            local doff = y * dstride
            for x = 0, dw - 1 do
                local sx = sx0 + math.floor(x * sw / dw)
                dpx[doff + x] = spx[so + sx]
            end
        end
    elseif bpp == 1 then
        local spx = ffi.cast("uint8_t*", src.data)
        local dpx = ffi.cast("uint8_t*", dst.data)
        for y = 0, dh - 1 do
            local sy = sy0 + math.floor(y * sh / dh)
            local so = sy * sstride
            local doff = y * dstride
            for x = 0, dw - 1 do
                local sx = sx0 + math.floor(x * sw / dw)
                dpx[doff + x] = spx[so + sx]
            end
        end
    else -- 2 or 3 bytes per pixel (RGB16, RGB24)
        local spx = ffi.cast("uint8_t*", src.data)
        local dpx = ffi.cast("uint8_t*", dst.data)
        for y = 0, dh - 1 do
            local sy = sy0 + math.floor(y * sh / dh)
            local so = sy * sstride
            local doff = y * dstride
            for x = 0, dw - 1 do
                local sx = sx0 + math.floor(x * sw / dw)
                local si, di = so + sx * bpp, doff + x * bpp
                for k = 0, bpp - 1 do
                    dpx[di + k] = spx[si + k]
                end
            end
        end
    end
end

-- The bytes of one black pixel of this buffer's format, for the border.
local function blackPixel(bbtype, bpp)
    local bytes = {}
    for k = 0, bpp - 1 do bytes[k] = 0 end
    local one = newBuffer(1, 1, bbtype)
    if not one then return bytes end
    one:fill(Blitbuffer.COLOR_BLACK)
    local ptr = ffi.cast("uint8_t*", one.data)
    for k = 0, bpp - 1 do bytes[k] = ptr[k] end
    one:free()
    return bytes
end

local function buildLoupe(bb, x, y, loupe)
    local t0 = os.clock()
    local reg = loupe.region
    local w, h = reg.w, reg.h
    local bpp = pixelBytes(bb)
    if not bpp then
        -- Unknown format: leave the page as it is rather than copy garbage.
        logger.warn("FingerTips: unsupported pixel format", bb:getType())
        return nil
    end
    local bbtype = bb:getType()

    -- Copy through unrotated buffers (blitFrom handles orientation), then
    -- scale the source area: nearest-neighbour, enough for a magnifier.
    local source = newBuffer(loupe.sw, loupe.sh, bbtype)
    local scaled = newBuffer(w, h, bbtype)
    local canvas = newBuffer(w, h, bbtype)
    if not (source and scaled and canvas) then
        if source then source:free() end
        if scaled then scaled:free() end
        if canvas then canvas:free() end
        return nil
    end
    source:fill(Blitbuffer.COLOR_WHITE)
    source:blitFrom(bb, 0, 0, x + loupe.sx, y + loupe.sy, loupe.sw, loupe.sh)
    scaleInto(scaled, source, 0, 0, loupe.sw, loupe.sh, w, h, bpp)
    canvas:blitFrom(bb, 0, 0, x + reg.x, y + reg.y, w, h)

    local outer = ffi.new("uint8_t[?]", w * h)
    local inner = ffi.new("uint8_t[?]", w * h)
    fillPath(outer, w, h, reg.x, reg.y, loupe.outer)
    fillPath(inner, w, h, reg.x, reg.y, loupe.inner)

    local sstride, cstride = tonumber(scaled.stride), tonumber(canvas.stride)
    if bpp == 4 then
        local spx = ffi.cast("uint32_t*", scaled.data)
        local cpx = ffi.cast("uint32_t*", canvas.data)
        sstride, cstride = sstride / 4, cstride / 4
        local black = 0xFF000000 -- opaque black
        for row = 0, h - 1 do
            local co = row * cstride
            local so = row * sstride
            local mo = row * w
            for col = 0, w - 1 do
                local m = mo + col
                if inner[m] == 1 then
                    cpx[co + col] = spx[so + col]
                elseif outer[m] == 1 then
                    cpx[co + col] = black
                end
            end
        end
    elseif bpp == 1 then
        local spx = ffi.cast("uint8_t*", scaled.data)
        local cpx = ffi.cast("uint8_t*", canvas.data)
        for row = 0, h - 1 do
            local co = row * cstride
            local so = row * sstride
            local mo = row * w
            for col = 0, w - 1 do
                local m = mo + col
                if inner[m] == 1 then
                    cpx[co + col] = spx[so + col]
                elseif outer[m] == 1 then
                    cpx[co + col] = 0
                end
            end
        end
    else
        local spx = ffi.cast("uint8_t*", scaled.data)
        local cpx = ffi.cast("uint8_t*", canvas.data)
        local black = blackPixel(bbtype, bpp)
        for row = 0, h - 1 do
            local co = row * cstride
            local so = row * sstride
            local mo = row * w
            for col = 0, w - 1 do
                local m = mo + col
                if inner[m] == 1 then
                    local di, si = co + col * bpp, so + col * bpp
                    for k = 0, bpp - 1 do cpx[di + k] = spx[si + k] end
                elseif outer[m] == 1 then
                    local di = co + col * bpp
                    for k = 0, bpp - 1 do cpx[di + k] = black[k] end
                end
            end
        end
    end
    source:free()
    scaled:free()
    logger.dbg(string.format("FingerTips: built magnifier %dx%d in %.1f ms",
        w, h, (os.clock() - t0) * 1000))
    return canvas
end

-- Draws the layout onto bb (the screen-sized page buffer at x, y), after the
-- page and its highlights are already there.
function Panel.paint(bb, x, y, layout)
    x, y = x or 0, y or 0
    -- Build the magnifier from the page before the handles are drawn, so
    -- its copy doesn't include them; then draw the handles and put the
    -- magnifier on top, where a floating UI element belongs.
    local canvas
    if layout.loupe then canvas = buildLoupe(bb, x, y, layout.loupe) end
    if layout.handles then drawHandles(bb, layout.handles, x, y) end
    if canvas then
        local reg = layout.loupe.region
        bb:blitFrom(canvas, x + reg.x, y + reg.y, 0, 0, reg.w, reg.h)
        canvas:free()
    end
end

return Panel
