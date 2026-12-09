--[[
QuickUI - Reader Sliders

Single source of truth for reader typography sliders, plus the reading
background feature (master toggle / background image / transparency),
exposed as a collapsible block right after Style Tweaks.

Reading background:
  - Painted by crengine via setBackgroundImage(), exactly like custombg.
  - The source image is scaled to screen size, the requested transparency
    is baked in by blending toward white per-pixel, and the result is
    written to cache/ so subsequent renders just reuse the cached file.
  - Transparency = 0 means "no overlay" (original image);
    transparency = 100 means "fully white" (image invisible).
  - Re-applied on open, on every render (via onPreRenderDocument), and on
    a short timer after open, so reflows that reset the background are
    corrected immediately.

Reading background storage:
  quickui.lua (via Utils.get/set):
    qa_common_reading_bg_enabled        master switch
    qa_common_reading_bg_transparency   global transparency 0..100
    qa_common_reading_bg_image          global default image path
  doc_settings (per book, sidecar):
    reading_bg_doc_image                this book's image path
    reading_bg_doc_none                 this book explicitly wants no background
    reading_bg_doc_transparency         this book's transparency override
]]
local ConfirmBox      = require("ui/widget/confirmbox")
local Dispatcher      = require("dispatcher")
local Event           = require("ui/event")
local ffiUtil         = require("ffi/util")
local Blitbuffer      = require("ffi/blitbuffer")
local Button          = require("ui/widget/button")
local BD              = require("ui/bidi")
local ButtonDialog    = require("ui/widget/buttondialog")
local CenterContainer = require("ui/widget/container/centercontainer")
local MovableContainer = require("ui/widget/container/movablecontainer")
local Device          = require("device")
local Font            = require("ui/font")
local FrameContainer  = require("ui/widget/container/framecontainer")
local Geom            = require("ui/geometry")
local GestureRange    = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan  = require("ui/widget/horizontalspan")
local InfoMessage     = require("ui/widget/infomessage")
local LineWidget      = require("ui/widget/linewidget")
local InputContainer  = require("ui/widget/container/inputcontainer")
local Notification    = require("ui/widget/notification")
local PathChooser     = require("ui/widget/pathchooser")
local Screen          = require("device").screen
local SpinWidget      = require("ui/widget/spinwidget")
local TextWidget      = require("ui/widget/textwidget")
local UIManager       = require("ui/uimanager")
local VerticalGroup   = require("ui/widget/verticalgroup")
local VerticalSpan    = require("ui/widget/verticalspan")
local lfs             = require("libs/libkoreader-lfs")
local logger          = require("logger")
local _               = require("gettext")
local C_              = _.pgettext
local Utils = require("qui_utils")

local M = {}

-- ============================================================
-- SlimSlider
-- ============================================================

local SlimSlider = require("ui/widget/widget"):extend{
    width = 200,
    height = Screen:scaleBySize(28),
    minimum = 0,
    maximum = 100,
    value = 0,
    show_parent = nil,
    enabled = true,
}

function SlimSlider:init()
    self.dimen = Geom:new{
        x = -10000, y = -10000,
        w = self.width, h = self.height,
    }
end

function SlimSlider:getSize()
    return Geom:new{
        x = -10000, y = -10000,
        w = self.width, h = self.height,
    }
end

function SlimSlider:setValue(v)
    self.value = math.max(self.minimum, math.min(self.maximum, v or 0))
end

function SlimSlider:getValueFromPosition(pos)
    if not self.dimen or not pos then return nil end
    local rel_x = pos.x - self.dimen.x
    rel_x = math.max(0, math.min(self.width, rel_x))
    local range = self.maximum - self.minimum
    if range <= 0 then return self.minimum end
    return self.minimum + (rel_x / self.width) * range
end

function SlimSlider:paintTo(bb, x, y)
    self.dimen.x = x
    self.dimen.y = y
    local track_h = Screen:scaleBySize(2)
    local thumb_w = Screen:scaleBySize(3)
    local thumb_h = Screen:scaleBySize(14)
    local cy = y + math.floor(self.height / 2)
    local range = math.max(1, self.maximum - self.minimum)
    local pct = (self.value - self.minimum) / range
    local fill_w = math.floor(pct * self.width)
    fill_w = math.max(0, math.min(self.width, fill_w))
    bb:paintRect(x, cy - math.floor(track_h / 2), self.width, track_h, Blitbuffer.COLOR_LIGHT_GRAY)
    if fill_w > 0 then
        bb:paintRect(x, cy - math.floor(track_h / 2), fill_w, track_h, Blitbuffer.COLOR_BLACK)
    end
    local tx = x + fill_w - math.floor(thumb_w / 2)
    tx = math.max(x, math.min(x + self.width - thumb_w, tx))
    bb:paintRect(tx, cy - math.floor(thumb_h / 2), thumb_w, thumb_h, Blitbuffer.COLOR_BLACK)
end

-- ============================================================
-- Reading Background — custombg port with baked-in transparency
-- ============================================================

local RBG_KEYS = {
    enabled      = "qa_common_reading_bg_enabled",
    transparency = "qa_common_reading_bg_transparency",
    image        = "qa_common_reading_bg_image",
    doc_image    = "reading_bg_doc_image",
    doc_none     = "reading_bg_doc_none",
    doc_transparency = "reading_bg_doc_transparency",
}

local RBG_DEFAULT_TRANSPARENCY = 85

local RBG_IMG_EXT = {
    jpg = true, jpeg = true, png = true, webp = true, bmp = true, gif = true,
}

local function rbg_warn(msg)
    logger.warn("QuickUI reading_bg: " .. tostring(msg))
end

local function rbg_cget(key, default)
    local v = Utils.get(key, nil)
    if v == nil then return default end
    return v
end

local function rbg_cset(key, value)
    Utils.set(key, value)
end

local function rbg_reader()
    local RUI = require("apps/reader/readerui")
    return RUI and RUI.instance
end

local function rbg_doc_settings(ui)
    -- 优先用调用方传入的 ui（patch 里的 self.ui），它一定指向当前 reader；
    -- 兜底用 ReaderUI.instance
    local reader = ui or rbg_reader()
    return reader and reader.doc_settings, reader
end

local function rbg_file_is_image(path)
    if type(path) ~= "string" or path == "" then return false end
    if lfs.attributes(path, "mode") ~= "file" then return false end
    local ext = path:match("%.([^%.]+)$")
    return ext and RBG_IMG_EXT[ext:lower()] or false
end

local function rbg_filename(path)
    if type(path) ~= "string" or path == "" then return "" end
    return path:match("([^/]+)$") or path
end

local function rbg_current_scope()
    local doc_settings = rbg_doc_settings()
    if not doc_settings then return "global" end
    if doc_settings:readSetting(RBG_KEYS.doc_none) == true then return "none" end
    local p = doc_settings:readSetting(RBG_KEYS.doc_image)
    if p and p ~= "" then return "doc" end
    return "global"
end

local function rbg_current_label()
    local doc_settings = rbg_doc_settings()
    if doc_settings then
        if doc_settings:readSetting(RBG_KEYS.doc_none) == true then
            return _("No background")
        end
        local p = doc_settings:readSetting(RBG_KEYS.doc_image)
        if p and p ~= "" then
            return rbg_filename(p)
        end
    end
    local gp = rbg_cget(RBG_KEYS.image, "")
    if gp ~= "" then
        return _("Follow global") .. " (" .. rbg_filename(gp) .. ")"
    end
    return _("Follow global")
end

local function rbg_resolve_image(ui)
    if rbg_cget(RBG_KEYS.enabled, false) ~= true then
        return nil
    end

    local doc_settings = rbg_doc_settings(ui)
    if doc_settings then
        if doc_settings:readSetting(RBG_KEYS.doc_none) == true then
            return nil
        end
        local path = doc_settings:readSetting(RBG_KEYS.doc_image)
        if rbg_file_is_image(path) then return path end
    end

    local path = rbg_cget(RBG_KEYS.image, "")
    if rbg_file_is_image(path) then return path end
    return nil
end

local function rbg_resolve_transparency(ui)
    local doc_settings = rbg_doc_settings(ui)
    if doc_settings then
        local v = doc_settings:readSetting(RBG_KEYS.doc_transparency)
        if v ~= nil then return tonumber(v) end
    end
    return tonumber(rbg_cget(RBG_KEYS.transparency, RBG_DEFAULT_TRANSPARENCY))
        or RBG_DEFAULT_TRANSPARENCY
end

-- ---- cache ----

-- Rendered backgrounds live under koreader/cache/quickui/, not inside the
-- plugin directory: the plugin folder may be read-only (or get replaced on
-- update), and cache files belong with the rest of KOReader's cache.
local function rbg_cache_dir()
    local base
    local ok, DataStorage = pcall(require, "datastorage")
    if ok and DataStorage and DataStorage.getDataDir then
        local ok_dir, dir = pcall(function() return DataStorage:getDataDir() end)
        if ok_dir and dir then base = dir end
    end
    if not base then
        -- Fall back to the plugin directory if DataStorage is unavailable.
        base = Utils.getPluginDir()
    end
    local dir = base .. "/cache/quickui/"
    -- lfs.mkdir is not recursive; create the intermediate cache/ first.
    pcall(function() lfs.mkdir(base .. "/cache") end)
    pcall(function() lfs.mkdir(dir) end)
    return dir
end

local function rbg_hash(s)
    local h = 5381
    for i = 1, #s do
        h = (h * 33 + string.byte(s, i)) % 2147483648
    end
    return string.format("%x", h)
end

local function rbg_read_rgb(px)
    if px == nil then return 0, 0, 0 end
    local ok, r, g, b = pcall(function()
        return px.r, px.g, px.b
    end)
    if ok and r ~= nil then
        return r, g, b
    end
    return 0, 0, 0
end

local function rbg_apply_white_overlay(bb, w, h, cover)
    if cover <= 0 then return end
    if cover >= 1 then
        bb:fill(Blitbuffer.Color8(0xFF))
        return
    end

    local solid = Blitbuffer.new(w, h, bb:getType())
    if not solid then return end
    solid:fill(Blitbuffer.Color8(0xFF))
    local intensity = math.floor((1 - cover) * 255)
    bb:addblitFrom(solid, 0, 0, 0, 0, w, h, intensity)
    solid:free()
end

local function rbg_apply_black_overlay(bb, w, h, cover)
    if cover <= 0 then return end
    if cover >= 1 then
        bb:fill(Blitbuffer.Color8(0x00))
        return
    end

    local solid = Blitbuffer.new(w, h, bb:getType())
    if not solid then return end
    solid:fill(Blitbuffer.Color8(0x00))
    local intensity = math.floor((1 - cover) * 255)
    bb:addblitFrom(solid, 0, 0, 0, 0, w, h, intensity)
    solid:free()
end

local function rbg_scaled_path(source, transparency)
    if not source or source == "" then return nil end
    transparency = math.max(0, math.min(100, math.floor((transparency or 0) + 0.5)))
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local night = (Screen.night_mode == true)
        or G_reader_settings:isTrue("night_mode")

    -- 夜间混合比例下限 50%
    local mix = transparency
    if night and mix < 60 then
        mix = 60
    end

    local source_name = rbg_filename(source)
    source_name = source_name:gsub("%.[^.]+$", "")
    source_name = source_name:gsub("[^%w%-_]", "_")
    source_name = source_name:sub(1, 40)

    local cache_name = string.format(
        "%s_%s_%dx%d_%s_t%d.png",
        source_name, rbg_hash(source), sw, sh,
        night and "night" or "day", mix
    )
    local cache_path = rbg_cache_dir() .. cache_name
    if lfs.attributes(cache_path, "mode") == "file" then
        return cache_path
    end

    local ok, result = pcall(function()
        local RenderImage = require("ui/renderimage")
        local src_bb = RenderImage:renderImageFile(source, false, nil, nil)
        if not src_bb then return nil end
        local final_bb
        if src_bb:getWidth() == sw and src_bb:getHeight() == sh then
            final_bb = src_bb:copy()
        else
            final_bb = RenderImage:scaleBlitBuffer(src_bb, sw, sh, true)
        end
        src_bb:free()
        if not final_bb then return nil end

        if mix > 0 then
            if night then
                rbg_apply_black_overlay(final_bb, sw, sh, mix / 100)
            else
                rbg_apply_white_overlay(final_bb, sw, sh, mix / 100)
            end
        end

        if final_bb:writeToFile(cache_path, "png", 75) then
            final_bb:free()
            return cache_path
        else
            final_bb:free()
            return nil
        end
    end)

    if ok and result then
        return result
    end
    rbg_warn("scale failed for " .. tostring(source) .. " err=" .. tostring(result))
    return source
end

local function rbg_apply_background(doc, ui)
    if not doc or type(doc.setBackgroundImage) ~= "function" then
        return
    end
    if rbg_cget(RBG_KEYS.enabled, false) ~= true then
        return
    end
    local source = rbg_resolve_image(ui)
    if source then
        local transparency = rbg_resolve_transparency(ui)
        local scaled = rbg_scaled_path(source, transparency)
        if scaled then
            doc:setBackgroundImage(scaled)
        else
            doc:setBackgroundImage()
        end
    else
        doc:setBackgroundImage()
    end
    if doc.setBackgroundColor then
        local night = (Screen.night_mode == true)
            or G_reader_settings:isTrue("night_mode")
        doc:setBackgroundColor(night and 0x000000 or 0xFFFFFF)
    end
end

local function rbg_reapply()
    local reader = rbg_reader()
    if not (reader and reader.document) then return end
    if type(reader.document.setBackgroundImage) ~= "function" then
        return
    end
    rbg_apply_background(reader.document, reader)
    UIManager:setDirty("all", "full")
end

-- ---- public actions ----

local function rbg_set_enabled(on)
    rbg_cset(RBG_KEYS.enabled, on == true)
    rbg_reapply()
end

local function rbg_set_global_transparency(v)
    v = math.max(0, math.min(100, math.floor((v or 0) + 0.5)))
    rbg_cset(RBG_KEYS.transparency, v)
    rbg_reapply()
    return v
end

local function rbg_set_doc_transparency(v)
    v = math.max(0, math.min(100, math.floor((v or 0) + 0.5)))
    local doc_settings = rbg_doc_settings()
    if doc_settings then
        doc_settings:saveSetting(RBG_KEYS.doc_transparency, v)
    end
    rbg_reapply()
    return v
end

local function rbg_clear_doc_transparency()
    local doc_settings = rbg_doc_settings()
    if doc_settings then
        doc_settings:saveSetting(RBG_KEYS.doc_transparency, nil)
    end
    rbg_reapply()
end

