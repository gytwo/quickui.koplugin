--[[
QuickUI - Page Browser

Standalone page-thumbnail navigation, self-contained in QuickUI. Provides two
views that do not require the page_scrubber plugin:

  * grid        - three side-by-side page thumbnails (previous / current / next),
                  the current one outlined. Tap a side thumbnail to jump there.
  * grid_simple - a single transparent card floating over the book showing the
                  current page with ‹ › step buttons and a ✕ close button.

Everything is built on stock KOReader APIs:
  * ui.thumbnail:getPageThumbnail(page, w, h, batch_id, callback) for thumbnails
  * Event("GotoPage", page) for jumping
  * ui.bookmark for the bookmark ribbon

The viewer is a single InputContainer widget. Only one instance may be open at a
time, so a stray gesture / action can't stack a second copy (which used to make
a jump snap back when the lower copy was dismissed).
]]

local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Event = require("ui/event")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local logger = require("logger")
local _ = require("gettext")
local Utils = require("qui_utils")

-- IconWidget is used for the pager chevrons (KOReader's own bundled icons).
-- Treated as optional so a missing module degrades to a text glyph instead of
-- breaking the whole preview.
local ok_icon, IconWidget = pcall(require, "ui/widget/iconwidget")
if not ok_icon then IconWidget = nil end

local Screen = Device.screen

local PagePreview = InputContainer:extend{
    name = "page_preview",
    is_doc_only = true,
    -- Transparent so grid_simple can show the book underneath. The grid view
    -- paints its own white background, so this is harmless there.
    transparent = true,
    view_mode = "grid",        -- "grid" | "grid_simple"
    initial_page = nil,        -- page to start on (defaults to the current one)
    -- True when the viewer was opened by swiping up from the bottom edge. The
    -- same gesture keeps being dispatched afterwards, so in that case an upward
    -- swipe must not be treated as a dismiss.
    opened_by_swipe_up = false,
}

-- ============================================================
-- Module state
-- ============================================================

-- Single-instance guard: at most one browser is on screen at a time.
local active_instance = nil

-- Prefix for ReaderThumbnail batch ids. Deliberately QuickUI-only: sharing a
-- prefix with the page_scrubber plugin would let either side cancel the
-- other's pending requests (both scan ui.thumbnail.thumbnails_requests for
-- their own prefix), and this module must stay usable after that plugin is
-- uninstalled.
local BATCH_PREFIX = "quickui_page_preview_"

local instance_seq = 0

-- Filled in at the bottom of the file. Declared here so methods defined above
-- can call back into the module's public open functions.
local PagePreviewModule = {}

-- ============================================================
-- Cross-session tile cache
-- ============================================================
--
-- Rendering one page thumbnail is the expensive part of this whole module;
-- reusing a finished one is free. Tiles therefore survive the widget that
-- produced them, keyed by the document plus the exact pixel size requested
-- (a tile scaled for one view is useless to the other).
--
-- The cache is small and bounded: a handful of pages per document, evicted
-- least-recently-used first. Entries are dropped wholesale when the document
-- changes, since page numbers would point at different content.
local tile_store = {
    doc_key = nil,     -- identifies the open document
    -- [size_key] = { [page] = { bb, last_used } }
    entries = {},
    -- Same per-size limit Page Scrubber applies to its own tile cache.
    max_per_size = 8,
    max_sizes = 4,
}

local function sizeKey(w, h)
    return tostring(w) .. "x" .. tostring(h)
end

local function documentKey(ui)
    local doc = ui and ui.document
    if not doc then return nil end
    local path = doc.file or (doc.getFilePath and doc:getFilePath())
    if path then return tostring(path) end
    -- Fall back to identifying by object: at least it is stable per open book.
    return tostring(doc)
end

local function resetStoreIfNeeded(ui)
    local key = documentKey(ui)
    if key and key ~= tile_store.doc_key then
        -- Different book: free everything, page numbers no longer correspond.
        for _, bucket in pairs(tile_store.entries) do
            for _, item in pairs(bucket) do
                if item and item.bb then pcall(function() item.bb:free() end) end
            end
        end
        tile_store.entries = {}
        tile_store.doc_key = key
    end
end

local function trimBucket(bucket)
    local n, oldest_page, oldest_used = 0, nil, math.huge
    for page, item in pairs(bucket) do
        n = n + 1
        if (item.last_used or 0) < oldest_used then
            oldest_used = item.last_used or 0
            oldest_page = page
        end
    end
    while n > tile_store.max_per_size and oldest_page do
        local victim = bucket[oldest_page]
        if victim and victim.bb then pcall(function() victim.bb:free() end) end
        bucket[oldest_page] = nil
        n = n - 1
        oldest_page, oldest_used = nil, math.huge
        for page, item in pairs(bucket) do
            if (item.last_used or 0) < oldest_used then
                oldest_used = item.last_used or 0
                oldest_page = page
            end
        end
    end
end

local function rememberTiles(cache, key)
    if type(cache) ~= "table" or not key then return end
    local bucket = tile_store.entries[key]
    if not bucket then
        bucket = {}
        tile_store.entries[key] = bucket
        -- Keep the number of distinct sizes bounded too.
        local sizes = 0
        for _ in pairs(tile_store.entries) do sizes = sizes + 1 end
        if sizes > tile_store.max_sizes then
            local victim_key
            for k in pairs(tile_store.entries) do
                if k ~= key then
                    victim_key = k
                    break
                end
            end
            if victim_key then
                for _, item in pairs(tile_store.entries[victim_key]) do
                    if item and item.bb then pcall(function() item.bb:free() end) end
                end
                tile_store.entries[victim_key] = nil
            end
        end
    end
    for page, item in pairs(cache) do
        if item and item.bb and not item.bb.freed then
            local existing = bucket[page]
            if existing and existing.bb and existing.bb ~= item.bb then
                pcall(function() existing.bb:free() end)
            end
            bucket[page] = { bb = item.bb, last_used = os.clock() }
        end
    end
    trimBucket(bucket)
end

-- Take a previously rendered tile, or nil.
local function recallTile(key, page)
    if not key then return nil end
    local bucket = tile_store.entries[key]
    local item = bucket and bucket[page]
    if item and item.bb and not item.bb.freed then
        item.last_used = os.clock()
        return item.bb
    end
    return nil
end

-- ============================================================
-- Helpers
-- ============================================================

local function nerdChar(cp)
    if cp < 0x80 then
        return string.char(cp)
    elseif cp < 0x800 then
        return string.char(0xC0 + math.floor(cp / 0x40), 0x80 + (cp % 0x40))
    elseif cp < 0x10000 then
        return string.char(0xE0 + math.floor(cp / 0x1000),
            0x80 + math.floor((cp % 0x1000) / 0x40), 0x80 + (cp % 0x40))
    end
    return string.char(0xF0 + math.floor(cp / 0x40000),
        0x80 + math.floor((cp % 0x40000) / 0x1000),
        0x80 + math.floor((cp % 0x1000) / 0x40), 0x80 + (cp % 0x40))
end

-- Nerd Font faces go through Utils.getFontFace so a missing symbols.ttf falls
-- back instead of returning nil (which would crash TextWidget:getSize()).
local function nerdFace(size)
    return Utils.getFontFace("symbols", math.max(1, math.floor(size)))
end

-- Rounded-rectangle primitives, matching the look of the original views.
local function paintCornerRect(bb, x, y, w, h, r, color, tl, tr, bl, br)
    if w <= 0 or h <= 0 then return end
    r = math.min(r, math.floor(w / 2), math.floor(h / 2))
    if r <= 0 then bb:paintRect(x, y, w, h, color); return end
    bb:paintRect(x + r, y, w - 2 * r, h, color)
    bb:paintRect(x, y + r, r, math.max(1, h - 2 * r), color)
    bb:paintRect(x + w - r, y + r, r, math.max(1, h - 2 * r), color)
    if not tl then bb:paintRect(x, y, r, r, color) end
    if not tr then bb:paintRect(x + w - r, y, r, r, color) end
    if not bl then bb:paintRect(x, y + h - r, r, r, color) end
    if not br then bb:paintRect(x + w - r, y + h - r, r, r, color) end
    for j = 0, r - 1 do
        local arc = math.ceil(math.sqrt(r * r - (r - j - 0.5) * (r - j - 0.5)))
        if arc > 0 then
            if tl then bb:paintRect(x + r - arc, y + j, arc, 1, color) end
            if tr then bb:paintRect(x + w - r, y + j, arc, 1, color) end
            if bl then bb:paintRect(x + r - arc, y + h - 1 - j, arc, 1, color) end
            if br then bb:paintRect(x + w - r, y + h - 1 - j, arc, 1, color) end
        end
    end
end

local function paintRoundRect(bb, x, y, w, h, r, color)
    paintCornerRect(bb, x, y, w, h, r, color, true, true, true, true)
end

-- Trace a rounded border of thickness `thick` around a rect, clearing the
-- outside of the curve to the background colour.
--
-- Row by row: work out how far the curve cuts in on each side, whiten that
-- sliver, then draw the border segment for the row. Port of Page Scrubber's
-- paintFrameOver, adapted to a plain background colour instead of restoring
-- snapped pixels.
local function paintFrameOver(bb, x, y, w, h, r, thick, bgcolor)
    if w <= 0 or h <= 0 then return end
    r = math.max(0, math.min(r, math.floor(w / 2), math.floor(h / 2)))
    thick = math.max(1, thick or 1)
    local bg = bgcolor or Blitbuffer.COLOR_WHITE
    local ri = math.max(0, r - thick)

    -- How far the curve cuts into the row at `j` rows from the nearest corner.
    local function inset(j, rad)
        if rad <= 0 or j >= rad then return 0 end
        local d = rad - j - 0.5
        return rad - math.ceil(math.sqrt(rad * rad - d * d))
    end

    for row = 0, h - 1 do
        local edge = math.min(row, h - 1 - row)
        -- Outer cut-in at this row (0 means the row is on the straight part).
        local o = inset(edge, r)
        -- Inner cut-in, one border width further in.
        local oi = inset(edge, ri)
        if edge >= thick then oi = thick + inset(edge - thick, ri) else oi = o end
        if oi < o then oi = o end

        -- Clear whatever was painted outside the rounded outline.
        if o > 0 then
            bb:paintRect(x, y + row, o, 1, bg)
            bb:paintRect(x + w - o, y + row, o, 1, bg)
        end

        if edge < thick then
            -- Top and bottom border runs the full width of the (inset) row.
            local len = w - o * 2
            if len > 0 then
                bb:paintRect(x + o, y + row, len, 1, Blitbuffer.COLOR_BLACK)
            end
        else
            -- Left and right border strips, between the outer and inner curve.
            local strip = oi - o
            if strip > 0 then
                bb:paintRect(x + o, y + row, strip, 1, Blitbuffer.COLOR_BLACK)
                bb:paintRect(x + w - oi, y + row, strip, 1, Blitbuffer.COLOR_BLACK)
            end
        end
    end
end

local function drawBookmarkRibbon(bb, x, y, w, h, color)
    local cut = math.floor(w / 2)
    local straight = h - cut
    if straight > 0 then bb:paintRect(x, y, w, straight, color) end
    for r = 0, cut - 1 do
        local leg = math.floor(w / 2) - r
        if leg > 0 then
            bb:paintRect(x, y + straight + r, leg, 1, color)
            bb:paintRect(x + w - leg, y + straight + r, leg, 1, color)
        end
    end
end

-- ============================================================
-- Lifecycle
-- ============================================================

