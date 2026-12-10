--[[
FingerTips: geometry and drawing of the magnifier and the selection handles.

While you drag, the magnifier shows a zoomed copy of the page around the end
of the selection, near it, so the words under your fingertip stay
readable. It is placed from that end, not from the finger, so it moves only
when the selection does — cheaper on e-ink. The handles are Android-style
(round body, one square corner) below their lines at both ends of the
selection, the corner pointing into the text, so the finger grabs them from
below.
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
-- shows more text in the same bubble and is cheaper to repaint on e-ink.
-- LEAD is the fraction of the source that lies before the selection end
-- (in reading order), so most of the bubble shows the text still ahead.
local ZOOM = 1.05
local MAG_LINES = 2.86
local MAG_ASPECT = 4.0
local LEAD = 0.35
-- Minimum gap between the selection end and the bubble, in screen-scaled
-- units: with small fonts the bubble is small too, and the finger would
-- cover it without a finger-sized clearance.
local FINGER_GAP = 30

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

-- The handles are Android/Material style: a round body with one square
-- corner. Both sit below their line, the corner pointing into the selection:
-- the start handle's corner is its top-right, the stop handle's its top-left.
function Panel.handleGeometry(lines)
    local first, last = lines[1], lines[#lines]
    local line_h = averageLineHeight(lines)
    local r = math.max(4, math.floor(line_h * 0.4 + 0.5))
    local start = {
        corner_x = first.x, corner_y = first.y + first.h,
        center_x = first.x - r, center_y = first.y + first.h + r,
        r = r,
    }
    local stop = {
        corner_x = last.x + last.w, corner_y = last.y + last.h,
        center_x = last.x + last.w + r, center_y = last.y + last.h + r,
        r = r,
    }
    local function rect(hd)
        local x0 = math.min(hd.corner_x, hd.center_x - r)
        local x1 = math.max(hd.corner_x, hd.center_x + r)
        local y0 = math.min(hd.corner_y, hd.center_y - r)
        local y1 = math.max(hd.corner_y, hd.center_y + r)
        return Geom:new{ x = x0 - 1, y = y0 - 1, w = x1 - x0 + 2, h = y1 - y0 + 2 }
    end
    return {
        start = start, stop = stop, r = r, depth = 2 * r,
        region = rect(start):combine(rect(stop)),
    }
end

-- One handle: a filled circle plus the quadrant between its centre and the
-- square corner (the union is the Android droplet shape).
local function drawHandle(bb, hd, dx, dy)
    local r = hd.r
    local cx = math.floor(hd.center_x + dx + 0.5)
    local cy = math.floor(hd.center_y + dy + 0.5)
    local sx = math.floor(math.min(hd.center_x, hd.corner_x) + dx + 0.5)
    local sy = math.floor(math.min(hd.center_y, hd.corner_y) + dy + 0.5)
    bb:paintRect(sx, sy, r, r, Blitbuffer.COLOR_BLACK)
    bb:paintCircle(cx, cy, r, Blitbuffer.COLOR_BLACK)
end

local function drawHandles(bb, hg, dx, dy, hide)
    for _, which in ipairs({ "start", "stop" }) do
        if which ~= hide then
            drawHandle(bb, hg[which], dx, dy)
        end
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
rtl: the text is read right to left, so the source is offset the other way.
]]
function Panel.computeLoupe(focus, line_h, border, radius, rtl)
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

    -- Above the selection's end; below it when there's no room above.
    local gap = math.max(Screen:scaleBySize(FINGER_GAP), math.floor(line_h * 0.9 + 0.5))
    -- The selection edge is LEAD of the way into the bubble; shift the
    -- bubble by the same amount so that edge sits directly above the
    -- page's selection edge, while most of the bubble shows text ahead.
    local lead = rtl and (1 - LEAD) or LEAD
    local bx = math.floor(focus.x - bw * lead + 0.5)
    bx = math.max(margin, math.min(screen_w - margin - bw, bx))
    -- If the bubble had to be clamped at the screen edge, the source is
    -- shifted instead so the edge still lands above its place on the page.
    local edge = math.max(0, math.min(bw, focus.x - bx))
    local by = math.floor(focus.y - gap - bh + 0.5)
    if by < margin then
        local below = math.floor(focus.y + gap + 0.5)
        if below + bh <= screen_h - margin then
            by = below
        else
            by = math.max(margin, math.min(screen_h - margin - bh, by))
        end
    end

    -- The text around the selection's end, kept on screen. Most of the
    -- bubble shows what comes next: less of the source before the end in
    -- LTR, mirrored for RTL. The exact amount follows where the edge had
    -- to land in the (possibly clamped) bubble.
    local sx = math.floor(focus.x - edge * src_w / bw + 0.5)
    sx = math.max(0, math.min(screen_w - src_w, sx))
    local sy = math.floor(focus.y - src_h / 2 + 0.5)
    sy = math.max(0, math.min(screen_h - src_h, sy))

    local corners = {
        { x = bx, y = by }, { x = bx + bw, y = by },
        { x = bx + bw, y = by + bh }, { x = bx, y = by + bh },
    }
    local r = math.max(0, math.min(radius, bw / 2, bh / 2))
    local radii = { r, r, r, r }
    -- The outlines are built at paint time: computing them here would run on
    -- every movement, even when the resulting layout is never painted.
    return {
        region = Geom:new{ x = bx, y = by, w = bw, h = bh },
        sx = sx, sy = sy, sw = src_w, sh = src_h,
        corners = corners, radii = radii,
        border = math.max(1, border),
        key = string.format("m%d,%d,%d,%d,%d,%d,%d,%d", bx, by, bw, bh, sx, sy, src_w, src_h),
    }
end

--[[
Works out what to draw. lines: screen boxes of the selected lines, top to
bottom. opts: border and radius (pixels, already screen-scaled), focus
(screen point the magnifier shows and sits at; it is left out without it),
rtl (the text reads right to left), no_handles (the first selection drag
draws none) and hide_handle ("start" or "stop": the one being dragged).
Returns nil when there is nothing to draw.
]]
function Panel.computeLayout(lines, opts)
    local screen_w, screen_h = Screen:getWidth(), Screen:getHeight()
    local layout = { parts = {} }
    local line_h = averageLineHeight(lines)

    local region
    if not opts.no_handles then
        layout.handles = Panel.handleGeometry(lines)
        layout.hide_handle = opts.hide_handle
        region = layout.handles.region
        local s, e = layout.handles.start, layout.handles.stop
        table.insert(layout.parts, string.format("h%.1f,%.1f,%.1f,%.1f;%.1f,%.1f,%.1f,%.1f;%d",
            s.corner_x, s.corner_y, s.center_x, s.center_y,
            e.corner_x, e.corner_y, e.center_x, e.center_y, layout.handles.r))
        table.insert(layout.parts, opts.hide_handle or "-")
    end

    if opts.focus then
        local loupe = Panel.computeLoupe(opts.focus, line_h, opts.border, opts.radius,
            opts.rtl)
        if loupe then
            layout.loupe = loupe
            region = region and region:combine(loupe.region) or loupe.region
            table.insert(layout.parts, loupe.key)
        end
    end

    if not region then return nil end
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

    local outer = loupe.outer
    local inner = loupe.inner
    if not outer then
        outer = roundedPath(loupe.corners, loupe.radii, 0)
        inner = roundedPath(loupe.corners, loupe.radii, loupe.border)
        loupe.outer, loupe.inner = outer, inner
    end
    -- The masks only depend on the bubble's geometry, which stays the same
    -- while the page repaints under a resting magnifier: build them once per
    -- layout, not on every paint.
    local outer_mask = loupe.outer_mask
    local inner_mask = loupe.inner_mask
    if not outer_mask then
        outer_mask = ffi.new("uint8_t[?]", w * h)
        inner_mask = ffi.new("uint8_t[?]", w * h)
        fillPath(outer_mask, w, h, reg.x, reg.y, outer)
        fillPath(inner_mask, w, h, reg.x, reg.y, inner)
        loupe.outer_mask, loupe.inner_mask = outer_mask, inner_mask
    end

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
                if inner_mask[m] == 1 then
                    cpx[co + col] = spx[so + col]
                elseif outer_mask[m] == 1 then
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
                if inner_mask[m] == 1 then
                    cpx[co + col] = spx[so + col]
                elseif outer_mask[m] == 1 then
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
                if inner_mask[m] == 1 then
                    local di, si = co + col * bpp, so + col * bpp
                    for k = 0, bpp - 1 do cpx[di + k] = spx[si + k] end
                elseif outer_mask[m] == 1 then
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
    if layout.handles then
        drawHandles(bb, layout.handles, x, y, layout.hide_handle)
    end
    if canvas then
        local reg = layout.loupe.region
        bb:blitFrom(canvas, x + reg.x, y + reg.y, 0, 0, reg.w, reg.h)
        canvas:free()
    end
end

return Panel