local function rbg_apply_image(path, scope)
    if not rbg_file_is_image(path) then
        return
    end
    if scope == "doc" then
        local doc_settings = rbg_doc_settings()
        if doc_settings then
            doc_settings:saveSetting(RBG_KEYS.doc_image, path)
            doc_settings:saveSetting(RBG_KEYS.doc_none, nil)
        end
    else
        rbg_cset(RBG_KEYS.image, path)
    end
    rbg_reapply()
end

local function rbg_set_doc_none()
    local doc_settings = rbg_doc_settings()
    if not doc_settings then return end
    doc_settings:saveSetting(RBG_KEYS.doc_none, true)
    doc_settings:saveSetting(RBG_KEYS.doc_image, nil)
    rbg_reapply()
end

local function rbg_clear_doc_override()
    local doc_settings = rbg_doc_settings()
    if not doc_settings then return end
    doc_settings:saveSetting(RBG_KEYS.doc_none, nil)
    doc_settings:saveSetting(RBG_KEYS.doc_image, nil)
    rbg_reapply()
end

local function rbg_pick_image(on_done)
    local start = G_reader_settings:readSetting("home_dir") or "/"
    local current = rbg_cget(RBG_KEYS.image, "")
    if current ~= "" then
        local dir = current:match("^(.*)/[^/]+$")
        if dir then start = dir end
    end

    local chooser
    chooser = PathChooser:new{
        select_directory = false,
        select_file = true,
        path = start,
        title = _("Choose background image"),
        file_filter = function(filename)
            local ext = filename:lower():match("%.([^%.]+)$")
            return ext ~= nil and RBG_IMG_EXT[ext] == true
        end,
        onConfirm = function(path)
            if not rbg_file_is_image(path) then
                UIManager:show(InfoMessage:new{
                    text = _("Please choose an image file."),
                    timeout = 2,
                })
                return
            end
            local dlg
            local buttons = {
                {
                    {
                        text = _("All books"),
                        callback = function()
                            UIManager:close(dlg)
                            rbg_apply_image(path, "global")
                            if on_done then on_done() end
                        end,
                    },
                    {
                        text = _("This book only"),
                        callback = function()
                            UIManager:close(dlg)
                            rbg_apply_image(path, "doc")
                            if on_done then on_done() end
                        end,
                    },
                },
                {
                    {
                        text = _("Cancel"),
                        id = "close",
                        callback = function() UIManager:close(dlg) end,
                    },
                },
            }
            dlg = ButtonDialog:new{
                title = _("Apply this background image to"),
                title_align = "center",
                buttons = buttons,
                width = math.floor(Screen:getWidth() * 0.7),
            }
            UIManager:show(dlg)
        end,
        onCancel = function() end,
    }
    UIManager:show(chooser)
end

-- ---- hook ----

-- ── 图片自动缩放 ──────────────────────────────────────────────
--
-- CREngine 自带一套图片缩放（crengine.image.scaling.*），但 KOReader 启动时把
-- 四组 mode 全置 0（见 frontend/document/credocument.lua，它改用 render.dpi 统一缩放），
-- 所以默认不生效。这里把它重新打开：
--
--   mode  = 2  自由缩放（0=关 / 1=整数倍 / 2=任意倍）
--   scale = 上限倍数
--
-- 实际放大缩小多少由 CREngine 自己算：按「原始宽高比 + 能不能放进段落宽/页高」定，
-- 不是死乘 scale。小图放大填满，大图缩小放得下，行内图与块图各用各的一组配置。
-- scale 只在源码里被夹到 >=1（lvtextfm.cpp: if maxScaleMult<1 → 1），
-- 所以它就是一个上限，不是实际倍数。
--- 阅读滑块弹窗里文字的字号上限（逻辑像素）。
--- scaleBySize 在大屏上会把 10 放大到 20+，整页看着太挤，这里封顶。
local READER_PANEL_MAX_FONT_SIZE = 18
local IMAGE_ZOOM_SCALE_DEFAULT = 2
local IMAGE_ZOOM_MODE_FREE = 2
local IMAGE_ZOOM_MODE_OFF = 0

--- 用户选的倍数上限。
---
--- 可选项对齐 CREngine 的编译期常量 MAX_IMAGE_SCALE_MUL（crengine/include/crsetup.h.cmake
--- 里写死为 2）：源码注释是「scale: 2=scale up to *2, 3=scale up to *3」，
--- 而 lvtextfm.cpp 会把 <1 的值夹成 1，所以 1 就是「不放大」。
local IMAGE_ZOOM_SCALES = { 1, 2, 3 }
local IMAGE_ZOOM_SCALE_KEY = "qa_common_image_zoom_scale"

--- 四组各自独立：放大/缩小 × 块图/行内图。
--- CREngine 的判定看图片在版面上的位置，不看书里写了什么：独占一行的算块图，
--- 混在文字行里的算行内图。两组互不影响，所以给用户自己挑。
---
--- @field key string 全局配置里的键
--- @field doc_key string sdr 里的单本覆盖键
--- @field prop string Crengine 属性名
--- @field label string
---@type { key: string, doc_key: string, prop: string, label: string }[]
local IMAGE_ZOOM_GROUPS = {
    { key = "qa_common_image_zoom_in_block",   doc_key = "quickui_image_zoom_in_block",
      prop = "zoomin.block",   label = _("Fit block images") },
    { key = "qa_common_image_zoom_in_inline",  doc_key = "quickui_image_zoom_in_inline",
      prop = "zoomin.inline",  label = _("Fit inline images") },
    { key = "qa_common_image_zoom_out_block",  doc_key = "quickui_image_zoom_out_block",
      prop = "zoomout.block",  label = _("Shrink oversized block images") },
    { key = "qa_common_image_zoom_out_inline", doc_key = "quickui_image_zoom_out_inline",
      prop = "zoomout.inline", label = _("Shrink oversized inline images") },
}

-- ── 图片缩放的「全局默认 + 单本覆盖」 ──────────────────────────
--
-- 和阅读背景同一套逻辑：全局值存在 quickui 配置文件里（Utils），
-- 当前这本书可以在面板里单独覆盖（写进 sdr 的 doc_settings）。
-- 有覆盖就用覆盖，没有就回落到全局值。

---@param reader table|nil
---@return table|nil doc_settings
local function imageZoomDocSettings(reader)
    local r = reader or (require("apps/reader/readerui") or {}).instance
    return r and r.doc_settings
end

--- 读某个键：先看本书覆盖，再看全局。
---@param reader table|nil
---@param doc_key string
---@param global_key string
---@param default any
---@return any
local function imageZoomGet(reader, doc_key, global_key, default)
    local doc_settings = imageZoomDocSettings(reader)
    if doc_settings and doc_settings:has(doc_key) then
        return doc_settings:readSetting(doc_key)
    end
    return Utils.get(global_key, default)
end

--- 本书是否单独覆盖了这个键。
---@param reader table|nil
---@param doc_key string
---@return boolean
local function imageZoomHasDocOverride(reader, doc_key)
    local doc_settings = imageZoomDocSettings(reader)
    return doc_settings ~= nil and doc_settings:has(doc_key)
end

--- 写本书覆盖（value 为 nil 表示清除覆盖，回到全局值）。
---@param reader table|nil
---@param doc_key string
---@param value any
local function imageZoomSetDoc(reader, doc_key, value)
    local doc_settings = imageZoomDocSettings(reader)
    if not doc_settings then return end
    if value == nil then
        doc_settings:delSetting(doc_key)
    else
        doc_settings:saveSetting(doc_key, value)
    end
    doc_settings:flush()
end

--- 当前上限倍数（本书覆盖 > 全局 > 默认 2）。
---@param reader table|nil
---@return number
local function imageZoomScale(reader)
    local v = tonumber(imageZoomGet(reader, IMAGE_ZOOM_SCALE_KEY .. "_doc", IMAGE_ZOOM_SCALE_KEY, nil))
        or IMAGE_ZOOM_SCALE_DEFAULT
    for _idx, allowed in ipairs(IMAGE_ZOOM_SCALES) do
        if allowed == v then return v end
    end
    return IMAGE_ZOOM_SCALE_DEFAULT
end

-- ── 用户样式微调（图片 / 表格公用） ────────────────────────────
--
-- 这几条要改的是「排版细节」，CREngine 的 image.scaling 只管图片尺寸，做不到。
-- 做法：往 KOReader 官方的用户样式目录 styletweaks/ 写一个 css，由 KOReader 自己
-- 拼进样式表（见 readerstyletweak.lua 的 process_tweaks_dir）——
-- 比 hook setStyleSheet 稳，也不跟原生 Style Tweaks 抢优先级。
-- 代价是重开文档才生效，所以开关只负责写/删文件 + 同步 style_tweaks 的启用标记。
--
-- 这些是 QuickUI 自己的功能，跟 KOReader 的「样式微调」总开关无关，
-- 但都在 crengine 文档上才有意义（PDF / DjVu 不经过 CSS 渲染）。

--- 一条用户样式微调。
---@class QuickUIUserTweak
---@field file string 文件名（含 .css），也是 style_tweaks 里的键
---@field setting string 存开关的配置键
---@field css string 文件内容
---@field title string 菜单里显示的名字（同时是文件名给人的印象）

---@type QuickUIUserTweak
local TWEAK_TABLE_NO_INDENT = {
    file = "quickui_table_no_indent.css",
    setting = "qa_common_table_no_indent",
    -- KOReader 的「段落缩进」自带 body,...,td,th { text-indent: 0 }，所以单元格本身没问题；
    -- 真正缩进的是单元格里的 <p>（p { text-indent: 1.2em !important; } 照样命中它们）。
    -- 用 table * 把所有后代一网打尽：不管书里的表格嵌套多少层、套了什么容器都盖得住。
    -- （* 通用选择器 crengine 支持，见 lvstsheet.cpp 的 cssrt_universal。）
    css = "table, table * { text-indent: 0 !important; }\n",
}

--- 用户样式目录（KOReader 的 DataStorage 约定，见 readerstyletweak.lua:646）。
---
--- 用 getFullDataDir() 而不是 getDataDir()：没设 KO_HOME 时后者返回 "."
--- （相对当前工作目录），而 getFullDataDir() 会把它换成 lfs.currentdir() 的绝对路径，
--- 中途 chdir 也不会写错地方。KOReader 自己扫描时用的是 getDataDir()，两者指向同一目录。
---@return string
local function styletweaksDir()
    return require("datastorage"):getFullDataDir() .. "/styletweaks"
end

--- 把这条 tweak 的 css 写到 styletweaks/（已存在就跳过）。
---
--- 文件只写不删：KOReader 的 tweaks_by_id 是 init() 扫这个目录建起来的，
--- 文件一直在，原生那个开关按钮才能随时点，不用每次重开文档。
---@param tweak QuickUIUserTweak
---@return boolean ok
local function ensureTweakFile(tweak)
    local lfs = require("libs/libkoreader-lfs")
    local path = styletweaksDir() .. "/" .. tweak.file
    -- 内容一致就不动写盘；不一致（插件更新过这条 CSS）就重写，
    -- 否则设备上永远留的还是老规则。
    local f = io.open(path, "r")
    if f then
        local current = f:read("*a")
        f:close()
        if current == tweak.css then return true end
    end
    local dir = styletweaksDir()
    if lfs.attributes(dir, "mode") ~= "directory" then
        local ok, err = lfs.mkdir(dir)
        if not ok then
            require("logger").warn("QuickUI: mkdir styletweaks failed", tostring(err))
            return false
        end
    end
    f = io.open(path, "w")
    if not f then return false end
    f:write(tweak.css)
    f:close()
    return true
end

--- 这条 tweak 现在开没开。直接问 KOReader，不自己存一份状态。
---@param reader table ReaderUI
---@param tweak QuickUIUserTweak
---@return boolean
local function tweakEnabled(reader, tweak)
    local RT = reader and reader.styletweak
    if RT and RT.isTweakEnabled then
        return RT:isTweakEnabled(tweak.file) == true
    end
    return false
end

--- 开 / 关这条 tweak。
---
--- 和 KOReader 原生那个按钮完全一致：调 onToggleStyleTweak，它改的是
--- doc_tweaks（只影响当前这本书），并立刻 updateCssText(true) 重排 ——
--- 所以不用重开文档。想要全局生效，用户按原生习惯长按那条 tweak 去设。
---@param reader table ReaderUI
---@param tweak QuickUIUserTweak
---@param on boolean 目标状态
---@return boolean 当前文档能不能立刻反映这个改动
local function applyUserTweak(reader, tweak, on)
    if not ensureTweakFile(tweak) then return false end
    local RT = reader and reader.styletweak
    if not (RT and RT.onToggleStyleTweak) then return false end
    -- KOReader 的 tweaks_by_id 只在 addToMainMenu 里填，而那是用户点开主菜单才跑的。
    -- 没点过主菜单就是空的，这里自己补一条 —— 结构和 process_tweaks_dir 建的一致。
    if RT.tweaks_by_id and not RT.tweaks_by_id[tweak.file] then
        RT.tweaks_by_id[tweak.file] = {
            id = tweak.file,
            title = tweak.file,
            css_path = styletweaksDir() .. "/" .. tweak.file,
            priority = 10,
        }
    end
    if tweakEnabled(reader, tweak) ~= on then
        RT:onToggleStyleTweak(tweak.file, nil, true)
    end
    return true
end

--- 把这条 tweak 存为默认（全局），对应原生长按里的「设为默认」。
--- 直接改 global_tweaks 再重排，不弹原生那个信息页。
---@param reader table ReaderUI
---@param tweak QuickUIUserTweak
---@return boolean
local function makeTweakDefault(reader, tweak)
    if not ensureTweakFile(tweak) then return false end
    local RT = reader and reader.styletweak
    if not (RT and RT.global_tweaks and RT.updateCssText) then return false end
    if RT.global_tweaks[tweak.file] then
        -- 已经是默认了：取消默认，回到「只影响这本书」的状态。
        RT.global_tweaks[tweak.file] = nil
        if RT.doc_tweaks and RT.doc_tweaks[tweak.file] == false then
            RT.doc_tweaks[tweak.file] = nil
        end
    else
        -- 设为默认：清掉这本书上的单独覆盖，让全局说了算。
        if RT.doc_tweaks then RT.doc_tweaks[tweak.file] = nil end
        RT.global_tweaks[tweak.file] = true
    end
    local gs = G_reader_settings
    if gs then
        gs:saveSetting("style_tweaks", RT.global_tweaks)
        gs:flush()
    end
    RT:updateCssText(true)
    return true
end

--- 启动 / 换书时把文件补齐，并把状态同步给 KOReader。
--- 换设备、插件升级、用户手动清了 styletweaks 目录，都靠这一步补回来。
function M.syncUserTweaks()
    -- 配置还没加载（模块刚 require 时 _G.__QUICKUI_CONFIG 可能还是 nil）：
    -- 这时候读到的开关一律是默认 false，照它做会把用户的设置冲掉。等下次再说。
    if type(_G.__QUICKUI_CONFIG) ~= "table" then return end
    for _idx, tweak in ipairs({ TWEAK_TABLE_NO_INDENT }) do
        ensureTweakFile(tweak)
    end