function PagePreview:init()
    if not (self.ui and self.ui.document) then
        self._invalid = true
        return
    end

    -- Diagnostic switch for bookmark lookups: set
    --   quickui_page_preview_debug_bookmarks = true
    -- in a book's settings, or enable it below while troubleshooting.
    self._debug_bookmarks = false
    if G_reader_settings and G_reader_settings.readSetting then
        local ok_dbg, v = pcall(function()
            return G_reader_settings:readSetting("quickui_page_preview_debug_bookmarks")
        end)
        if ok_dbg and v then self._debug_bookmarks = true end
    end

    -- Needed so grid_simple lets the book show through. Set on the instance
    -- because a `new{}` field would otherwise shadow the class default.
    self.transparent = true

    -- Ghost-tap guard: a tap arriving in the same event batch that opened us
    -- would otherwise act on the fresh view. Kept short, and only "dismiss"
    -- gestures are ignored while it is active (see onTap) -- blocking real
    -- button presses made the preview feel unresponsive.
    --
    -- The swipe-up entry point makes this essential: the very gesture that asks
    -- for the preview keeps being dispatched after the widget is shown, and an
    -- "north" swipe would immediately dismiss the view that just opened.
    self._input_ready = false
    -- 0.25s: long enough for the gesture that opened us to finish being
    -- dispatched, short enough that the view never feels unresponsive.
    UIManager:scheduleIn(0.25, function()
        self._input_ready = true
    end)

    self._sw = Screen:getWidth()
    self._sh = Screen:getHeight()
    -- Scale factor: everything is tuned for 600px-wide screens.
    self._S = function(px) return math.max(1, math.floor(px * self._sw / 600)) end
    local S = self._S
    self.S = S

    self.document = self.ui.document
    local doc = self.document

    self._total_pages = doc.getPageCount and doc:getPageCount() or 1
    if self._total_pages < 1 then self._total_pages = 1 end

    -- 不能用 doc:getCurrentPage()：PdfDocument 根本没有这个方法，
    -- 之前那个 `doc.getCurrentPage and ... or 1` 会一路落到 1，
    -- 于是不管在哪一页打开都显示第 1 页。
    -- ReaderUI:getCurrentPage() 是 KOReader 自己的封装：
    -- 分页模式读 paging.current_page，滚动模式读 document:getCurrentPage()。
    local cur = 1
    if self.ui and self.ui.getCurrentPage then
        local ok, v = pcall(function() return self.ui:getCurrentPage() end)
        if ok and tonumber(v) then cur = tonumber(v) end
    end
    self._origin_page = math.max(1, math.min(self._total_pages, tonumber(cur) or 1))
    self._cur_page = tonumber(self.initial_page) or self._origin_page
    self._cur_page = math.max(1, math.min(self._total_pages, self._cur_page))

    self.is_rtl = false
    local ok_dir, BD = pcall(require, "ui/bidi")
    if ok_dir and BD and BD.mirroredUILayout then
        self.is_rtl = BD.mirroredUILayout()
    end

    instance_seq = instance_seq + 1
    self._batch_id = BATCH_PREFIX .. tostring(os.time()) .. "_" .. tostring(instance_seq)

    self._tile_cache = {}       -- page -> { bb, own, last_used }
    -- Same limit Page Scrubber uses for its own tile cache.
    self._max_cached_tiles = 8
    self._slots = {}            -- idx -> { page, tile_bb, loading, error }
    self._closing = false
    self._thumb_seq = 0
    self._tasks_in_flight = 0

    -- Thumbnails come from ReaderThumbnail via ui.thumbnail.
    self._thumb_available = not not (self.ui.thumbnail and self.ui.thumbnail.getPageThumbnail)

    -- Key for the cross-session tile cache. A different document flushes it,
    -- since the same page number would mean different content.
    resetStoreIfNeeded(self.ui)
    self._cache_key = nil

    self.dimen = Geom:new{ x = 0, y = 0, w = self._sw, h = self._sh }

    if Device:hasKeys() then
        self.key_events = {
            Close = { { "Back" } },
        }
    end
    if Device:isTouchDevice() then
        self.ges_events = {
            Tap = {
                GestureRange:new{ ges = "tap", range = self.dimen },
            },
            Swipe = {
                GestureRange:new{ ges = "swipe", range = self.dimen },
            },
        }
    end

    self:_layout()
    -- Tiles are cached per exact pixel size, so the key can only be derived
    -- once the layout has settled on a thumbnail size.
    self._cache_key = sizeKey(self._thumb_req_w or 0, self._thumb_req_h or 0)
    self:_requestThumbnails()
end

-- ============================================================
-- Layout
-- ============================================================

function PagePreview:_layout()
    local S = self.S
    local sw, sh = self._sw, self._sh

    if self.view_mode == "grid_simple" then
        -- The card is centred on screen and carries everything: header, the
        -- page thumbnail, the page number, and the chapter row beneath it.
        -- Kept well short of the full screen: the card has to read as a preview
        -- laid over the book, not as a replacement for it.
        local max_p_w = math.floor(sw * 0.62)
        local max_p_h = math.floor(sh * 0.62)

        local target_h = max_p_h
        local target_w = math.floor(target_h * (sw / sh))
        if target_w > max_p_w then
            target_w = max_p_w
            target_h = math.floor(target_w * (sh / sw))
        end

        local pad_x = S(6)
        local arrow_area_w = S(32)
        local row_gap = S(14)          -- equal space above and below the page

        -- Header band: the title sits in the middle of it.
        local top_offset = S(46)

        -- Chapter row sits in a band of its own below the page, with the same
        -- gap the page keeps from the header above it.
        local ch_btn_sz = S(36)
        local ch_row_h = ch_btn_sz + S(4)
        local bot_offset = row_gap + ch_row_h + S(6)

        local panel_w = target_w + arrow_area_w * 2 + pad_x * 2
        local panel_h = target_h + top_offset + bot_offset
        local panel_x = math.floor((sw - panel_w) / 2)
        local panel_y = math.max(S(4), math.floor((sh - panel_h) / 2))

        self._gs_pad_x = pad_x
        self._gs_arrow_w = arrow_area_w
        self._gs_row_gap = row_gap
        self._gs_panel = Geom:new{ x = panel_x, y = panel_y, w = panel_w, h = panel_h }
        self._gs_page = Geom:new{
            x = panel_x + pad_x + arrow_area_w,
            y = panel_y + top_offset,
            w = target_w,
            h = target_h,
        }
        -- Chapter row sits under the page, exactly row_gap below it.
        local row_y = self._gs_page.y + self._gs_page.h + row_gap
        self._gs_ch_btn_sz = ch_btn_sz
        self._gs_ch_y = row_y
        local page_x = self._gs_page.x
        local page_w = self._gs_page.w
        self._gs_ch_prev_dimen = Geom:new{
            x = page_x, y = row_y, w = ch_btn_sz, h = ch_btn_sz,
        }
        self._gs_ch_next_dimen = Geom:new{
            x = page_x + page_w - ch_btn_sz, y = row_y, w = ch_btn_sz, h = ch_btn_sz,
        }
        self._gs_ch_label_w = page_w - ch_btn_sz * 2 - S(8)
        -- The full chapter row, for hit-testing the inert title area.
        self._gs_ch_row = Geom:new{
            x = page_x, y = row_y, w = page_w, h = ch_btn_sz,
        }

        -- Touch zones
        local close_sz = S(48)
        self._gs_close_dimen = Geom:new{
            x = panel_x + panel_w - close_sz - S(6),
            y = panel_y + S(4),
            w = close_sz,
            h = close_sz,
        }
        -- 「打开原生排版菜单」按钮，放在 ✕ 左边。
        self._gs_menu_dimen = Geom:new{
            x = self._gs_close_dimen.x - close_sz - S(2),
            y = self._gs_close_dimen.y,
            w = close_sz,
            h = close_sz,
        }
        -- Bookmark toggle, mirroring the close button on the opposite corner.
        self._gs_bm_dimen = Geom:new{
            x = panel_x + S(6),
            y = panel_y + S(4),
            w = close_sz,
            h = close_sz,
        }
        -- The ‹ › arrows are drawn centred on the thumbnail. Their touch zones
        -- span the card's side gutters vertically, but must stop below the
        -- header row: the bookmark and close buttons live there, and an arrow
        -- zone reaching the top edge would swallow taps meant for them.
        local arrow_x_l = panel_x
        local arrow_w_l = pad_x + arrow_area_w
        local arrow_x_r = self._gs_page.x + target_w
        local arrow_w_r = panel_x + panel_w - arrow_x_r
        local arrow_top = panel_y + S(4) + close_sz + S(4)
        local arrow_bottom = panel_y + panel_h - S(4)

        self._gs_prev_dimen = Geom:new{
            x = arrow_x_l,
            y = arrow_top,
            w = arrow_w_l,
            h = arrow_bottom - arrow_top,
        }
        self._gs_next_dimen = Geom:new{
            x = arrow_x_r,
            y = arrow_top,
            w = arrow_w_r,
            h = arrow_bottom - arrow_top,
        }
        self._thumb_req_w = target_w
        self._thumb_req_h = target_h
    else
        -- grid: three columns between a title strip and a bottom bar.
        local top_h = S(56)
        local margin = S(10)
        self._grid_margin = margin
        self._grid_cols = 3
        self._grid_top = top_h

        -- Bottom bar, three rows: the bookmark toggle on top, then the progress
        -- slider, then chapter ‹ / page number / chapter ›. The chapter title
        -- is shown once, in the top strip.
        local ch_btn_sz = S(40)
        local slider_h = S(20)
        local bm_row_h = S(40)
        local row_gap = S(8)
        local bar_h = bm_row_h + row_gap + slider_h + row_gap + ch_btn_sz + S(8)
        self._grid_bar_h = bar_h
        self._grid_bar_y = sh - bar_h
        self._grid_ch_btn_sz = ch_btn_sz
        self._grid_slider_h = slider_h
        self._grid_bm_row_h = bm_row_h

        -- Bookmark toggle: icon only, no frame, no label. The touch target is
        -- larger than the glyph so it stays easy to hit.
        local bm_touch = S(56)
        local bm_y = self._grid_bar_y + S(4)
        self._grid_bm_dimen = Geom:new{
            x = math.floor((sw - bm_touch) / 2),
            y = bm_y,
            w = bm_touch,
            h = bm_row_h,
        }

        local slider_margin = S(20)
        self._grid_slider = Geom:new{
            x = slider_margin,
            y = bm_y + bm_row_h + row_gap,
            w = sw - slider_margin * 2,
            h = slider_h,
        }
        self._grid_slider_dragging = false

        local row_y = self._grid_slider.y + slider_h + row_gap
        self._grid_ch_y = row_y

        local side = S(16)
        self._grid_ch_prev_dimen = Geom:new{
            x = side, y = row_y, w = ch_btn_sz, h = ch_btn_sz,
        }
        self._grid_ch_next_dimen = Geom:new{
            x = sw - side - ch_btn_sz, y = row_y, w = ch_btn_sz, h = ch_btn_sz,
        }
        -- Page number occupies the span between the two buttons and is drawn
        -- centred in it.
        self._grid_page_x = self._grid_ch_prev_dimen.x + ch_btn_sz + S(8)
        self._grid_page_w = self._grid_ch_next_dimen.x - S(8) - self._grid_page_x

        -- Middle page sized so the two neighbours keep a tappable strip on
        -- screen. Filling the full height left less than a finger's width for
        -- them, which made them effectively impossible to hit.
        local gap = S(12)                                    -- space between pages
        local side_strip = math.min(S(56), math.floor(sw * 0.14))  -- visible width of each neighbour
        local item_w = sw - side_strip * 2 - gap * 2
        local item_h = math.floor(item_w * sh / sw)
        -- Vertical room between the title strip and the bottom bar, minus the
        -- breathing space kept above and below the tiles.
        local band_pad = S(20)
        self._grid_band_pad = band_pad
        local avail_h = self._grid_bar_y - top_h - band_pad * 2
        if item_h > avail_h then
            item_h = avail_h
            item_w = math.floor(item_h * sw / sh)
        end
        self._grid_gap = gap
        self._grid_item_w = item_w
        self._grid_item_h = item_h
        self._thumb_req_w = item_w
        self._thumb_req_h = item_h

        -- Close button: a ✕ at the right end of the title strip. Nothing is
        -- painted behind it; only the touch area (_grid_close_dimen, padded
        -- around this box) is enlarged for comfortable tapping.
        local btn_d = S(40)
        local btn_cx = sw - S(14) - math.floor(btn_d / 2)
        local btn_cy = math.floor(top_h / 2)
        self._grid_close_btn = Geom:new{
            x = btn_cx - math.floor(btn_d / 2),
            y = btn_cy - math.floor(btn_d / 2),
            w = btn_d,
            h = btn_d,
        }
        -- 左边再加一个「打开原生排版菜单」按钮，画 ≡。关闭 ✕ 保持最右。
        self._grid_menu_btn = Geom:new{
            x = self._grid_close_btn.x - btn_d - S(4),
            y = self._grid_close_btn.y,
            w = btn_d,
            h = btn_d,
        }
        local pad = S(10)
        local mdim = Geom:new{
            x = self._grid_menu_btn.x - pad,
            y = self._grid_menu_btn.y - pad,
            w = btn_d + pad * 2,
            h = btn_d + pad * 2,
        }
        if mdim.y < 0 then mdim.h = mdim.h + mdim.y; mdim.y = 0 end
        if mdim.x < 0 then mdim.w = mdim.w + mdim.x; mdim.x = 0 end
        self._grid_menu_dimen = mdim

        local dim = Geom:new{
            x = self._grid_close_btn.x - pad,
            y = self._grid_close_btn.y - pad,
            w = btn_d + pad * 2,
            h = btn_d + pad * 2,
        }
        -- Keep the touch target on screen: a negative origin would leave part
        -- of it unreachable.
        if dim.y < 0 then
            dim.h = dim.h + dim.y
            dim.y = 0
        end
        if dim.x < 0 then
            dim.w = dim.w + dim.x
            dim.x = 0
        end
        self._grid_close_dimen = dim
    end