end

--- 生成一个「用户样式微调」开关行。
---@param reader table ReaderUI
---@param tweak QuickUIUserTweak
---@param label string
---@return table
local function userTweakRow(reader, tweak, label)
    return {
        type = "toggle",
        key = tweak.setting,
        label = label,
        get_on = function() return tweakEnabled(reader, tweak) end,
        on_toggle = function()
            local on = not tweakEnabled(reader, tweak)
            if not applyUserTweak(reader, tweak, on) then
                UIManager:show(InfoMessage:new{
                    text = _("Reopen the book to apply it."), timeout = 3,
                })
            end
        end,
        -- 长按 = 存为默认（全局），和原生那条 tweak 的长按是一个意思。
        hold_callback = function()
            if not makeTweakDefault(reader, tweak) then
                UIManager:show(InfoMessage:new{
                    text = _("Reopen the book to apply it."), timeout = 3,
                })
                return
            end
            UIManager:show(Notification:new{
                text = (reader.styletweak.global_tweaks[tweak.file]
                        and _("Saved as default for all books")
                        or _("Default removed")),
            })
        end,
    }
end

--- 这一组开没开（本书覆盖 > 全局）。
---@param reader table|nil
---@param group table
---@return boolean
local function imageZoomOn(reader, group)
    return imageZoomGet(reader, group.doc_key, group.key, false) == true
end

--- 往文档上写一组（或全部撤回）。
---@param reader table|nil
---@param doc table
---@param on boolean
---@param prop string|nil 省略则四组一起
local function writeImageZoom(reader, doc, on, prop)
    -- setIntProperty 在 CreDocument 下面的 _document 上，CreDocument 本身没暴露这个方法。
    local cre = doc and doc._document
    if not (cre and cre.setIntProperty) then return end
    for _idx, g in ipairs(IMAGE_ZOOM_GROUPS) do
        if not prop or g.prop == prop then
            local prefix = "crengine.image.scaling." .. g.prop
            cre:setIntProperty(prefix .. ".mode", on and IMAGE_ZOOM_MODE_FREE or IMAGE_ZOOM_MODE_OFF)
            cre:setIntProperty(prefix .. ".scale", on and imageZoomScale(reader) or 1)
        end
    end
end

--- 按当前四组开关整体应用一遍，然后重排。
--- 属性本身由 onPreRenderDocument 钩子在每次渲染前补（KOReader 每次建文档会置回 0）；
--- 这里负责刚切开关时立刻生效 + 把关掉的那组撤回。
---@param reader table ReaderUI
local function applyImageZoom(reader)
    local doc = reader and reader.document
    for _idx, g in ipairs(IMAGE_ZOOM_GROUPS) do
        writeImageZoom(reader, doc, imageZoomOn(reader, g), g.prop)
    end
    reader:handleEvent(Event:new("ApplyStyleSheet"))
    UIManager:setDirty(reader, "ui")
    return true
end

local function rbg_install_hook()
    local ReaderRolling = require("apps/reader/modules/readerrolling")
    if ReaderRolling._quickui_rbg_patched then return end
    ReaderRolling._quickui_rbg_patched = true

    -- 每次渲染前应用背景（首帧、翻页、reflow 都走这里）
    -- 不 setDirty：设置在渲染前生效，本次渲染自然带上
    local orig_pre = ReaderRolling.onPreRenderDocument
    ReaderRolling.onPreRenderDocument = function(self, ...)
        if orig_pre then orig_pre(self, ...) end
        -- 图片自动缩放：KOReader 每次新建文档都把 crengine.image.scaling.* 置回 0
        -- （credocument.lua 里写死的），所以不能只在开关时设一次，渲染前补上才稳。
        pcall(function()
            local ui = self.ui
            local doc = ui and ui.document
            for _idx, g in ipairs(IMAGE_ZOOM_GROUPS) do
                writeImageZoom(ui, doc, imageZoomOn(ui, g), g.prop)
            end
        end)
        if rbg_cget(RBG_KEYS.enabled, false) ~= true then return end
        pcall(function()
            local doc = self.ui and self.ui.document
            if doc then
                rbg_apply_background(doc, self.ui)
            end
        end)
    end

    -- 切夜间模式时重绘
    local orig_screen_toggle = Screen.toggleNightMode
    if type(orig_screen_toggle) == "function" then
        function Screen:toggleNightMode(...)
            local ret = orig_screen_toggle(self, ...)
            if rbg_cget(RBG_KEYS.enabled, false) == true then
                UIManager:nextTick(function() pcall(rbg_reapply) end)
            end
            return ret
        end
    end

    local orig_SetNightMode = UIManager.SetNightMode
    if orig_SetNightMode then
        function UIManager:SetNightMode(nightmode)
            orig_SetNightMode(self, nightmode)
            if rbg_cget(RBG_KEYS.enabled, false) == true then
                rbg_reapply()
            end
        end
    end
end

local function rbg_install_footer_transparent()
    local ReaderFooter = require("apps/reader/modules/readerfooter")
    if ReaderFooter._quickui_transparent_patched then return end
    ReaderFooter._quickui_transparent_patched = true

    local orig = ReaderFooter.updateFooterContainer
    ReaderFooter.updateFooterContainer = function(self, ...)
        orig(self, ...)
        if rbg_cget(RBG_KEYS.enabled, false) == true and self.footer_content then
            self.footer_content.background = nil
        end
    end
end

-- ============================================================
-- Slider definitions
-- ============================================================