end

function PagePreview:_gridSlotDimen(idx)
    local m = self._grid_gap or self._grid_margin
    local w, h = self._grid_item_w, self._grid_item_h
    -- Centre the tiles in the band between the title strip and the bottom bar,
    -- so the whitespace above and below them comes out equal.
    local band_y = self._grid_top
    local band_h = (self._grid_bar_y or self._sh) - self._grid_top
    local mid_x = math.floor((self._sw - w) / 2)
    local y = band_y + math.floor((band_h - h) / 2)
    local offsets = { -(w + m), 0, (w + m) }
    return Geom:new{ x = mid_x + offsets[idx], y = y, w = w, h = h }
end

-- Pages shown in each slot, in slot order.
function PagePreview:_pagedSlots()
    local out = {}
    if self.view_mode == "grid_simple" then
        out[2] = self._cur_page
    else
        local cols = self._grid_cols or 3
        for idx = 1, cols do
            local offset = idx - 2
            if self.is_rtl then offset = -offset end
            local p = self._cur_page + offset
            if p >= 1 and p <= self._total_pages then
                out[idx] = p
            end
        end
    end
    return out
end

-- ============================================================
-- Thumbnails
-- ============================================================

function PagePreview:_freeSlotTile(slot)
    -- Deliberately only drops the reference. The underlying blitbuffer is owned
    -- by _tile_cache (or, for an uncached tile, by nothing else) and is freed
    -- once, in _close(). Freeing here would double-free a cached tile that a
    -- neighbouring slot still points at.
    if slot then
        slot.tile_bb = nil
    end
end

-- Store a tile for this page, pruning with an LRU bound.
--
-- Same approach as Page Scrubber's _cacheTile: record when each entry was last
-- used, then while the cache is over its limit drop the least recently used
-- entry, protecting the pages currently on screen plus their immediate
-- neighbours so nothing visible disappears.
function PagePreview:_cacheOwnTile(page, bb)
    if not (page and bb) then return end

    local prev = self._tile_cache[page]
    if prev and prev.bb and prev.bb ~= bb then
        pcall(function() prev.bb:free() end)
    end
    self._tile_cache[page] = {
        bb = bb,
        own = true,
        last_used = os.clock(),
    }

    local count = 0
    local oldest_page, oldest_time = nil, math.huge
    for p, item in pairs(self._tile_cache) do
        count = count + 1
        -- Keep the current page and its immediate neighbours.
        local protected = (math.abs(p - self._cur_page) <= 1)
        if not protected and (item.last_used or 0) < oldest_time then
            oldest_time = item.last_used or 0
            oldest_page = p
        end
    end

    while count > self._max_cached_tiles and oldest_page do
        self._tile_cache[oldest_page] = nil
        count = count - 1
        -- Find the next victim.
        oldest_page, oldest_time = nil, math.huge
        for p, item in pairs(self._tile_cache) do
            if math.abs(p - self._cur_page) > 1 and (item.last_used or 0) < oldest_time then
                oldest_time = item.last_used or 0
                oldest_page = p
            end
        end
    end
end

-- Remember a page whose render failed, so it is not asked for again on every
-- visit. A page that genuinely cannot be rendered would otherwise be retried
-- forever, each attempt forking another child.
function PagePreview:_markPageFailed(page)
    if not page then return end
    self._failed_pages = self._failed_pages or {}
    self._failed_pages[page] = true
end

function PagePreview:_isPageFailed(page)
    return self._failed_pages and page and self._failed_pages[page] == true
end

function PagePreview:_cancelPending()
    local thumb = self.ui and self.ui.thumbnail
    if not (thumb and thumb.cancelPageThumbnailRequests and type(thumb.thumbnails_requests) == "table") then
        return
    end
    -- Only our own batches: the shared "page_scrubber_" prefix must not cause
    -- us to cancel requests belonging to that plugin.
    local mine = "^" .. BATCH_PREFIX
    local cancelled = 0
    for bid in pairs(thumb.thumbnails_requests) do
        if type(bid) == "string" and bid:find(mine) then
            pcall(function() thumb:cancelPageThumbnailRequests(bid) end)
            cancelled = cancelled + 1
        end
    end
    -- ReaderThumbnail drops when_generated_callback on a cancelled request, so
    -- our completion handler never runs. Release the in-flight count here or it
    -- stays permanently above zero and every later request waits forever.
    if cancelled > 0 then
        self._tasks_in_flight = 0
        self._requested_pages = {}
    end
    -- A cancelled in-progress render also never calls back; treat the pipe as
    -- settling rather than trusting the counter.
    return cancelled
end

-- Run callback once no render is in flight.
--
-- ReaderThumbnail forks a child per request and reads its output through a
-- pipe. Cancelling a request does not wait for that child to exit: start a new
-- one immediately and two writers can be feeding the pipe, which is what
-- surfaces as "deserialize() failed: unexpected end of buffer" and can take the
-- process down. Page Scrubber serialises the same way with _waitForIdle.
function PagePreview:_waitForIdle(callback)
    if (self._tasks_in_flight or 0) == 0 then
        callback()
        return
    end
    UIManager:scheduleIn(0.05, function()
        if self._closing or self._released then return end
        self:_waitForIdle(callback)
    end)
end

-- Turn a thumbnail delivered by ReaderThumbnail into a blitbuffer that this
-- module OWNS, scaled to the requested box.
--
-- Ownership is the whole point: the bb inside a delivered tile belongs to
-- KOReader's own tile_cache, which may evict or reuse it at any time. Holding
-- that buffer, or freeing it, leads to use-after-free / double-free and a
-- hard segfault inside the C blitbuffer code. So we always copy first and
-- only ever free our own copy.
function PagePreview:_ownTile(tile, req_w, req_h)
    if not (tile and tile.bb) then return nil end
    local src = tile.bb
    -- Guard against a buffer that KOReader already freed underneath us.
    if type(src.getWidth) ~= "function" or type(src.getHeight) ~= "function" then
        return nil
    end
    local sw = src:getWidth()
    local sh = src:getHeight()
    if not sw or not sh or sw < 1 or sh < 1 then return nil end

    -- Copy at the source size first: from here on the memory is ours alone.
    local ok_copy, own = pcall(function() return src:copy() end)
    if not (ok_copy and own) then return nil end

    local req = req_w or 1
    local rqh = req_h or 1
    local scale = math.min(req / sw, rqh / sh)
    local nw = math.max(1, math.floor(sw * scale))
    local nh = math.max(1, math.floor(sh * scale))

    if nw == sw and nh == sh then
        return own
    end

    local ok_sc, scaled = pcall(function() return own:scale(nw, nh) end)
    if ok_sc and scaled then
        pcall(function() own:free() end)
        return scaled
    end
    return own
end

function PagePreview:_requestThumbnails()
    if self._closing or self._released then return end
    -- A pass is already queued; it re-reads the current position when it runs,
    -- so a newer position needs no extra bookkeeping.
    if self._idle_wait_pending then return end
    -- Let any render still running finish before cancelling and starting more.
    if (self._tasks_in_flight or 0) > 0 then
        self._idle_wait_pending = true
        self:_waitForIdle(function()
            self._idle_wait_pending = false
            self:_requestThumbnails()
        end)
        return
    end

    -- Bump the sequence so results from the previous position are discarded.
    -- Requests are NOT cancelled here: ReaderThumbnail reads a child's pipe as
    -- soon as any data is available and treats that as "the tile is ready", so
    -- killing a child mid-write is exactly what produces truncated payloads
    -- ("deserialize() failed: unexpected end of buffer") and, occasionally, a
    -- segfault. Letting the in-flight render finish costs one thumbnail and
    -- keeps the pipe consistent; _waitForIdle above already guarantees we only
    -- get here with nothing outstanding.
    self._thumb_seq = self._thumb_seq + 1
    local my_seq = self._thumb_seq
    self._requested_pages = {}
    -- Cancelled requests are gone; start the in-flight bookkeeping fresh.
    self._requested_pages = {}

    local wanted = self:_pagedSlots()
    -- Free tiles that no longer belong to a visible slot.
    local keep = {}
    for idx, page in pairs(wanted) do
        local slot = self._slots[idx]
        if not (slot and slot.page == page) then
            self:_freeSlotTile(slot)
            self._slots[idx] = { page = page, loading = true }
        end
        keep[page] = true
    end
    for idx, slot in pairs(self._slots) do
        if not wanted[idx] then
            self:_freeSlotTile(slot)
            self._slots[idx] = nil
        end
    end

    -- Restore cached tiles first.
    for idx, page in pairs(wanted) do
        local slot = self._slots[idx]
        if slot and not slot.tile_bb then
            local cached = self._tile_cache[page]
            if cached and cached.bb then
                slot.tile_bb = cached.bb
                slot.loading = false
                slot.error = nil
            end
        end
    end

    if not self._thumb_available then
        for _, slot in pairs(self._slots) do
            if slot and not slot.tile_bb then
                slot.loading = false
                slot.error = true
            end
        end
        UIManager:setDirty(self, "ui")
        return
    end

    -- Pull in tiles rendered during an earlier session (reopening the preview,
    -- or stepping back to a page seen before) before asking for any new ones.
    for idx, page in pairs(wanted) do
        local slot = self._slots[idx]
        if slot and not slot.tile_bb then
            local kept = recallTile(self._cache_key, page)
            if kept then
                slot.tile_bb = kept
                slot.loading = false
                slot.error = nil
                self._tile_cache[page] = { bb = kept, own = true }
            end
        end
    end

    local thumb = self.ui.thumbnail
    local req_w, req_h = self._thumb_req_w, self._thumb_req_h

    -- The current page first, then the neighbours. ReaderThumbnail services
    -- requests serially, so asking for everything at once only queues the
    -- centre page behind the others and makes the whole view look slow.
    -- Requesting the centre alone and firing the rest from its callback gets
    -- the page the user cares about on screen first.
    local center_idx
    if self.view_mode == "grid_simple" then
        center_idx = 2
    else
        center_idx = 2
    end

    local function requestSlot(idx, batch_suffix, on_done)
        if self._closing or self._released or my_seq ~= self._thumb_seq then
            if on_done then on_done() end
            return
        end
        local page = wanted[idx]
        local slot = self._slots[idx]
        if not (page and slot) or slot.tile_bb then
            if on_done then on_done() end
            return
        end
        -- Known-bad page: show the error mark instead of forking again.
        if self:_isPageFailed(page) then
            slot.loading = false
            slot.error = true
            if on_done then on_done() end
            return
        end

        slot.loading = true
        slot.error = nil
        self._tasks_in_flight = self._tasks_in_flight + 1
        -- Remember that this page is already being rendered, so the preload
        -- pass does not ask for it a second time. Two concurrent renders of
        -- the same page corrupt the serialised tile and crash the process.
        self._requested_pages = self._requested_pages or {}
        self._requested_pages[page] = true
        local settled = false
        local function done()
            if settled then return end
            settled = true
            if self._requested_pages then self._requested_pages[page] = nil end
            self._tasks_in_flight = math.max(0, self._tasks_in_flight - 1)
            if on_done then on_done() end
        end

        -- Watchdog. ReaderThumbnail silently drops the callback when a request
        -- is cancelled, and a render child that dies never calls back either.
        -- Without this the in-flight count would stay above zero forever and
        -- every later request would wait on an idle that never comes. Page
        -- Scrubber guards its batch bookkeeping the same way.
        local watchdog = self._batch_id .. "_wd_" .. tostring(idx) .. (batch_suffix or "")
        UIManager:scheduleIn(10, function()
            if settled then return end
            if self._closing or self._released then return end
            if my_seq ~= self._thumb_seq then
                done()
                return
            end
            local s = self._slots and self._slots[idx]
            if not (s and s.page == page) then
                done()
                return
            end
            if not s.tile_bb then
                s.loading = false
                s.error = true
                self:_markPageFailed(page)
                pcall(function() UIManager:setDirty(self, "ui") end)
            end
            done()
        end)

        local batch = self._batch_id .. "_" .. tostring(idx) .. (batch_suffix or "")
        local ok = pcall(function()
            thumb:getPageThumbnail(page, req_w, req_h, batch, function(tile)
                -- This callback is invoked from inside ReaderThumbnail, so it
                -- must never raise. Every early-out covers the reader UI going
                -- away underneath us.
                if self._closing or self._released or my_seq ~= self._thumb_seq then
                    done()
                    return
                end
                if not (self.ui and self.ui.document) then
                    done()
                    return
                end
                local s = self._slots and self._slots[idx]
                if not (s and s.page == page) then
                    done()
                    return
                end

                if type(tile) ~= "table" or not tile.bb then
                    s.loading = false
                    s.error = true
                    pcall(function() UIManager:setDirty(self, "ui") end)
                    done()
                    return
                end

                local ok_fit, bb = pcall(function()
                    return self:_ownTile(tile, req_w, req_h)
                end)
                if not ok_fit then bb = nil end

                if bb then
                    self:_cacheOwnTile(page, bb)
                    s.tile_bb = bb
                    s.loading = false
                    s.error = nil
                else
                    s.loading = false
                    s.error = true
                end
                pcall(function() UIManager:setDirty(self, "ui") end)
                done()
            end)
        end)
        if not ok then done() end
    end

    -- Build the list of slots still missing a tile, centre first.
    local remaining = {}
    for idx = 1, (self._grid_cols or 3) do
        local s = self._slots[idx]
        if s and s.page and not s.tile_bb then
            remaining[#remaining + 1] = idx
        end
    end
    table.sort(remaining, function(a, b)
        if a == center_idx then return true end
        if b == center_idx then return false end
        return a < b
    end)

    -- Fetch the centre first, then chain the rest off its completion.
    local function next_in_chain()
        local idx = table.remove(remaining, 1)
        if not idx then
            self:_schedulePreload()
            return
        end
        requestSlot(idx, "", next_in_chain)
    end
    next_in_chain()
end

-- Warm the neighbouring pages so stepping feels instant. Debounced, and only
-- for pages not already cached. Mirrors what Page Scrubber does.
function PagePreview:_schedulePreload()
    if self._closing or self._released then return end
    self._preload_token = (self._preload_token or 0) + 1
    local token = self._preload_token
    UIManager:scheduleIn(0.18, function()
        if self._closing or self._released then return end
        if token ~= self._preload_token then return end
        pcall(function() self:_doPreloadNeighborPages() end)
    end)
end

function PagePreview:_doPreloadNeighborPages()
    if self._closing or self._released then return end
    local thumb = self.ui and self.ui.thumbnail
    if not (thumb and thumb.getPageThumbnail) then return end

    -- Never start preloading while a render is still running. ReaderThumbnail
    -- forks one child per request and reads its output through a pipe; if a
    -- second child writes at the same time the payload arrives truncated,
    -- which is the "unexpected end of buffer" / segfault path.
    if (self._tasks_in_flight or 0) > 0 then
        if not self._preload_waiting then
            self._preload_waiting = true
            self:_waitForIdle(function()
                self._preload_waiting = false
                self:_doPreloadNeighborPages()
            end)
        end
        return
    end

    local req_w, req_h = self._thumb_req_w, self._thumb_req_h
    if not (req_w and req_h) then return end

    -- Simple Grid steps one page at a time; the Grid view shows ±1 around the
    -- current page, so ±2 is next in line there.
    local offsets = (self.view_mode == "grid") and { 2, -2, 3, -3 } or { 1, -1, 2, -2 }
    if self.is_rtl then
        for i = 1, #offsets do offsets[i] = -offsets[i] end
    end

    -- Visiting the direction of travel first makes forward stepping the
    -- smoothest, which is the common case.
    if self._nav_dir and self._nav_dir ~= 0 then
        local first, rest = {}, {}
        for _, off in ipairs(offsets) do
            if (off > 0 and self._nav_dir > 0) or (off < 0 and self._nav_dir < 0) then
                first[#first + 1] = off
            else
                rest[#rest + 1] = off
            end
        end
        offsets = {}
        for _, off in ipairs(first) do offsets[#offsets + 1] = off end
        for _, off in ipairs(rest) do offsets[#offsets + 1] = off end
    end

    local my_seq = self._thumb_seq

    -- Requests are issued one at a time, each triggered by the previous one
    -- finishing. Firing them all at once makes ReaderThumbnail run several
    -- render children concurrently, and on this device a truncated result
    -- surfaces as "unexpected end of buffer" and takes the process down.
    local targets = {}
    for _, off in ipairs(offsets) do
        local target = self._cur_page + off
        if target >= 1 and target <= self._total_pages
                and not self._tile_cache[target]
                and not (self._requested_pages and self._requested_pages[target])
                and not self:_isPageFailed(target) then
            targets[#targets + 1] = target
        end
    end

    local function nextOne()
        if self._closing or self._released then return end
        if my_seq ~= self._thumb_seq then return end
        local target = table.remove(targets, 1)
        if not target then return end

        -- A distinct batch id per page: ReaderThumbnail groups requests by
        -- batch, and a unique id lets each request be cancelled on its own.
        local batch = self._batch_id .. "_pre_" .. tostring(target)
        self._requested_pages = self._requested_pages or {}
        self._requested_pages[target] = true

        -- Preloading has to make progress even if the render never comes back,
        -- otherwise the chain stops here and every later pass thinks a page is
        -- still being worked on.
        local preload_done = false
        local function preloadFinished()
            if preload_done then return end
            preload_done = true
            if self._requested_pages then self._requested_pages[target] = nil end
        end
        UIManager:scheduleIn(10, function()
            if preload_done then return end
            if self._closing or self._released then
                preloadFinished()
                return
            end
            if my_seq ~= self._thumb_seq then
                preloadFinished()
                return
            end
            preloadFinished()
            self:_markPageFailed(target)
            pcall(nextOne)
        end)

        local ok = pcall(function()
            thumb:getPageThumbnail(target, req_w, req_h, batch, function(tile)
                preloadFinished()
                if self._closing or self._released then return end
                if my_seq ~= self._thumb_seq then return end
                if type(tile) == "table" and tile.bb then
                    local ok_fit, bb = pcall(function()
                        return self:_ownTile(tile, req_w, req_h)
                    end)
                    if ok_fit and bb then
                        self:_cacheOwnTile(target, bb)
                        pcall(function() UIManager:setDirty(self, "ui") end)
                    end
                else
                    self:_markPageFailed(target)
                end
                -- Keep the chain going even when this page failed.
                pcall(nextOne)
            end)
        end)
        if not ok then
            preloadFinished()
            pcall(nextOne)
        end
    end

    nextOne()
end

-- ============================================================
-- Painting
-- ============================================================

function PagePreview:paintTo(bb, x, y)
    self.dimen.x = x
    self.dimen.y = y
    if self.view_mode == "grid_simple" then
        self:_paintSimple(bb)
    else
        self:_paintGrid(bb)
    end
    return self.dimen
end

function PagePreview:_paintTileIn(bb, slot, rect, border, radius)
    bb:paintRect(rect.x, rect.y, rect.w, rect.h, Blitbuffer.COLOR_WHITE)

    if slot and slot.tile_bb then
        -- Validate the buffer before touching it: a blitbuffer that has been
        -- freed underneath us reports bogus dimensions, and handing those to
        -- blitFrom() is an out-of-bounds read that crashes in C.
        local tw = slot.tile_bb:getWidth()
        local th = slot.tile_bb:getHeight()
        if not (tw and th and tw > 0 and th > 0 and tw < 65536 and th < 65536) then
            slot.tile_bb = nil
            slot.error = true
            return
        end

        local src_x, src_y = 0, 0
        local bw, bh = tw, th
        if bw > rect.w then src_x = math.floor((bw - rect.w) / 2); bw = rect.w end
        if bh > rect.h then src_y = math.floor((bh - rect.h) / 2); bh = rect.h end

        -- Last line of defence: never pass a rectangle that falls outside the
        -- source buffer.
        if src_x < 0 or src_y < 0 or bw <= 0 or bh <= 0
                or src_x + bw > tw or src_y + bh > th then
            slot.tile_bb = nil
            slot.error = true
            return
        end

        local ox = rect.x + math.floor((rect.w - bw) / 2)
        local oy = rect.y + math.floor((rect.h - bh) / 2)

        -- A tile can start off-screen: the side pages are wider than the strip
        -- they leave visible. Shift the source region instead of giving up, or
        -- the left page would never be drawn at all.
        if ox < 0 then
            src_x = src_x - ox
            bw = bw + ox
            ox = 0
        end
        if oy < 0 then
            src_y = src_y - oy
            bh = bh + oy
            oy = 0
        end
        if ox + bw > self._sw then bw = self._sw - ox end
        if oy + bh > self._sh then bh = self._sh - oy end

        if bw <= 0 or bh <= 0
                or src_x < 0 or src_y < 0
                or src_x + bw > tw or src_y + bh > th then
            slot.tile_bb = nil
            slot.error = true
            return
        end

        local ok_blit = pcall(function()
            bb:blitFrom(slot.tile_bb, ox, oy, src_x, src_y, bw, bh)
        end)
        if not ok_blit then
            slot.tile_bb = nil
            slot.error = true
        end
    elseif slot and slot.error then
        if not self._tw_error then
            self._tw_error = TextWidget:new{
                text = "!", face = Font:getFace("cfont", math.min(self.S(32), 44)),
                fgcolor = Blitbuffer.COLOR_BLACK,
            }
        end
        local esz = self._tw_error:getSize()
        self._tw_error:paintTo(bb, rect.x + math.floor((rect.w - esz.w) / 2),
            rect.y + math.floor((rect.h - esz.h) / 2))
    elseif slot and slot.loading then
        bb:paintRect(rect.x + math.floor(rect.w / 2) - 1, rect.y + math.floor(rect.h / 2) - 1,
            2, 2, Blitbuffer.COLOR_GRAY)
    end

    if border and border > 0 then
        local r = radius or 0
        if r > 0 then
            -- Rounded frame. The page is already painted, so outside the curve
            -- is cleared back to the view's white background first, then the
            -- border is traced row by row.
            paintFrameOver(bb, rect.x, rect.y, rect.w, rect.h, r, border)
        else
            bb:paintBorder(rect.x, rect.y, rect.w, rect.h, border, Blitbuffer.COLOR_BLACK, 0)
        end
    end
end

function PagePreview:_paintGrid(bb)
    local S = self.S
    local sw, sh = self._sw, self._sh

    bb:paintRect(0, 0, sw, sh, Blitbuffer.COLOR_WHITE)

    -- Title strip: the chapter the previewed page belongs to, as in the simple
    -- view. The page number moved to the bottom bar.
    local title = self:_chapterTitle(self._cur_page) or _("—")
    if not self._tw_title then
        self._tw_title = TextWidget:new{
            text = "", face = Font:getFace("cfont", math.min(S(19), 26)),
            fgcolor = Blitbuffer.COLOR_BLACK, truncate_with_ellipsis = true,
        }
    end
    -- Leave room for the two buttons on the right (menu then close). Derived from
    -- the buttons' actual geometry instead of a guessed constant: the title used to
    -- overrun onto the menu button on long chapter names.
    local title_x = S(16)
    local right_limit
    if self._grid_menu_btn then
        right_limit = self._grid_menu_btn.x - S(8)
    elseif self._grid_close_btn then
        right_limit = self._grid_close_btn.x - S(8)
    else
        right_limit = sw - S(16)
    end
    local title_max_w = math.max(S(40), right_limit - title_x)
    -- 必须是 max_width，不是 width：TextWidget 只在 self.max_width 上做截断
    -- （textwidget.lua:154），设 width 只是布局宽度，长标题照样会画到按钮上。
    -- 截断走 RenderText:getSubTextByWidth，按 UTF-8 字符退，汉字不会被切坏。
    if self._tw_title.max_width ~= title_max_w then
        self._tw_title.max_width = title_max_w
        self._tw_title.text = nil
        self._tw_title:setText(title)
    end
    if self._tw_title.text ~= title then
        self._tw_title.text = nil
        self._tw_title:setText(title)
    end
    local tsz = self._tw_title:getSize()
    self._tw_title:paintTo(bb, title_x, math.floor((self._grid_top - tsz.h) / 2))

    -- 菜单按钮：≡ 字形，点了关掉预览并打开 KOReader 原生的排版菜单。
    local mbtn = self._grid_menu_btn
    if mbtn then
        local mr = math.floor(mbtn.w / 2)
        local mcx = mbtn.x + mr
        local mcy = mbtn.y + mr
        local mglyph = math.min(math.max(12, mr), 30)
        if not self._tw_grid_menu then
            self._tw_grid_menu = TextWidget:new{
                -- ☰（U+2630）是三条粗横线，占高比 ≡（U+2261）大，
                -- 和同样字号的 ✕ 放在一起视觉上才平衡。
                text = "\u{2630}",
                face = Font:getFace("cfont", mglyph),
                fgcolor = Blitbuffer.COLOR_BLACK,
            }
        else
            self._tw_grid_menu.face = Font:getFace("cfont", mglyph)
        end
        local msz = self._tw_grid_menu:getSize()
        self._tw_grid_menu:paintTo(bb,
            mcx - math.floor(msz.w / 2),
            mcy - math.floor(msz.h / 2))
    end

    -- Close button: a plain ✕ glyph, same as the icon picker uses. No
    -- background is painted; the touch target is invisible.
    local btn = self._grid_close_btn
    if btn then
        local r = math.floor(btn.w / 2)
        local cx = btn.x + r
        local cy = btn.y + r

        -- Capped like the simple view's ✕. Without the cap the glyph is sized
        -- straight from the scaled touch box, which on a high-DPI device
        -- (Kindle Scribe, 300 PPI) turns it into a huge cross.
        local glyph_sz = math.min(math.max(12, r), 30)
        if not self._tw_grid_close then
            self._tw_grid_close = TextWidget:new{
                text = "✕",   -- same glyph the icon picker uses for close
                face = Font:getFace("cfont", glyph_sz),
                fgcolor = Blitbuffer.COLOR_BLACK,
            }
        else
            self._tw_grid_close.face = Font:getFace("cfont", glyph_sz)
        end
        local xsz = self._tw_grid_close:getSize()
        self._tw_grid_close:paintTo(bb,
            cx - math.floor(xsz.w / 2),
            cy - math.floor(xsz.h / 2))
    end

    local bms = self:_bookmarkedSet()

    -- Rounded page corners, same radius Page Scrubber uses for its 3-page grid.
    local page_radius = S(10)

    for idx = 1, (self._grid_cols or 3) do
        local slot = self._slots[idx]
        local rect = self:_gridSlotDimen(idx)
        local is_cur = (idx == 2)
        local border = S(1)

        if slot and slot.page then
            self:_paintTileIn(bb, slot, rect, border, page_radius)

            -- Bookmark ribbon in the top-right of the tile. No white mask: the
            -- thumbnail already shows the page's own dogear, and painting a
            -- rectangle over it left a visible notch in the image.
            if bms[slot.page] then
                local bw, bh = S(28), S(46)
                local bx = rect.x + rect.w - bw - S(16) - border
                local by = rect.y + border
                drawBookmarkRibbon(bb, bx, by, bw, bh, Blitbuffer.COLOR_BLACK)
            end

            if is_cur then
                -- Thicker outline marking the current page, rounded to match.
                paintFrameOver(bb, rect.x, rect.y, rect.w, rect.h, page_radius, S(3))
            end

            -- Grey dot in the top-left of the page the reader was on when the
            -- preview opened, so its place in the run of pages is obvious.
            if tonumber(slot.page) == tonumber(self._origin_page) then
                local dot_sz = S(8)
                local dot_off = S(8)
                local dx = rect.x + dot_off + border
                local dy = rect.y + dot_off + border
                paintRoundRect(bb, dx, dy, dot_sz, dot_sz,
                    math.floor(dot_sz / 2), Blitbuffer.COLOR_DARK_GRAY)
            end
        end
    end

    self:_paintGridBottomBar(bb)
end

-- Progress slider: a grey track with the read part in black and a round knob.
-- Tapping or dragging anywhere on the track moves the preview there.
function PagePreview:_paintGridSlider(bb)
    local sl = self._grid_slider
    if not sl then return end
    local S = self.S

    local track_h = math.max(2, S(4))
    local track_y = sl.y + math.floor((sl.h - track_h) / 2)
    paintCornerRect(bb, sl.x, track_y, sl.w, track_h,
        math.floor(track_h / 2), Blitbuffer.COLOR_LIGHT_GRAY)

    local range = math.max(1, (self._total_pages or 1) - 1)
    local frac = (self._cur_page - 1) / range
    frac = math.max(0, math.min(1, frac))
    local fill_w = math.floor(frac * sl.w + 0.5)
    if fill_w > 0 then
        paintCornerRect(bb, sl.x, track_y, fill_w, track_h,
            math.floor(track_h / 2), Blitbuffer.COLOR_BLACK)
    end

    -- Knob: a filled circle with a white centre, drawn only while not dragging
    -- so the bar stays clean under the finger.
    if not self._grid_slider_dragging then
        local r = math.max(3, math.floor(sl.h / 2) - 1)
        local kx = sl.x + fill_w
        local ky = sl.y + math.floor(sl.h / 2)
        self:_paintCircle(bb, kx, ky, r, Blitbuffer.COLOR_BLACK)
        self:_paintCircle(bb, kx, ky, math.max(1, r - S(3)), Blitbuffer.COLOR_WHITE)
    end
end

function PagePreview:_paintCircle(bb, cx, cy, r, color)
    if r <= 0 then return end
    for row = -r, r do
        local half = math.floor(math.sqrt(r * r - row * row) + 0.5)
        if half > 0 then
            bb:paintRect(cx - half, cy + row, half * 2, 1, color)
        end
    end
end

-- Bottom bar of the grid view: progress slider on top, then chapter ‹, the page
-- number centred between them, and chapter ›.
function PagePreview:_paintGridBottomBar(bb)
    local S = self.S
    local row_cy = self._grid_ch_y + math.floor(self._grid_ch_btn_sz / 2)
    -- Readable at arm's length: bigger than the previous bar text, still capped
    -- so a high-DPI device does not blow it up.
    local text_sz = math.min(S(20), 28)

    self:_paintGridSlider(bb)

    -- Page number, centred between the two chapter buttons.
    local page_text = string.format("%d / %d", self._cur_page, self._total_pages)
    if not self._tw_grid_page then
        self._tw_grid_page = TextWidget:new{
            text = "", face = Font:getFace("cfont", text_sz), fgcolor = Blitbuffer.COLOR_BLACK,
        }
    end
    if self._tw_grid_page.text ~= page_text then
        self._tw_grid_page.text = nil
        self._tw_grid_page:setText(page_text)
    end
    local psz = self._tw_grid_page:getSize()
    local gpage_x = self._grid_page_x + math.floor((self._grid_page_w - psz.w) / 2)
    self._tw_grid_page:paintTo(bb, gpage_x, row_cy - math.floor(psz.h / 2))

    -- The page number doubles as the view switch.
    local pad_touch = S(10)
    self._grid_page_touch = Geom:new{
        x = math.max(self._grid_page_x, gpage_x - pad_touch),
        y = row_cy - math.floor(psz.h / 2) - pad_touch,
        w = psz.w + pad_touch * 2,
        h = psz.h + pad_touch * 2,
    }

    -- ‹ › chapter switchers, same glyphs the simple view uses.
    local arrow_sz = math.min(S(26), 34)
    local function paintArrow(dimen, glyph, enabled)
        if not dimen then return end
        local key = "_tw_grid_ch_" .. glyph
        if not self[key] then
            self[key] = TextWidget:new{
                text = glyph, face = Font:getFace("cfont", arrow_sz),
                fgcolor = enabled and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_GRAY,
            }
        end
        self[key].fgcolor = enabled and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_GRAY
        local asz = self[key]:getSize()
        self[key]:paintTo(bb,
            dimen.x + math.floor((dimen.w - asz.w) / 2),
            dimen.y + math.floor((dimen.h - asz.h) / 2))
    end
    paintArrow(self._grid_ch_prev_dimen, "‹", self:_chapterTarget(-1) ~= nil)
    paintArrow(self._grid_ch_next_dimen, "›", self:_chapterTarget(1) ~= nil)

    -- Bookmark toggle: just the glyph. Outlined when the previewed page is not
    -- bookmarked, filled when it is. No frame and no label -- the icon state is
    -- the whole message, and the touch area around it is larger than the glyph.
    local bd = self._grid_bm_dimen
    if bd then
        local is_bmed = self:_isPageBookmarked(self._cur_page)
        local glyph = is_bmed and nerdChar(0xE7BF) or nerdChar(0xE7C2)
        local gsz = math.min(S(24), 32)

        if not self._tw_grid_bm_glyph then
            self._tw_grid_bm_glyph = TextWidget:new{
                text = glyph, face = nerdFace(gsz), fgcolor = Blitbuffer.COLOR_BLACK,
            }
        end
        self._tw_grid_bm_glyph.text = nil
        self._tw_grid_bm_glyph:setText(glyph)

        local gs = self._tw_grid_bm_glyph:getSize()
        self._tw_grid_bm_glyph:paintTo(bb,
            bd.x + math.floor((bd.w - gs.w) / 2),
            bd.y + math.floor((bd.h - gs.h) / 2))
    end
end

function PagePreview:_paintSimple(bb)
    local S = self.S
    local pn = self._gs_panel
    local pg = self._gs_page

    -- Transparent background: leave the book visible, only draw the card.
    local radius = S(18)
    local border = S(2)
    local shadow = S(5)

    paintRoundRect(bb, pn.x, pn.y + shadow, pn.w, pn.h, radius, Blitbuffer.COLOR_DARK_GRAY)
    paintRoundRect(bb, pn.x, pn.y, pn.w, pn.h, radius, Blitbuffer.COLOR_BLACK)
    paintRoundRect(bb, pn.x + border, pn.y + border, pn.w - border * 2, pn.h - border * 2,
        math.max(1, radius - border), Blitbuffer.COLOR_WHITE)

    -- The clock is replaced by the chapter title, using the clock's own style
    -- (same face, size and colour).
    self._hdr_title = self:_chapterTitle(self._cur_page)
    if self._hdr_title then
        -- One size for every piece of text in the card, so the header and the
        -- bottom row carry the same weight.
        local text_sz = math.min(S(13), 20)
        self._gs_text_sz = text_sz
        if not self._tw_clock then
            self._tw_clock = TextWidget:new{
                text = "", face = Font:getFace("cfont", text_sz),
                fgcolor = Blitbuffer.COLOR_BLACK,
            }
        else
            self._tw_clock.face = Font:getFace("cfont", text_sz)
        end
        self._tw_clock.text = nil
        self._tw_clock:setText(self._hdr_title)
        local csz = self._tw_clock:getSize()
        -- Keep clear of the bookmark badge on the left and the ✕ on the right.
        local max_hdr_w = pn.w - S(100)
        if csz.w > max_hdr_w and max_hdr_w > 0 then
            local kept = self._hdr_title
            while #kept > 1 do
                kept = kept:sub(1, #kept - 1)
                self._tw_clock.text = nil
                self._tw_clock:setText(kept .. "…")
                csz = self._tw_clock:getSize()
                if csz.w <= max_hdr_w then break end
            end
        end
        self._hdr_title = self._tw_clock.text
        local clock_x = pn.x + math.floor((pn.w - csz.w) / 2)
        -- Place the title so the space under it equals the gap the page keeps
        -- from the chapter row below.
        local clock_y = pg.y - self._gs_row_gap - csz.h
        local min_y = pn.y + S(8)
        if clock_y < min_y then clock_y = min_y end
        self._tw_clock:paintTo(bb, clock_x, clock_y)
        self._hdr_h = csz.h
    else
        self._hdr_h = 0
    end

    -- The page thumbnail.
    self:_paintTileIn(bb, self._slots[2], pg, 0)

    -- The thumbnail already carries the bookmarked page's dogear from the
    -- render, scaled down with everything else. Masking it with a white square
    -- only punched a visible hole in the page corner, so nothing is drawn here.

    -- ‹ › step buttons, using KOReader's own bundled chevron icons (the same
    -- resources QuickActionsPanel uses), so they render identically on every
    -- device and never depend on a Nerd Font being installed.
    -- Capped: S() scales with DPI and a 300 PPI device would otherwise make
    -- these enormous.
    local arrow_size = math.min(S(44), 64)
    local prev_name = "chevron.left"
    local next_name = "chevron.right"
    -- In RTL layouts the left arrow advances.
    if self.is_rtl then
        prev_name, next_name = next_name, prev_name
    end
    if not (self._icon_prev and self._icon_next) then
        if IconWidget then
            local ok_prev, ip = pcall(function()
                return IconWidget:new{
                    icon = prev_name, width = arrow_size, height = arrow_size,
                    alpha = true, file_do_cache = true,
                }
            end)
            local ok_next, inw = pcall(function()
                return IconWidget:new{
                    icon = next_name, width = arrow_size, height = arrow_size,
                    alpha = true, file_do_cache = true,
                }
            end)
            self._icon_prev = ok_prev and ip or false
            self._icon_next = ok_next and inw or false
        else
            self._icon_prev = false
            self._icon_next = false
        end
    end

    if self._icon_prev and self._icon_next then
        local psz = self._icon_prev:getSize() or { w = arrow_size, h = arrow_size }
        local nsz = self._icon_next:getSize() or { w = arrow_size, h = arrow_size }
        local left_x = pn.x + self._gs_pad_x + math.floor((self._gs_arrow_w - psz.w) / 2)
        local right_x = pg.x + pg.w + math.floor((self._gs_arrow_w - nsz.w) / 2)
        local arrow_y = self._gs_page.y + math.floor((self._gs_page.h - psz.h) / 2)
        self._icon_prev:paintTo(bb, left_x, arrow_y)
        self._icon_next:paintTo(bb, right_x, arrow_y)
    else
        -- Fallback: plain text chevrons if the icon module is unavailable.
        if not self._tw_prev then
            self._tw_prev = TextWidget:new{
                text = nerdChar(0xE76B), face = nerdFace(arrow_size),
                fgcolor = Blitbuffer.COLOR_BLACK,
            }
            self._tw_next = TextWidget:new{
                text = nerdChar(0xE76D), face = nerdFace(arrow_size),
                fgcolor = Blitbuffer.COLOR_BLACK,
            }
        end
        if self.is_rtl then
            self._tw_prev:setText(nerdChar(0xE76D))
            self._tw_next:setText(nerdChar(0xE76B))
        end
        local psz = self._tw_prev:getSize()
        local nsz = self._tw_next:getSize()
        local left_x = pn.x + self._gs_pad_x + math.floor((self._gs_arrow_w - psz.w) / 2)
        local right_x = pg.x + pg.w + math.floor((self._gs_arrow_w - nsz.w) / 2)
        local arrow_y = self._gs_page.y + math.floor((self._gs_page.h - psz.h) / 2)
        self._tw_prev:paintTo(bb, left_x, arrow_y)
        self._tw_next:paintTo(bb, right_x, arrow_y)
    end

    -- ✕ close button: a plain glyph, no background.
    if not self._tw_close then
        self._tw_close = TextWidget:new{
            text = "✕",   -- same glyph the icon picker uses for close
            face = Font:getFace("cfont", math.min(S(20), 30)),
            fgcolor = Blitbuffer.COLOR_BLACK,
        }
    end
    -- 菜单按钮 ≡（✕ 左边）：点了关掉预览并打开 KOReader 原生排版菜单。
    local md = self._gs_menu_dimen
    if md then
        if not self._tw_gs_menu then
            self._tw_gs_menu = TextWidget:new{
                -- ☰（U+2630）：和网格那边同字形，视觉大小才和 ✕ 匹配。
                text = "\u{2630}",
                face = Font:getFace("cfont", math.min(S(20), 30)),
                fgcolor = Blitbuffer.COLOR_BLACK,
            }
        end
        local msz = self._tw_gs_menu:getSize()
        self._tw_gs_menu:paintTo(bb,
            md.x + math.floor((md.w - msz.w) / 2),
            md.y + math.floor((md.h - msz.h) / 2))
    end

    local cd = self._gs_close_dimen
    local xsz = self._tw_close:getSize()
    self._tw_close:paintTo(bb,
        cd.x + math.floor((cd.w - xsz.w) / 2),
        cd.y + math.floor((cd.h - xsz.h) / 2))

    -- Bookmark toggle, top-left: outlined when the page is not bookmarked,
    -- filled when it is.
    local bd = self._gs_bm_dimen
    if bd then
        local is_bmed = self:_isPageBookmarked(self._cur_page)
        local bm_char = is_bmed and nerdChar(0xE7BF) or nerdChar(0xE7C2)
        if not self._tw_bm then
            self._tw_bm = TextWidget:new{
                text = bm_char, face = nerdFace(math.min(S(22), 30)),
                fgcolor = Blitbuffer.COLOR_BLACK,
            }
        end
        self._tw_bm.text = nil
        self._tw_bm:setText(bm_char)
        local bsz = self._tw_bm:getSize()
        self._tw_bm:paintTo(bb,
            bd.x + math.floor((bd.w - bsz.w) / 2),
            bd.y + math.floor((bd.h - bsz.h) / 2))
        self._bm_char_shown = bm_char
    end

    -- Origin dot in the header, right of the bookmark button.
    if self._cur_page == self._origin_page then
        local dot = S(8)
        local header_y = pn.y + S(15)
        local header_h = self._hdr_h or 0
        local dot_x = (bd and (bd.x + bd.w + S(6))) or (pn.x + S(16))
        paintRoundRect(bb, dot_x, header_y + math.floor((header_h - dot) / 2), dot, dot,
            math.floor(dot / 2), Blitbuffer.COLOR_DARK_GRAY)
    end

    -- Bottom row: chapter buttons and the page number share one line, in the
    -- same colour and size as the page number.
    -- Matched to the header title so the two ends of the card read at the same
    -- weight.
    local hdr_sz = self._gs_text_sz or math.min(S(13), 20)
    if not self._tw_page then
        self._tw_page = TextWidget:new{
            text = "", face = Font:getFace("cfont", hdr_sz),
            fgcolor = Blitbuffer.COLOR_BLACK,
        }
        self._tw_ch_prev = TextWidget:new{
            text = "<", face = Font:getFace("cfont", hdr_sz),
            fgcolor = Blitbuffer.COLOR_BLACK,
        }
        self._tw_ch_next = TextWidget:new{
            text = ">", face = Font:getFace("cfont", hdr_sz),
            fgcolor = Blitbuffer.COLOR_BLACK,
        }
    else
        self._tw_page.face = Font:getFace("cfont", hdr_sz)
        self._tw_ch_prev.face = Font:getFace("cfont", hdr_sz)
        self._tw_ch_next.face = Font:getFace("cfont", hdr_sz)
    end

    self._tw_page.text = nil
    self._tw_page:setText(string.format("%d / %d", self._cur_page, self._total_pages))
    local lsz = self._tw_page:getSize()
    local row_cy = self._gs_ch_y + math.floor(self._gs_ch_btn_sz / 2)

    local page_x = pg.x + math.floor((pg.w - lsz.w) / 2)
    self._tw_page:paintTo(bb, page_x, row_cy - math.floor(lsz.h / 2))

    -- The page number doubles as the view switch. Pad the touch area so it is
    -- comfortable to hit, but keep it clear of the chapter buttons beside it.
    local pad_touch = S(8)
    self._gs_page_touch = Geom:new{
        x = math.max(pg.x, page_x - pad_touch),
        y = row_cy - math.floor(lsz.h / 2) - pad_touch,
        w = lsz.w + pad_touch * 2,
        h = lsz.h + pad_touch * 2,
    }

    -- Chapter buttons flank the page number, vertically centred on it.
    local prev_p = self:_chapterTarget(-1)
    local next_p = self:_chapterTarget(1)
    self._show_ch_prev = prev_p ~= nil
    self._show_ch_next = next_p ~= nil

    if prev_p then
        local sz = self._tw_ch_prev:getSize()
        local b = self._gs_ch_prev_dimen
        self._tw_ch_prev:paintTo(bb,
            b.x + math.floor((b.w - sz.w) / 2),
            row_cy - math.floor(sz.h / 2))
    end
    if next_p then
        local sz = self._tw_ch_next:getSize()
        local b = self._gs_ch_next_dimen
        self._tw_ch_next:paintTo(bb,
            b.x + math.floor((b.w - sz.w) / 2),
            row_cy - math.floor(sz.h / 2))
    end
    self._ch_title_shown = self._hdr_title
end

-- ============================================================
-- Bookmarks
-- ============================================================

-- Bookmarked pages for this document. Rebuilt on each open (bookmarks can
-- change between openings) and reused across repaints within one instance.
--
-- KOReader keeps bookmarks in more than one place depending on version and
-- whether the entry is a plain bookmark or an annotation, so all the known
-- sources are consulted. Page keys may also be strings, hence the tonumber
-- normalisation.
function PagePreview:_bookmarkedSet()
    if self._bm_set then return self._bm_set end

    local set = {}
    local ui = self.ui
    local doc = self.document
    local total = self._total_pages or 1

    local function add(p)
        p = tonumber(p)
        if p and p >= 1 and p <= total then
            set[math.floor(p)] = true
        end
    end

    -- ReaderBookmark stores every mark in ui.annotation.annotations. A plain
    -- bookmark is an entry with a page and no drawer; highlights and notes carry
    -- a drawer and must not be treated as bookmarks.
    local function page_of(entry)
        local raw = entry.page
        if raw == nil then return nil end
        if type(raw) == "number" then return raw end
        if doc and doc.getPageFromXPointer then
            local ok, p = pcall(function() return doc:getPageFromXPointer(raw) end)
            if ok and tonumber(p) then return tonumber(p) end
        end
        return tonumber(raw)
    end

    pcall(function()
        local annotations = ui.annotation and ui.annotation.annotations
        if type(annotations) ~= "table" then return end
        for _, entry in ipairs(annotations) do
            if type(entry) == "table" and entry.drawer == nil then
                add(page_of(entry))
            end
        end
    end)

    self._bm_set = set
    return set
end

-- ============================================================
-- Chapters
-- ============================================================

-- Whether a page carries a bookmark.
--
-- ReaderBookmark:isPageBookmarked(pn_or_xp) is authoritative and accepts a page
-- number directly, so the reader never has to be moved.
function PagePreview:_isPageBookmarked(page)
    page = tonumber(page or self._cur_page)
    if not page then return false end
    page = math.floor(page)

    local ui = self.ui
    local bookmark = ui and ui.bookmark
    if bookmark and type(bookmark.isPageBookmarked) == "function" then
        -- Reflowable documents expect an xpointer; paged ones expect a page.
        local target = page
        local doc = ui.document
        if ui.rolling and doc and doc.getPageXPointer then
            local ok_xp, xp = pcall(function() return doc:getPageXPointer(page) end)
            if ok_xp and xp then target = xp end
        end
        local ok, res = pcall(function() return bookmark:isPageBookmarked(target) end)
        if self._debug_bookmarks then
            logger.info(string.format(
                "QuickUI PagePreview: isPageBookmarked(page=%s, target=%s) -> ok=%s res=%s",
                tostring(page), tostring(target), tostring(ok), tostring(res)))
        end
        if ok and type(res) == "boolean" then return res end
    end

    local set = self:_bookmarkedSet()
    if self._debug_bookmarks then
        local n = 0
        for _ in pairs(set) do n = n + 1 end
        logger.info(string.format(
            "QuickUI PagePreview: fallback set has %d pages, contains %s = %s",
            n, tostring(page), tostring(set[page] == true)))
    end
    return set[page] == true
end

-- Toggle the bookmark on the previewed page.
--
-- ReaderBookmark:onToggleBookmark (what a Toggle-bookmark gesture runs) is just
-- two steps: change the annotation, then flip the dogear for the visible page.
-- Doing those two directly is what makes bookmarking an arbitrary page possible
-- without moving the reader -- chaining GotoPage around the event briefly
-- repaints the page behind the preview.
function PagePreview:_toggleBookmark()
    local ui = self.ui
    local bookmark = ui and ui.bookmark
    if not bookmark then return end
    if self._toggling_bookmark then return end
    self._toggling_bookmark = true

    local page = tonumber(self._cur_page)
    if not page then
        self._toggling_bookmark = false
        return
    end
    page = math.floor(page)

    local ok, err = pcall(function()
        -- Step 1: change the annotation for this specific page.
        bookmark:toggleBookmark(page)

        -- Step 2: the dogear describes the page on screen, so only refresh it
        -- when the previewed page is the one the reader is showing.
        local shown = (ui.view and ui.view.state and ui.view.state.page)
            or (ui.document and ui.document.getCurrentPage and ui.document:getCurrentPage())
        if shown and math.floor(tonumber(shown) or -1) == page then
            local dogear = ui.view and ui.view.dogear
            if dogear and dogear.onSetDogearVisibility then
                dogear:onSetDogearVisibility(not ui.view.dogear_visible)
            elseif ui.view then
                ui.view.dogear_visible = not ui.view.dogear_visible
            end
        end
    end)

    self._toggling_bookmark = false

    if not ok then
        logger.warn("QuickUI PagePreview: bookmark toggle failed: " .. tostring(err))
        return
    end

    -- The thumbnail embeds the page's own dogear, so it has to be rendered
    -- again for the bookmark to be visible. Drop the cached tile for this page
    -- and request a fresh one; the button flips on the repaint below.
    self._bm_set = nil
    self:_invalidateBookmarkTile(page)
    pcall(function() UIManager:setDirty(self, "ui", self.dimen) end)
    UIManager:nextTick(function()
        if self._closing or self._released then return end
        self:_requestThumbnails()
    end)
end

-- Drop this page's tile so a changed dogear is picked up on the next request.
--
-- Both layers have to go: the module's own cache, and KOReader's ReaderThumbnail
-- cache, which is keyed by "p<page>-w<width>_h<height>" and would otherwise hand
-- back the thumbnail rendered before the bookmark existed.
function PagePreview:_invalidateBookmarkTile(page)
    local cached = self._tile_cache[page]
    if cached and cached.bb then
        pcall(function() cached.bb:free() end)
    end
    self._tile_cache[page] = nil

    for _, slot in pairs(self._slots) do
        if slot and slot.page == page then
            slot.tile_bb = nil
            slot.loading = true
        end
    end

    local thumb = self.ui and self.ui.thumbnail
    if thumb and thumb.removeFromCache then
        -- Plain substring match against the hash prefix for this page.
        pcall(function() thumb:removeFromCache("p" .. tostring(page) .. "-") end)
    end
end

-- Chapter title for a page, or nil when the document has no table of contents.
--- 当前页所属章节的标题。
---
--- 分三级回退：
---   1. getTocTitleByPage     —— 最精确，只要当前页落在某个目录项上就能拿到
---   2. getFullTocTitleByPage —— 把各级标题拼起来，目录层级深或页码对不齐时更易命中
---   3. 书名                   —— 有些 PDF 的大纲是外部链接 / 命名目标，mupdf 解析出的
---                                page 对不上正文页码，前两级都会落空；此时显示书名，
---                                总比一条无意义的短横线强
function PagePreview:_chapterTitle(page)
    local toc = self.ui and self.ui.toc
    if toc and toc.getTocTitleByPage then
        local ok, title = pcall(function() return toc:getTocTitleByPage(page) end)
        if ok and type(title) == "string" and title ~= "" then
            return title
        end
    end
    if toc and toc.getFullTocTitleByPage then
        local ok, chapters = pcall(function() return toc:getFullTocTitleByPage(page) end)
        if ok and type(chapters) == "table" and #chapters > 0 then
            -- 拼成「第一章 › 第一节」这样的层级串，取最后两段就够标题区显示了
            local from = math.max(1, #chapters - 1)
            local parts = {}
            for i = from, #chapters do parts[#parts + 1] = chapters[i] end
            local joined = table.concat(parts, " \u{203A} ")
            if joined ~= "" then return joined end
        end
    end
    -- 最后兜底：书名
    local doc = self.ui and self.ui.document
    if doc then
        local ok, props = pcall(function() return doc:getProps() end)
        if ok and props and type(props.title) == "string" and props.title ~= "" then
            return props.title
        end
    end
    return nil
end

-- Page of the previous / next chapter, or nil when already at the first / last.
function PagePreview:_chapterTarget(direction)
    local toc = self.ui and self.ui.toc
    if not toc then return nil end
    local page = self._cur_page
    if direction < 0 then
        if not toc.getPreviousChapter then return nil end
        local ok, p = pcall(function() return toc:getPreviousChapter(page) end)
        if ok and tonumber(p) then return tonumber(p) end
    else
        if not toc.getNextChapter then return nil end
        local ok, p = pcall(function() return toc:getNextChapter(page) end)
        if ok and tonumber(p) then return tonumber(p) end
    end
    return nil
end

function PagePreview:_jumpChapter(direction)
    local target = self:_chapterTarget(direction)
    if not target then return end
    target = math.max(1, math.min(self._total_pages, target))
    if target == self._cur_page then return end

    -- A chapter jump can move many pages at once. Asking for thumbnails right
    -- away means the old position's render requests and the new position's are
    -- in flight together, which on this device has been observed to take the
    -- whole process down. So: cancel what is in flight, move the position, and
    -- let the next repaint request just the page that is actually shown.
    pcall(function() self:_cancelPending() end)

    self._nav_dir = (target > self._cur_page) and 1 or -1
    self._cur_page = target

    -- Bump the sequence so results from the previous position are discarded,
    -- and drop the slot tiles that belonged to it.
    self._thumb_seq = self._thumb_seq + 1
    for idx, slot in pairs(self._slots) do
        self:_freeSlotTile(slot)
        self._slots[idx] = nil
    end

    -- Do not start preloading from a chapter jump either: it multiplies the
    -- number of pages we ask the thumbnailer for right at the moment the
    -- position changed.
    self._preload_token = (self._preload_token or 0) + 1

    -- Repaint the whole widget: the chapter strip lives outside the card and
    -- a partial dirty region can leave the old chapter title on screen.
    UIManager:setDirty(self, "ui", self.dimen)
    UIManager:nextTick(function()
        if self._closing or self._released then return end
        self:_requestThumbnails()
    end)
end

-- ============================================================
-- Navigation
-- ============================================================

function PagePreview:_step(delta)
    local target = self._cur_page + delta
    if target < 1 then target = 1 end
    if target > self._total_pages then target = self._total_pages end
    if target == self._cur_page then return end
    -- Remember the direction of travel so preloading warms the pages the user
    -- is heading towards first.
    self._nav_dir = (delta > 0) and 1 or -1
    self._cur_page = target
    self:_requestThumbnails()
    UIManager:setDirty(self, "ui")
end

function PagePreview:_jumpTo(page)
    page = math.max(1, math.min(self._total_pages, tonumber(page) or 1))
    local ui = self.ui

    -- Close first so the reader has the full screen, then jump on the next
    -- tick. Mirrors KOReader's own page browser: no wait for thumbnails.
    self:_close()

    UIManager:nextTick(function()
        if not (ui and ui.document) then return end
        pcall(function()
            if ui.link and ui.link.addCurrentLocationToStack then
                ui.link:addCurrentLocationToStack()
            end
        end)
        -- Force ReaderView to recompute its cached page number.
        if ui.view and ui.view.state then ui.view.state.page = -1 end
        if ui.rolling then ui.rolling.current_page = nil end
        if ui.paging then ui.paging.current_page = nil end
        ui:handleEvent(Event:new("GotoPage", page))
        UIManager:setDirty(nil, "full")
    end)
end

-- ============================================================
-- Input
-- ============================================================

function PagePreview:onTap(_, ges)
    if self._closing then return true end
    local pos = ges.pos

    if self.view_mode == "grid_simple" then
        -- Hit test done on the tap point directly. (pos is a point, not a
        -- rectangle, so comparing edges is more predictable here than
        -- intersectWith, whose result depends on the point's degenerate size.)
        local function hits(rect)
            if not rect then return false end
            local px, py = pos.x or 0, pos.y or 0
            return px >= rect.x and px < rect.x + rect.w
                and py >= rect.y and py < rect.y + rect.h
        end

        if self._gs_menu_dimen and hits(self._gs_menu_dimen) then
        self:_openNativeConfigMenu()
        return true
    end

    if hits(self._gs_close_dimen) then
            if self._input_ready then
                self:_close()
            end
            return true
        end
        if hits(self._gs_bm_dimen) then
            self:_toggleBookmark()
            return true
        end
        if hits(self._gs_prev_dimen) then
            self:_step(self.is_rtl and 1 or -1)
            return true
        end
        if hits(self._gs_next_dimen) then
            self:_step(self.is_rtl and -1 or 1)
            return true
        end

        -- Chapter controls live inside the card, below the page number. The
        -- target pages are checked live rather than through paint-time flags.
        if hits(self._gs_ch_prev_dimen) and self:_chapterTarget(-1) then
            self:_jumpChapter(-1)
            return true
        end
        if hits(self._gs_ch_next_dimen) and self:_chapterTarget(1) then
            self:_jumpChapter(1)
            return true
        end
        -- The page number switches between the two views. Checked before the
        -- chapter row: the row spans the full page width and would otherwise
        -- swallow taps meant for the number sitting inside it.
        if self._gs_page_touch and hits(self._gs_page_touch) then
            self:_switchViewMode()
            return true
        end
        -- The chapter title itself is inert.
        if self._ch_title_shown and hits(self._gs_ch_row) then
            return true
        end
        if hits(self._gs_page) then
            self:_jumpTo(self._cur_page)
            return true
        end

        -- Tapping outside the card closes it. Edges are compared directly so a
        -- tap in the card's lower strip (home of the chapter row) can never be
        -- mistaken for an outside tap.
        if self._gs_panel then
            local pn = self._gs_panel
            local inside = pos.x >= pn.x and pos.x < pn.x + pn.w
                and pos.y >= pn.y and pos.y < pn.y + pn.h
            if not inside then
                -- A tap that just misses the card while the user is tapping
                -- rapidly is more likely a mis-aimed press than a deliberate
                -- dismiss. Require the tap to be clearly away from the edge.
                local margin = self.S(4)
                local near = pos.x >= pn.x - margin and pos.x < pn.x + pn.w + margin
                    and pos.y >= pn.y - margin and pos.y < pn.y + pn.h + margin
                if not near and self._input_ready then
                    self:_close()
                end
            end
        end
        return true
    end

    -- grid: tap a side tile to jump, tap the center to confirm that page.
    -- The ✕ in the title strip closes without changing the page, so there is
    -- always a way out (including from the very first and last page).
    if self._grid_menu_dimen and pos:intersectWith(self._grid_menu_dimen) then
        self:_openNativeConfigMenu()
        return true
    end

    if self._grid_close_dimen and pos:intersectWith(self._grid_close_dimen) then
        self:_close()
        return true
    end

    -- Tapping the title strip (but not the ✕) also closes: it is a neutral
    -- area with no other meaning.
    if pos.y < self._grid_top then
        self:_close()
        return true
    end

    -- Bottom bar: the slider, the chapter switchers, the bookmark toggle, and
    -- nothing else that reacts -- a stray tap in the bar must not dismiss it.
    if self._grid_bar_y and pos.y >= self._grid_bar_y then
        if self._grid_page_touch and pos:intersectWith(self._grid_page_touch) then
            self:_switchViewMode()
        elseif self._grid_bm_dimen and pos:intersectWith(self._grid_bm_dimen) then
            self:_toggleBookmark()
        elseif self._grid_slider and self:_inGridSlider(pos) then
            self:_setPreviewFromSliderX(pos.x)
        elseif self._grid_ch_next_dimen and pos:intersectWith(self._grid_ch_next_dimen)
                and self:_chapterTarget(1) then
            self:_jumpChapter(1)
        elseif self._grid_ch_prev_dimen and pos:intersectWith(self._grid_ch_prev_dimen)
                and self:_chapterTarget(-1) then
            self:_jumpChapter(-1)
        end
        return true
    end

    -- grid: same split as Page Scrubber. The centre tile is the page currently
    -- being previewed, so tapping it confirms and closes. The side tiles move
    -- the preview one page over and keep the viewer open, which is what makes
    -- browsing by tapping the neighbours work.
    for idx = 1, (self._grid_cols or 3) do
        local rect = self:_gridSlotDimen(idx)
        if pos:intersectWith(rect) then
            if idx == 2 then
                self:_jumpTo(self._cur_page)
            else
                self:_step(idx < 2 and (self.is_rtl and 1 or -1) or (self.is_rtl and -1 or 1))
            end
            return true
        end
    end

    -- Tapped a blank area between/around the tiles: close, like the simple
    -- view does when you tap outside its card.
    self:_close()
    return true
end

-- Whether a point falls on the progress slider, with a little vertical slack so
-- the thin track is still easy to hit.
function PagePreview:_inGridSlider(pos)
    local sl = self._grid_slider
    if not (sl and pos) then return false end
    local slack = self.S(10)
    return pos.x >= sl.x and pos.x < sl.x + sl.w
        and pos.y >= sl.y - slack and pos.y < sl.y + sl.h + slack
end

-- Move the preview to wherever the slider was tapped/dragged to.
function PagePreview:_setPreviewFromSliderX(x)
    local sl = self._grid_slider
    if not sl or sl.w <= 0 then return end
    local frac = (x - sl.x) / sl.w
    -- Snap the outer few pixels to the ends, otherwise reaching the first or
    -- last page exactly is impossible on a wide track.
    local edge = self.S(6)
    if frac * sl.w <= edge then
        frac = 0
    elseif (1 - frac) * sl.w <= edge then
        frac = 1
    end
    frac = math.max(0, math.min(1, frac))
    if self.is_rtl then frac = 1 - frac end
    local target = math.floor(frac * ((self._total_pages or 1) - 1) + 0.5) + 1
    target = math.max(1, math.min(self._total_pages or 1, target))
    if target == self._cur_page then return end
    self._nav_dir = (target > self._cur_page) and 1 or -1
    self._cur_page = target
    self:_requestThumbnails()
    UIManager:setDirty(self, "ui")
end

function PagePreview:onPan(_, ges)
    if self._closing then return true end
    local pos = ges.pos
    if not pos then return true end
    -- A mostly vertical drag over the slider is a dismiss gesture, not a
    -- scrub; let it through so onSwipe sees it.
    local dir = ges.direction
    if (dir == "north" or dir == "south") and not self._grid_slider_dragging then
        return false
    end
    if self._grid_slider_dragging or self:_inGridSlider(pos) then
        self._grid_slider_dragging = true
        self:_setPreviewFromSliderX(pos.x)
        return true
    end
    return false
end

function PagePreview:onPanRelease(_, ges)
    if self._grid_slider_dragging then
        self._grid_slider_dragging = false
        if ges and ges.pos then
            self:_setPreviewFromSliderX(ges.pos.x)
        end
        UIManager:setDirty(self, "ui")
        return true
    end
    return false
end

function PagePreview:onSwipe(_, ges)
    if self._closing then return true end
    -- Swipes are ignored while the ghost-input window is open: the gesture that
    -- opened the viewer can still be in flight when the widget appears.
    if not self._input_ready then
        return true
    end
    local dir = ges.direction
    if dir == "west" then
        self:_step(self.is_rtl and -1 or 1)
    elseif dir == "east" then
        self:_step(self.is_rtl and 1 or -1)
    elseif dir == "south" then
        -- Swipe down always dismisses.
        self:_close()
    elseif dir == "north" then
        -- Swipe up dismisses too, EXCEPT when the viewer was opened by a
        -- swipe up from the bottom edge. In that case the very same gesture
        -- keeps being dispatched after the widget appears, and treating it as
        -- a close made the preview vanish right after opening.
        if not self.opened_by_swipe_up then
            self:_close()
        end
    end
    return true
end

function PagePreview:onClose()
    self:_close()
    return true
end

function PagePreview:onAnyKeyPressed()
    self:_close()
    return true
end

-- ============================================================
-- Teardown
-- ============================================================

-- Switch to the other view, staying on the page being previewed.
--
-- The current widget is closed first and the replacement opened on the next
-- tick: showing the new one while the old is still registered would trip the
-- one-instance-at-a-time guard in open().
function PagePreview:_switchViewMode()
    if self._switching then return end
    self._switching = true

    local target = (self.view_mode == "grid_simple") and "grid" or "grid_simple"
    local page = self._cur_page
    local ui = self.ui

    self:_close()

    UIManager:nextTick(function()
        if not (ui and ui.document) then return end
        local ok, err = pcall(function()
            -- No swipe-up flag: switching views is a deliberate action, so the
            -- new instance dismisses on an upward swipe like any other.
            if target == "grid" then
                PagePreviewModule.openGrid(ui, page)
            else
                PagePreviewModule.openSimpleGrid(ui, page)
            end
        end)
        if not ok then
            logger.warn("QuickUI PagePreview: view switch failed: " .. tostring(err))
        end
    end)
end

--- 关掉预览并打开 KOReader 原生的排版菜单（等价于原生上滑）。
function PagePreview:_openNativeConfigMenu()
    local ui = self.ui
    if not ui then return end
    self:_close()
    -- 等预览先退场，再开菜单，避免两个对话框叠在一起。
    UIManager:nextTick(function()
        -- 不同 KOReader 版本上这个方法的位置/签名可能有差异，
        -- 失败了也只是没打开菜单，不该把 reader 带崩。
        pcall(function()
            local cfg = ui.config
            if cfg and type(cfg.onShowConfigMenu) == "function" then
                cfg:onShowConfigMenu()
            end
        end)
    end)
end

function PagePreview:_close()
    if self._closing then return false end
    self._closing = true
    self:_cancelPending()

    if active_instance == self then active_instance = nil end

    UIManager:close(self)

    -- Defer freeing so the widget is off screen first.
    UIManager:nextTick(function()
        self:_releaseTiles()
        UIManager:setDirty(nil, "full")
    end)
    return true
end

-- Drop every cached blitbuffer exactly once. Safe to call more than once, and
-- safe after the reader UI is gone: it only touches this widget's own tables.
--
-- Tiles are handed to the module-level cache instead of being freed. Regenerating
-- a thumbnail means another full render (a fork on most devices), so keeping the
-- finished images around makes reopening the preview and stepping back to a
-- previous page effectively instant.
function PagePreview:_releaseTiles()
    if self._released then return end
    self._released = true
    pcall(function()
        for _, slot in pairs(self._slots or {}) do
            self:_freeSlotTile(slot)
        end
    end)
    self._slots = {}
    pcall(function()
        rememberTiles(self._tile_cache, self._cache_key)
    end)
    self._tile_cache = {}
end

-- Called by KOReader when the widget is removed from the screen, including
-- when the reader UI itself is being torn down (closing the book). Cancelling
-- here is what keeps a thumbnail request that is still in flight from landing
-- on a half-destroyed ReaderThumbnail.
function PagePreview:onCloseWidget()
    self._closing = true
    pcall(function() self:_cancelPending() end)
    if active_instance == self then active_instance = nil end
    pcall(function() self:_releaseTiles() end)
end

-- ============================================================
-- Public API
-- ============================================================

-- Open a page browser. Returns false when there is nothing to show.
local function open(ui, mode, initial_page, opened_by_swipe_up)
    if not ui then
        local ok, RUI = pcall(require, "apps/reader/readerui")
        ui = ok and RUI and RUI.instance or nil
        if not ok then
            logger.warn("QuickUI PagePreview: cannot require readerui: " .. tostring(RUI))
        end
    end
    if not ui then
        logger.warn("QuickUI PagePreview: no reader UI instance")
        return false
    end
    if not ui.document then
        logger.warn("QuickUI PagePreview: reader UI has no document")
        return false
    end

    -- One at a time: a second open while one is on screen is a no-op.
    if active_instance then
        local ok, shown = pcall(function() return UIManager:isWidgetShown(active_instance) end)
        if ok and shown then return true end
        active_instance = nil
    end

    local widget = PagePreview:new{
        ui = ui,
        document = ui.document,
        view_mode = mode or "grid",
        initial_page = initial_page,
        transparent = (mode == "grid_simple"),
        opened_by_swipe_up = opened_by_swipe_up and true or false,
    }
    if widget._invalid then
        logger.warn("QuickUI PagePreview: widget marked invalid (ui="
            .. tostring(widget.ui ~= nil) .. ", document=" .. tostring(widget.document ~= nil) .. ")")
        return false
    end

    active_instance = widget
    UIManager:show(widget)
    if Device:isKindle() then UIManager:setDirty(nil, "full") end
    return true
end

-- Callers may pass the reader UI either plainly (openGrid(ui)) or colon-style
-- (PP:openGrid(ui), which becomes openGrid(PP, ui)), shifting the module table
-- into the `ui` slot. Both conventions are handled below so every argument --
-- including the initial page -- survives.

function PagePreviewModule.openGrid(ui, initial_page, opened_by_swipe_up)
    local args = { ui, initial_page, opened_by_swipe_up }
    if ui == PagePreviewModule then
        args = { initial_page, opened_by_swipe_up }
    end
    local ok, result = pcall(open, args[1], "grid", args[2], args[3])
    if not ok then
        logger.warn("QuickUI PagePreview: openGrid raised: " .. tostring(result))
        return false
    end
    return result
end

function PagePreviewModule.openSimpleGrid(ui, initial_page, opened_by_swipe_up)
    local args = { ui, initial_page, opened_by_swipe_up }
    if ui == PagePreviewModule then
        args = { initial_page, opened_by_swipe_up }
    end
    local ok, result = pcall(open, args[1], "grid_simple", args[2], args[3])
    if not ok then
        logger.warn("QuickUI PagePreview: openSimpleGrid raised: " .. tostring(result))
        return false
    end
    return result
end

function PagePreviewModule.close()
    if active_instance then
        active_instance:_close()
    end
end

function PagePreviewModule.isOpen()
    if not active_instance then return false end
    local ok, shown = pcall(function() return UIManager:isWidgetShown(active_instance) end)
    return ok and shown or false
end

PagePreviewModule.widget = PagePreview

return PagePreviewModule