function M.getSliders(reader)
    if not reader or not reader.document then return {} end

    local is_reflow = Utils.isReflowable(reader.document)
    -- kopt_* 那套排版设置只对有 kopt 引擎的文档有效（PDF / DjVu），图片没有。
    local has_kopt = Utils.hasKoptConfig(reader.document)
    local configurable = reader.document.configurable
    local G_defaults = rawget(_G, "G_defaults")

    local function readDefault(global_key, factory_key, fallback)
        if G_reader_settings and global_key then
            local v = G_reader_settings:readSetting(global_key)
            if v ~= nil then return v end
        end
        if G_defaults and factory_key then
            local v = G_defaults:readSetting(factory_key)
            if v ~= nil then return v end
        end
        return fallback
    end

    local out = {}

    if is_reflow then
        out[#out + 1] = {
            key = "font_size",
            label = _("Font Size"),
            enabled_key = "qa_panel_reader_font_size",
            min = 12, max = 90, step = 1,
            default = function()
                return readDefault("copt_font_size", "DCREREADER_CONFIG_DEFAULT_FONT_SIZE", 22)
            end,
            global_key = "copt_font_size",
            get = function() return reader.font.configurable.font_size end,
            set = function(v)
                v = math.max(12, math.min(90, math.floor(v + 0.5)))
                reader.font:onSetFontSize(v)
                return reader.font.configurable.font_size
            end,
        }
        out[#out + 1] = {
            key = "line_spacing",
            label = _("Line Spacing"),
            enabled_key = "qa_panel_reader_line_spacing",
            min = 50, max = 200, step = 1,
            default = function()
                return readDefault("copt_line_spacing", "DCREREADER_CONFIG_LINE_SPACE_PERCENT_MEDIUM", 100)
            end,
            global_key = "copt_line_spacing",
            get = function() return reader.font.configurable.line_spacing end,
            set = function(v)
                v = math.max(50, math.min(200, math.floor(v + 0.5)))
                reader.font:onSetLineSpace(v)
                return reader.font.configurable.line_spacing
            end,
        }
        out[#out + 1] = {
            key = "gamma",
            label = _("Contrast"),
            enabled_key = "qa_panel_reader_gamma",
            min = 10, max = 56, step = 1,
            default = function()
                return readDefault("copt_font_gamma", nil, 15)
            end,
            global_key = "copt_font_gamma",
            get = function() return reader.font.configurable.font_gamma end,
            set = function(v)
                v = math.max(10, math.min(56, math.floor(v + 0.5)))
                reader:handleEvent(Event:new("SetFontGamma", v))
                return reader.font.configurable.font_gamma
            end,
        }
        out[#out + 1] = {
            key = "h_margin",
            label = _("L/R Margins"),
            enabled_key = "qa_panel_reader_margins_h",
            min = 0, max = 140, step = 1,
            default = function()
                local v = readDefault("copt_h_page_margins", "DCREREADER_CONFIG_H_MARGIN_SIZES_MEDIUM", 10)
                if type(v) == "table" then return v[1] or 10 end
                return v
            end,
            global_key = "copt_h_page_margins",
            global_is_pair = true,
            get = function()
                local m = reader.font.configurable.h_page_margins
                return type(m) == "table" and m[1] or 10
            end,
            set = function(v)
                v = math.max(0, math.min(140, math.floor(v + 0.5)))
                reader.typeset:onSetPageHorizMargins({ v, v })
                return v
            end,
        }
        out[#out + 1] = {
            key = "t_margin",
            label = _("Top Margin"),
            enabled_key = "qa_panel_reader_margin_top",
            min = 0, max = 140, step = 1,
            default = function()
                return readDefault("copt_t_page_margin", "DCREREADER_CONFIG_T_MARGIN_SIZES_LARGE", 10)
            end,
            global_key = "copt_t_page_margin",
            get = function() return reader.font.configurable.t_page_margin end,
            set = function(v)
                v = math.max(0, math.min(140, math.floor(v + 0.5)))
                reader.typeset:onSetPageTopMargin(v)
                return v
            end,
        }
        out[#out + 1] = {
            key = "b_margin",
            label = _("Bottom Margin"),
            enabled_key = "qa_panel_reader_margin_bot",
            min = 0, max = 140, step = 1,
            default = function()
                return readDefault("copt_b_page_margin", "DCREREADER_CONFIG_B_MARGIN_SIZES_LARGE", 10)
            end,
            global_key = "copt_b_page_margin",
            get = function() return reader.font.configurable.b_page_margin end,
            set = function(v)
                v = math.max(0, math.min(140, math.floor(v + 0.5)))
                reader.typeset:onSetPageBottomMargin(v)
                return v
            end,
        }

        -- ── Reading Background ────────────────────────────────────────
        if rbg_cget(RBG_KEYS.enabled, false) == true then
            out[#out + 1] = {
                type = "choice",
                group = "reading_bg",
                key = RBG_KEYS.image,
                label = _("Background image"),
                default_label = _("Follow global"),
                choices = {
                    { id = "global", label = _("Follow global") },
                    { id = "pick",   label = _("Choose image…") },
                    { id = "none",   label = _("No background") },
                },
                get_active = function()
                    local scope = rbg_current_scope()
                    if scope == "doc" then return "pick" end
                    return scope
                end,
                get_current_label = rbg_current_label,
                on_pick = function(id)
                    if id == "none" then
                        rbg_set_doc_none()
                    elseif id == "global" then
                        rbg_clear_doc_override()
                    elseif id == "pick" then
                        rbg_pick_image(function()
                            if _dialog then
                                UIManager:close(_dialog)
                                _dialog = nil
                            end
                            M.show()
                        end)
                    end
                end,
            }

            out[#out + 1] = {
                key = "global_transparency",
                group = "reading_bg",
                label = _("Global transparency"),
                min = 0, max = 100, step = 1,
                default = function() return RBG_DEFAULT_TRANSPARENCY end,
                global_key = RBG_KEYS.transparency,
                get = function()
                    return tonumber(rbg_cget(RBG_KEYS.transparency,
                        RBG_DEFAULT_TRANSPARENCY)) or RBG_DEFAULT_TRANSPARENCY
                end,
                set = function(v)
                    return rbg_set_global_transparency(v)
                end,
            }

            out[#out + 1] = {
                key = "doc_transparency",
                group = "reading_bg",
                label = _("This book transparency"),
                min = 0, max = 100, step = 1,
                default = function()
                    local doc_settings = rbg_doc_settings()
                    if doc_settings then
                        doc_settings:saveSetting(RBG_KEYS.doc_transparency, nil)
                    end
                    rbg_reapply()
                    return rbg_resolve_transparency()
                end,
                get = function()
                    local doc_settings = rbg_doc_settings()
                    if doc_settings then
                        local v = doc_settings:readSetting(RBG_KEYS.doc_transparency)
                        if v ~= nil then return tonumber(v) end
                    end
                    return nil
                end,
                set = function(v)
                    return rbg_set_doc_transparency(v)
                end,
            }
        end

        -- 表格不缩进：QuickUI 自己的，不受「启用样式微调」总开关限制，
        -- 所以放在下面那个 if 外面。排在原生表格 tweak 之前（二级页签里显示在最上面）。
        if is_reflow then
            -- 表格单元格继承段落的 text-indent，首行文字被推下去、列宽跟着歪。
            local table_row = userTweakRow(reader, TWEAK_TABLE_NO_INDENT, _("No indent for tables"))
            table_row.subtweak = "table"
            out[#out + 1] = table_row
        end

        -- ── Style Tweaks (crengine only) ─────────────────────────────
        if reader.styletweak and reader.styletweak.enabled ~= false then
            local RT = reader.styletweak

            out[#out + 1] = {
                type = "toggle",
                subtweak = "native",
                key = "cjk_tailored",
                label = _("Tailor widths and text-indent for CJK"),
                get_on = function() return RT:isTweakEnabled("cjk_tailored") end,
                on_toggle = function() RT:onToggleStyleTweak("cjk_tailored", nil, true) end,
            }

            local INDENT_IDS = {
                "paragraph_no_indent",
                "paragraph_indent",
                "paragraph_first_no_indent",
                "paragraph_following_no_indent",
            }
            out[#out + 1] = {
                type = "choice",
                subtweak = "native",
                key = "first_line_indent",
                label = _("Paragraph first-line indentation"),
                default_label = _("Default"),
                choices = {
                    { id = nil,                              label = _("Default") },
                    { id = "paragraph_no_indent",           label = _("No indentation on first paragraph line") },
                    { id = "paragraph_indent",              label = _("Indentation on first paragraph line") },
                    { id = "paragraph_first_no_indent",     label = _("No indentation on first paragraph") },
                    { id = "paragraph_following_no_indent", label = _("No indentation on following paragraphs") },
                },
                get_active = function()
                    for _idx, id in ipairs(INDENT_IDS) do
                        if RT:isTweakEnabled(id) then return id end
                    end
                    return nil
                end,
                on_pick = function(chosen_id)
                    for _idx, id in ipairs(INDENT_IDS) do
                        if RT:isTweakEnabled(id) then
                            RT:onToggleStyleTweak(id, nil, true)
                        end
                    end
                    if chosen_id then
                        RT:onToggleStyleTweak(chosen_id, nil, true)
                    end
                end,
            }

            local SPACING_IDS = {
                "paragraph_whitespace",
                "paragraph_whitespace_half",
                "paragraph_no_whitespace",
            }
            out[#out + 1] = {
                type = "choice",
                subtweak = "native",
                key = "paragraph_spacing",
                label = _("Spacing between paragraphs"),
                default_label = _("Default"),
                choices = {
                    { id = nil,                          label = _("Default") },
                    { id = "paragraph_whitespace",      label = _("Spacing between paragraphs") },
                    { id = "paragraph_whitespace_half", label = _("Spacing between paragraphs (half)") },
                    { id = "paragraph_no_whitespace",   label = _("No spacing between paragraphs") },
                },
                get_active = function()
                    for _idx, id in ipairs(SPACING_IDS) do
                        if RT:isTweakEnabled(id) then return id end
                    end
                    return nil
                end,
                on_pick = function(chosen_id)
                    for _idx, id in ipairs(SPACING_IDS) do
                        if RT:isTweakEnabled(id) then
                            RT:onToggleStyleTweak(id, nil, true)
                        end
                    end
                    if chosen_id then
                        RT:onToggleStyleTweak(chosen_id, nil, true)
                    end
                end,
            }

            -- 原生「表格」分组下的 7 条，id / 标题 / css 全部照抄
            -- frontend/ui/data/css_tweaks.lua 的 "Tables" 子菜单：
            --   table_no_presentational_hints / table_full_width / table_td_width_auto /
            --   table_margin_left_right_auto / td_vertical_align_none /
            --   table_row_odd_even / table_force_border
            -- 行为也照原生：受「启用样式微调」总开关限制（关着时这一段不生成，
            -- 和上面 CJK、首行缩进、段间距一样）。
            local TABLE_TWEAKS = {
                { id = "table_no_presentational_hints",
                  label = _("Ignore tables related HTML presentational hints") },
                { id = "table_full_width",
                  label = _("Full-width tables") },
                { id = "table_td_width_auto",
                  label = _("Ignore publisher table and cell widths") },
                { id = "table_margin_left_right_auto",
                  label = _("Center small tables") },
                { id = "td_vertical_align_none",
                  label = _("Ignore publisher vertical alignment in tables") },
                { id = "table_row_odd_even",
                  label = _("Alternate background color of table rows") },
                { id = "table_force_border",
                  label = _("Show borders on all tables") },
            }
            for _idx, tw in ipairs(TABLE_TWEAKS) do
                local tid = tw.id
                out[#out + 1] = {
                    type = "toggle",
                    subtweak = "table",
                    key = tid,
                    label = tw.label,
                    get_on = function() return RT:isTweakEnabled(tid) end,
                    on_toggle = function() RT:onToggleStyleTweak(tid, nil, true) end,
                }
            end

        end
    end

    -- 内嵌样式 / 视图模式：跟 KOReader 原生的排版设置走，存在 configurable 里（按书）。
    -- 它们和「启用样式微调」总开关无关，所以放在那个 if 外面，但仍归到「原生」子页签。
    if is_reflow then
        out[#out + 1] = {
            type = "toggle",
            subtweak = "native",
            key = "embedded_css",
            label = _("Embedded style"),
            get_on = function() return configurable.embedded_css == 1 end,
            on_toggle = function()
                reader.typeset:onToggleEmbeddedStyleSheet(configurable.embedded_css ~= 1)
            end,
        }
    end
    -- 视图模式（crengine）：configurable.view_mode + SetViewMode("page"/"scroll")
    if is_reflow then
        out[#out + 1] = {
            type = "choice",
            subtweak = "native",
            key = "view_mode",
            label = _("View Mode"),
            -- 用 C_("View mode", ...) 带上下文，和 KOReader 原生 creoptions 一致。
            -- 用裸 _("Page") 会撞上别处 "Page %d of %d" 之类的词条，显示成「第」。
            default_label = C_("View mode", "page"),
            choices = {
                { id = "page",   label = C_("View mode", "page") },
                { id = "scroll", label = C_("View mode", "continuous") },
            },
            -- configurable.view_mode：0 = page，非 0 = scroll（见 readercoptlistener.lua:20）
            get_active = function() return configurable.view_mode == 1 and "scroll" or "page" end,
            get_current_label = function()
                return configurable.view_mode == 1 and C_("View mode", "continuous")
                    or C_("View mode", "page")
            end,
            on_pick = function(id)
                local scroll = (id == "scroll")
                -- onSetViewMode 只写 readerview.view_mode 和 document，
                -- 不写 configurable.view_mode —— 那是持久化用的，
                -- 不自己写的话按钮状态不动、重开书也会回到旧值。
                configurable.view_mode = scroll and 1 or 0
                reader:handleEvent(Event:new("SetViewMode", scroll and "scroll" or "page"))
            end,
        }
    end

    -- 图片微调 / 表格微调：在「样式微调」页里作为二级页签出现。
    -- 它们是 QuickUI 自己的功能，跟 KOReader 的「样式微调」总开关无关，
    -- 所以放在上面那个 if 外面；subtweak 字段决定归到哪个二级页签。
    -- 只对 crengine 文档有意义（PDF / DjVu 不走 CSS 渲染）。
    if is_reflow then
        out[#out + 1] = {
            type = "hint",
            subtweak = "image",
            label = _("Tap: this book only.  Hold: save as the default for all books."),
        }

        -- 倍数上限：只影响下面四组里的「放大」方向。
        -- 取值受 CREngine 的 MAX_IMAGE_SCALE_MUL 约束（crsetup.h.cmake 写死 2，
        -- 源码注释也写明 1/2/3），超出范围的会按越界处理，所以这里只给 1/2/3。
        out[#out + 1] = {
            type = "choice",
            subtweak = "image",
            key = IMAGE_ZOOM_SCALE_KEY,
            label = _("Max image zoom"),
            choices = {
                { id = "1", label = _("1× (no upscaling)") },
                { id = "2", label = "2×" },
                { id = "3", label = "3×" },
            },
            get_active = function() return tostring(imageZoomScale(reader)) end,
            get_current_label = function()
                return tostring(imageZoomScale(reader)) .. "×"
            end,
            on_pick = function(id)
                -- 单击：只改当前这本书（写进 sdr），全局默认值不动。
                imageZoomSetDoc(reader, IMAGE_ZOOM_SCALE_KEY .. "_doc", tonumber(id))
                applyImageZoom(reader)
            end,
            hold_callback = function()
                -- 长按：把当前这本书的倍数存为所有书的默认。
                Utils.set(IMAGE_ZOOM_SCALE_KEY, imageZoomScale(reader))
                imageZoomSetDoc(reader, IMAGE_ZOOM_SCALE_KEY .. "_doc", nil)
                applyImageZoom(reader)
                UIManager:show(Notification:new{
                    text = _("Saved as default for all books"),
                })
            end,
        }

        -- 图片缩放：CREngine 自带的 image.scaling，KOReader 默认四组全关（改用 render.dpi）。
        -- 四组各管一边，用户自己挑：小图放大 / 大图缩小 × 块图 / 行内图。
        -- 倍数只是上限，具体放多大由 CREngine 按「宽高比 + 可用空间」算。
        for _idx, g in ipairs(IMAGE_ZOOM_GROUPS) do
            out[#out + 1] = {
                type = "toggle",
                subtweak = "image",
                key = g.key,
                label = g.label,
                get_on = function() return imageZoomOn(reader, g) end,
                on_toggle = function()
                    -- 单击：只改当前这本书（写进 sdr），全局默认值不动。
                    imageZoomSetDoc(reader, g.doc_key, not imageZoomOn(reader, g))
                    applyImageZoom(reader)
                end,
                hold_callback = function()
                    -- 长按：设为所有书的默认（写全局 + 清掉本书覆盖），和原生那条 tweak 一个意思。
                    local on = not imageZoomOn(reader, g)
                    Utils.set(g.key, on)
                    imageZoomSetDoc(reader, g.doc_key, nil)
                    applyImageZoom(reader)
                    UIManager:show(Notification:new{
                        text = on and _("Saved as default for all books")
                            or _("Default removed"),
                    })
                end,
            }
        end

        -- 原生「图片」分组下的 2 条，排在四个缩放开关之后。
        -- id / 标题照抄 css_tweaks.lua 的 "Images" 子菜单；和原生一样受
        -- 「启用样式微调」总开关限制 —— 关着时整段不生成。
        local RT_img = reader.styletweak
        if RT_img and RT_img.enabled ~= false then
            local IMAGE_TWEAKS = {
                { id = "image_full_width",
                  label = _("Full-width images") },
                { id = "image_valign_middle",
                  label = _("Vertically center-align images relative to text") },
            }
            for _idx, tw in ipairs(IMAGE_TWEAKS) do
                local tid = tw.id
                out[#out + 1] = {
                    type = "toggle",
                    subtweak = "image",
                    key = tid,
                    label = tw.label,
                    get_on = function() return RT_img:isTweakEnabled(tid) end,
                    on_toggle = function() RT_img:onToggleStyleTweak(tid, nil, true) end,
                }
            end
        end

    end


    -- ── PDF / DjVu 排版（「排版」页签） ──────────────────────────
    -- 全部照 KOReader 原生 ui/data/koptoptions.lua 的字段、事件和显示条件来。
    -- should_show 照搬原生的 show_func；原生用 enabled_func（变灰）的地方，
    -- 这里统一改成不显示 —— 和面板里其它不可用项的取舍保持一致。
    -- has_kopt 保证是 PDF/DjVu，但 configurable 仍然可能因为引擎异常而缺失。
    -- 缺了就没有任何字段可读写，整块跳过比一路 nil 崩到底好。
    if has_kopt and configurable then
        local CFG = configurable

        --- 加一条 PDF 排版行（只在本页签显示）。
        local function pdf_row(row)
            row.group = "pdf_layout"
            out[#out + 1] = row
        end

        local function is_on(v) return v == 1 end

        -- 设备能力的安全查询：不同设备/版本上这些方法不一定都有，缺了就当 false，
        -- 而不是抛「attempt to call a nil value」。
        local function dev_can(name)
            local fn = Device and Device[name]
            if type(fn) ~= "function" then return false end
            local ok, v = pcall(fn, Device)
            return ok and v == true
        end
        local function fb_bpp()
            return Device and Device.screen and Device.screen.fb_bpp or nil
        end


        -- 原「滑块」页签里的 5 个 PDF 滑块，挪到「缩放」子页签。
        -- 对比度排第一，其余四个按原生条件（zoom_mode_genus）决定是否出现。
        pdf_row{
            key = "pdf_contrast",
            subtab = "zoom",
            label = _("Contrast"),
            enabled_key = "qa_panel_reader_gamma",
            min = 0.8, max = 50, step = 0.1, precision = "%.1f",
            default = function()
                return readDefault("kopt_contrast", "DKOPTREADER_CONFIG_CONTRAST", 1.0)
            end,
            global_key = "kopt_contrast",
            get = function() return configurable.contrast end,
            set = function(v)
                v = math.max(0.8, math.min(50, v))
                configurable.contrast = v
                reader:handleEvent(Event:new("GammaUpdate", v, true))
                UIManager:setDirty(reader, "full")
                return v
            end,
        }
        pdf_row{
            key = "pdf_zoom_overlap_h",
            subtab = "zoom",
            enabled_key = "qa_panel_reader_zoom",
            label = _("Horizontal overlap"),
            min = 0, max = 84, step = 1,
            default = function()
                return readDefault("kopt_zoom_overlap_h", nil, 36)
            end,
            global_key = "kopt_zoom_overlap_h",
            get = function() return configurable.zoom_overlap_h end,
            set = function(v)
                v = math.max(0, math.min(84, math.floor(v + 0.5)))
                reader:handleEvent(Event:new("SetZoomPan", { zoom_overlap_h = v }))
                return configurable.zoom_overlap_h
            end,
            should_show = function()
                local g = configurable.zoom_mode_genus
                return g ~= nil and g < 3
            end,
        }
        pdf_row{
            key = "pdf_zoom_overlap_v",
            subtab = "zoom",
            label = _("Vertical overlap"),
            enabled_key = "qa_panel_reader_zoom",
            min = 0, max = 84, step = 1,
            default = function()
                return readDefault("kopt_zoom_overlap_v", nil, 36)
            end,
            global_key = "kopt_zoom_overlap_v",
            get = function() return configurable.zoom_overlap_v end,
            set = function(v)
                v = math.max(0, math.min(84, math.floor(v + 0.5)))
                reader:handleEvent(Event:new("SetZoomPan", { zoom_overlap_v = v }))
                return configurable.zoom_overlap_v
            end,
            should_show = function()
                local g = configurable.zoom_mode_genus
                return g ~= nil and g < 3
            end,
        }
        pdf_row{
            key = "pdf_zoom_range_number",
            subtab = "zoom",
            enabled_key = "qa_panel_reader_zoom",
            label = _("Rows") .. "/" .. _("Columns"),
            min = 0.1, max = 8, step = 0.1, precision = "%.1f",
            default = function()
                return readDefault("kopt_zoom_range_number", nil, 2)
            end,
            global_key = "kopt_zoom_range_number",
            get = function() return configurable.zoom_range_number end,
            set = function(v)
                v = math.max(0.1, math.min(8, v))
                configurable.zoom_range_number = v
                reader:handleEvent(Event:new("DefineZoom"))
                return configurable.zoom_range_number
            end,
            should_show = function()
                local g = configurable.zoom_mode_genus
                return g ~= nil and (g == 1 or g == 2)
            end,
        }
        pdf_row{
            key = "pdf_zoom_factor",
            subtab = "zoom",
            label = _("Zoom factor"),
            enabled_key = "qa_panel_reader_zoom",
            min = 0.1, max = 20, step = 0.1, precision = "%.1f",
            default = function()
                return readDefault("kopt_zoom_factor", nil, 1.5)
            end,
            global_key = "kopt_zoom_factor",
            get = function() return configurable.zoom_factor end,
            set = function(v)
                v = math.max(0.1, math.min(20, v))
                reader:handleEvent(Event:new("SetZoomPan", { kopt_zoom_factor = v }))
                return configurable.zoom_factor
            end,
            should_show = function()
                local g = configurable.zoom_mode_genus
                return g ~= nil and g == 0
            end,
        }

        -- 屏幕方向：全局设备状态（Screen:getRotationMode），不属于某本书。
        -- 和原生 koptoptions 的 rotation_mode 一致：values/values 顺序取自
        -- optionsutil.rotation_modes，event = SetRotationMode 直接传 mode 值。
        -- 这里用 current_func 语义：始终读 Screen，不读 configurable。
        -- Screen.DEVICE_ROTATED_* 是平台常量，老版本/别的平台不一定都有；
        -- getRotationMode 同理。缺任何一样就整行不显示。
        local ROTATIONS
        if Screen.DEVICE_ROTATED_COUNTER_CLOCKWISE
                and Screen.DEVICE_ROTATED_UPRIGHT
                and Screen.DEVICE_ROTATED_CLOCKWISE
                and Screen.DEVICE_ROTATED_UPSIDE_DOWN
                and type(Screen.getRotationMode) == "function" then
            ROTATIONS = {
                { Screen.DEVICE_ROTATED_COUNTER_CLOCKWISE, C_("Rotation", "⤹ 90°") },
                { Screen.DEVICE_ROTATED_UPRIGHT,           C_("Rotation", "↑ 0°") },
                { Screen.DEVICE_ROTATED_CLOCKWISE,         C_("Rotation", "⤸ 90°") },
                { Screen.DEVICE_ROTATED_UPSIDE_DOWN,       C_("Rotation", "↓ 180°") },
            }
        end
        if ROTATIONS then
            local rot_choices, rot_labels = {}, {}
            for _idx, d in ipairs(ROTATIONS) do
                local sid = tostring(d[1])
                rot_choices[#rot_choices + 1] = { id = sid, label = d[2] }
                rot_labels[sid] = d[2]
            end
            local function cur_rotation()
                local ok, m = pcall(Screen.getRotationMode, Screen)
                return ok and m or nil
            end
            pdf_row{
                type = "choice",
                key = "kopt_rotation_mode",
                subtab = "view",
                label = _("Rotation"),
                default_label = C_("Rotation", "↑ 0°"),
                choices = rot_choices,
                get_active = function()
                    local m = cur_rotation()
                    return m ~= nil and tostring(m) or nil
                end,
                get_current_label = function()
                    return rot_labels[tostring(cur_rotation())] or C_("Rotation", "↑ 0°")
                end,
                on_pick = function(id)
                    reader:handleEvent(Event:new("SetRotationMode", tonumber(id)))
                end,
            }
        end

        -- 视图模式：page_scroll 0/1，事件 SetScrollMode
        pdf_row{
            type = "choice",
            key = "kopt_page_scroll",
            subtab = "view",
            label = _("View Mode"),
            default_label = C_("View mode", "page"),
            choices = {
                -- 用 C_ 带上下文，和 KOReader 原生 koptoptions 的 C_("View mode", ...) 对齐，
                -- 否则命不中它自己 po 里的翻译
                { id = "page",   label = C_("View mode", "page") },
                { id = "scroll", label = C_("View mode", "continuous") },
            },
            get_active = function() return is_on(CFG.page_scroll) and "scroll" or "page" end,
            get_current_label = function()
                return is_on(CFG.page_scroll) and C_("View mode", "continuous")
                    or C_("View mode", "page")
            end,
            on_pick = function(id)
                local scroll = (id == "scroll")
                -- onSetScrollMode 收的是布尔值（原生 koptoptions 的 args = {false, true}），
                -- 传 1/0 的话 `if not page_scroll` 永远不成立，关不掉连续模式。
                CFG.page_scroll = scroll and 1 or 0
                if reader.view then reader.view.page_scroll = scroll end
                reader:handleEvent(Event:new("SetScrollMode", scroll))
            end,
        }

        -- 页面间隙：只在连续模式下有意义
        pdf_row{
            type = "choice",
            key = "kopt_page_gap_height",
            subtab = "view",
            label = _("Page Gap"),
            default_label = "0",
            choices = {
                { id = "0",  label = "0" },
                { id = "2",  label = "2" },
                { id = "4",  label = "4" },
                { id = "8",  label = "8" },
                { id = "16", label = "16" },
                { id = "32", label = "32" },
                { id = "64", label = "64" },
            },
            should_show = function() return is_on(CFG.page_scroll) end,
            get_active = function() return tostring(CFG.page_gap_height) end,
            get_current_label = function() return tostring(CFG.page_gap_height) end,
            on_pick = function(id)
                local v = tonumber(id)
                -- onPageGapUpdate 只改 self.page_gap.height，不写 configurable
                CFG.page_gap_height = v
                reader:handleEvent(Event:new("PageGapUpdate", v))
            end,
        }

        -- 重排开关：本身无条件显示
        pdf_row{
            type = "toggle",
            key = "kopt_text_wrap",
            subtab = "reflow",
            label = _("Reflow"),
            get_on = function() return is_on(CFG.text_wrap) end,
            on_toggle = function()
                -- koptinterface 渲染时直接看 configurable.text_wrap，
                -- 所以自己写这个字段，再触发重绘。
                -- （ToggleReflow 走的是 ReaderPaging 的 self.view，未必指向当前文档，
                --   实测点了没反应。）
                local v = is_on(CFG.text_wrap) and 0 or 1
                CFG.text_wrap = v
                reader:handleEvent(Event:new("ReflowUpdated", v))
                reader:handleEvent(Event:new("UpdatePos"))
            end,
        }

        -- 缩放目标 / 适配方式：只在非重排模式下可用。
        --
        -- 数字和名字的对应关系来自 readerzooming.lua 的 zoom_genus_to_mode：
        --   [4]=page [3]=content [2]=columns [1]=rows [0]=manual
        -- 注意不是按 koptoptions 里的书写顺序 —— 反着来的。
        -- SetZoomMode 收的是拼好的字符串（"page"/"pagewidth"/"contentheight"/"columns"…），
        -- 传表或数字会崩在 mode_to_combo 的 zoom_mode:match()。
        local GENUS_TO_MODE = { ["4"]="page", ["3"]="content", ["2"]="columns", ["1"]="rows", ["0"]="manual" }
        local MODE_TO_GENUS = {}
        for k, v in pairs(GENUS_TO_MODE) do MODE_TO_GENUS[v] = k end
        local genus_choices = {
            { id = "4", label = _("page") },
            { id = "3", label = _("content") },
            { id = "2", label = _("columns") },
            { id = "1", label = _("rows") },
            { id = "0", label = _("manual") },
        }
        pdf_row{
            type = "choice",
            key = "kopt_zoom_mode_genus",
            subtab = "zoom",
            label = _("Zoom to"),
            default_label = _("page"),
            choices = genus_choices,
            should_show = function() return not is_on(CFG.text_wrap) end,
            get_active = function()
                local m = GENUS_TO_MODE[tostring(CFG.zoom_mode_genus)]
                return m and MODE_TO_GENUS[m] or "4"
            end,
            get_current_label = function()
                -- GENUS_TO_MODE 给的是原始英文串，必须再过 _() 才有中文
                return _(GENUS_TO_MODE[tostring(CFG.zoom_mode_genus)] or "page")
            end,
            on_pick = function(id)
                -- page/content 还要带上当前的 type（width/height/""），否则会退回默认
                local mode = GENUS_TO_MODE[id]
                if not mode then return end
                if mode == "page" or mode == "content" then
                    local TYPE_TO_MODE = { ["2"] = "", ["1"] = "width", ["0"] = "height" }
                    mode = mode .. (TYPE_TO_MODE[tostring(CFG.zoom_mode_type)] or "")
                end
                -- SetZoomMode 会经 _updateConfigurable 反推 genus/type 写回 configurable，
                -- 这里先乐观写一次，界面立刻反映；事件回来后以引擎算出的为准。
                if GENUS_TO_MODE[id] == "page" or GENUS_TO_MODE[id] == "content" then
                    CFG.zoom_mode_genus = tonumber(id)
                else
                    CFG.zoom_mode_genus = tonumber(id)
                    CFG.zoom_mode_type = 2
                end
                reader:handleEvent(Event:new("SetZoomMode", mode))
            end,
        }

        -- 适配方式：只在 page / content 缩放目标下有意义（原生 show_func: genus > 2）。
        -- type 的映射来自 zoom_type_to_mode：[2]=""（整页）[1]="width" [0]="height"
        local TYPE_TO_MODE = { ["2"] = "", ["1"] = "width", ["0"] = "height" }
        local MODE_TO_TYPE = { [""] = "2", width = "1", height = "0" }
        pdf_row{
            type = "choice",
            key = "kopt_zoom_mode_type",
            subtab = "zoom",
            label = _("Fit"),
            default_label = _("page"),
            choices = {
                { id = "2", label = _("page") },
                { id = "1", label = _("width") },
                { id = "0", label = _("height") },
            },
            should_show = function()
                return not is_on(CFG.text_wrap) and (CFG.zoom_mode_genus or 4) > 2
            end,
            get_active = function()
                return tostring(CFG.zoom_mode_type or 2)
            end,
            get_current_label = function()
                local t = tostring(CFG.zoom_mode_type or 2)
                if t == "1" then return _("width") end
                if t == "0" then return _("height") end
                return _("page")
            end,
            on_pick = function(id)
                local genus = GENUS_TO_MODE[tostring(CFG.zoom_mode_genus)] or "page"
                local mode = genus .. (TYPE_TO_MODE[id] or "")
                -- SetZoomMode 会经 _updateConfigurable 反推 type 写回 configurable；
                -- 先乐观写一次，界面立刻反映。
                CFG.zoom_mode_type = tonumber(id)
                reader:handleEvent(Event:new("SetZoomMode", mode))
            end,
        }

        -- 翻页方向：原生条件 text_wrap == 0 且 zoom_mode_genus < 3（和「重叠」一样），
        -- 也就是只在 columns / rows / manual 下出现。
        local DIRECTIONS = {
            { "7", _("Left to Right, Top to Bottom") },
            { "6", _("Top to Bottom, Left to Right") },
            { "5", _("Left to Right, Bottom to Top") },
            { "4", _("Bottom to Top, Left to Right") },
            { "3", _("Bottom to Top, Right to Left") },
            { "2", _("Right to Left, Bottom to Top") },
            { "1", _("Top to Bottom, Right to Left") },
            { "0", _("Right to Left, Top to Bottom") },
        }
        local dir_choices = {}
        local dir_labels = {}
        for _idx, d in ipairs(DIRECTIONS) do
            dir_choices[#dir_choices + 1] = { id = d[1], label = d[2] }
            dir_labels[d[1]] = d[2]
        end
        pdf_row{
            type = "choice",
            key = "kopt_zoom_direction",
            subtab = "zoom",
            label = _("Direction"),
            default_label = _("Left to Right, Top to Bottom"),
            choices = dir_choices,
            should_show = function()
                local g = CFG.zoom_mode_genus
                return not is_on(CFG.text_wrap) and g ~= nil and g < 3
            end,
            get_active = function() return tostring(CFG.zoom_direction or 7) end,
            get_current_label = function()
                return dir_labels[tostring(CFG.zoom_direction or 7)] or tostring(CFG.zoom_direction or 7)
            end,
            on_pick = function(id)
                CFG.zoom_direction = tonumber(id)
                reader:handleEvent(Event:new("DefineZoom"))
            end,
        }

        -- 页面裁剪
        pdf_row{
            type = "choice",
            key = "kopt_trim_page",
            subtab = "zoom",
            label = _("Page Crop"),
            default_label = _("none"),
            choices = {
                { id = "3", label = C_("Page crop", "none") },
                { id = "1", label = C_("Page crop", "auto") },
                { id = "2", label = C_("Page crop", "semi-auto") },
                { id = "0", label = C_("Page crop", "manual") },
            },
            should_show = function() return dev_can("isTouchDevice") or dev_can("hasDPad") end,
            get_active = function() return tostring(CFG.trim_page) end,
            get_current_label = function()
                local v = tostring(CFG.trim_page)
                local map = {
                    ["3"] = C_("Page crop", "none"),
                    ["1"] = C_("Page crop", "auto"),
                    ["2"] = C_("Page crop", "semi-auto"),
                    ["0"] = C_("Page crop", "manual"),
                }
                return map[v] or v
            end,
            on_pick = function(id)
                local v = tonumber(id)
                CFG.trim_page = v
                -- PageCrop 收的是字符串（readercropping.lua 里按 "auto"/"none" 判断），
                -- 不是 configurable 里的 3/1/2/0。
                local MODE = { ["3"] = "none", ["1"] = "auto", ["2"] = "semi-auto", ["0"] = "manual" }
                reader:handleEvent(Event:new("PageCrop", MODE[id] or "none"))
            end,
        }

        -- 边距
        local MARGINS = { "0.05", "0.10", "0.25", "0.40", "0.55", "0.70", "0.85", "1.00" }
        local margin_choices = {}
        for _idx, m in ipairs(MARGINS) do
            margin_choices[#margin_choices + 1] = { id = m, label = m }
        end
        pdf_row{
            type = "choice",
            key = "kopt_page_margin",
            subtab = "zoom",
            label = _("Margin"),
            default_label = "0.10",
            choices = margin_choices,
            get_active = function() return string.format("%.2f", tonumber(CFG.page_margin) or 0.1) end,
            get_current_label = function()
                return string.format("%.2f", tonumber(CFG.page_margin) or 0.1)
            end,
            on_pick = function(id)
                local v = tonumber(id)
                -- page_margin 进 getContextHash（Configurable:hash 会把所有数字字段算进去），
                -- 所以改完缓存会自动失效、重建 k2pdfopt context。
                -- 但 onMarginUpdate 只发 ReZoom（重算缩放），不会请求重绘，得自己补。
                CFG.page_margin = v
                reader:handleEvent(Event:new("MarginUpdate", v))
                reader:handleEvent(Event:new("RedrawCurrentPage"))
            end,
        }

        -- 去水印：原生要求 white_threshold == 255
        pdf_row{
            type = "toggle",
            key = "kopt_page_opt",
            subtab = "view",
            label = _("Dewatermark"),
            should_show = function() return CFG.white_threshold == 255 end,
            get_on = function() return is_on(CFG.page_opt) end,
            on_toggle = function()
                CFG.page_opt = is_on(CFG.page_opt) and 0 or 1
                reader:handleEvent(Event:new("UpdatePos"))
            end,
        }

        -- 背景清理：原生 show_func 是 document.is_pdf == true（DjVu 没有这项），
        -- 没有专门事件，写 configurable 后重绘。
        pdf_row{
            type = "toggle",
            key = "kopt_background_cleanup",
            subtab = "view",
            label = _("Background Cleanup"),
            should_show = function()
                local doc = reader.document
                return doc and doc.is_pdf == true
            end,
            get_on = function() return is_on(CFG.background_cleanup) end,
            on_toggle = function()
                CFG.background_cleanup = is_on(CFG.background_cleanup) and 0 or 1
                reader:handleEvent(Event:new("UpdatePos"))
            end,
        }

        -- 抖动：原生里 hw_dithering 和 sw_dithering 二选一 ——
        -- 硬件能抖动就用 hw_dithering，否则才用 sw_dithering（还要求屏幕 8bpp）。
        -- readerview.lua 的 onDitheringUpdate 也是按这个顺序挑字段读的。
        pdf_row{
            type = "toggle",
            key = "kopt_hw_dithering",
            subtab = "view",
            label = _("Dithering"),
            should_show = function()
                return dev_can("hasEinkScreen") and dev_can("canHWDither")
            end,
            get_on = function() return is_on(CFG.hw_dithering) end,
            on_toggle = function()
                local v = is_on(CFG.hw_dithering) and 0 or 1
                -- onHWDitheringUpdate 只改 document.hw_dithering
                CFG.hw_dithering = v
                reader:handleEvent(Event:new("HWDitheringUpdate", v == 1))
            end,
        }
        pdf_row{
            type = "toggle",
            key = "kopt_sw_dithering",
            subtab = "view",
            label = _("Dithering"),
            should_show = function()
                return dev_can("hasEinkScreen") and not dev_can("canHWDither")
                    and fb_bpp() == 8
            end,
            get_on = function() return is_on(CFG.sw_dithering) end,
            on_toggle = function()
                local v = is_on(CFG.sw_dithering) and 0 or 1
                -- onSWDitheringUpdate 只改 document.sw_dithering
                CFG.sw_dithering = v
                reader:handleEvent(Event:new("SWDitheringUpdate", v == 1))
            end,
        }

        -- 字号：原生 FONT_SCALE_FACTORS，event = FontSizeUpdate，只在重排模式下可用。
        local FONT_SCALES = {0.2, 0.4, 0.5, 0.6, 0.7, 0.8, 0.9, 1.0, 1.1, 1.3, 1.6, 2.0}
        pdf_row{
            key = "pdf_font_size",
            subtab = "reflow",
            label = _("Font Size"),
            -- 复用面板里的「字号」开关：EPUB 和 PDF 都用 qa_panel_reader_font_size
            enabled_key = "qa_panel_reader_font_size",
            min = 0.2, max = 2.0, step = 0.1, precision = "%.1f",
            default = function() return 1.0 end,
            global_key = "kopt_font_size",
            should_show = function() return is_on(CFG.text_wrap) end,
            get = function() return CFG.font_size or 1.0 end,
            set = function(v)
                v = math.max(0.2, math.min(2.0, v))
                CFG.font_size = v
                reader:handleEvent(Event:new("FontSizeUpdate", v))
                return v
            end,
        }

        -- 行距：原生 values = {1.0, 1.2, 1.4}，只在重排模式下可用。
        local LINE_SPACINGS = {
            { "1",   C_("Line spacing", "small") },
            { "1.2", C_("Line spacing", "medium") },
            { "1.4", C_("Line spacing", "large") },
        }
        local ls_choices, ls_labels = {}, {}
        for _idx, d in ipairs(LINE_SPACINGS) do
            ls_choices[#ls_choices + 1] = { id = d[1], label = d[2] }
            ls_labels[d[1]] = d[2]
        end
        pdf_row{
            type = "choice",
            key = "kopt_line_spacing",
            subtab = "reflow",
            label = _("Line Spacing"),
            default_label = C_("Line spacing", "medium"),
            choices = ls_choices,
            should_show = function() return is_on(CFG.text_wrap) end,
            get_active = function()
                return ls_labels[string.format("%g", tonumber(CFG.line_spacing) or 1.2)] and
                    string.format("%g", tonumber(CFG.line_spacing) or 1.2) or "1.2"
            end,
            get_current_label = function()
                return ls_labels[string.format("%g", tonumber(CFG.line_spacing) or 1.2)]
                    or C_("Line spacing", "medium")
            end,
            on_pick = function(id)
                CFG.line_spacing = tonumber(id)
                -- koptinterface 渲染时读 configurable.line_spacing，重绘即可。
                reader:handleEvent(Event:new("UpdatePos"))
            end,
        }

        -- 对齐：原生 values = {-1,0,1,2,3}，只在重排模式下可用。
        local ALIGNS = {
            { "-1", C_("Alignment", "auto") },
            { "0",  C_("Alignment", "left") },
            { "1",  C_("Alignment", "center") },
            { "2",  C_("Alignment", "right") },
            { "3",  C_("Alignment", "justify") },
        }
        local al_choices, al_labels = {}, {}
        for _idx, d in ipairs(ALIGNS) do
            al_choices[#al_choices + 1] = { id = d[1], label = d[2] }
            al_labels[d[1]] = d[2]
        end
        pdf_row{
            type = "choice",
            key = "kopt_justification",
            subtab = "reflow",
            label = _("Alignment"),
            default_label = C_("Alignment", "auto"),
            choices = al_choices,
            should_show = function() return is_on(CFG.text_wrap) end,
            get_active = function() return tostring(CFG.justification or 0) end,
            get_current_label = function()
                return al_labels[tostring(CFG.justification or 0)] or C_("Alignment", "auto")
            end,
            on_pick = function(id)
                CFG.justification = tonumber(id)
                reader:handleEvent(Event:new("UpdatePos"))
            end,
        }

        -- 词间距：原生 values 来自 G_defaults 的 DKOPTREADER_CONFIG_WORD_SPACINGS，
        -- 默认是 {0.05, -0.2, 0.375}，默认值 -0.2。只在重排模式下可用。
        local WORD_SPACINGS = {
            { "0.05",  C_("Word gap", "small") },
            { "-0.2",  C_("Word gap", "auto") },
            { "0.375", C_("Word gap", "large") },
        }
        local ws_choices, ws_labels = {}, {}
        for _idx, d in ipairs(WORD_SPACINGS) do
            ws_choices[#ws_choices + 1] = { id = d[1], label = d[2] }
            ws_labels[d[1]] = d[2]
        end
        pdf_row{
            type = "choice",
            key = "kopt_word_spacing",
            subtab = "reflow",
            label = _("Word Gap"),
            default_label = C_("Word gap", "auto"),
            choices = ws_choices,
            should_show = function() return is_on(CFG.text_wrap) end,
            get_active = function()
                return string.format("%g", tonumber(CFG.word_spacing) or -0.2)
            end,
            get_current_label = function()
                return ws_labels[string.format("%g", tonumber(CFG.word_spacing) or -0.2)]
                    or C_("Word gap", "auto")
            end,
            on_pick = function(id)
                CFG.word_spacing = tonumber(id)
                reader:handleEvent(Event:new("UpdatePos"))
            end,
        }

        -- 渲染质量：原生要求 text_wrap == 1。
        -- 值不是 0/1/2 而是 0.5 / 1.0 / 1.5（见 koptoptions 的 values）。
        -- 标签要用 C_("Quality", ...) 才能命中 KOReader 自己的翻译。
        local QUALITY_LABELS = {
            ["0.5"] = C_("Quality", "low"),
            ["1"]   = C_("Quality", "default"),
            ["1.5"] = C_("Quality", "high"),
        }
        pdf_row{
            type = "choice",
            key = "kopt_quality",
            subtab = "reflow",
            label = C_("Quality", "Render Quality"),
            default_label = C_("Quality", "default"),
            choices = {
                { id = "0.5", label = C_("Quality", "low") },
                { id = "1",   label = C_("Quality", "default") },
                { id = "1.5", label = C_("Quality", "high") },
            },
            should_show = function() return is_on(CFG.text_wrap) end,
            get_active = function()
                local v = tonumber(CFG.quality) or 1
                return string.format("%g", v)
            end,
            get_current_label = function()
                local v = tonumber(CFG.quality) or 1
                return QUALITY_LABELS[string.format("%g", v)] or string.format("%g", v)
            end,
            on_pick = function(id)
                CFG.quality = tonumber(id)
                reader:handleEvent(Event:new("UpdatePos"))
            end,
        }

        -- 文档反色：原生要求夜间模式开着
        pdf_row{
            type = "toggle",
            key = "kopt_nightmode_document",
            subtab = "view",
            label = _("Invert Document"),
            should_show = function() return Device.screen.night_mode end,
            get_on = function() return is_on(CFG.nightmode_document) end,
            on_toggle = function()
                -- koptinterface 渲染时直接读 configurable.nightmode_document，
                -- KOReader 没有对应的 Update 事件，写完让当前页重绘即可。
                CFG.nightmode_document = is_on(CFG.nightmode_document) and 0 or 1
                reader:handleEvent(Event:new("UpdatePos"))
            end,
        }

        -- 文档分栏：原生要求 text_wrap == 1
        pdf_row{
            type = "choice",
            key = "kopt_max_columns",
            subtab = "reflow",
            label = _("Document Columns"),
            default_label = "1",
            choices = {
                { id = "1", label = "1" },
                { id = "2", label = "2" },
                { id = "3", label = "3" },
            },
            should_show = function() return is_on(CFG.text_wrap) end,
            get_active = function() return tostring(CFG.max_columns) end,
            get_current_label = function() return tostring(CFG.max_columns) end,
            on_pick = function(id)
                -- koptinterface 用 configurable.max_columns 调 kc:setColumns()，
                -- 没有专门的更新事件，写完重绘就行。
                CFG.max_columns = tonumber(id)
                reader:handleEvent(Event:new("UpdatePos"))
            end,
        }
    end


    return out
end

-- ============================================================
-- Slider row builder
-- ============================================================

function M.buildSliderRow(opts, row_width, label_size, show_parent, on_change, no_touch)
    local gap         = Screen:scaleBySize(4)
    local small_btn_w = Screen:scaleBySize(40)
    local label_w     = Screen:scaleBySize(70)
    local value_w     = Screen:scaleBySize(50)

    local _d = Button:new{
        text = "\u{2212}", width = small_btn_w,
        show_parent = show_parent,
        callback = function() end,
    }
    local btn_h = math.max(30, _d:getSize().h)

    local apply, refresh

    local label_widget = Button:new{
        text = opts.label,
        width = label_w,
        height = btn_h,
        padding = 0,
        bordersize = 0,
        text_font_size = label_size,
        text_font_bold = false,
        show_parent = show_parent,
        callback = function()
            -- 行可以自己接管「点标签」的动作（比如前光要记下关灯前的亮度）
            if opts.on_label_tap then
                opts.on_label_tap(apply)
                return
            end
            if apply then apply(opts.min) end
        end,
        hold_callback = function()
            if opts.on_label_hold then
                opts.on_label_hold(apply)
                return
            end
            local dv = opts.default and opts.default() or opts.min
            if type(dv) == "table" then dv = dv[1] end
            if dv ~= nil and apply then
                apply(dv)
                UIManager:show(Notification:new{
                    text = string.format(_("Reset to %s"), tostring(dv)),
                    timeout = 2,
                })
            end
        end,
    }

    local slider_w = row_width - label_w - 2 * small_btn_w - 3 * gap - value_w

    local slider = SlimSlider:new{
        width = slider_w,
        height = btn_h,
        minimum = opts.min,
        maximum = opts.max,
        value = opts.get() or opts.min,
        show_parent = show_parent,
        enabled = true,
    }

    local slider_wrapper = InputContainer:new{
        dimen = Geom:new{ w = slider_w, h = btn_h },
    }
    slider_wrapper[1] = slider

    local function _is_inside(ges)
        local rel_x = ges.pos.x - (slider_wrapper.dimen and slider_wrapper.dimen.x or 0)
        local rel_y = ges.pos.y - (slider_wrapper.dimen and slider_wrapper.dimen.y or 0)
        return rel_x >= 0 and rel_x <= slider_w and rel_y >= 0 and rel_y <= btn_h
    end

    local function _set_from_pos(ges)
        local new_val = slider:getValueFromPosition(ges.pos)
        if new_val and apply then apply(new_val) end
    end

    local zones = {}
    if not no_touch then
        zones[#zones + 1] = {
            id = "sld_tap_" .. opts.key,
            ges = "tap",
            screen_zone = { ratio_x = 0, ratio_y = 0, ratio_w = 1, ratio_h = 1 },
            handler = function(ges)
                if _is_inside(ges) then _set_from_pos(ges); return true end
                return false
            end,
        }
        zones[#zones + 1] = {
            id = "sld_pan_" .. opts.key,
            ges = "pan",
            screen_zone = { ratio_x = 0, ratio_y = 0, ratio_w = 1, ratio_h = 1 },
            handler = function(ges)
                if _is_inside(ges) then _set_from_pos(ges); return true end
                return false
            end,
        }
        zones[#zones + 1] = {
            id = "sld_pan_release_" .. opts.key,
            ges = "pan_release",
            screen_zone = { ratio_x = 0, ratio_y = 0, ratio_w = 1, ratio_h = 1 },
            handler = function(ges)
                if _is_inside(ges) then _set_from_pos(ges); return true end
                return false
            end,
        }
    end
    zones[#zones + 1] = {
        id = "sld_hold_" .. opts.key,
        ges = "hold",
        screen_zone = { ratio_x = 0, ratio_y = 0, ratio_w = 1, ratio_h = 1 },
        handler = function(ges)
            if _is_inside(ges) then
                if show_parent and type(show_parent.handleEvent) == "function" then
                    UIManager:close(show_parent)
                end
                local settings = require("qui_actions/qa_settings")
                if settings and settings.showSlidersMenu then
                    settings.showSlidersMenu(nil, nil)
                end
                return true
            end
            return false
        end,
    }
    slider_wrapper:registerTouchZones(zones)

    local _init_val = opts.get()
    if _init_val == nil then _init_val = opts.min end

    local initial_text
    if opts.precision then
        initial_text = string.format(opts.precision, _init_val)
    else
        initial_text = tostring(_init_val)
    end

    local value_btn = Button:new{
        text = initial_text,
        width = value_w,
        height = btn_h,
        padding = 0,
        bordersize = 0,
        text_font_size = label_size,
        text_font_bold = false,
        show_parent = show_parent,
        callback = function()
            local dv = opts.default and opts.default() or opts.min
            if type(dv) == "table" then dv = dv[1] end
            local spin_args = {
                title_text = opts.label,
                value = opts.get() or opts.min,
                value_min = opts.min,
                value_max = opts.max,
                value_step = opts.step or 1,
                value_hold_step = opts.hold_step or 5,
                precision = opts.precision,
                default_value = dv,
                callback = function(spin_w)
                    if apply then apply(spin_w.value) end
                end,
            }
            -- 只有能落到全局设置（copt_* / kopt_* 这类）的滑块才给「设为默认」。
            -- 前光、色温没有对应的全局默认值，给了按钮也点不动，索性不显示。
            if opts.global_key then
                spin_args.extra_text = _("Set as default")
                spin_args.extra_callback = function(spin_w)
                    if not G_reader_settings then return end
                    local v = spin_w.value
                    if opts.global_is_pair then
                        G_reader_settings:saveSetting(opts.global_key, {v, v})
                    else
                        G_reader_settings:saveSetting(opts.global_key, v)
                    end
                    UIManager:show(Notification:new{
                        text = _("Set as default"),
                        timeout = 2,
                    })
                end
            end
            UIManager:show(SpinWidget:new(spin_args))
        end,
        hold_callback = function()
            local dv = opts.default and opts.default() or opts.min
            if type(dv) == "table" then dv = dv[1] end
            if dv ~= nil and apply then
                apply(dv)
                UIManager:show(Notification:new{
                    text = string.format(_("Reset to %s"), tostring(dv)),
                    timeout = 2,
                })
            end
        end,
    }

    refresh = function(v)
        if v == nil then v = opts.min end
        slider:setValue(v)
        if opts.precision then
            value_btn:setText(string.format(opts.precision, v), value_w)
        else
            value_btn:setText(tostring(v), value_w)
        end
        UIManager:setDirty(show_parent, "ui")
    end

    apply = function(v)
        if v == nil then return end
        local real = opts.set(v)
        refresh(real or v)
        if on_change then on_change(real or v) end
    end

    local minus = Button:new{
        text = "\u{2212}", width = small_btn_w,
        show_parent = show_parent,
        callback = function() apply(slider.value - (opts.step or 1)) end,
        bordersize = 0, background = nil, framebg = nil,
        -- 不设的话 Button 用自己的默认字号（20），会比标签和数值大一圈。
        text_font_size = label_size,
    }
    local plus = Button:new{
        text = "\u{FF0B}", width = small_btn_w,
        show_parent = show_parent,
        callback = function() apply(slider.value + (opts.step or 1)) end,
        bordersize = 0, background = nil, framebg = nil,
        text_font_size = label_size,
    }

    local row = HorizontalGroup:new{
        align = "center",
        label_widget,
        HorizontalSpan:new{ width = gap },
        minus,
        HorizontalSpan:new{ width = gap },
        slider_wrapper,
        HorizontalSpan:new{ width = gap },
        plus,
        HorizontalSpan:new{ width = gap },
        value_btn,
    }

    return row, slider, apply
end

-- ============================================================
-- Choice row builder
-- ============================================================

function M.buildChoiceRow(opts, row_width, label_size, show_parent, on_change)
    local gap         = Screen:scaleBySize(4)
    local small_btn_w = Screen:scaleBySize(40)
    local label_w     = Screen:scaleBySize(180)
    local value_w     = row_width - label_w - 2 * small_btn_w - 3 * gap

    local _d = Button:new{
        text = "\u{2212}", width = small_btn_w,
        show_parent = show_parent,
        callback = function() end,
    }
    local btn_h = math.max(30, _d:getSize().h)

    local function getCurrentLabel()
        if opts.get_current_label then
            local s = opts.get_current_label()
            if s and s ~= "" then return s end
        end
        local active_id = opts.get_active and opts.get_active() or nil
        for _idx, c in ipairs(opts.choices) do
            if c.id == active_id then return c.label end
        end
        return opts.default_label or "—"
    end

    local value_btn
    value_btn = Button:new{
        text           = getCurrentLabel(),
        width          = value_w,
        height         = btn_h,
        padding        = 0,
        bordersize     = 0,
        text_font_size = label_size,
        text_font_bold = false,
        align     = "left",
        show_parent    = show_parent,
        callback = function()
            local dlg
            local btns = {}
            for _idx, c in ipairs(opts.choices) do
                local choice = c
                table.insert(btns, {{
                    text = choice.label,
                    callback = function()
                        UIManager:close(dlg)
                        if opts.on_pick then opts.on_pick(choice.id) end
                        value_btn:setText(getCurrentLabel(), value_w)
                        UIManager:setDirty(show_parent, "ui")
                        if on_change then on_change(choice.id) end
                    end,
                }})
            end
            table.insert(btns, {{
                text = _("Cancel"),
                id = "close",
                callback = function() UIManager:close(dlg) end,
            }})
            dlg = ButtonDialog:new{
                title = opts.label,
                buttons = btns,
                width = math.floor(Screen:getWidth() * 0.7),
                tap_close_callback = function() UIManager:close(dlg) end,
            }
            UIManager:show(dlg)
        end,
    }
    -- 需要「单击选值 / 长按存默认」这种两段行为的行，自己传 hold_callback。
    if opts.hold_callback then
        value_btn.hold_callback = function()
            opts.hold_callback()
            value_btn:setText(getCurrentLabel(), value_w)
            UIManager:setDirty(show_parent, "ui")
            if on_change then on_change() end
        end
    end

    local label_widget = Button:new{
        text           = opts.label,
        width          = label_w,
        height         = btn_h,
        padding        = 0,
        bordersize     = 0,
        text_font_size = label_size,
        text_font_bold = false,
        align     = "left",
        show_parent    = show_parent,
        callback       = function() end,
    }

    local row = HorizontalGroup:new{
        align = "center",
        label_widget,
        HorizontalSpan:new{ width = gap },
        value_btn,
    }

    return row, value_btn
end

-- ============================================================
-- Toggle row builder
-- ============================================================

--- 把一条 tweak 行追加进 VerticalGroup。
---
--- 支持 type：
---   "choice" / "toggle"  普通行
---   "header"             小标题，用来把 QuickUI 自己的分组和 KOReader 原生
---                        Style Tweaks 区分开（{ type = "header", label = "…" }）
---@param vg table VerticalGroup
---@param opts table
---@param inner_w number
---@param label_size number
---@param show_parent table
--- 画一个页签按钮。选中时整个按钮反色（黑底白字），否则白底黑字。
---
--- 不能只传 Button 的 background：它内部把文字颜色写死成黑色
--- （button.lua:114 `fgcolor = self.enabled and COLOR_BLACK or COLOR_DARK_GRAY`），
--- 黑底黑字会看不见。所以建好之后再改 label_widget.fgcolor。
---@param args table { text, width, height, font_size, active, show_parent, callback }
---@return table Button
local function makeTabButton(args)
    local btn = Button:new{
        text = args.text,
        width = args.width,
        height = args.height,
        padding = 0,
        bordersize = args.active and Screen:scaleBySize(1) or 0,
        background = args.active and Blitbuffer.COLOR_BLACK or nil,
        text_font_size = args.font_size,
        text_font_bold = args.active and true or false,
        align = "center",
        show_parent = args.show_parent,
        callback = args.callback,
    }
    if args.active and btn.label_widget then
        btn.label_widget.fgcolor = Blitbuffer.COLOR_WHITE
    end
    return btn
end

function M.appendTweakRow(vg, opts, inner_w, label_size, show_parent)
    if opts.type == "header" then
        vg[#vg + 1] = VerticalSpan:new{ width = Screen:scaleBySize(10) }
        vg[#vg + 1] = Button:new{
            text = opts.label,
            width = inner_w,
            height = Screen:scaleBySize(26),
            padding = 0,
            bordersize = 0,
            text_font_size = label_size,
            text_font_bold = true,
            align = "left",
            show_parent = show_parent,
            callback = function() end,
        }
        return
    end
    if opts.type == "hint" then
        -- 一行小字说明，不可点。用来交代「轻点 / 长按」这类没法从标签上看出来的约定。
        -- 用深灰（不是纯黑）和普通条目区分开，读起来像注解而不是设置项。
        local hint_btn = Button:new{
            text = opts.label,
            width = inner_w,
            height = Screen:scaleBySize(24),
            padding = 0,
            bordersize = 0,
            text_font_size = label_size,
            text_font_bold = false,
            align = "left",
            show_parent = show_parent,
            callback = function() end,
        }
        if hint_btn.label_widget then
            hint_btn.label_widget.fgcolor = Blitbuffer.COLOR_DARK_GRAY
        end
        vg[#vg + 1] = hint_btn
        return
    end
    local row
    if opts.type == "choice" then
        row = M.buildChoiceRow(opts, inner_w, label_size, show_parent, nil)
    elseif opts.type == "toggle" then
        row = M.buildToggleRow(opts, inner_w, label_size, show_parent, nil)
    elseif opts.type == nil then
        -- 没有 type 的是普通滑块（PDF 排版页里那几个就是这么进来的）
        row = M.buildSliderRow(opts, inner_w, label_size, show_parent, nil)
    end
    if row then
        vg[#vg + 1] = VerticalSpan:new{ width = Screen:scaleBySize(8) }
        vg[#vg + 1] = row
    end
end

function M.buildToggleRow(opts, row_width, label_size, show_parent, on_change)
    local small_btn_w = Screen:scaleBySize(40)

    local _d = Button:new{
        text = "\u{2212}", width = small_btn_w,
        show_parent = show_parent,
        callback = function() end,
    }
    local btn_h = math.max(30, _d:getSize().h)

    local row_w = row_width

    local function label_text()
        -- 打勾放在文字后面：前面打勾会让文字起始位置随勾的状态左右跳
        local text = opts.get_label and opts.get_label() or opts.label
        return opts.get_on() and (text .. "  ✓") or text
    end

    local btn
    btn = Button:new{
        text           = label_text(),
        width          = row_w,
        height         = btn_h,
        padding        = 0,
        bordersize     = 0,
        text_font_size = label_size,
        text_font_bold = false,
        align     = "left",
        show_parent    = show_parent,
        callback = function()
            if opts.on_toggle then opts.on_toggle() end
            btn:setText(label_text(), row_w)
            UIManager:setDirty(show_parent, "ui")
            if on_change then on_change() end
        end,
    }
    -- 需要「单击切换 / 长按存默认」这种两段行为的行，自己传 hold_callback。
    if opts.hold_callback then
        btn.hold_callback = function()
            opts.hold_callback()
            btn:setText(label_text(), row_w)
            UIManager:setDirty(show_parent, "ui")
            if on_change then on_change() end
        end
    end

    return btn, btn
end

-- ============================================================
-- Standalone popup with ALL sliders
-- ============================================================

local _dialog = nil

function M.show()
    local RUI = require("apps/reader/readerui")
    local reader = RUI and RUI.instance
    if not reader or not reader.document then
        UIManager:show(InfoMessage:new{
            text = _("Please open a book first"),
            timeout = 2,
        })
        return
    end

    -- 对齐 styletweaks 里的那几个 css。放在这里而不是 init：这个模块的 M.init
    -- 并没有被谁来调用（面板是直接 require().show() 打开的），挂在那儿不会执行。
    pcall(M.syncUserTweaks)

    local sliders = M.getSliders(reader)
    if #sliders == 0 then
        UIManager:show(InfoMessage:new{
            text = _("No reader sliders available for this document"),
            timeout = 3,
        })
        return
    end

    if _dialog then
        UIManager:close(_dialog)
        _dialog = nil
    end

    -- 字号：scaleBySize 会让大屏上的字跟着 DPI 放大，面板一长就密密麻麻。
    -- 这里封个顶，超过就用上限（小屏仍按原比例缩，不受影响）。
    local scale_pct = Utils.getNumber("qa_panel_label_scale_pct", 90)
    local base_fs = math.max(6, math.floor(12 * (scale_pct / 100)))
    local label_size = math.min(Screen:scaleBySize(base_fs), READER_PANEL_MAX_FONT_SIZE)
    local panel_w    = math.floor(Screen:getWidth() * 0.85)
    local padding    = Screen:scaleBySize(14)
    local inner_w    = panel_w - padding * 2

    local vg = VerticalGroup:new{ align = "left" }

    local temp_parent = {}

    -- ── 页签 ──────────────────────────────────────────────────
    -- 内容太长放不下一屏，按区块拆成三页；底部「配置 / 默认设置」固定留在每页底部。
    -- 打开时停在「滑块」，之后记住上次停在哪一页（只在本次进程内记，不落盘）。
    M._tab = M._tab or "sliders"
    -- 「样式微调」页里的二级页签：原生 / 图片 / 表格。
    M._subtweak = M._subtweak or "native"

    -- 一级页签。crengine 文档显示前三项，PDF / DjVu 显示后四项 ——
    -- 两者互斥，所以任何一本书上最多只有 4 个页签，一行放得下。
    local TABS = {
        { id = "sliders", label = _("Sliders") },
        { id = "tweaks",  label = _("Style Tweaks") },
        { id = "bg",      label = _("Reading Background") },
        -- PDF / DjVu（kopt）的排版设置
        { id = "zoom",    label = _("Zoom") },
        -- 重排放在视图前面：重排是「怎么排版」，视图是「怎么显示」，先排版后显示
        { id = "reflow",  label = _("Reflow") },
        { id = "view",    label = _("View") },
    }
    local PDF_TABS = { zoom = true, view = true, reflow = true }

    -- 「样式微调」页里的二级页签。提到这一层是为了左右滑动切页签时能一起循环。
    local SUBTABS = {
        { id = "native", label = _("Style Tweaks") },
        { id = "image",  label = _("Image tweaks") },
        { id = "table",  label = _("Table tweaks") },
    }

    -- 某页对当前文档没意义时就不给这个页签。
    -- 「样式微调」和「阅读背景」都只对 crengine 文档有效：前者是往 CSS 里塞规则，
    -- 后者是把图片设成页面背景，PDF / DjVu 根本不经过这条链路。
    -- 注意别拿 reader.styletweak 判断 —— 它在 readerui 里是无条件注册的，
    -- PDF 文档一样有这个对象，拿它当条件会让 PDF 也冒出这个页签。
    local function tab_available(id)
        if PDF_TABS[id] then
            return Utils.hasKoptConfig(reader.document)
        end
        -- 剩下的都是 crengine 的页
        return Utils.isReflowable(reader.document)
    end

    -- 选中的页被关掉时（换了文档）退回一个能用的页。
    if not tab_available(M._tab) then
        M._tab = Utils.hasKoptConfig(reader.document) and "zoom" or "sliders"
    end

    do
        local shown = {}
        for _idx, tab in ipairs(TABS) do
            if tab_available(tab.id) then shown[#shown + 1] = tab end
        end
        local GAP = Screen:scaleBySize(6)
        local tab_w = math.floor((inner_w - GAP * (#shown - 1)) / math.max(1, #shown))
        local row = HorizontalGroup:new{ align = "center" }
        for i, tab in ipairs(shown) do
            local active = tab.id == M._tab
            if i > 1 then row[#row + 1] = HorizontalSpan:new{ width = GAP } end
            row[#row + 1] = makeTabButton{
                text = tab.label,
                width = tab_w,
                height = Screen:scaleBySize(32),
                font_size = label_size,
                active = active,
                show_parent = temp_parent,
                callback = function()
                    if tab.id == M._tab then return end
                    M._tab = tab.id
                    UIManager:close(_dialog)
                    _dialog = nil
                    M.show()
                end,
            }
        end
        vg[#vg + 1] = row
        vg[#vg + 1] = VerticalSpan:new{ width = Screen:scaleBySize(10) }
        -- 一级 / 二级页签之间的分隔线
        vg[#vg + 1] = LineWidget:new{
            dimen = Geom:new{ w = inner_w, h = Screen:scaleBySize(1) },
            background = Blitbuffer.COLOR_DARK_GRAY,
        }
        vg[#vg + 1] = VerticalSpan:new{ width = Screen:scaleBySize(10) }
    end

    local regular, tweak_rows, bg_rows, pdf_rows = {}, {}, {}, {}
    for _idx, opts in ipairs(sliders) do
        if opts.group == "reading_bg" then
            bg_rows[#bg_rows + 1] = opts
        elseif opts.group == "pdf_layout" then
            pdf_rows[#pdf_rows + 1] = opts
        elseif opts.type then
            tweak_rows[#tweak_rows + 1] = opts
        else
            regular[#regular + 1] = opts
        end
    end

    -- 1. Regular sliders（「滑块」页签）
    if M._tab == "sliders" then
        for _idx, opts in ipairs(regular) do
            -- should_show 为 false 的行直接不显示（和 KOReader 原生菜单的条件对齐）
            if not opts.should_show or opts.should_show() then
                local row = M.buildSliderRow(opts, inner_w, label_size, temp_parent, nil)
                vg[#vg + 1] = row
                vg[#vg + 1] = VerticalSpan:new{ width = Screen:scaleBySize(8) }
            end
        end
    end

    -- 2. Style-Tweaks（「样式微调」页签，里面再分原生 / 图片 / 表格三个二级页签）
    if M._tab == "tweaks" and Utils.isReflowable(reader.document) then
        do
            -- 二级页签
            local GAP2 = Screen:scaleBySize(6)
            local sub_w = math.floor((inner_w - GAP2 * (#SUBTABS - 1)) / #SUBTABS)
            local sub_row = HorizontalGroup:new{ align = "center" }
            for i, sub in ipairs(SUBTABS) do
                local active = sub.id == M._subtweak
                if i > 1 then sub_row[#sub_row + 1] = HorizontalSpan:new{ width = GAP2 } end
                sub_row[#sub_row + 1] = makeTabButton{
                    text = sub.label,
                    width = sub_w,
                    height = Screen:scaleBySize(28),
                    font_size = label_size,
                    active = active,
                    show_parent = temp_parent,
                    callback = function()
                        if sub.id == M._subtweak then return end
                        M._subtweak = sub.id
                        UIManager:close(_dialog)
                        _dialog = nil
                        M.show()
                    end,
                }
            end
            vg[#vg + 1] = sub_row
            vg[#vg + 1] = VerticalSpan:new{ width = Screen:scaleBySize(10) }

            -- 「原生」页保留 KOReader 自己的总开关；图片 / 表格是我们自己的，不需要它。
            local RT = reader.styletweak
            if M._subtweak == "native" and RT then
                local function master_label()
                    local text = _("Enable style tweaks")
                    return (RT.enabled ~= false) and (text .. "  ✓") or text
                end
                local master_btn
                master_btn = Button:new{
                    text           = master_label(),
                    width          = inner_w,
                    height         = Screen:scaleBySize(30),
                    padding        = 0,
                    bordersize     = 0,
                    text_font_size = label_size,
                    text_font_bold = true,
                    align          = "left",
                    show_parent    = temp_parent,
                    callback = function()
                        RT.enabled = not (RT.enabled ~= false)
                        RT:updateCssText(true)
                        UIManager:close(_dialog)
                        _dialog = nil
                        M.show()
                    end,
                }
                vg[#vg + 1] = master_btn
            end

            for _idx, opts in ipairs(tweak_rows) do
                if (opts.subtweak or "native") == M._subtweak
                        and (not opts.should_show or opts.should_show()) then
                    M.appendTweakRow(vg, opts, inner_w, label_size, temp_parent)
                end
            end
        end
    end

    -- 3. Reading Background（「阅读背景」页签）
    if M._tab == "bg" and Utils.isReflowable(reader.document) then
        do
            local enabled = rbg_cget(RBG_KEYS.enabled, false) == true
            local function master_label()
                local text = _("Enable reading background")
                    return enabled and (text .. "  ✓") or text
            end
            local master_btn
            master_btn = Button:new{
                text           = master_label(),
                width          = inner_w,
                height         = Screen:scaleBySize(30),
                padding        = 0,
                bordersize     = 0,
                text_font_size = label_size,
                text_font_bold = true,
                align          = "left",
                show_parent    = temp_parent,
                callback = function()
                    rbg_set_enabled(not enabled)
                    UIManager:close(_dialog)
                    _dialog = nil
                    M.show()
                end,
            }
            vg[#vg + 1] = master_btn

            if enabled then
                for _idx, opts in ipairs(bg_rows) do
                    local row
                    if opts.type == "choice" then
                        row = M.buildChoiceRow(opts, inner_w, label_size, temp_parent, nil)
                    else
                        row = M.buildSliderRow(opts, inner_w, label_size, temp_parent, nil)
                    end
                    if row then
                        vg[#vg + 1] = VerticalSpan:new{ width = Screen:scaleBySize(8) }
                        vg[#vg + 1] = row
                    end
                end
            end
        end
    end

    -- 3b. PDF / DjVu 排版（缩放 / 视图 / 重排 / 其他，各是一级页签）
    if PDF_TABS[M._tab] and Utils.hasKoptConfig(reader.document) then
        --- 改完值后重开面板。PDF 这些项的 should_show 互相依赖
        --- （比如打开「分栏」会影响别的项、改「缩放目标」会影响那四个滑块），
        --- 不重开的话得先翻到别的页签再回来才看得到变化。
        local function reopen()
            UIManager:close(_dialog)
            _dialog = nil
            M.show()
        end
        local function wrap_then(row, field)
            local orig = row[field]
            row[field] = function(...)
                if orig then orig(...) end
                reopen()
            end
        end

        for _idx, opts in ipairs(pdf_rows) do
            if (opts.subtab or "zoom") == M._tab
                    and (not opts.should_show or opts.should_show()) then
                if opts.type == "choice" then
                    wrap_then(opts, "on_pick")
                elseif opts.type == "toggle" then
                    wrap_then(opts, "on_toggle")
                end
                M.appendTweakRow(vg, opts, inner_w, label_size, temp_parent)
            end
        end
    end

    -- 5. Profiles section
    do
        local profiles = reader.profiles
        if profiles and profiles.data then
            vg[#vg + 1] = VerticalSpan:new{ width = Screen:scaleBySize(16) }

            local profile_names = {}
            for name in ffiUtil.orderedPairs(profiles.data) do
                profile_names[#profile_names + 1] = name
            end

            local COLS = 5
            local GAP = Screen:scaleBySize(6)
            local cell_w = math.floor((inner_w - (COLS - 1) * GAP) / COLS)
            local cell_h = Screen:scaleBySize(36)

            local entries = {}
            entries[#entries + 1] = { kind = "new" }
            for _idx, name in ipairs(profile_names) do
                entries[#entries + 1] = { kind = "profile", name = name }
            end

            local row_hg = nil
            for i, entry in ipairs(entries) do
                if (i - 1) % COLS == 0 then
                    if row_hg then
                        vg[#vg + 1] = row_hg
                        vg[#vg + 1] = VerticalSpan:new{ width = GAP }
                    end
                    row_hg = HorizontalGroup:new{ align = "center" }
                else
                    row_hg[#row_hg + 1] = HorizontalSpan:new{ width = GAP }
                end

                local btn
                if entry.kind == "new" then
                    btn = Button:new{
                        text = "＋ " .. _("Profile"),
                        width = cell_w,
                        height = cell_h,
                        bordersize = 0,
                        text_font_size = label_size,
                        text_font_bold = false,
                        show_parent = temp_parent,
                        callback = function()
                            profiles:editProfileName(function(name)
                                profiles.data[name] = profiles:getProfileFromCurrentBookSettings(name)
                                profiles.updated = true
                                UIManager:close(_dialog)
                                _dialog = nil
                                M.show()
                            end)
                        end,
                    }
                else
                    local _name = entry.name
                    btn = Button:new{
                        text = _name,
                        width = cell_w,
                        height = cell_h,
                        bordersize = 0,
                        text_font_size = label_size,
                        text_font_bold = false,
                        show_parent = temp_parent,
                        callback = function()
                            UIManager:close(_dialog)
                            _dialog = nil
                            profiles:onProfileExecute(_name, { qm_show = false })
                        end,
                        hold_callback = function()
                            UIManager:show(ConfirmBox:new{
                                text = string.format(_("Delete profile \"%s\"?"), _name),
                                ok_text = _("Delete"),
                                cancel_text = _("Cancel"),
                                ok_callback = function()
                                    local profile = profiles.data[_name]
                                    if profile then
                                        profiles:updateAutoExec(_name)
                                        if profile.settings and profile.settings.registered then
                                            Dispatcher:removeAction(profiles.prefix .. _name)
                                            UIManager:broadcastEvent(Event:new("DispatcherActionNameChanged",
                                                { old_name = profiles.prefix .. _name, new_name = nil }))
                                        end
                                        profiles.data[_name] = nil
                                        profiles.updated = true
                                        UIManager:close(_dialog)
                                        _dialog = nil
                                        M.show()
                                    end
                                end,
                            })
                        end,
                    }
                end

                row_hg[#row_hg + 1] = btn
            end

            if row_hg then
                vg[#vg + 1] = row_hg
            end
        end
    end

    -- 6. Document settings: Reset + Save as default
    do
        local reader2 = RUI and RUI.instance
        if reader2 and reader2.menu then
            vg[#vg + 1] = VerticalSpan:new{ width = Screen:scaleBySize(16) }

            local GAP = Screen:scaleBySize(6)
            local btn_w = math.floor((inner_w - GAP) / 2)
            local btn_h = Screen:scaleBySize(36)

            local reset_btn = Button:new{
                text = _("Reset document settings to default"),
                width = btn_w,
                height = btn_h,
                bordersize = 0,
                text_font_size = label_size,
                show_parent = temp_parent,
                callback = function()
                    UIManager:show(ConfirmBox:new{
                        text = _("Reset current document settings to their default values?\n\nReading position, highlights and bookmarks will be kept.\nThe document will be reloaded."),
                        ok_text = _("Reset"),
                        cancel_text = _("Cancel"),
                        ok_callback = function()
                            local current_file = reader2.document and reader2.document.file
                            UIManager:close(_dialog)
                            _dialog = nil
                            if not current_file then return end
                            reader2:onClose()
                            require("apps/filemanager/filemanagerutil").resetDocumentSettings(current_file)
                            require("apps/reader/readerui"):showReader(current_file)
                        end,
                    })
                end,
            }

            local save_btn = Button:new{
                text = _("Save document settings as default"),
                width = btn_w,
                height = btn_h,
                bordersize = 0,
                text_font_size = label_size,
                show_parent = temp_parent,
                callback = function()
                    UIManager:show(ConfirmBox:new{
                        text = _("Save current document settings as default values?"),
                        ok_text = _("Save"),
                        cancel_text = _("Cancel"),
                        ok_callback = function()
                            if reader2 and reader2.menu then
                                reader2.menu:saveDocumentSettingsAsDefault()
                                UIManager:show(Notification:new{
                                    text = _("Default settings updated"),
                                    timeout = 2,
                                })
                            end
                        end,
                    })
                end,
            }

            vg[#vg + 1] = HorizontalGroup:new{
                align = "center",
                reset_btn,
                HorizontalSpan:new{ width = GAP },
                save_btn,
            }
        end
    end

    local frame = FrameContainer:new{
        width = panel_w,
        padding = padding,
        margin = 0,
        bordersize = Screen:scaleBySize(1),
        color = Blitbuffer.COLOR_BLACK,
        background = Blitbuffer.COLOR_WHITE,
        vg,
    }

    local PickerDlg = InputContainer:extend{ is_always_active = true }
    function PickerDlg:init()
        self.dimen = Geom:new{
            x = 0, y = 0,
            w = Screen:getWidth(), h = Screen:getHeight(),
        }
        self.movable = MovableContainer:new{
            ignore_events = {
                "touch",
                "hold",
                "hold_pan",
                "hold_release",
                "pan",
                "pan_release",
                -- swipe 留给下面的左右滑动切页签用（否则会被拿去拖动窗口）
                "swipe",
            },
            frame,
        }
        self[1] = CenterContainer:new{
            dimen = Geom:new{
                w = Screen:getWidth(),
                h = Screen:getHeight(),
            },
            self.movable,
        }
        if Device:isTouchDevice() then
            self.ges_events.Tap = {
                GestureRange:new{
                    ges = "tap",
                    range = Geom:new{
                        w = Screen:getWidth(),
                        h = Screen:getHeight(),
                    },
                },
            }
            self.ges_events.Swipe = {
                GestureRange:new{
                    ges = "swipe",
                    range = Geom:new{
                        w = Screen:getWidth(),
                        h = Screen:getHeight(),
                    },
                },
            }
        end
    end
    function PickerDlg:onTap(arg, ges)
        if ges.pos:notIntersectWith(self.movable.dimen) then
            UIManager:close(self)
            _dialog = nil
        end
        return true
    end
    -- 左右滑动切换页签。
    --
    -- 只在「样式微调」页展开成它的三个子页签，其余页签本身就是一级页签
    -- （PDF / DjVu 的缩放 / 视图 / 重排 / 其他 也是），所以循环序列是：
    --   crengine: 滑块 → 样式微调(原生) → 样式微调(图片) → 样式微调(表格) → 阅读背景 → 回到滑块
    --   kopt:     缩放 → 视图 → 重排 → 其他 → 回到缩放
    function PickerDlg:onSwipe(arg, ges)
        local direction = BD.flipDirectionIfMirroredUILayout(ges.direction)
        if direction ~= "west" and direction ~= "east" then return false end

        -- 摊平：{ tab = 一级 id, sub = 二级 id|nil }
        local flat = {}
        for _idx, tab in ipairs(TABS) do
            if tab_available(tab.id) then
                if tab.id == "tweaks" then
                    for _jdx, sub in ipairs(SUBTABS) do
                        flat[#flat + 1] = { tab = tab.id, sub = sub.id }
                    end
                else
                    flat[#flat + 1] = { tab = tab.id }
                end
            end
        end
        if #flat == 0 then return false end

        local cur = 1
        for i, e in ipairs(flat) do
            local same_sub = (e.sub == nil) or (e.sub == M._subtweak)
            if e.tab == M._tab and same_sub then
                cur = i
                break
            end
        end

        local target = cur
        if direction == "west" then
            target = cur + 1                        -- 向左滑 → 后一个
            if target > #flat then target = 1 end    -- 到末尾绕回开头
        else
            target = cur - 1                         -- 向右滑 → 前一个
            if target < 1 then target = #flat end    -- 到开头绕到末尾
        end
        if target == cur then return true end

        local e = flat[target]
        M._tab = e.tab
        if e.sub then M._subtweak = e.sub end
        UIManager:close(self)
        _dialog = nil
        M.show()
        return true
    end

    _dialog = PickerDlg:new{}
    UIManager:show(_dialog, "ui")
end

-- ============================================================
-- Init
-- ============================================================

function M.init()
    rbg_install_hook()
    rbg_install_footer_transparent()
    -- 对齐 styletweaks 里那个 css：换设备、清目录、改过开关，都在这里补正。
    pcall(M.syncUserTweaks)
end

-- 兜底：模块加载时立即安装钩子
pcall(rbg_install_hook)
pcall(rbg_install_footer_transparent)

return M