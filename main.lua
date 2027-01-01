--[[--
漫画助手 (comicassistant)

- 屏幕右侧边缘下拉/上拉：顺时针/逆时针旋转屏幕（任何界面可用）
- 双指扩大/缩小：仅在横屏缩放漫画/PDF 等分页文档（原生 manual 模式 + zoom_factor），
  只记忆横屏比例，旋转回横屏时自动恢复；竖屏时双指手势回落给原生行为
- 横屏单指拖动：移动视图位置，拖动中不刷新（墨水屏特性），松手时一次性刷新；
  竖屏/流式文档回落原生行为
- 菜单可分别开关上述手势
- 兼容漫画格式（comicbridge/）：AZW/AZW3/EPUB/MOBI 纯图漫画提取成缓存 CBZ，用 PDF/CBZ 引擎打开

纯运行时实现，不修改系统文件。
--]]--

local Device = require("device")
local Event = require("ui/event")
local Geom = require("ui/geometry")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local bit = require("bit")
local ffi = require("ffi")
local logger = require("logger")
local _ = require("gettext")

-- UI 语言：KOReader 界面语言为中文 → 中文菜单/文案，否则英文。
-- 语言来源：设置项 language；未设置（跟随系统）时用 gettext 当前语言
-- （pcall 包裹：gettext 在 stub 环境可能是纯函数，取不到 current_lang）。
local function isZhUi()
    local lang = G_reader_settings and G_reader_settings:readSetting("language")
    if not lang or lang == "C" then
        local ok, cur = pcall(function() return _.current_lang end)
        lang = ok and cur or nil
    end
    return tostring(lang or ""):find("^zh") ~= nil
end

local function L(zh, en)
    if isZhUi() then return zh end
    return en
end

-- 兼容漫画格式：AZW/AZW3/EPUB/MOBI 纯图漫画用 PDF/CBZ 引擎打开（见 comicbridge/provider.lua）。
-- provider 必须在任何文档被打开前注册（含文件浏览器后台提取封面），所以在模块加载时注册；
-- 加载失败只记日志，不影响其余功能。
do
    local ok, mod = pcall(require, "comicbridge/provider")
    if ok and type(mod) == "table" then
        mod.L = L
        local ok_reg, err = pcall(mod.register, mod)
        if not ok_reg then
            logger.warn("comicassistant: comic bridge registration failed:", err)
        end
        pcall(require("comicbridge/build").sweepOrphans) -- 删书后清理孤儿 CBZ 缓存（每会话一次，代价是逐个读侧车）
    else
        logger.warn("comicassistant: comic bridge unavailable:", mod)
    end
end

if not pcall(ffi.typeof, "uint8_t") then
    ffi.cdef("typedef unsigned char uint8_t;")
end
local UINT8P = ffi.typeof("uint8_t*")

-- 原生加速库（可选）：armv7_hardfp(Kobo) / armv7_softfp(Kindle) / x86_64(模拟器)。
-- 加载失败（缺文件/ABI 不匹配）时自动回落纯 Lua 实现。
local NATIVE_DECLARED = false
local function loadNativeLib(plugin_dir)
    if not plugin_dir then return nil end
    for _, arch in ipairs({ "armv7_hardfp", "armv7_softfp", "x86_64" }) do
        local ok, lib = pcall(ffi.load, plugin_dir .. "/lib/" .. arch .. "/libcomicassist.so")
        if ok and lib then
            if not NATIVE_DECLARED then
                local ok2 = pcall(ffi.cdef, [[
                    void ca_sharpen(uint8_t *data, int stride, int x0, int y0, int w, int h, int strength);
                    int ca_auto_gray(uint8_t *data, int stride, int x0, int y0, int w, int h, int strength, int inverse);
                    void ca_enhance(uint8_t *data, int stride, int x0, int y0, int w, int h,
                                    int ag_strength, int inverse, int sh_strength);
                    void ca_row_ink_neon(const uint8_t *data, int stride, int bw, int bh,
                                         int ex, int ey, int x0, int w, int y_start, int y_end,
                                         int bpp, float *ink);
                    void ca_denoise(uint8_t *data, int stride, int x0, int y0, int w, int h, int strength, int passes);
                ]])
                if not ok2 then return nil end
                NATIVE_DECLARED = true
            end
            return lib
        end
    end
    return nil
end

-- 锐化 clamp 查表：索引 v+2048，覆盖 [-2048, 3071]（强度上限 500% 时 v ∈ [-1992, 2247]）
local SHARPEN_CLAMP = {}
for i = 0, 5119 do
    local v = i - 2048
    if v < 0 then v = 0 elseif v > 255 then v = 255 end
    SHARPEN_CLAMP[i] = v
end

-- 把逻辑矩形换算成 8bit 灰度 BB（墨水屏；TYPE_BB8 = 1）的物理区域。
-- 旋转 90° 步长下逻辑矩形仍是物理矩形，点运算与方向无关；不适用返回 nil。
local function physicalRegion(bb, x, y, w, h)
    if not bb or not bb.data or not bb.getType or bb:getType() ~= 1 then return nil end
    local lw, lh = bb:getWidth(), bb:getHeight()
    local x0, y0 = math.max(0, math.floor(x)), math.max(0, math.floor(y))
    local x1, y1 = math.min(lw, math.floor(x + w)), math.min(lh, math.floor(y + h))
    if x1 <= x0 or y1 <= y0 then return nil end
    local px, py, pw, ph = x0, y0, x1 - x0, y1 - y0
    if bb.getPhysicalRect then
        px, py, pw, ph = bb:getPhysicalRect(px, py, pw, ph)
    end
    local bw, bh = bb.w or lw, bb.h or lh
    local bx0, by0 = math.max(0, px), math.max(0, py)
    local bx1, by1 = math.min(bw, px + pw), math.min(bh, py + ph)
    if bx1 <= bx0 or by1 <= by0 then return nil end
    return ffi.cast(UINT8P, bb.data), tonumber(bb.stride), bx0, by0, bx1 - bx0, by1 - by0
end

local Screen = Device.screen

-- 增强页缓存：用 DocCache 的 LRU 存「增强后的 tile」，替换原始渲染 tile。
-- 命中时直接 blit 已增强的 BB，不再每帧跑 C/NEON；内存与原生缓存共用同一预算。
local helper_ok, DocCache = pcall(require, "document/doccache")
if not helper_ok then DocCache = nil end
local CacheItem
local Blitbuffer
local EnhancedTile
local function ensureCacheDeps()
    if not CacheItem then
        CacheItem = require("cacheitem")
        EnhancedTile = CacheItem:extend{
            _comicassistant_enhanced = true,
            persistent = false, -- 不落磁盘，避免与原生 tile 磁盘缓存混淆
        }
        function EnhancedTile:onFree()
            if self.bb then self.bb:free() end
        end
    end
    if not Blitbuffer then Blitbuffer = require("ffi/blitbuffer") end
end

local function newEnhancedTile(bb, excerpt, size)
    ensureCacheDeps()
    return EnhancedTile:new{
        bb = bb,
        excerpt = excerpt,
        size = size,
        created_ts = os.time(),
    }
end

local SETTING_ROTATE_DOWN = "comicassistant_rotate_down"
local SETTING_ROTATE_UP = "comicassistant_rotate_up"
local SETTING_PINCH = "comicassistant_pinch_zoom"
local SETTING_DRAG_PAN = "comicassistant_drag_pan"
local SETTING_PAN_THRESHOLD = "comicassistant_pan_threshold"
local SETTING_ZOOM_LANDSCAPE = "comicassistant_zoom_landscape"
local SETTING_SPREAD = "comicassistant_spread_pages"
local SETTING_SPREAD_ORDER = "comicassistant_spread_order"
local SETTING_AUTO_GRAY = "comicassistant_auto_gray"
local SETTING_AUTO_GRAY_STRENGTH = "comicassistant_auto_gray_strength"
local SETTING_SHARPEN = "comicassistant_sharpen"
local SETTING_SHARPEN_STRENGTH = "comicassistant_sharpen_strength"
local SETTING_SHARPEN_LEVEL = "comicassistant_sharpen_level"
local SETTING_DENOISE = "comicassistant_denoise"
local SETTING_DENOISE_STRENGTH = "comicassistant_denoise_strength"
local SETTING_DENOISE_TWICE = "comicassistant_denoise_twice"
local SETTING_MASTER = "comicassistant_master"
local SETTING_WEBTOON = "comicassistant_webtoon_split"
local SETTING_WEBTOON_ON = "comicassistant_webtoon_on"
local SETTING_SWIPE_FULL_REFRESH = "comicassistant_swipe_full_refresh"
local SETTING_COMPAT_FORMATS = "comicassistant_compat_formats" -- 与 comicbridge/provider.lua 的 SETTING 同步
local SETTING_WT_MIN_COEF = "comicassistant_wt_min_coef"       -- 每段最短高度 = 可视高度 × 系数（%）
local SETTING_WT_MAX_COEF = "comicassistant_wt_max_coef"       -- 每段最长高度 = 可视高度 × 系数（%）
local DEFAULT_WT_MIN_COEF = 50                                 -- 25-75%，步长 5
local DEFAULT_WT_MAX_COEF = 125                                -- 100-250%，步长 5
local WEBTOON_MIN_ASPECT = 2.2      -- 页高/页宽 >= 2.2 才视为长条漫候选
local WEBTOON_SAMPLE_W = 32         -- 与 zip2cbz 一致的 32 列缩略行墨量
local WT_INK_WHITE = 0.005
local WT_MIN_SEAM = 8
local WT_OVERLAP = 20
-- 默认关闭的开关（总开关、自动灰度、降噪、锐化均默认开启；仅「降噪两遍」默认关）
local DEFAULT_OFF_SETTINGS = {
    [SETTING_DENOISE_TWICE] = true,
}
-- 记录插件接管前的系统缩放设置（竖屏恢复用）
local SETTING_SYSTEM_ZOOM_MODE = "comicassistant_system_zoom_mode"
local SETTING_SYSTEM_ZOOM_FACTOR = "comicassistant_system_zoom_factor"

local MIN_ZOOM = 0.1
local MAX_ZOOM = 10
local ZOOM_STEP = 0.1
local DEFAULT_PAN_THRESHOLD = 30 -- dp，横屏拖动触发阈值（原生 35dp）
-- 旋转边缘手势最小垂直位移：原生 swipe 只要 <900ms 内有 1px 位移就触发，太敏感。
local ROTATE_SWIPE_MIN_RATIO = 0.12 -- 屏高比例
local ROTATE_SWIPE_MIN_DP = 60 -- 且不小于 60dp
local DEFAULT_AUTO_GRAY_STRENGTH = 60 -- 百分比，默认 60%，避免过强对比导致残影加重
-- 降噪阈值：3x3 邻域内与中心差值 |n-c| <= T 的邻居才参与平均。
-- 强度 0..100：混合比例 = 强度%，T 固定 24；强度 100..200：混合保持 100%，T 从 24 线性放宽到 48
-- （100 以上若继续线性混合会越过均值把残余噪点反相，所以改为放宽门限吸收更淡的文字边缘伪影）。
local DENOISE_T = 24
local DENOISE_T_MAX = 48
local DENOISE_MAX = 200
local DEFAULT_DENOISE_STRENGTH = 40 -- 百分比，0 = 不处理，100 = 完全取合格邻居均值，200 = 满混合 + 门限 48
-- 锐化 10 挡：50..500%，步长 50（每挡 +50%）
local SHARPEN_LEVELS = { 50, 100, 150, 200, 250, 300, 350, 400, 450, 500 }
local DEFAULT_SHARPEN_LEVEL = 4 -- 对应 200%

-- Gestures 插件为每个 swipe 手势注册了 <id>_pan / <id>_pan_release 的 dummy zone，
-- 这些节点同样 override paging_pan。我们的 pan zone 必须 override 它们全部，
-- DepGraph 才会把我们的节点排在它们之后（onGesture 里第一个返回 true 的先消费）。
local GESTURE_PAN_ZONES = {}
do
    local swipe_ids = {
        "short_diagonal_swipe",
        "one_finger_swipe_left_edge_down", "one_finger_swipe_left_edge_up",
        "one_finger_swipe_right_edge_down", "one_finger_swipe_right_edge_up",
        "one_finger_swipe_top_edge_right", "one_finger_swipe_top_edge_left",
        "one_finger_swipe_bottom_edge_right", "one_finger_swipe_bottom_edge_left",
        "two_finger_swipe_east", "two_finger_swipe_west",
        "two_finger_swipe_south", "two_finger_swipe_north",
        "two_finger_swipe_northeast", "two_finger_swipe_northwest",
        "two_finger_swipe_southeast", "two_finger_swipe_southwest",
    }
    for _, id in ipairs(swipe_ids) do
        table.insert(GESTURE_PAN_ZONES, id .. "_pan")
        table.insert(GESTURE_PAN_ZONES, id .. "_pan_release")
    end
    table.insert(GESTURE_PAN_ZONES, "paging_pan")
    table.insert(GESTURE_PAN_ZONES, "rolling_pan")
    table.insert(GESTURE_PAN_ZONES, "paging_pan_release")
    table.insert(GESTURE_PAN_ZONES, "rolling_pan_release")
    -- 系统菜单角区的 pan zone 也要压过，否则横屏拖动在上下角区被它们先消费
    for _, id in ipairs({ "readermenu_pan", "readermenu_ext_pan",
                          "readerconfigmenu_pan", "readerconfigmenu_ext_pan" }) do
        table.insert(GESTURE_PAN_ZONES, id)
    end
end

local function settingEnabled(key)
    return G_reader_settings:readSetting(key) ~= false
end

local function masterEnabled()
    return G_reader_settings:readSetting(SETTING_MASTER) ~= false
end


local spreadPageCount

local function isPaginatedDoc(ui)
    if not ui then return false end
    if ui.paging then return true end
    -- Only pure-image comic documents rendered via CREngine (e.g. AZW3 manga from azw3reader).
    if ui.rolling and ui.view and ui.view.view_mode == "page" then
        local doc = ui.view.document
        return (doc and doc._azw_info and doc._azw_info.is_comic) and true or false
    end
    return false
end

local function isLandscape(mode)
    return bit.band(mode or Screen:getRotationMode(), 1) == 1
end

local function roundFactor(f)
    -- 固定步长累加会带浮点毛刺，规范化到两位小数
    return math.floor(f * 100 + 0.5) / 100
end

local ComicAssistant = WidgetContainer:extend{
    name = "comicassistant",
}

function ComicAssistant:init()
    self:initNative()
    self:registerComicTouchZones()
    self:applyPanThreshold()
    self:installSpreadHook()
    self:installZoomHook()
    self:installPageTurnHook()
    self:installRotationHook()
    self:installMenuCloseHook()
    self:installRenderPageHook()
    self._wt_on = false -- 分屏开关按书记忆（见 doc_settings），严禁用全局键跨书传染
    if self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end
end

-- 物理旋转提速：包住同步的 view:rotate（旋转处理在一次事件里同步完成，_repaint 才统一刷屏）。
-- 1) 旋转窗口内的 setDirty 照常标脏重绘，但刷新模式收敛为最多一次 "full"（其余降级为 "ui" 合并），
--    避免插件 setZoom/recalculate 的 partial 在 FULL_REFRESH_COUNT=1 下晋升成额外整屏 FLASH；
-- 2) 旋转气泡（Notification）会额外触发 2 次小区域刷新（弹出 + 2 秒关闭），旋转期间临时屏蔽；
-- 3) 原生 zoom_mode 非 page* 且开启自动裁白边(trim_page=1)时，recalculate→getUsedBBoxDimensions 会
--    光栅化原图扫 bbox（长条页实测 5~6s），旋转期间临时按整页模式算，结束恢复原设置。
function ComicAssistant:installRotationHook()
    local view = self.ui.view
    if view and view.rotate and not view._comicassistant_rotate_hooked then
        view._comicassistant_rotate_hooked = true
        local orig_rotate = view.rotate
        view.rotate = function(v, mode, old_mode)
            local zooming = self.ui and self.ui.zooming
            local conf = v.document and v.document.configurable
            local zm = zooming and zooming.zoom_mode
            if conf and zm and not zm:match("^page") and conf.trim_page == 1 and conf.text_wrap ~= 1 then
                local old_trim = conf.trim_page
                conf.trim_page = 3
                local ok, err = pcall(orig_rotate, v, mode, old_mode)
                conf.trim_page = old_trim
                if not ok then error(err) end
                return
            end
            return orig_rotate(v, mode, old_mode)
        end
    end
    local ui = self.ui
    if not ui or not ui.handleEvent or ui._comicassistant_rotate_hooked then return end
    ui._comicassistant_rotate_hooked = true
    local plugin = self
    local orig_handleEvent = ui.handleEvent
    ui.handleEvent = function(u, event, ...)
        if not event or event.handler ~= "onSetRotationMode" then
            return orig_handleEvent(u, event, ...)
        end
        local orig_sd = UIManager.setDirty
        local full_used = false
        UIManager.setDirty = function(um, widget, refreshtype, region, dither)
            if refreshtype == "full" then
                if full_used then refreshtype = "ui" else full_used = true end
            elseif refreshtype == "partial" and full_used then
                refreshtype = "ui"
            end
            return orig_sd(um, widget, refreshtype, region, dither)
        end
        -- 预置旋转后的缩放模式/比例：让原生 SetDimensions → ReaderZooming:onSetDimensions → setZoom()
        -- 直接用目标比例算一次正确的 zoom，插件 onSetRotationMode 不再重复 SetZoomPan/SetZoomMode/setZoom。
        local mode = event.args and event.args[1]
        if mode ~= nil then
            local old_mode = Screen:getRotationMode()
            if mode == old_mode then
                plugin._rot_noop = true
            elseif bit.band(mode, 1) ~= bit.band(old_mode, 1) then
                if plugin:webtoonActive() then
                    plugin._rot_skip_zoom = true -- 分屏由 locateWebtoonView/getZoom hook 自管缩放
                elseif masterEnabled() and settingEnabled(SETTING_PINCH)
                   and plugin.ui.paging and plugin.ui.zooming and plugin.ui.view
                   and not plugin._spread_on and not plugin.ui.view.page_scroll then
                    if plugin:preapplyRotationZoom(mode) then
                        plugin._rot_zoom_preapplied = true
                    end
                end
            end
        end
        if not plugin._notification_cls then
            local ok_n, cls = pcall(require, "ui/widget/notification")
            plugin._notification_cls = ok_n and cls or false
        end
        local Notif = plugin._notification_cls or nil
        local orig_notify = Notif and Notif.notify
        if orig_notify then Notif.notify = function() return false end end
        local ok, ret = pcall(orig_handleEvent, u, event, ...)
        if orig_notify then Notif.notify = orig_notify end
        UIManager.setDirty = orig_sd
        plugin._rot_zoom_preapplied, plugin._rot_skip_zoom, plugin._rot_noop = nil, nil, nil
        if not ok then error(ret) end
        return ret
    end
end

-- 菜单关闭后做一次全屏刷新：在设置回调里菜单还盖在页面上，此时 setDirty 不会重绘页面，
-- 且菜单关闭自带的 "ui" 波形在 186 上会残留菜单残影。等菜单真正关闭后再刷一次全屏。
function ComicAssistant:installMenuCloseHook()
    local menu = self.ui.menu
    if not menu or menu._comicassistant_close_hooked then return end
    local orig = menu.onCloseReaderMenu
    if not orig then return end
    menu._comicassistant_orig_onCloseReaderMenu = orig
    menu._comicassistant_close_hooked = true
    local plugin = self
    menu.onCloseReaderMenu = function(m)
        local ok, ret = pcall(orig, m)
        if plugin._pending_enhance_refresh then
            plugin._pending_enhance_refresh = false
            UIManager:setDirty("all", "full")
        end
        if ok then return ret end
    end
end

function ComicAssistant:requestEnhanceRefresh()
    if self.ui.menu and self.ui.menu.menu_container then
        self._pending_enhance_refresh = true
    else
        UIManager:setDirty("all", "full")
    end
end

-- 强制刷新本级菜单项文字（text_func），避免改完强度后上级菜单仍显示旧值
function ComicAssistant:refreshMainMenu()
    local container = self.ui.menu and self.ui.menu.menu_container
    local main_menu = container and container[1]
    if main_menu and main_menu.updateItems then
        main_menu:updateItems()
    end
end

-- 增强页缓存开关：hook Document:renderPage，把增强后的 tile 放进 DocCache 替代原 tile。
-- 命中直接 blit 已增强 BB，避免每帧重算；同一个 DocCache 预算，不额外耗内存。
function ComicAssistant:cacheEnhanceEnabled()
    return true -- 强制启用增强页缓存，替代原始渲染页缓存
end

function ComicAssistant:enhanceSig(inv)
    local ag = self:autoGrayEnabled() and self:autoGrayStrength() or 0
    local dn = self:denoiseEnabled() and self:denoiseStrength() or 0
    local sh = self:sharpenEnabled() and self:sharpenStrength() or 0
    local tw = (dn > 0 and self:denoiseTwiceEnabled()) and 1 or 0
    return "ca|" .. ag .. "|" .. dn .. "|" .. sh .. "|" .. tw .. "|" .. (inv or 0)
end

function ComicAssistant:installRenderPageHook()
    local doc = self.ui.view and self.ui.view.document
    if not doc or not DocCache or doc._comicassistant_render_hooked then return end
    local orig = doc.renderPage
    doc._comicassistant_orig_renderPage = orig
    doc._comicassistant_render_hooked = true
    local plugin = self
    doc.renderPage = function(d, pageno, rect, zoom, rotation, gamma, saturation, hinting)
        local ok, ret = pcall(plugin.renderPageCached, plugin, d, pageno, rect, zoom, rotation, gamma, saturation, hinting, orig)
        if ok then return ret end
        logger.warn("comicassistant renderPage hook failed:", ret)
        return orig(d, pageno, rect, zoom, rotation, gamma, saturation, hinting)
    end
end

function ComicAssistant:renderPageCached(d, pageno, rect, zoom, rotation, gamma, saturation, hinting, orig)
    if not masterEnabled() or not self:cacheEnhanceEnabled() then
        return orig(d, pageno, rect, zoom, rotation, gamma, saturation, hinting)
    end
    local ag = self:autoGrayEnabled() and self:autoGrayStrength() or 0
    local dn = self:denoiseEnabled() and self:denoiseStrength() or 0
    local sh = self:sharpenEnabled() and self:sharpenStrength() or 0
    if ag <= 0 and dn <= 0 and sh <= 0 then
        return orig(d, pageno, rect, zoom, rotation, gamma, saturation, hinting)
    end
    local dn_passes = (dn > 0 and self:denoiseTwiceEnabled()) and 2 or 1
    -- 先按「原始 hash + 增强签名」命中缓存，命中直接返回已增强 tile，
    -- 跳过原生渲染（原生 base_hash 已被我们替换掉）。
    local ok, base_hash = pcall(d.getFullPageHash, d, pageno, zoom, rotation, gamma, saturation)
    if not ok or not base_hash then
        return orig(d, pageno, rect, zoom, rotation, gamma, saturation, hinting)
    end
    -- 夜间模式反色状态：Screen.bb 可用时优先，否则按屏幕全局反色标志
    local inv = (Screen.bb and Screen.bb.getInverse and Screen.bb:getInverse() == 1)
                or Screen.night_mode == true
    local eh = base_hash .. "|" .. self:enhanceSig(inv and 1 or 0)
    local cached = DocCache:check(eh)
    if cached and cached.bb
       and (not d.tile_cache_validity_ts
            or (cached.created_ts and cached.created_ts >= d.tile_cache_validity_ts)) then
        return cached
    end
    local tile = orig(d, pageno, rect, zoom, rotation, gamma, saturation, hinting)
    if not tile or not tile.bb then return tile end
    local bb = tile.bb
    -- 只处理 BB8
    if not bb.getType or bb:getType() ~= 1 then return tile end
    local w, h = bb:getWidth(), bb:getHeight()
    local inverse = bb.getInverse and bb:getInverse() == 1
    local eh = base_hash .. "|" .. self:enhanceSig(inverse and 1 or 0)
    -- 复制一份 BB：不能原地改 orig 缓存的 BB（原件可能还在 DocCache 中）
    -- bb:copy() 一次 memcpy 保留 stride/rotation/inverse，比新建+blitFrom 更快更安全
    local copy = bb:copy()
    if self.native then
        -- 处理顺序：降噪 → 自动灰度 → 锐化。降噪放在最前：灰度拉伸与锐化都会放大残余噪点。
        if dn > 0 and self._native_denoise then
            self.native.ca_denoise(ffi.cast(UINT8P, copy.data), tonumber(copy.stride), 0, 0, w, h, dn, dn_passes)
        end
        if ag > 0 or sh > 0 then
            self.native.ca_enhance(ffi.cast(UINT8P, copy.data), tonumber(copy.stride),
                0, 0, w, h, ag, inverse and 1 or 0, sh)
        end
    else
        if dn > 0 then self:applyDenoiseRect(copy, 0, 0, w, h) end
        if ag > 0 then self:applyAutoGrayRect(copy, 0, 0, w, h) end
        if sh > 0 then self:applySharpenRect(copy, 0, 0, w, h) end
    end
    local new_tile = newEnhancedTile(copy, tile.excerpt, tile.size)
    new_tile._comicassistant_enhanced = true
    if DocCache.cache and DocCache.cache.delete then
        DocCache.cache:delete(base_hash)
    end
    DocCache:insert(eh, new_tile)
    return new_tile
end

-- 拼页配对规则：当前页 cur 始终在右，左页为前一页 cur-1。
-- 翻页一次一对：下一对右侧页 = cur+2；上一对右侧页：若当前左边已空(cur=1)或已到上一对则退 2。
function ComicAssistant:spreadTurnTarget(cur, diff)
    local n = (self.ui.paging and self.ui.paging.number_of_pages) or spreadPageCount(self) or 0
    if n <= 0 then n = 999999 end
    local target = diff > 0 and (cur + 2) or (cur - 2)
    -- 从右页 cur=2 往前退一对应到 cur=1 的「(空,1)」视图，保持不重复读页
    if target < 1 then target = 1 end
    if target > n then target = n end
    return target
end

function ComicAssistant:installPageTurnHook()
    local paging = self.ui.paging or (isPaginatedDoc(self.ui) and self.ui.rolling) or nil
    if not paging or paging._comicassistant_turn_hooked then return end
    local orig = paging.onGotoViewRel
    paging._comicassistant_orig_onGotoViewRel = orig
    paging._comicassistant_turn_hooked = true
    local plugin = self
    paging.onGotoViewRel = function(p, diff, no_page_turn)
        if plugin:webtoonActive() and type(diff) == "number" and diff ~= 0 then
            return plugin:webtoonTurn(p, diff, no_page_turn)
        end
        if plugin:spreadActive() and type(diff) == "number" and diff ~= 0 then
            local cur_pg = p.current_page or (plugin.ui.view.state and plugin.ui.view.state.page) or 1
            local target = plugin:spreadTurnTarget(cur_pg, diff)
            if p.setPagePosition then p:setPagePosition(target, 0) end
            if target == cur_pg then
                if plugin.ui.handleEvent then
                    plugin.ui:handleEvent(Event:new("PageUpdate", target))
                end
            elseif p._gotoPage then
                p:_gotoPage(target)
            elseif p.onGotoPage then
                p:onGotoPage(target)
            end
            UIManager:setDirty(nil, "full")
            return true
        end
        -- 横屏单页放大或竖屏 manual 放大：原生 zoom_overlap_h/v 默认 40% 使每次翻页只平移
        -- 60% 屏宽，一页占多屏时要翻两三次。临时清零让每次平移整屏。
        if (isLandscape() or (plugin.ui.zooming and plugin.ui.zooming.zoom_mode == "manual"))
           and type(diff) == "number" and diff ~= 0
           and plugin.ui.zooming then
            local z = plugin.ui.zooming
            local oh, ov = z.zoom_overlap_h, z.zoom_overlap_v
            z.zoom_overlap_h, z.zoom_overlap_v = 0, 0
            local ok, ret = pcall(orig, p, diff, no_page_turn)
            z.zoom_overlap_h, z.zoom_overlap_v = oh, ov
            if ok then return ret end
            return nil
        end
        return orig(p, diff, no_page_turn)
    end
end

-- 竖屏跨页拼接：hook ReaderView:drawSinglePage，把一屏分左右两半各画一页。
-- 只包装一次；原函数保存供恢复单页时回落。
function ComicAssistant:installSpreadHook()
    local view = self.ui.view
    if not view then return end
    local plugin = self
    if not view._comicassistant_spread_hooked then
        local orig = view.drawSinglePage
        view._comicassistant_orig_drawSinglePage = orig
        view._comicassistant_spread_hooked = true
        view.drawSinglePage = function(v, bb, x, y)
            if plugin:webtoonActive() and v.document then
                plugin:locateWebtoonView(v)
                if not plugin:drawWebtoonSegCached(v, bb, x, y) then
                    orig(v, bb, x, y)
                end
                plugin:scheduleWebtoonPrefetch()
                return
            elseif plugin:spreadActive() and v.document then
                plugin:drawSpreadPages(v, bb, x, y)
            else
                orig(v, bb, x, y)
                plugin:_agDiag("hook-drawSinglePage")
                -- 缓存模式已在 renderPage 中增强 tile，不再重复处理 Screen.bb
                if not plugin:cacheEnhanceEnabled() then
                    local va = v.visible_area
                    if va and bb then
                        local off = v.state and v.state.offset
                        plugin:applyEnhanceRect(bb, x + (off and off.x or 0),
                            y + (off and off.y or 0), va.w, va.h)
                    end
                end
            end
        end
    end
    -- CREngine paged view (AZW3 manga etc.): drawPageView is used instead of drawSinglePage.
    if not view._comicassistant_cre_draw_hooked and view.drawPageView then
        local orig_dpv = view.drawPageView
        view._comicassistant_orig_drawPageView = orig_dpv
        view._comicassistant_cre_draw_hooked = true
        view.drawPageView = function(v, bb, x, y)
            if plugin:spreadActive() and v.document then
                local ok, err = pcall(plugin.drawCreSpreadPages, plugin, v, bb, x, y)
                if ok then return end
                logger.warn("comicassistant CRE spread failed, fallback native:", err)
                plugin._spread_on = false
            end
            orig_dpv(v, bb, x, y)
            if isPaginatedDoc(plugin.ui) then
                plugin:applyEnhanceDirect(bb, x, y, v.visible_area and v.visible_area.w or v.dimen.w,
                    v.visible_area and v.visible_area.h or v.dimen.h)
            end
        end
    end
    -- 必须在 paintTo 最前面定位：原生 paintTo 先用 visible_area/offset 画页面外框背景，
    -- 若等 drawSinglePage 才改 visible_area，外框白边与图像位置不一致，缝隙里会露出上一屏残影。
    if not view._comicassistant_paint_hooked and view.paintTo then
        local orig_paint = view.paintTo
        view._comicassistant_orig_paintTo = orig_paint
        view._comicassistant_paint_hooked = true
        view.paintTo = function(v, bb, x, y)
            if plugin:webtoonActive() and v.document and v.ui and v.ui.paging then
                plugin:syncWebtoonHinting(true)
                plugin:locateWebtoonView(v)
            end
            return orig_paint(v, bb, x, y)
        end
    end
    -- recalculate 纯自维护（绝不调 orig_recalc）：原生 getPageArea 在开启 bbox 时会调 getUsedBBoxDimensions，
    -- 长条页实测单次扫描原图耗时 5.6~6.0 秒。这里只做定位 + 同步 ReaderPaging 的 ViewRecalculate 事件 + 标脏。
    if not view._comicassistant_recalc_hooked and view.recalculate then
        local orig_recalc = view.recalculate
        view._comicassistant_orig_recalculate = orig_recalc
        view._comicassistant_recalc_hooked = true
        view.recalculate = function(v)
            if plugin:webtoonActive() and v.state and v.state.page then
                plugin:syncWebtoonHinting(true)
                v.dialog.dithered = (v.document.hw_dithering == true)
                if v.dim_area and v.dim_area.clear then v.dim_area:clear() end
                plugin:locateWebtoonView(v)
                if v.ui and v.ui.handleEvent and Event then
                    v.ui:handleEvent(Event:new("ViewRecalculate", v.visible_area, v.page_area))
                end
                local dlg = v.dialog
                if plugin._wt_fast_turn_pending and not (Screen.refreshFast) then plugin._wt_fast_turn_pending = false end
                UIManager:setDirty(dlg, plugin._wt_fast_turn_pending and "fast" or "partial", nil, plugin._wt_need_dither_refresh or nil)
                plugin._wt_fast_turn_pending = false
                return
            end
            plugin:syncWebtoonHinting(false)
            return orig_recalc(v)
        end
    end
end

-- 换源页码卡顿根因拦截：原生 ReaderZooming:onPageUpdate → setZoom() → getZoom() 在 zoom_mode="rows"
-- 等非 page 模式下会调 getUsedBBoxDimensions 扫描整张 13184px 原图（实测单次 4~6 秒）。
-- 分屏激活时 getZoom/setZoom 直接返回当前分段的目标等比 zoom，绝不走 bbox 墨迹扫描。
function ComicAssistant:installZoomHook()
    local zooming = self.ui.zooming
    if not zooming or zooming._comicassistant_zoom_hooked then return end
    local plugin = self
    local orig_getZoom = zooming.getZoom
    zooming._comicassistant_orig_getZoom = orig_getZoom
    zooming._comicassistant_zoom_hooked = true
    zooming.getZoom = function(z, pageno, ...)
        if plugin:webtoonActive() and plugin.ui.view and plugin.ui.view.document then
            local view = plugin.ui.view
            local p = pageno or z.current_page or view.state.page or 1
            local info = view.state.rotation == 0 and plugin:ensureWebtoonPagePlan(p) or nil
            local pw, seg_h
            if info then
                local segs = info.segs
                local idx = (plugin._wt_cur_page == p and plugin._wt_seg_idx) or 1
                idx = math.max(1, math.min(#segs, idx))
                pw, seg_h = info.pw, (segs[idx].y1 - segs[idx].y0)
            else
                local sz = view.document:getPageDimensions(p, 1, view.state.rotation or 0)
                if not sz or sz.w <= 0 or sz.h <= 0 then return orig_getZoom(z, pageno, ...) end
                pw, seg_h = sz.w, sz.h
            end
            local zoom = math.min(view.dimen.w / pw, plugin:webtoonViewHeight() / seg_h)
            return zoom, view.dimen.w / pw, view.dimen.h / seg_h
        end
        -- 插件横屏 manual 缩放不需要裁 bbox（整页坐标拖动），但原生 getZoom 在非 ^page 模式且
        -- trim_page~=3 时会 getUsedBBoxDimensions→getAutoBBox 光栅化整页扫描，长条/大图可达数秒。
        if z.zoom_mode == "manual" then
            local doc = plugin.ui.view and plugin.ui.view.document
            local conf = doc and doc.configurable
            if conf and conf.trim_page ~= 3 then
                local old_trim = conf.trim_page
                conf.trim_page = 3
                local ok, a, b, c = pcall(orig_getZoom, z, pageno, ...)
                conf.trim_page = old_trim
                if ok then return a, b, c end
            end
        end
        return orig_getZoom(z, pageno, ...)
    end
end

-- 分屏模式下禁用原生 HintPage 预缓存：原生会对后续 2 页同步光栅化 24MB 整页位图（偶发 3~5s 卡死的主因），
-- 而分屏只读自管分段小位图缓存。关闭时恢复原值。
function ComicAssistant:syncWebtoonHinting(active)
    local view = self.ui.view
    if not view then return end
    if active then
        if not view._comicassistant_hint_saved then
            view._comicassistant_hint_saved = view.hinting == nil and true or view.hinting
        end
        view.hinting = false
        view.use_bbox = false -- 防止原生 getZoom 的 bbox 裁剪改动 page_area
    else
        if view._comicassistant_hint_saved ~= nil then
            view.hinting = view._comicassistant_hint_saved
            view._comicassistant_hint_saved = nil
        end
    end
end

function ComicAssistant:spreadActive()
    return masterEnabled() and settingEnabled(SETTING_SPREAD)
        and self._spread_on
        and isLandscape()   -- 拼页时已自动切横屏
        and isPaginatedDoc(self.ui) and self.ui.view and self.ui.view.document
end

spreadPageCount = function(plugin)
    local doc = plugin.ui and plugin.ui.view and plugin.ui.view.document
    if not doc then return 0 end
    local n = doc.getPageCount and doc:getPageCount() or 0
    if (not n or n <= 0) and doc.info then n = doc.info.number_of_pages or 0 end
    return n
end

-- 拼页前先清干净整块阅读画布：原生 drawPageSurround 只涂四周边框，中间留着上一屏残影，
-- 去白边后中间缝隙和外框就会透出别的页面画面。
local function clearSpreadCanvas(view, bb, x, y)
    if not bb or not bb.paintRect then return end
    if not Blitbuffer then
        local ok, mod = pcall(require, "ffi/blitbuffer")
        if ok then Blitbuffer = mod end
    end
    local bg = view.page_bgcolor or (Blitbuffer and Blitbuffer.COLOR_WHITE)
    local w, h = view.dimen.w, view.dimen.h
    -- 连外圈边框及底部 footer 区域一起清成背景色，杜绝露出残留页边
    bb:paintRect(x, y, w, h, bg)
    if view.footer and view.footer_visible and view.footer.getHeight then
        local fh = view.footer:getHeight()
        if fh and fh > 0 then
            bb:paintRect(x, y + h - fh, w, fh, bg)
        end
    end
end

function ComicAssistant:drawSingleSpreadFallback(view, bb, x, y, pageno)
    local doc = view.document
    local st = view.state
    local rotation = st.rotation or 0
    local size = doc:getPageDimensions(pageno, 1, rotation)
    local full_w, full_h = view.dimen.w, view.dimen.h
    local zoom = (size and size.w > 0 and size.h > 0) and math.min(full_w / size.w, full_h / size.h) or st.zoom
    local w, h = math.floor(size.w * zoom + 0.5), math.floor(size.h * zoom + 0.5)
    local px = x + math.floor((full_w - w) / 2)
    local py = y + math.floor((full_h - h) / 2)
    local rect = Geom:new{ x = 0, y = 0, w = w, h = h }
    local draw = bb and bb.getInverse and bb:getInverse() == 1 and doc.drawPageInverted or doc.drawPage
    clearSpreadCanvas(view, bb, x, y)
    draw(doc, bb, px, py, rect, pageno, zoom, rotation, st.gamma, st.saturation)
end

-- 扫描渲染出的整页 tile，返回页面坐标系（屏幕缩放像素）里的墨迹包围矩形 {x,y,w,h}。
-- 隔 3 像素采样找暗像素（阈值 <205 避开浅灰纸底），各边留少量白边余量，单边最多裁 42% 防止误裁主体。
local function findInkRect(tile, full_w, full_h)
    if not tile or not tile.bb or not tile.excerpt then return nil end
    local b = tile.bb
    if not b.getType or b:getType() ~= 1 then return nil end
    if b.getRotation and b:getRotation() ~= 0 then return nil end
    if not b.data then return nil end
    local bw, bh = b:getWidth(), b:getHeight()
    local stride = tonumber(b.stride)
    if bw <= 0 or bh <= 0 or stride <= 0 then return nil end
    local data = ffi.cast(UINT8P, b.data)
    local minx, miny, maxx, maxy = bw, bh, -1, -1
    for yy = 0, bh - 1, 3 do
        local row = yy * stride
        for xx = 0, bw - 1, 3 do
            if data[row + xx] < 205 then
                if xx < minx then minx = xx end
                if xx > maxx then maxx = xx end
                if yy < miny then miny = yy end
                if yy > maxy then maxy = yy end
            end
        end
    end
    if maxx < 0 or maxy <= miny or maxx <= minx then return nil end -- 空白页
    local ex, ey = tile.excerpt.x or 0, tile.excerpt.y or 0
    -- 转为整页矩形内的相对偏移
    local rel_x0 = math.max(0, ex + minx)
    local rel_y0 = math.max(0, ey + miny)
    local rel_x1 = math.min(full_w, ex + maxx + 2)
    local rel_y1 = math.min(full_h, ey + maxy + 2)
    -- 外侧留 4px、内侧留 2px 呼吸边，不贴死人物线条；单边裁剪上限 42%
    local pad_outer = 4
    local margin_x = math.floor(full_w * 0.42)
    local margin_y = math.floor(full_h * 0.35)
    local x0 = math.min(rel_x0, margin_x)
    local x1 = math.max(rel_x1, full_w - margin_x)
    local y0 = math.max(0, math.min(rel_y0, margin_y))
    local y1 = math.min(full_h, math.max(rel_y1, full_h - margin_y))
    -- 四周保留 4px 白边余量，避免切到最外侧墨线
    x0 = math.max(0, x0 - pad_outer)
    y0 = math.max(0, y0 - pad_outer)
    x1 = math.min(full_w, x1 + pad_outer)
    y1 = math.min(full_h, y1 + pad_outer)
    if x1 - x0 < full_w * 0.25 or y1 - y0 < full_h * 0.25 then return nil end
    return { x = x0, y = y0, w = x1 - x0, h = y1 - y0 }
end


-- === CREngine paged pure-comic spread stitching (safe scaled buffers) ===
-- Render one CREngine page to a standalone BB8 and return a scaled+cropped BB8.
function ComicAssistant:creRenderScaledPage(page, target_w, target_h)
    local doc = self.ui.view.document
    local Geom = require("ui/geometry")
    local BlitbufferMod = require("ffi/blitbuffer")
    local Screen = require("device").screen
    -- Use the engine's current page geometry; for pure comics page fills the engine page
    local scr_w, scr_h = Screen:getWidth(), Screen:getHeight()
    -- Portrait reference size: use fixed portrait orientation dimensions from settings/view
    local portrait_h = math.max(scr_w, scr_h)
    local portrait_w = math.min(scr_w, scr_h)
    local ph = portrait_h - 60
    if ph < 100 or ph > portrait_h + 50 then ph = portrait_h - 40 end
    local pw = portrait_w - 12

    local render_bb = BlitbufferMod.new(pw, ph)
    local saved_page = (doc.getCurrentPage and doc:getCurrentPage()) or page
    local rect = Geom:new{ x = 0, y = 0, w = pw, h = ph }
    doc:gotoPage(page)
    render_bb:paintRect(0, 0, pw, ph, BlitbufferMod.COLOR_WHITE)
    -- Use CreDocument:drawCurrentView which manages the engine's draw buffer properly
    doc:drawCurrentView(render_bb, 0, 0, rect)
    if saved_page ~= page then pcall(function() doc:gotoPage(saved_page) end) end

    -- Find ink bounding box to trim margins
    local data, stride = ffi.cast("const uint8_t*", render_bb.data), tonumber(render_bb.stride)
    local minx, miny, maxx, maxy = pw, ph, -1, -1
    if data and stride then
        for yy = 0, ph - 1, 4 do
            local row = yy * stride
            for xx = 0, pw - 1, 4 do
                if data[row + xx] < 215 then
                    if xx < minx then minx = xx end; if xx > maxx then maxx = xx end
                    if yy < miny then miny = yy end; if yy > maxy then maxy = yy end
                end
            end
        end
    end
    local cropped
    if maxx > minx and maxy > miny then
        local iw, ih = maxx - minx + 1, maxy - miny + 1
        local tmp = BlitbufferMod.new(iw, ih)
        tmp:blitFrom(render_bb, 0, 0, minx, miny, iw, ih)
        cropped = tmp
    else
        cropped = render_bb:copy()
    end
    render_bb:free()

    local scale = math.min(target_w / cropped:getWidth(), target_h / cropped:getHeight())
    local nw = math.max(1, math.floor(cropped:getWidth() * scale + 0.5))
    local nh = math.max(1, math.floor(cropped:getHeight() * scale + 0.5))
    local scaled = cropped:scale(nw, nh)
    if scaled ~= cropped then cropped:free() end
    return scaled
end

function ComicAssistant:drawCreSpreadPages(view, bb, x, y)
    local doc = view.document
    local st = view.state or {}
    local cur = st.page or (self.ui.rolling and self.ui.rolling.current_page) or 1
    local full_w = (self.ui.dimen and self.ui.dimen.w) or view.dimen.w
    local full_h = (self.ui.dimen and self.ui.dimen.h) or view.dimen.h
    clearSpreadCanvas(view, bb, x, y)
    local prev_page = math.max(1, cur - 1)
    local has_prev = cur > 1
    local GAP = 6
    local rtl = self:spreadOrder() == "rtl"

    if not has_prev then
        local half_w = math.floor(full_w / 2)
        local slot_x = rtl and (x + half_w) or x
        local img = self:creRenderScaledPage(cur, half_w, full_h)
        bb:blitFrom(img, slot_x + math.floor((half_w - img:getWidth()) / 2), y + math.floor((full_h - img:getHeight()) / 2), 0, 0, img:getWidth(), img:getHeight())
        img:free()
    else
        local left_pg = rtl and cur or prev_page
        local right_pg = rtl and prev_page or cur
        local wslot = math.floor((full_w - GAP) / 2)
        local img_l = self:creRenderScaledPage(left_pg, wslot, full_h)
        local img_r = self:creRenderScaledPage(right_pg, wslot, full_h)
        bb:blitFrom(img_l, x + math.floor((wslot - img_l:getWidth()) / 2), y + math.floor((full_h - img_l:getHeight()) / 2), 0, 0, img_l:getWidth(), img_l:getHeight())
        bb:blitFrom(img_r, x + wslot + GAP + math.floor((wslot - img_r:getWidth()) / 2), y + math.floor((full_h - img_r:getHeight()) / 2), 0, 0, img_r:getWidth(), img_r:getHeight())
        img_l:free()
        img_r:free()
    end
    -- Re-sync engine viewport and current page so subsequent page turns render normally
    pcall(function()
        if view.visible_area and view.visible_area.w > 0 then
            doc:setViewDimen(view.visible_area)
        end
        doc:gotoPage(cur)
    end)
    self:applyEnhanceDirect(bb, x, y, full_w, full_h)
end

-- 阅读顺序：默认 "rtl"（从右往左/日漫：右页先读 = 前一页 cur-1，左页后读 = 当前页 cur，即 [cur | cur-1]）；
-- 设为 "ltr"（从左往右）则左页 = 前一页 cur-1、右页 = 当前页 cur，即 [cur-1 | cur]。
function ComicAssistant:spreadOrder()
    return G_reader_settings:readSetting(SETTING_SPREAD_ORDER) == "ltr" and "ltr" or "rtl"
end
function ComicAssistant:drawSpreadPages(view, bb, x, y)
    local doc = view.document
    local st = view.state
    local cur = st.page
    local n = spreadPageCount(self) > 0 and spreadPageCount(self) or (doc:getPageCount() or 0)
    local full_w, full_h = view.dimen.w, view.dimen.h
    local rotation = st.rotation or 0
    local gamma, saturation = st.gamma, st.saturation
    clearSpreadCanvas(view, bb, x, y)

    local function isWideSpread(pageno)
        local sz = doc:getPageDimensions(pageno, 1, rotation)
        return sz and sz.w > 0 and sz.h > 0 and (sz.w / sz.h) >= 1.4
    end
    if isWideSpread(cur) then
        self:drawSingleSpreadFallback(view, bb, x, y, cur)
        return
    end

    local prev_page = cur - 1
    if doc.getPrevPage then
        local pp = doc:getPrevPage(cur)
        prev_page = (pp and pp > 0 and pp < cur) and pp or 0
    end
    local has_prev = prev_page >= 1 and prev_page <= n and not isWideSpread(prev_page)

    -- 渲染整页一次，同时拿到增强 tile 与墨迹裁剪框；直接用 tile 贴屏，
    -- 避免再调 doc:drawPage 触发第二次 renderPage 光栅化（实测每翻页省 ~500ms）。
    local function measure(pageno, zoom)
        local sz = doc:getPageDimensions(pageno, 1, rotation)
        if not sz or sz.w <= 0 or sz.h <= 0 then return nil end
        local rw, rh = math.floor(sz.w * zoom + 0.5), math.floor(sz.h * zoom + 0.5)
        local full_rect = Geom:new{ x = 0, y = 0, w = rw, h = rh }
        local crop
        if doc.renderPage then
            local ok, tile = pcall(doc.renderPage, doc, pageno, full_rect, zoom, rotation, gamma, saturation)
            if ok and tile then crop = findInkRect(tile, rw, rh) end
        end
        if not crop then
            crop = { x = 0, y = 0, w = rw, h = rh }
        end
        return crop
    end
    -- Always draw via doc:drawPage with the crop rect so engine tile coordinates and
    -- non-full-page tiles map correctly (blitFrom on raw tiles caused white/misplaced spreads).
    local function drawCrop(crop, px, py, pageno, zoom)
        doc:drawPage(bb, px, py, crop, pageno, zoom, rotation, gamma, saturation)
        self:applyEnhanceRect(bb, px, py, crop.w, crop.h)
    end

    local GAP = 4 -- 中间只留 4px 呼吸缝
    local rtl = self:spreadOrder() == "rtl"
    -- rtl: 左=cur、右=prev；ltr: 左=prev、右=cur
    local p_left_pg = rtl and cur or prev_page
    local p_right_pg = rtl and prev_page or cur
    if has_prev then
        local sz_l = doc:getPageDimensions(p_left_pg, 1, rotation)
        local sz_r = doc:getPageDimensions(p_right_pg, 1, rotation)
        local est_w = (sz_l.w + sz_r.w) * 0.90
        local est_h = math.max(sz_l.h, sz_r.h) * 0.94
        local z = math.min(full_w / est_w, full_h / est_h)
        local cl = measure(p_left_pg, z)
        local cr = measure(p_right_pg, z)
        if cl and cr then
            local lw, lh = cl.w, cl.h
            local rw, rh = cr.w, cr.h
            local total_w = lw + GAP + rw
            if total_w > full_w then
                local over = total_w - full_w
                local dl = math.min(math.floor(lw * 0.15), math.ceil(over / 2))
                local dr = math.min(math.floor(rw * 0.15), over - dl)
                cl.x, cl.w = cl.x + math.floor(dl / 2), cl.w - dl
                cr.x, cr.w = cr.x + dr - math.floor(dr / 2), cr.w - (dr - math.floor(dr / 2))
                lw, rw = cl.w, cr.w
            end
            local function fitH(c)
                if c.h <= full_h then return c end
                local dy = math.floor((c.h - full_h) / 2)
                return Geom:new{ x = c.x, y = c.y + dy, w = c.w, h = full_h }
            end
            cl, cr = fitH(cl), fitH(cr)
            local x0 = x + math.max(0, math.floor((full_w - (cl.w + GAP + cr.w)) / 2))
            local y_l = y + math.floor((full_h - cl.h) / 2)
            local y_r = y + math.floor((full_h - cr.h) / 2)
            drawCrop(cl, x0, y_l, p_left_pg, z)
            drawCrop(cr, x0 + cl.w + GAP, y_r, p_right_pg, z)
            return
        end
    end

    -- 无前一页：当前页单独画在首读侧（rtl 放右半幅先读位，ltr 放左半幅先读位）
    local half_w = math.floor(full_w / 2)
    local sz_l = doc:getPageDimensions(cur, 1, rotation)
    if not sz_l or sz_l.w <= 0 then return end
    local z = math.min(half_w / (sz_l.w * 0.9), full_h / (sz_l.h * 0.94))
    local cl = measure(cur, z)
    if cl then
        if cl.h > full_h then
            local dy = math.floor((cl.h - full_h) / 2)
            cl = Geom:new{ x = cl.x, y = cl.y + dy, w = cl.w, h = full_h }
        end
        local slot_x = rtl and (x + half_w) or x
        local px = slot_x + math.floor((half_w - cl.w) / 2)
        local py = y + math.floor((full_h - cl.h) / 2)
        drawCrop(cl, px, py, cur, z)
    end
end

-- === 长条漫自动检测与分屏（白缝 DP 算法移植自 zip2cbz webtoon_plan_pages） ===
-- 返回 0-based 区间列表 {{a, b, clean}, ...}（左闭右开，a/b 为源图行号）。
-- min_coef/max_coef：段高下/上限 = full_h × 系数（0.5/1.25 默认，菜单「分屏系数」可调）。
local function webtoonPlanPages(ink, n, full_h, min_coef, max_coef)
    local white = {}
    for y = 0, n - 1 do white[y] = ink[y] < WT_INK_WHITE end
    local first_ink, last_ink = 0, n - 1
    for y = 0, n - 1 do
        if not white[y] then first_ink = y break end
    end
    for y = n - 1, 0, -1 do
        if not white[y] then last_ink = y break end
    end
    if first_ink >= last_ink then return { { 0, n, true } } end

    local min_h = math.floor(full_h * (min_coef or 0.5) + 0.5)
    local max_h = math.floor(full_h * (max_coef or 1.25) + 0.5)
    local max_h_stretch = math.floor(max_h * 1.145 + 0.5)
    local target_h = full_h

    local seam_pts = {}
    local i = 0
    while i < n do
        if white[i] then
            local j = i
            while j < n and white[j] do j = j + 1 end
            if j - i >= WT_MIN_SEAM and i > 0 and j < n then
                local mid = math.floor((i + j) / 2)
                for _, p in ipairs({ i + 1, math.floor((i + mid) / 2), mid, math.floor((mid + j) / 2), j - 2 }) do
                    if p >= i and p < j then seam_pts[p] = true end
                end
            end
            i = j
        else
            i = i + 1
        end
    end

    local next_ink, prev_ink = { [n] = n, [n + 1] = n }, {}
    local ls = n
    for y = n - 1, 0, -1 do
        if not white[y] then ls = y end
        next_ink[y] = ls
    end
    ls = -1
    prev_ink[0] = -1
    for y = 0, n - 1 do
        if not white[y] then ls = y end
        prev_ink[y + 1] = ls
    end
    local pre = { [0] = 0.0 }
    for y = 0, n - 1 do pre[y + 1] = pre[y] + ink[y] end
    local function sm(y, hw)
        hw = hw or 5
        local a, b = math.max(0, y - hw), math.min(n, y + hw + 1)
        return (pre[b] - pre[a]) / math.max(1, b - a)
    end

    local cand = {}
    for p in pairs(seam_pts) do cand[p] = true end
    cand[first_ink], cand[last_ink] = true, true
    local y = math.max(10, first_ink + 20)
    local y_end = math.min(n - 10, last_ink)
    while y < y_end do
        local a, b = math.max(first_ink, y - 20), math.min(last_ink, y + 20)
        local best_p, best_v = a, sm(a, 5)
        for p = a + 1, b do
            local v = sm(p, 5)
            if v < best_v then best_p, best_v = p, v end
        end
        cand[best_p] = true
        y = y + 40
    end
    local pts = {}
    for p in pairs(cand) do
        if p >= first_ink and p <= last_ink then pts[#pts + 1] = p end
    end
    table.sort(pts)
    -- 转成 0-based 数组 pts0[0..m-1]，后续严格对照 Python 下标
    local m = #pts
    local pts0, is_seam, cut_pen = {}, {}, {}
    for idx = 1, m do
        local p = pts[idx]
        pts0[idx - 1] = p
        local seam = seam_pts[p] == true or idx == 1 or idx == m
        is_seam[idx - 1] = seam
        cut_pen[idx - 1] = seam and 0.0 or (200.0 + 200.0 * sm(p, 5) ^ 2)
    end

    local INF = math.huge
    local cost, prev = {}, {}
    for k = 0, m - 1 do cost[k], prev[k] = INF, -1 end
    cost[0] = 0.0
    local lo = 0
    for j = 1, m - 1 do
        local b = pts0[j]
        local is_last = (j == m - 1)
        while lo < j - 1 and pts0[lo] < b - max_h_stretch do lo = lo + 1 end
        local best_c, best_k = INF, -1
        local cj_pen = (is_seam[j] or is_last) and 0.0 or cut_pen[j]
        for k = lo, j - 1 do
            if cost[k] ~= INF then
                local a = pts0[k]
                local span_win = b - a
                if span_win <= max_h_stretch then
                    local ink_a = next_ink[math.min(n - 1, a)]
                    local ink_b = prev_ink[math.min(n, b)]
                    local span_ink = math.max(1, ink_b - ink_a + 1)
                    if span_ink <= max_h_stretch and (span_win >= min_h or is_last) then
                        local pen_up = (k == 0 or is_seam[k]) and 0.0 or cut_pen[k] * 0.5
                        local stretch_pen = span_ink > max_h and 0.01 or 0.0
                        local dev = math.abs(span_ink - target_h) / target_h
                            + (math.max(0, span_win - span_ink) / target_h) * 0.4
                        if is_last and span_ink < min_h then
                            dev = dev + (min_h - span_ink) / min_h * 2.0
                        end
                        local c = cost[k] + dev + stretch_pen + cj_pen + pen_up
                        if c < best_c - 1e-9 then best_c, best_k = c, k end
                    end
                end
            end
        end
        if best_k >= 0 then cost[j], prev[j] = best_c, best_k end
    end

    local bounds = {}
    if prev[m - 1] < 0 then
        local k2 = m - 2
        while k2 > 0 and prev[k2] < 0 do k2 = k2 - 1 end
        local seq, cur = { k2 }, k2
        while cur > 0 and prev[cur] >= 0 do
            cur = prev[cur]
            seq[#seq + 1] = cur
        end
        -- seq 是逆序，反转
        local rev = {}
        for idx = #seq, 1, -1 do rev[#rev + 1] = seq[idx] end
        seq = rev
        for idx = 1, #seq - 1 do
            local a0, b0 = seq[idx], seq[idx + 1]
            bounds[#bounds + 1] = { pts0[a0], pts0[b0], is_seam[b0] }
        end
        if pts0[k2] < last_ink then bounds[#bounds + 1] = { pts0[k2], last_ink + 1, true } end
    else
        local seq, k = {}, m - 1
        while k > 0 and prev[k] >= 0 do
            seq[#seq + 1] = k
            k = prev[k]
        end
        seq[#seq + 1] = 0
        local rev = {}
        for idx = #seq, 1, -1 do rev[#rev + 1] = seq[idx] end
        seq = rev
        for idx = 1, #seq - 1 do
            local a0, b0 = seq[idx], seq[idx + 1]
            bounds[#bounds + 1] = { pts0[a0], pts0[b0], is_seam[b0] or idx == #seq - 1 }
        end
        while #bounds >= 2 do
            local pa = bounds[#bounds - 1][1]
            local pb2 = bounds[#bounds][2]
            local span_ink = prev_ink[math.min(n, pb2)] - next_ink[math.min(n - 1, pa)] + 1
            if span_ink < min_h and (pb2 - pa) <= max_h_stretch then
                bounds[#bounds - 1][2] = pb2
                bounds[#bounds - 1][3] = true
                bounds[#bounds] = nil
            else
                break
            end
        end
    end

    local pages = {}
    for idx = 1, #bounds do
        local pa, pb, clean_end = bounds[idx][1], bounds[idx][2], bounds[idx][3]
        local a_fin = (idx > 1 and not bounds[idx - 1][3]) and math.max(0, pa - math.floor(WT_OVERLAP / 2)) or pa
        local b_fin
        if idx == #bounds then
            b_fin = n
        else
            b_fin = clean_end and pb or math.min(n, pb + math.floor(WT_OVERLAP / 2))
        end
        if b_fin - a_fin > max_h_stretch + WT_OVERLAP then
            b_fin = math.min(n, pb + math.max(0, max_h_stretch + WT_OVERLAP - (pb - a_fin)))
        end
        pages[#pages + 1] = { a_fin, math.max(a_fin + 1, b_fin), clean_end }
    end
    return pages
end
ComicAssistant.webtoonPlanPages = webtoonPlanPages

-- 提取一页中间 70% 宽区域的逐行墨量（0..1，暗像素占比）。
-- 只按原始分辨率渲染子条带，保证 8px 白缝在源像素尺度上不会被缩放抹掉。
function ComicAssistant:extractPageInk(pageno, pw, ph)
    local doc = self.ui.view.document
    local x0 = math.floor(pw * 5 / 32)
    local w = math.max(8, math.ceil(pw * 22 / 32))
    -- 快速路径（实测真机 13184px 长条页从 ~2.8s 降到 ~50ms）：
    -- 一次渲染 96px 宽缩略整页（MuPDF 一次解析整页，只光栅化 ~96×2100 像素），用 NEON 批量算缩略行墨量，
    -- 再最近邻映射回源像素行号 ph 行供 DP 使用（8px 白缝映射后约 8~18 源行，仍满足白缝判定）。
    local THUMB_W = 96
    local zoom = THUMB_W / pw
    local tw_target = math.max(16, math.floor(pw * zoom + 0.5))
    local th_target = math.max(1, math.floor(ph * zoom + 0.5))
    local rect = Geom:new{ x = 0, y = 0, w = tw_target, h = th_target }
    local ok, tile = pcall(doc.renderPage, doc, pageno, rect, zoom, 0, 1.0, 1.0)
    if not ok or not tile or not tile.bb then return nil end
    local b = tile.bb
    local btype = b:getType()
    local bpp = (btype == 1 and 1) or ((btype == 4 and 3) or (btype == 5 and 4)) or nil
    if not bpp or (b.getRotation and b:getRotation() ~= 0) then return nil end
    local ex, ey = math.floor(tile.excerpt.x or 0), math.floor(tile.excerpt.y or 0)
    local bw, bh_px = b:getWidth(), b:getHeight()
    local stride = tonumber(b.stride)
    local data = ffi.cast(UINT8P, b.data)
    local th_avail = math.max(1, math.min(th_target, ey + bh_px) - ey)
    local th_ink = ffi.new("float[?]", th_avail)

    if self._has_ink_neon == nil then
        local ok_sym, sym = false, nil
        if self.native then ok_sym, sym = pcall(function() return self.native.ca_row_ink_neon end) end
        self._has_ink_neon = ok_sym and sym ~= nil
    end
    if self._has_ink_neon then
        -- 缩略宽就是 tw_target，x0=0、w=tw_target 直接按 22/32 列采样
        self.native.ca_row_ink_neon(data, stride, bw, bh_px, ex, ey, 0, tw_target,
            ey, ey + th_avail, bpp, th_ink)
    else
        for ty = 0, th_avail - 1 do
            local row = data + stride * (ey + ty)
            local dark, cnt = 0, 0
            for c = 5, 26 do
                local col = math.floor(c * tw_target / 32 + 0.5) - ex
                if col >= 0 and col < bw then
                    local off = col * bpp
                    local v = bpp == 1 and row[off] or ((row[off] + row[off + 1] + row[off + 2]) / 3)
                    if v < 235 then dark = dark + 1 end
                    cnt = cnt + 1
                end
            end
            th_ink[ty] = cnt > 0 and (dark / cnt) or 1
        end
    end

    local ink_buf = ffi.new("float[?]", ph)
    local step_src = (ph / th_avail)
    for y = 0, ph - 1 do
        local ty = math.floor((y + 0.5) / step_src)
        if ty < 0 then ty = 0 elseif ty >= th_avail then ty = th_avail - 1 end
        ink_buf[y] = th_ink[ty]
    end
    return ink_buf
end

function ComicAssistant:webtoonViewHeight()
    local view = self.ui.view
    local h = view.dimen and view.dimen.h or Screen:getHeight()
    if view.footer_visible and view.footer and view.footer.getHeight
       and not (view.footer.settings and view.footer.settings.reclaim_height) then
        h = h - view.footer:getHeight()
    end
    return h
end

-- 分屏系数：段高下限/上限 = 屏幕可视高度 × 系数。默认 50%/125%，菜单可调。
function ComicAssistant:webtoonMinCoef()
    local v = G_reader_settings:readSetting(SETTING_WT_MIN_COEF)
    if type(v) == "number" and v >= 25 and v <= 75 then return math.floor(v + 0.5) end
    return DEFAULT_WT_MIN_COEF
end

function ComicAssistant:webtoonMaxCoef()
    local v = G_reader_settings:readSetting(SETTING_WT_MAX_COEF)
    if type(v) == "number" and v >= 100 and v <= 300 then return math.floor(v + 0.5) end
    return DEFAULT_WT_MAX_COEF
end

-- 改完系数清分段缓存并重画当前页，立即生效
function ComicAssistant:saveWebtoonCoef(key, v)
    G_reader_settings:saveSetting(key, v)
    if G_reader_settings.flush then G_reader_settings:flush() end
    self._wt_pages = {}
    self:refreshMainMenu()
    self:requestEnhanceRefresh()
end

function ComicAssistant:showWebtoonMinCoefDialog()
    local SpinWidget = require("ui/widget/spinwidget")
    local cur = self:webtoonMinCoef()
    UIManager:show(SpinWidget:new{
        title_text = L("最小分屏系数", "Minimum split coefficient"),
        info_text = L("每段最短高度 = 屏幕可视高度 × 该系数。25-75%，默认 50%：调小允许切出更短的段，调大避免产生过短的段。",
            "Minimum segment height = visible viewport height × coefficient. 25-75%, default 50%."),
        value = cur,
        value_min = 25,
        value_max = 75,
        value_step = 5,
        default_value = DEFAULT_WT_MIN_COEF,
        ok_text = L("确定", "OK"),
        cancel_text = L("取消", "Cancel"),
        callback = function(widget)
            local v = widget and widget.value or cur
            self:saveWebtoonCoef(SETTING_WT_MIN_COEF, v)
        end,
    })
end

function ComicAssistant:showWebtoonMaxCoefDialog()
    local SpinWidget = require("ui/widget/spinwidget")
    local cur = self:webtoonMaxCoef()
    UIManager:show(SpinWidget:new{
        title_text = L("最大分屏系数", "Maximum split coefficient"),
        info_text = L("每段最长高度 = 屏幕可视高度 × 该系数。100-300%，默认 125%：调大一段看得更多（翻页更少），调小段更短（翻页更频繁）。",
            "Maximum segment height = visible viewport height × coefficient. 100-300%, default 125%."),
        value = cur,
        value_min = 100,
        value_max = 300,
        value_step = 5,
        default_value = DEFAULT_WT_MAX_COEF,
        ok_text = L("确定", "OK"),
        cancel_text = L("取消", "Cancel"),
        callback = function(widget)
            local v = widget and widget.value or cur
            self:saveWebtoonCoef(SETTING_WT_MAX_COEF, v)
        end,
    })
end

-- 按需计算某页的分屏段：非长条/切不出多段返回 false（缓存负结果，避免每次重绘重算）
function ComicAssistant:ensureWebtoonPagePlan(pageno)
    self._wt_pages = self._wt_pages or {}
    local cached = self._wt_pages[pageno]
    if cached ~= nil then return cached or nil end
    local doc = self.ui.view and self.ui.view.document
    if not doc or pageno < 1 then self._wt_pages[pageno] = false return nil end
    local ok, sz = pcall(doc.getPageDimensions, doc, pageno, 1, 0)
    if not ok or not sz or sz.w <= 0 or sz.h <= 0 or (sz.h / sz.w) < WEBTOON_MIN_ASPECT then
        self._wt_pages[pageno] = false
        return nil
    end
    local ink = self:extractPageInk(pageno, sz.w, sz.h)
    if not ink then self._wt_pages[pageno] = false return nil end
    local vw = (self.ui.view.dimen and self.ui.view.dimen.w) or Screen:getWidth()
    local full_h = sz.w * self:webtoonViewHeight() / math.max(1, vw)
    local pages = webtoonPlanPages(ink, sz.h, full_h, self:webtoonMinCoef() / 100, self:webtoonMaxCoef() / 100)
    if not pages or #pages < 2 then
        self._wt_pages[pageno] = false
        return nil
    end
    local segs = {}
    for _, p in ipairs(pages) do segs[#segs + 1] = { y0 = p[1], y1 = p[2] } end
    self._wt_pages[pageno] = { segs = segs, ph = sz.h, pw = sz.w }
    return self._wt_pages[pageno]
end

function ComicAssistant:webtoonActive()
    if isPaginatedDoc(self.ui) and self.ui.rolling then return false end
    return masterEnabled() and settingEnabled(SETTING_WEBTOON) and self._wt_on == true
        and self.ui.paging and self.ui.view and self.ui.view.document
        and not self.ui.view.page_scroll
end

function ComicAssistant:scheduleWebtoonInit()
    local function run()
        local ok, err = pcall(function() self:tryAutoWebtoon() end)
        if not ok then logger.warn("comicassistant webtoon init failed:", err) end
    end
    if UIManager.nextTick then UIManager:nextTick(run) else run() end
end

function ComicAssistant:tryAutoWebtoon()
    if self._wt_on and settingEnabled(SETTING_WEBTOON) and masterEnabled() then return true end
    if not masterEnabled() or not settingEnabled(SETTING_WEBTOON) then return false end
    local doc = self.ui.view and self.ui.view.document
    if not (self.ui.paging and self.ui.zooming and doc) or not doc.getPageDimensions then return false end
    local n = spreadPageCount(self)
    if n <= 0 then return false end
    local cur = (self.ui.view.state and self.ui.view.state.page) or 1
    local cands = { cur }
    if n >= 5 then cands[#cands + 1] = math.max(1, math.floor(n / 2)) end
    local next_p = doc.getNextPage and doc:getNextPage(cur)
    if next_p and next_p > 0 and next_p ~= cur then cands[#cands + 1] = next_p end
    local found = false
    for _, p in ipairs(cands) do
        if p >= 1 and p <= n and self:ensureWebtoonPagePlan(p) then found = true break end
    end
    if not found then return false end
    self._wt_on = true
    self._wt_cur_page, self._wt_seg_idx, self._wt_pending_seg = nil, 1, nil
    local ds = self.ui and self.ui.doc_settings
    if ds then ds:saveSetting("comicassistant_wt_book", true) end
    self._wt_cur_page, self._wt_seg_idx, self._wt_pending_seg = nil, 1, nil
    logger.info("comicassistant: webtoon auto split enabled")
    pcall(function()
        local InfoMessage = require("ui/widget/infomessage")
        UIManager:show(InfoMessage:new{
            text = L("检测到长条漫，已自动开启白缝分屏（菜单「漫画助手」可关闭）",
                "Long-strip comic detected: white-gap auto split enabled (toggle in Comic Assistant menu)"),
            timeout = 3,
        })
    end)
    UIManager:setDirty(self.ui.view.dialog or "all", "full")
    return true
end

local function syncWebtoonPage(plugin, pageno)
    if plugin._wt_cur_page ~= pageno then
        plugin._wt_cur_page = pageno
        plugin._wt_seg_idx = plugin._wt_pending_seg or 1
        plugin._wt_pending_seg = nil
    end
end

local function blitOrInvert(doc, bb, px, py, rect, pageno, zoom, rotation, gamma, saturation)
    local draw = (bb.getInverse and bb:getInverse() == 1 and doc.drawPageInverted) or doc.drawPage
    draw(doc, bb, px, py, rect, pageno, zoom, rotation, gamma, saturation)
end

-- 不切割图像，只按分段设置原生视图定位参数（zoom / visible_area / page_area / offset），
-- 交由原生 ReaderView:drawSinglePage 绘制。分段高度超过实际显示高度时（120% 以内及更高分段）
-- 缩小 zoom 使整段恰好落入一屏；不足一屏则等比适应宽度并垂直居中。
function ComicAssistant:locateWebtoonView(view)
    local doc, st = view.document, view.state
    local pageno = st.page or 1
    local full_w = view.dimen.w
    local full_h = view.dimen.h
    local avail_h = self:webtoonViewHeight()
    local rotation = st.rotation or 0
    local info = rotation == 0 and self:ensureWebtoonPagePlan(pageno) or nil
    syncWebtoonPage(self, pageno)

    local pw, ph, y0_src, seg_h_src
    if info then
        local segs = info.segs
        local idx = math.max(1, math.min(#segs, self._wt_seg_idx or 1))
        self._wt_seg_idx = idx
        local seg = segs[idx]
        pw, ph, y0_src, seg_h_src = info.pw, info.ph, seg.y0, (seg.y1 - seg.y0)
    else
        local sz = doc:getPageDimensions(pageno, 1, rotation)
        if not sz or sz.w <= 0 or sz.h <= 0 then return end
        pw, ph, y0_src, seg_h_src = sz.w, sz.h, 0, sz.h
    end

    local zoom = math.min(full_w / pw, avail_h / seg_h_src)
    local w, h = math.floor(pw * zoom + 0.5), math.floor(seg_h_src * zoom + 0.5)
    local y = math.max(0, math.floor(y0_src * zoom + 0.5))
    st.zoom = zoom
    if not view.page_area then view.page_area = Geom:new{} end
    view.page_area.x, view.page_area.y = 0, 0
    view.page_area.w, view.page_area.h = w, math.floor(ph * zoom + 0.5)
    view.visible_area.x, view.visible_area.y = 0, y
    view.visible_area.w, view.visible_area.h = w, h
    if not st.offset then st.offset = { x = 0, y = 0 } end
    st.offset.x = math.floor((full_w - w) / 2)
    st.offset.y = math.floor((full_h - h) / 2)
    self._wt_locate_info = info and { w = w, h = h, y = y, zoom = zoom, pageno = pageno } or nil
end

-- 自管分段小位图 LRU：绕开 DocCache 整页策略（13184px 长页在 DocCache 会渲成 24MB 整页并频繁驱逐）。
local WT_SEG_CACHE_MAX = 12
function ComicAssistant:segCachePut(key, entry)
    self._wt_seg_cache = self._wt_seg_cache or {}
    self._wt_seg_order = self._wt_seg_order or {}
    local cache, order = self._wt_seg_cache, self._wt_seg_order
    if not cache[key] then
        order[#order + 1] = key
        if #order > WT_SEG_CACHE_MAX then
            local old = table.remove(order, 1)
            local e = cache[old]
            if e and e.bb then e.bb:free() end
            cache[old] = nil
        end
    end
    cache[key] = entry
end

-- 把源页中某段精确渲染进一张 w×h 的小 BB（走底层 page:draw 部分渲染，~0.4s/段），并应用增强。
function ComicAssistant:renderWebtoonSegBB(pageno, zoom, rx, ry, w, h)
    local doc = self.ui.view.document
    local ok, BlitbufferMod = pcall(require, "ffi/blitbuffer")
    if not BlitbufferMod then return nil end
    local DrawContext = require("ffi/drawcontext")
    local bb = BlitbufferMod.new(w, h, BlitbufferMod.TYPE_BB8)
    local t0 = os.clock()
    -- 优先走 page:draw 部分渲染（仅当文档未开启 kopt 重排/优化页时，避免 k2pdfopt 上下文路径不兼容）
    local cfg = doc.configurable or {}
    local can_partial = doc._document and doc._document.openPage and (cfg.text_wrap or 0) == 0
        and (cfg.page_opt or 0) == 0 and (cfg.auto_straighten or 0) == 0 and (cfg.white_threshold == nil or cfg.white_threshold == 255)
    if can_partial then
        local page = doc._document:openPage(pageno)
        if page then
            local dc = DrawContext.new(0, zoom, 0, 0, doc.configurable.gamma or 1, (cfg.background_cleanup or 0) ~= 0, 1)
            page:draw(dc, bb, rx, ry)
            page:close()
            -- 夜间模式文档反色
            if bb.getInverse and doc.configurable.nightmode_document == 1 and Screen.night_mode then
                bb:invertRect(0, 0, w, h)
            end
        else
            can_partial = false
        end
    end
    if not can_partial then
        -- 回落原生整页渲染（DocCache 路径），按 rect 截取
        local rect = Geom:new{ x = rx, y = ry, w = w, h = h }
        doc:drawPage(bb, 0, 0, rect, pageno, zoom, 0, 1.0, 1.0)
    end
    local cost_ms = (os.clock() - t0) * 1000
    -- 对这张独立小位图跑增强（不污染 DocCache）
    local ag = self:autoGrayEnabled() and self:autoGrayStrength() or 0
    local sh = self:sharpenEnabled() and self:sharpenStrength() or 0
    if self.native and (ag > 0 or sh > 0) then
        self.native.ca_enhance(ffi.cast(UINT8P, bb.data), tonumber(bb.stride), 0, 0, w, h, ag, 0, sh)
    end
    self._wt_last_render_ms = math.floor(cost_ms + 0.5)
    return bb
end

function ComicAssistant:drawWebtoonSegCached(view, bb, x, y)
    local info = self._wt_locate_info
    if not info or not bb or not bb.blitFrom then return false end
    local doc = view.document
    local cfg = doc.configurable or {}
    if (cfg.text_wrap or 0) ~= 0 then return false end -- 重排文档回落原生
    local w, h = view.visible_area.w, view.visible_area.h
    local key = table.concat({ doc.file, info.pageno, string.format("%.5f", info.zoom), info.y, w, h,
        self:enhanceSig(Screen.night_mode and 1 or 0) }, "|")
    local cached = self._wt_seg_cache and self._wt_seg_cache[key]
    local sb = cached and cached.bb or self:renderWebtoonSegBB(info.pageno, info.zoom, 0, info.y, w, h)
    if not sb then return false end
    if not cached then self:segCachePut(key, { bb = sb }) end

    -- 清整屏背景为白，把段 BB 画在居中位置（width < full_w 时左右留白也为纯白）
    local BBWhite = require("ffi/blitbuffer").COLOR_WHITE
    if bb.paintRect then bb:paintRect(x, y, view.dimen.w, view.dimen.h, BBWhite) end
    local full_h = self:webtoonViewHeight()
    local py = y + math.max(0, math.floor((full_h - h) / 2))
    local px = x + math.floor((view.dimen.w - w) / 2)
    -- 抖动：缓存 BB 保持原始像素（开关切换立即生效），贴屏时按软/硬抖动分别处理
    local sw_dither = (doc.sw_dithering == true)
    local hw_dither = (doc.hw_dithering == true)
    if view.dialog then view.dialog.dithered = hw_dither end
    if bb.getInverse and bb:getInverse() == 1 then
        if bb.invertblitFrom then bb:invertblitFrom(sb, px, py, 0, 0, w, h) else bb:blitFrom(sb, px, py, 0, 0, w, h) end
    elseif sw_dither and bb.ditherblitFrom then
        bb:ditherblitFrom(sb, px, py, 0, 0, w, h)
    else
        bb:blitFrom(sb, px, py, 0, 0, w, h)
    end
    self._wt_need_dither_refresh = hw_dither
    return true
end

-- 翻页/绘制后空闲预取：仅预计算前后 2 页的分段方案（NEON 加速后开销小），
-- 不同步预渲染整页（单次 400ms+ 的 MuPDF 光栅化会阻塞用户连续翻页）。
function ComicAssistant:scheduleWebtoonPrefetch()
    if not UIManager.scheduleIn then return end
    if self._wt_prefetch_task and UIManager.unschedule then
        UIManager:unschedule(self._wt_prefetch_task)
    end
    local task
    task = function()
        if self._wt_prefetch_task == task then self._wt_prefetch_task = nil end
        if not self:webtoonActive() or self._spread_on then return end
        local ok, err = pcall(function()
            local doc = self.ui.view.document
            local cfg = doc.configurable or {}
            if (cfg.text_wrap or 0) ~= 0 then return end
            local cur = (self.ui.view.state and self.ui.view.state.page) or 1
            local n = spreadPageCount(self)
            if n <= 0 then n = cur end
            local pno, seg_idx = cur, (self._wt_seg_idx or 1) + 1
            local info = self:ensureWebtoonPagePlan(pno)
            if not info or seg_idx > #info.segs then
                pno = cur + 1
                seg_idx = 1
                if pno > n then return end
                info = self:ensureWebtoonPagePlan(pno)
            end
            local seg = info and info.segs and info.segs[seg_idx]
            if not seg then return end
            local full_w = self.ui.view.dimen.w
            local avail_h = self:webtoonViewHeight()
            local z = math.min(full_w / info.pw, avail_h / (seg.y1 - seg.y0))
            local w = math.floor(info.pw * z + 0.5)
            local h = math.floor((seg.y1 - seg.y0) * z + 0.5)
            local ry = math.max(0, math.floor(seg.y0 * z + 0.5))
            local key = table.concat({ doc.file, pno, string.format("%.5f", z), ry, w, h,
                self:enhanceSig(Screen.night_mode and 1 or 0) }, "|")
            self._wt_seg_cache = self._wt_seg_cache or {}
            if not self._wt_seg_cache[key] then
                local sb = self:renderWebtoonSegBB(pno, z, 0, ry, w, h)
                if sb then self:segCachePut(key, { bb = sb }) end
            end
        end)
        if not ok then logger.warn("comicassistant webtoon prefetch:", err) end
    end
    self._wt_prefetch_task = task
    UIManager:scheduleIn(0.45, task)
end

-- 分屏翻页刷新请求：当「极速翻页」(fastpage) 开启时使用 FAST 波形（与 fastpage 一致）；
-- 分屏内翻段不走 PageUpdate 所以原 fastpage 钩子不触发，这里直接补上。
function ComicAssistant:requestWebtoonDirty(force_fast)
    local dialog = (self.ui.view and self.ui.view.dialog) or "all"
    local fast = force_fast
    if fast == nil then
        fast = (G_reader_settings.readSetting(G_reader_settings, "fastpage_enabled") == true) or (G_reader_settings.readSetting(G_reader_settings, "fastpage_global") == true)
        if fast and not (Screen.refreshFast) then fast = false end
    end
    local mode = fast and "fast" or "partial"
    local dither = self._wt_need_dither_refresh or (self.ui.view and self.ui.view.document and self.ui.view.document.hw_dithering == true) or nil
    UIManager:setDirty(dialog, mode, nil, dither)
end

function ComicAssistant:webtoonTurn(p, diff, no_page_turn)
    local t_turn0 = os.clock()
    local doc = self.ui.view.document
    self._wt_fast_turn_pending = ((G_reader_settings.readSetting(G_reader_settings, "fastpage_enabled") == true) or (G_reader_settings.readSetting(G_reader_settings, "fastpage_global") == true)) and Screen.refreshFast ~= nil
    local cur = p.current_page or (self.ui.view.state and self.ui.view.state.page) or 1
    syncWebtoonPage(self, cur)
    local n = spreadPageCount(self)
    if n <= 0 then n = cur end
    local info = self:ensureWebtoonPagePlan(cur)
    local k = info and #info.segs or 1
    local idx = self._wt_seg_idx or 1

    if diff < 0 then
        if idx > 1 then
            self._wt_seg_idx = idx - 1
        elseif no_page_turn then
            return true
        else
            local prev_p = doc.getPrevPage and doc:getPrevPage(cur) or (cur - 1)
            if not prev_p or prev_p < 1 then return false end
            local prev_info = self:ensureWebtoonPagePlan(prev_p)
            self._wt_cur_page = prev_p
            self._wt_pending_seg = nil
            self._wt_seg_idx = prev_info and #prev_info.segs or 1
            p:setPagePosition(prev_p, 0)
            if prev_p ~= cur then p:_gotoPage(prev_p) else UIManager:setDirty(self.ui.view.dialog or "all", "partial") end
            return true
        end
    else
        if idx < k then
            self._wt_seg_idx = idx + 1
        elseif no_page_turn then
            return true
        else
            local next_p = doc.getNextPage and doc:getNextPage(cur) or (cur + 1)
            if not next_p or next_p <= 0 or next_p > n then
                -- 已到全书最后一页最后一段：发出与原生一致的 EndOfBook 事件以显示末尾提示
                self.ui:handleEvent(Event:new("EndOfBook"))
                return true
            end
            self._wt_cur_page = next_p
            self._wt_pending_seg = nil
            self._wt_seg_idx = 1
            p:setPagePosition(next_p, 0)
            p:_gotoPage(next_p)
            return true
        end
    end

    -- 同页内切换分段：直接局部刷新，不走 PageUpdate 避免 recalculate 抖动
    local seg = info and info.segs[self._wt_seg_idx]
    if seg and info.ph > 0 then
        p:setPagePosition(cur, seg.y0 / info.ph)
    end
    if self.ui.view.footer and self.ui.view.footer_visible and self.ui.view.footer.onUpdateFooter then
        self.ui.view.footer:onUpdateFooter(true)
    end
    self:requestWebtoonDirty()
    self:scheduleWebtoonPrefetch()
    local dt_ms = math.floor((os.clock() - t_turn0) * 1000 + 0.5)
    if dt_ms > 300 then
        logger.warn(string.format("comicassistant: slow webtoon turn logic %.0fms (p=%d seg=%d)", dt_ms, cur, self._wt_seg_idx))
    end
    return true
end

-- 横屏且拖动开关开启时，降低 GestureDetector 的 pan 触发阈值，允许小幅拖动。
-- 只改 PAN_THRESHOLD（原生 35dp），保存原生值以便竖屏/关闭时恢复。
function ComicAssistant:applyPanThreshold()
    local gd = Device.input and Device.input.gesture_detector
    if not gd then return end
    if gd._comicassistant_orig_threshold == nil then
        gd._comicassistant_orig_threshold = gd.PAN_THRESHOLD
    end
    local want = masterEnabled() and settingEnabled(SETTING_DRAG_PAN) and isLandscape()
    if want then
        local dpi = Screen.getDPI and Screen:getDPI() or 160
        local dp = G_reader_settings:readSetting(SETTING_PAN_THRESHOLD) or DEFAULT_PAN_THRESHOLD
        gd.PAN_THRESHOLD = math.ceil(dp * dpi / 160)
    else
        gd.PAN_THRESHOLD = gd._comicassistant_orig_threshold
    end
end

local function inRatioZone(x, y, zone)
    if not zone or not x or not y then return false end
    local w, h = Screen:getWidth(), Screen:getHeight()
    return x >= zone.x * w and x <= (zone.x + zone.w) * w
       and y >= zone.y * h and y <= (zone.y + zone.h) * h
end

-- 旋转边缘手势是否满足触发条件：开关开启、非竖屏拼接模式、方向上下、垂直位移达到阈值
-- （KOReader swipe 判定只看时间 <900ms 和位移非 0，不加阈值时边缘轻微滑动就会误旋转）
function ComicAssistant:rotateGestureAllowed(ges)
    if not masterEnabled() or not self:rotateEdgeEnabled() then return false end
    -- 拼接模式（横竖屏均）禁用横竖屏切换手势，保留翻页与捏合/张开恢复
    if self._spread_on then
        self:_diag("rotate gesture disabled in spread mode")
        return false
    end
    local dir = ges and ges.direction
    if dir ~= "south" and dir ~= "north" then return false end
    local sp = ges.start_pos or ges.pos
    local ep = ges.end_pos or ges.pos
    local dpi = Screen.getDPI and Screen:getDPI() or 160
    local min_dy = math.max((Screen:getHeight() or 0) * ROTATE_SWIPE_MIN_RATIO,
                            ROTATE_SWIPE_MIN_DP * dpi / 160)
    if sp and ep and sp.x and ep.x and sp.y and ep.y then
        local dx, dy = ep.x - sp.x, ep.y - sp.y
        if math.abs(dy) < min_dy then return false end
        if math.abs(dy) < math.abs(dx) then return false end
    elseif ges.distance and ges.distance < min_dy then
        return false
    end
    return true
end

function ComicAssistant:registerComicTouchZones()
    local right_edge = G_defaults and G_defaults:readSetting("DSWIPE_ZONE_RIGHT_EDGE")
        or { x = 7 / 8, y = 0, w = 1 / 8, h = 1 }
    local right_edge_zone = {
        ratio_x = right_edge.x,
        ratio_y = right_edge.y,
        ratio_w = right_edge.w,
        ratio_h = right_edge.h,
    }
    local fullscreen_zone = {
        ratio_x = 0, ratio_y = 0, ratio_w = 1, ratio_h = 1,
    }
    -- 需要压过 Gestures 插件与原生翻页/滚动/菜单的滑动区；本插件 handler 返回 false 时照常回落到它们
    local swipe_overrides = {
        "one_finger_swipe_right_edge_down",
        "one_finger_swipe_right_edge_down_pan",
        "one_finger_swipe_right_edge_down_pan_release",
        "one_finger_swipe_right_edge_up",
        "one_finger_swipe_right_edge_up_pan",
        "one_finger_swipe_right_edge_up_pan_release",
        "paging_swipe",
        "rolling_swipe",
        "readermenu_swipe",
        "readermenu_ext_swipe",
        "readerconfigmenu_swipe",
        "readerconfigmenu_ext_swipe",
        "filemanager_swipe",
        "filemanager_ext_swipe",
    }

    self.ui:registerTouchZones({
        -- 顶部下滑呼出 KOReader 系统菜单：activate_menu="swipe" 时最高优先级，
        -- 直接复用 ReaderMenu:onSwipeShowMenu，彻底避开全屏拖动 zone 与 DepGraph 顺序竞争。
        {
            id = "comicassistant_menu_swipe",
            ges = "swipe",
            screen_zone = {
                ratio_x = 0, ratio_y = 0, ratio_w = 1, ratio_h = 1 / 5,
            },
            overrides = {
                "comicassistant_drag_swipe", "comicassistant_drag_pan",
                "comicassistant_rotate_down", "comicassistant_rotate_up",
                "comicassistant_swipe_full_refresh", "readermenu_swipe",
                "readermenu_ext_swipe", "paging_swipe", "rolling_swipe",
            },
            handler = function(ges)
                if G_reader_settings:readSetting("activate_menu") ~= "swipe" then return false end
                if ges.direction ~= "south" then return false end
                local menu = self.ui.menu
                if not menu or not menu.onSwipeShowMenu then return false end
                local p = ges.start_pos or ges.pos
                if p then
                    local right = G_defaults and G_defaults:readSetting("DSWIPE_ZONE_RIGHT_EDGE")
                    if inRatioZone(p.x, p.y, right) then return false end -- 右侧旋转优先
                end
                return menu:onSwipeShowMenu(ges)
            end,
        },
        {
            id = "comicassistant_rotate_down",
            ges = "swipe",
            screen_zone = right_edge_zone,
            overrides = swipe_overrides,
            handler = function(ges)
                if ges.direction ~= "south" or not self:rotateGestureAllowed(ges) then
                    return false
                end
                self:rotateScreen(true) -- 逆时针
                return true
            end,
        },
        {
            id = "comicassistant_rotate_up",
            ges = "swipe",
            screen_zone = right_edge_zone,
            overrides = swipe_overrides,
            handler = function(ges)
                if ges.direction ~= "north" or not self:rotateGestureAllowed(ges) then
                    return false
                end
                self:rotateScreen(false) -- 顺时针
                return true
            end,
        },
        {
            id = "comicassistant_pinch",
            ges = "pinch",
            screen_zone = fullscreen_zone,
            overrides = { "pinch_gesture", "spread_gesture" },
            handler = function(ges) return self:onPinchZoom(ges) end,
        },
        {
            id = "comicassistant_spread",
            ges = "spread",
            screen_zone = fullscreen_zone,
            overrides = { "spread_gesture", "pinch_gesture" },
            handler = function(ges) return self:onPinchZoom(ges) end,
        },
        {
            id = "comicassistant_drag_pan",
            ges = "pan",
            screen_zone = fullscreen_zone,
            overrides = GESTURE_PAN_ZONES,
            handler = function(ges) return self:onDragPan(ges) end,
        },
        {
            id = "comicassistant_drag_pan_release",
            ges = "pan_release",
            screen_zone = fullscreen_zone,
            overrides = GESTURE_PAN_ZONES,
            handler = function(ges) return self:onDragPanRelease(ges) end,
        },
        -- 关键：KOReader 的 isSwipe() 只看时间(<900ms)不看距离，正常滑动松手都发 swipe
        -- 而非 pan_release。故必须接管 swipe，用 start_pos→pos 的位移执行"释放时移动"。
        -- 不 override 旋转 zone（否则 DepGraph BFS 会把本 zone 排到最前，吞掉旋转/菜单手势）；
        -- 改在 onDragSwipe 里按起点位置主动放行右侧旋转区与上下菜单角区。
        {
            id = "comicassistant_drag_swipe",
            ges = "swipe",
            screen_zone = fullscreen_zone,
            overrides = { "paging_swipe", "rolling_swipe" },
            handler = function(ges) return self:onDragSwipe(ges) end,
        },
        -- 漫画不需要长按选词/OCR 复制：分页文档下吞掉系统长按手势，
        -- 避免拖动稍慢时触发 OCR；流式文档（EPUB）与总开关关闭时回落原生。
        {
            id = "comicassistant_block_hold",
            ges = "hold",
            screen_zone = fullscreen_zone,
            overrides = { "readerhighlight_hold" },
            handler = function(ges) return self:blockHold(ges) end,
        },
        {
            id = "comicassistant_block_hold_release",
            ges = "hold_release",
            screen_zone = fullscreen_zone,
            overrides = { "readerhighlight_hold_release" },
            handler = function(ges) return self:blockHold(ges) end,
        },
        {
            id = "comicassistant_block_hold_pan",
            ges = "hold_pan",
            screen_zone = fullscreen_zone,
            overrides = { "readerhighlight_hold_pan" },
            handler = function(ges) return self:blockHold(ges) end,
        },
        -- 屏幕下方 1/5 下拉全刷（y=4/5..1，全宽）：与右侧旋转区用起点坐标分流，
        -- 避开所有 tap/进度条竞争；下拉由本 zone 优先消费，上滑/其他方向回落原生。
        {
            id = "comicassistant_swipe_full_refresh",
            ges = "swipe",
            screen_zone = {
                ratio_x = 0, ratio_y = 4 / 5, ratio_w = 1, ratio_h = 1 / 5,
            },
            overrides = { "paging_swipe", "rolling_swipe", "readermenu_swipe",
                          "readermenu_ext_swipe", "readerconfigmenu_swipe",
                          "readerconfigmenu_ext_swipe", "one_finger_swipe_right_edge_down",
                          "one_finger_swipe_right_edge_down_pan",
                          "one_finger_swipe_right_edge_down_pan_release" },
            handler = function(ges) return self:onSwipeFullRefresh(ges) end,
        },
    })
end

local BOTTOM_FIFTH_ZONE = { x = 0, y = 4 / 5, w = 1, h = 1 / 5 }

local function gesDelta(ges)
    local sdx, sdy = 0, 0
    if ges.start_pos and ges.pos then
        sdx = ges.pos.x - ges.start_pos.x
        sdy = ges.pos.y - ges.start_pos.y
    elseif ges.relative then
        sdx, sdy = ges.relative.x or 0, ges.relative.y or 0
    end
    return sdx, sdy
end

function ComicAssistant:onSwipeFullRefresh(ges)
    if not masterEnabled() or not settingEnabled(SETTING_SWIPE_FULL_REFRESH) then return false end
    if not (self.ui.paging and self.ui.view) and not isPaginatedDoc(self.ui) then return false end
    local p = ges.start_pos or ges.pos
    if p then
        if not inRatioZone(p.x, p.y, BOTTOM_FIFTH_ZONE) then return false end
        local right = G_defaults and G_defaults:readSetting("DSWIPE_ZONE_RIGHT_EDGE")
        if inRatioZone(p.x, p.y, right) then return false end -- 右侧旋转优先
    end
    -- 用起终点位移判断，兼容横屏时 KOReader 的 gesture 方向坐标旋转
    local _, sdy = gesDelta(ges)
    if sdy <= 0 then return false end -- 只响应手指向下拖（下拉）
    self:_diag("swipe full refresh triggered")
    UIManager:setDirty("all", "full")
    return true
end

-- 稍慢的下拉会被 KOReader 判成 pan 而非 swipe；在拖动入口优先拦截底部 1/5 下拉。
-- 位移阈值 80px，一次下拉只全刷一次，回拖或松手后复位。
function ComicAssistant:tryBottomPullFullRefresh(ges)
    if not masterEnabled() or not settingEnabled(SETTING_SWIPE_FULL_REFRESH) then return false end
    if not (self.ui.paging and self.ui.view) and not isPaginatedDoc(self.ui) then return false end
    local sdx, sdy = gesDelta(ges)
    if sdy < 40 then
        self._bottom_pull_fr_done = nil
        return false
    end
    if self._bottom_pull_fr_done then return true end
    local p = ges.start_pos or ges.pos
    if not p or not inRatioZone(p.x, p.y, BOTTOM_FIFTH_ZONE) then return false end
    local right = G_defaults and G_defaults:readSetting("DSWIPE_ZONE_RIGHT_EDGE")
    if inRatioZone(p.x, p.y, right) then return false end
    if sdy < 80 or sdy <= math.abs(sdx) then return false end
    self._bottom_pull_fr_done = true
    self._drag_dx, self._drag_dy = nil, nil
    self:_diag("bottom pull full refresh (pan) triggered")
    UIManager:setDirty("all", "full")
    return true
end

function ComicAssistant:rotateScreen(ccw)
    logger.info("comicassistant: rotate", ccw and "ccw" or "cw")
    self.ui:handleEvent(Event:new("IterateRotation", ccw))
end

-- 横屏单指拖动：仅在分页文档的 page 模式（非连续）下接管。
-- 拖动中不刷新（墨水屏特性），只记录累计位移；松手时一次性 PanningUpdate 触发刷新。
function ComicAssistant:dragPanActive()
    if not masterEnabled() or not settingEnabled(SETTING_DRAG_PAN) then
        self:_diag("dragPanActive: switch off")
        return false
    end
    if not isLandscape() then
        self:_diag("dragPanActive: not landscape (" .. tostring(Screen:getRotationMode()) .. ")")
        return false
    end
    if not ((self.ui.paging and self.ui.zooming) or isPaginatedDoc(self.ui)) then
        self:_diag("dragPanActive: not paging doc")
        return false
    end
    if self.ui.view.page_scroll then
        self:_diag("dragPanActive: page_scroll true")
        return false
    end
    return true
end

-- 诊断日志限频（同类原因 30 秒内只记一次），避免刷屏
function ComicAssistant:_diag(msg)
    self._diag_log = self._diag_log or {}
    local now = os.time()
    if self._diag_log[msg] and now - self._diag_log[msg] < 30 then return end
    self._diag_log[msg] = now
    logger.info("comicassistant diag:", msg)
end

function ComicAssistant:_agDiag(key, detail)
    self._ag_log = self._ag_log or {}
    local now = os.time()
    if self._ag_log[key] and now - self._ag_log[key] < 30 then return end
    self._ag_log[key] = now
    logger.info("comicassistant autogray:", key, detail or "")
end

-- 横屏手势分工：左右滑=翻页（放行原生），上下滑=拖动视图（本插件接管）。
local function isVerticalSwipe(dx, dy)
    -- 允许斜向微调（约 ±24° 内都算纵向移动视图）；只有明显横向翻页（|dx| 比 |dy| 大 2 倍以上）才放行原生翻页
    return math.abs(dy) >= 0.45 * math.abs(dx) and math.abs(dy) > math.abs(dx) * 0.5
end

function ComicAssistant:onDragPan(ges)
    if self:tryBottomPullFullRefresh(ges) then return true end
    if self:skipSystemGestureZone(ges, "onDragPan") and self._drag_dy == nil then
        return false
    end
    -- 统一用起终点位移：KOReader 横屏已把 start_pos/pos/relative 旋转到屏幕坐标，
    -- 但部分设备上 relative 未同步旋转（或旋转方向不同），起终点最可靠。
    if not self:dragPanActive() then return false end
    local dx, dy = gesDelta(ges)
    self:_diag("onDragPan called, delta=" .. dx .. "," .. dy)
    -- 水平移动是翻页手势，不记录、不接管
    if not isVerticalSwipe(dx, dy) then
        self._drag_dx, self._drag_dy = nil, nil
        return false
    end
    -- 只记下累计位移；拖动中不 PanningUpdate、不 setDirty
    self._drag_dx, self._drag_dy = dx, dy
    return true
end

-- 执行"释放时移动视图"：只移动垂直方向（左右归原生翻页）。
function ComicAssistant:commitDragMove(ges)
    local dy = self._drag_dy
    self._drag_dx, self._drag_dy = nil, nil
    if not dy and ges and ges.start_pos and ges.pos then
        dy = ges.pos.y - ges.start_pos.y
    end
    dy = dy or 0
    self:_diag("commitDragMove dy=" .. dy)
    if dy ~= 0 then
        -- 手指向下拖 → 视图内容下移 → visible_area 上移（取负号，与原生 PanningStart 一致）
        self.ui.view:PanningUpdate(0, -dy)
    end
end

function ComicAssistant:onDragPanRelease(ges)
    self._bottom_pull_fr_done = nil
    self:_diag("onDragPanRelease called, dy=" .. tostring(self._drag_dy))
    if not self:dragPanActive() then
        self._drag_dx, self._drag_dy = nil, nil
        return false
    end
    if self._drag_dy == nil then return false end -- 水平翻页手势，放行
    self:commitDragMove(ges)
    return true
end

-- 起点落在系统手势区（右侧旋转、顶/底菜单角区、底部配置角区）时放行原生，
-- 避免全屏拖动 zone 吞掉 activate_menu="swipe" 的顶部下拉菜单手势（186 实测坑）。
function ComicAssistant:skipSystemGestureZone(ges, tag)
    local p = ges.start_pos or ges.pos
    if not p then return false end
    local right = G_defaults and G_defaults:readSetting("DSWIPE_ZONE_RIGHT_EDGE")
    if inRatioZone(p.x, p.y, right) then
        self:_diag(tag .. ": skip right edge (rotate)")
        return true
    end
    for _, key in ipairs({ "DTAP_ZONE_MENU", "DTAP_ZONE_MENU_EXT",
                           "DTAP_ZONE_CONFIG", "DTAP_ZONE_CONFIG_EXT" }) do
        local z = G_defaults and G_defaults:readSetting(key)
        if inRatioZone(p.x, p.y, z) then
            self:_diag(tag .. ": skip menu corner " .. key)
            return true
        end
    end
    return false
end

-- Gestures 插件的四个长按角区手势（用户可分别绑定动作，如截图）。
-- 本插件的全屏 hold 屏蔽区在 DepGraph 里排在它们之前（本插件按路径字母序先初始化），
-- 若直接返回 true，角区手势永远收不到事件——所以命中已配置动作的角区时要放行。
local HOLD_CORNER_GESTURES = {
    "hold_top_left_corner", "hold_top_right_corner",
    "hold_bottom_left_corner", "hold_bottom_right_corner",
}

-- 触点是否落在「已配置动作的长按角区」内。完全按 Gestures 插件的判定条件来：
-- gestureAction 里 action_list 为 nil 或全局忽略角区长按（ignore_hold_corners）时不动手。
function ComicAssistant:holdGestureWillHandle(ges)
    if not ges or not ges.pos then return false end
    local gestures = self.ui.gestures
    local zones = self.ui._zones
    if not gestures or not gestures.gestures or not zones then return false end
    if gestures.ignore_hold_corners then return false end
    for _, id in ipairs(HOLD_CORNER_GESTURES) do
        if gestures.gestures[id] ~= nil then
            local z = zones[id]
            if z and z.gs_range and z.gs_range:match(ges) then
                return true
            end
        end
    end
    return false
end

-- 漫画分页文档下屏蔽系统长按选词/OCR 复制；返回 true 消费手势（不触发 ReaderHighlight）。
-- 但长按角区若在 KOReader 手势设置里绑定了动作（如截图），必须放行给 Gestures 插件。
function ComicAssistant:blockHold(ges)
    if not masterEnabled() or not self.ui.paging then return false end
    if self:holdGestureWillHandle(ges) then
        self:_diag("hold: let configured corner gesture run")
        return false
    end
    self:_diag("block system hold (OCR/text selection)")
    return true
end

function ComicAssistant:onDragSwipe(ges)
    if self:onSwipeFullRefresh(ges) then return true end
    self._bottom_pull_fr_done = nil
    self:_diag("onDragSwipe called")
    if not self:dragPanActive() then
        self._drag_dx, self._drag_dy = nil, nil
        return false
    end
    -- 若前面 pan 已经积累了位移（松手被判成 swipe 而非 pan_release），优先把这段位移落地，绝不丢弃。
    local pending_dy = self._drag_dy
    if pending_dy and math.abs(pending_dy) >= 15 then
        self:commitDragMove(ges)
        return true
    end
    self._drag_dx, self._drag_dy = nil, nil
    if self:skipSystemGestureZone(ges, "onDragSwipe") then return false end
    -- 方向分流：左右滑=翻页，放行原生；上下滑=拖动视图
    local sdx, sdy = gesDelta(ges)
    if not isVerticalSwipe(sdx, sdy) then
        self:_diag("onDragSwipe: horizontal → page turn")
        return false -- 放行原生翻页
    end
    self._drag_dy = sdy
    self:commitDragMove(ges)
    return true -- 消费垂直 swipe
end

-- 用 KOReader 官方 manual 模式 + kopt_zoom_factor 设置缩放比例。
-- 关键：不能用 "free" 模式——它不在官方 zoom_mode_to_genus 映射表里，
-- 旋转后 _updateConfigurable("free") 会把 zoom_mode_genus 置 nil，导致配置菜单崩溃；
-- 且 free 模式让 ReaderPaging:onGotoPageRel 跳过 pan_off，点击翻页失效。
-- 首次接管前记下系统缩放模式与比例，供竖屏恢复用。
-- 用 "koptlistener" 作为 orig，避免被 ReaderKoptListener:onSetZoomMode 当成用户设置记下来。
function ComicAssistant:captureSystemZoom(zooming)
    if G_reader_settings:readSetting(SETTING_SYSTEM_ZOOM_MODE) ~= nil then return end
    -- koptlistener.normal_zoom_mode 是 KOReader 官方维护的"非插件"缩放模式，比当前 zoom_mode 更准
    local kopt = self.ui.koptlistener
    local mode = (kopt and kopt.normal_zoom_mode) or zooming.zoom_mode or "pagewidth"
    G_reader_settings:saveSetting(SETTING_SYSTEM_ZOOM_MODE, mode)
    G_reader_settings:saveSetting(SETTING_SYSTEM_ZOOM_FACTOR,
        zooming.kopt_zoom_factor or zooming:getNumberOf("columns") or 1)
end

-- SetZoomPan 会先把 zooming.zoom_mode 设成目标值，导致随后的 SetZoomMode 因
-- "zoom_mode 未变" 跳过 setZoom()，view.state.zoom 停留在旧值（旋转时画面没撑满）。
-- 统一在改完模式/比例后强制 setZoom() 按新 dimen 重算，并整屏刷新。
-- 用 self.ui.dialog（ReaderUI 顶层 widget）标记重绘，避免额外多一次
-- RedrawCurrentPage→PageUpdate→recalculate 事件链。
function ComicAssistant:refreshZoomNow()
    local zooming = self.ui.zooming
    zooming:setZoom() -- 发 ZoomUpdate → ReaderView:onZoomUpdate → recalculate
    -- 不使用 "full"：设备上 full_refresh_count=1 + 多次 setDirty("full") 会排队多个
    -- 全屏 FLASH 刷新（每次 ~664ms），旋转一次黑闪两三次。用 "partial" 让 UIManager
    -- 的刷新队列合并区域，只做一次刷屏（full_refresh_count=1 时 partial 也会升为 full）。
    UIManager:setDirty(self.ui.dialog or "all", "partial")
end

function ComicAssistant:applyZoomFactor(factor)
    local zooming = self.ui.zooming
    factor = math.max(MIN_ZOOM, math.min(MAX_ZOOM, roundFactor(factor)))
    self:captureSystemZoom(zooming)
    -- 先切到 manual 模式（zoom_mode_genus=0，合法），并把比例一起带过去（无重绘）
    self.ui:handleEvent(Event:new("SetZoomPan", {
        zoom_mode = "manual",
        kopt_zoom_factor = factor,
    }, true))
    if zooming.zoom_mode ~= "manual" then
        self.ui:handleEvent(Event:new("SetZoomMode", "manual", "koptlistener"))
    end
    -- 不再发第二次带重绘的 SetZoomPan（它会多触发一次 RedrawCurrentPage/recalculate），
    -- 由 refreshZoomNow 统一 setZoom + 整屏重绘。
    self:refreshZoomNow()
    return factor
end

-- 旋转前预置目标缩放模式/比例（不触发 setZoom/recalculate）：
-- 原生 ReaderView:rotate 换方向时 SetDimensions → ReaderZooming:onSetDimensions → setZoom() 会算一次 zoom，
-- 预先写好 zoom_mode/kopt_zoom_factor 并同步 rotation，这一次 setZoom 就按记忆比例算出正确值，
-- 插件 onSetRotationMode 不再重复 SetZoomPan/SetZoomMode/setZoom（省掉 2~3 次 recalculate）。
function ComicAssistant:preapplyRotationZoom(mode)
    local zooming, view = self.ui.zooming, self.ui.view
    if not (zooming and view and self.ui.paging) or view.page_scroll then return false end
    local target_mode, target_factor
    if isLandscape(mode) then
        self:captureSystemZoom(zooming)
        target_factor = G_reader_settings:readSetting(SETTING_ZOOM_LANDSCAPE)
        if not target_factor then
            -- 未记忆过比例：用旋转后的屏幕尺寸与旋转角计算「一页两屏」默认比例
            -- （此时 Screen 尚未切换，临时换到 zooming 上算完再恢复；同时临时关闭 auto-bbox 扫描）
            local old_rot, old_dimen = zooming.rotation, zooming.dimen
            local conf = view.document and view.document.configurable
            local old_trim = conf and conf.trim_page
            if conf and old_trim ~= 3 and conf.text_wrap ~= 1 then conf.trim_page = 3 end
            local sw, sh = Screen:getWidth(), Screen:getHeight()
            zooming.dimen = { w = sh, h = sw }
            local ok, z = pcall(self.twoScreenFactor, self, zooming)
            zooming.rotation, zooming.dimen = old_rot, old_dimen
            if conf and old_trim ~= nil then conf.trim_page = old_trim end
            if ok then target_factor = z end
        end
        if not target_factor then return false end
        target_mode = "manual"
    else
        target_mode = G_reader_settings:readSetting(SETTING_SYSTEM_ZOOM_MODE)
        if not target_mode then return false end
        target_factor = G_reader_settings:readSetting(SETTING_SYSTEM_ZOOM_FACTOR)
            or zooming.kopt_zoom_factor or 1
    end
    target_factor = math.max(MIN_ZOOM, math.min(MAX_ZOOM, roundFactor(target_factor)))
    zooming.zoom_mode = target_mode
    zooming.kopt_zoom_factor = target_factor
    if zooming._updateConfigurable then pcall(zooming._updateConfigurable, zooming, target_mode) end
    view.zoom_mode = target_mode
    if self.ui.paging then self.ui.paging.zoom_mode = target_mode end
    local ds = self.ui.doc_settings
    if ds and ds.saveSetting then
        ds:saveSetting("zoom_mode", target_mode)
        ds:saveSetting("kopt_zoom_factor", target_factor)
    end
    local conf = view.document and view.document.configurable
    if conf and conf.zoom_factor ~= nil then conf.zoom_factor = target_factor end
    return true
end

-- 竖屏恢复系统缩放设置（orig="koptlistener" 不污染 normal_zoom_mode）
function ComicAssistant:restoreSystemZoom()
    local zooming = self.ui.zooming
    local mode = G_reader_settings:readSetting(SETTING_SYSTEM_ZOOM_MODE)
    if not mode then return end
    local factor = G_reader_settings:readSetting(SETTING_SYSTEM_ZOOM_FACTOR)
    self.ui:handleEvent(Event:new("SetZoomPan", {
        zoom_mode = mode,
        kopt_zoom_factor = factor or zooming.kopt_zoom_factor or 1,
    }, true))
    self.ui:handleEvent(Event:new("SetZoomMode", mode, "koptlistener"))
    self:refreshZoomNow()
end

-- 捏合(pinch)：转横屏 + 上下拼页；张开(spread)：恢复单页 + 转回竖屏
function ComicAssistant:onSpreadGesture(ges)
    if not masterEnabled() or not settingEnabled(SETTING_SPREAD) then return false end
    if not ((self.ui.paging or isPaginatedDoc(self.ui)) and self.ui.view and self.ui.view.document) then return false end
    local want_on = (ges.ges == "pinch")
    if self._spread_on == want_on then return true end -- 状态没变，吞掉避免误缩放
    self._spread_on = want_on
    -- 拼接态按整页尺寸定位，跳过每新页码的 getAutoBBox 光栅化扫描（实测每翻页 3 次 ~560ms）；
    -- 退出拼接恢复原值，不影响普通单页阅读的自动裁边。
    local conf = self.ui.view.document and self.ui.view.document.configurable
    if not conf then conf = {} ; self.ui.view.document.configurable = conf end
    if want_on then
        if self._spread_orig_trim == nil then self._spread_orig_trim = conf.trim_page end
        conf.trim_page = 3
    elseif self._spread_orig_trim ~= nil then
        conf.trim_page = self._spread_orig_trim
        self._spread_orig_trim = nil
    end
    self:_diag("spread pages " .. (want_on and "ON" or "OFF"))
    self:installSpreadHook()
    self:installPageTurnHook()
    -- 拼页由 drawSpreadPages 自己算 zoom；进入拼页前抓一次当前竖屏的系统缩放，
    -- 覆盖可能来自其它会话/横屏态的旧快照，确保退出拼页恢复竖屏时页宽准确，
    -- 不会因缩放误差导致一次翻页要点两次。
    if want_on and not isLandscape() and self.ui.zooming then
        G_reader_settings:delSetting(SETTING_SYSTEM_ZOOM_MODE)
        G_reader_settings:delSetting(SETTING_SYSTEM_ZOOM_FACTOR)
        self:captureSystemZoom(self.ui.zooming)
    end
    -- 拼页状态已设好，下面的旋转事件里 onSetRotationMode 会据此跳过缩放恢复；不改当前页码
    if want_on and not isLandscape() then
        self:rotateScreen(false) -- 竖 → 横（顺时针一档）
    elseif not want_on and isLandscape() then
        self:rotateScreen(true)  -- 横 → 竖（逆时针一档）
    else
        UIManager:setDirty(nil, "full")
    end
    return true
end

function ComicAssistant:onPinchZoom(ges)
    -- 拼页开关开启时，捏合/张开始终走跨页拼接（含拼页后的横屏状态）
    if masterEnabled() and settingEnabled(SETTING_SPREAD) then
        if not isLandscape() or self._spread_on then
            return self:onSpreadGesture(ges)
        end
    end
    -- 竖屏（拼页关闭）：回落原生双指
    if not isLandscape() then return false end
    if not masterEnabled() or not settingEnabled(SETTING_PINCH) then return false end
    -- 仅处理分页文档（漫画/PDF/图片）；EPUB 等流式文档回落给原生双指调字号
    if not (self.ui.paging and self.ui.zooming and self.ui.view) then return false end
    local zooming = self.ui.zooming
    local old_factor = zooming.kopt_zoom_factor or zooming:getNumberOf("columns")
    if not old_factor then return false end

    -- 缩放重绘会走 recalculate()，把 visible_area 重置到页首。
    -- 先记下视图中心在页面中的相对比例，缩放后按新 page_area 平移回原位置。
    local view = self.ui.view
    local cx, cy = 0.5, 0.5
    local va, pa = view.visible_area, view.page_area
    if va and pa and pa.w > 0 and pa.h > 0 then
        cx = (va.x + va.w / 2 - pa.x) / pa.w
        cy = (va.y + va.h / 2 - pa.y) / pa.h
    end

    local new_factor = roundFactor(old_factor + (ges.ges == "spread" and ZOOM_STEP or -ZOOM_STEP))
    self:applyZoomFactor(new_factor)

    va, pa = view.visible_area, view.page_area
    if va and pa then
        local dx = pa.x + cx * pa.w - (va.x + va.w / 2)
        local dy = pa.y + cy * pa.h - (va.y + va.h / 2)
        if dx ~= 0 or dy ~= 0 then
            view:PanningUpdate(dx, dy)
        end
    end

    G_reader_settings:saveSetting(SETTING_ZOOM_LANDSCAPE, new_factor)
    return true
end

-- 横屏"一页两屏"比例：manual 模式 zoom = zoom_w × factor，
-- 而 zoom_h 正是"一页一屏高"的 zoom，故 factor = 2 × zoom_h / zoom_w。
-- 这样原生翻页节奏就是：上半 → 下半 → 下一页（每次点击平移一屏）。
function ComicAssistant:twoScreenFactor(zooming)
    local _, zoom_w, zoom_h = zooming:getZoom(zooming.current_page or 1)
    if not zoom_w or not zoom_h or zoom_w <= 0 then return nil end
    return roundFactor(2 * zoom_h / zoom_w)
end

-- 横屏目标比例：优先用上次记忆值（双指微调过的），没有记忆值才回退到"一页两屏"默认。
function ComicAssistant:landscapeFactor(zooming)
    return G_reader_settings:readSetting(SETTING_ZOOM_LANDSCAPE)
        or self:twoScreenFactor(zooming)
end

-- 开书时若已是横屏，读设置里的旋转是直接方法调用不广播 SetRotationMode，
-- 插件收不到；故在 ReaderReady 时补一次横屏自适应。
-- 在 ReadSettings 之前介入：若当前文档是长条漫，直接把开书缩放/滚动参数改为分页 + pagewidth。
-- 这样避免首屏按 sidecar 里遗留的连续滚动(page_scroll=1)与行模式(rows)初始化（后者每次 getZoom 扫原图 bbox 耗时 5~6 秒）。
function ComicAssistant:onDocSettingsLoad(config, document)
    if not masterEnabled() or not settingEnabled(SETTING_WEBTOON) or not config or not document then return end
    if not (self.ui.paging and document.getPageDimensions) or (config:readSetting("kopt_text_wrap") or 0) == 1 then return end
    local n = document:getPageCount() or (document.info and document.info.number_of_pages) or 0
    if n <= 0 then return end
    -- 按书独立记忆（存本书 .sdr 的 comicassistant_wt_book），绝不读全局键跨书传染
    local remembered = config:readSetting("comicassistant_wt_book")
    local is_wt = remembered == true
    if remembered == nil then
        local last_p = tonumber(config:readSetting("last_page")) or 1
        local probes = { last_p, 1, math.max(1, math.floor(n / 2)) }
        for _, p in ipairs(probes) do
            if p >= 1 and p <= n then
                local ok, sz = pcall(document.getPageDimensions, document, p, 1, 0)
                if ok and sz and sz.w > 0 and (sz.h / sz.w) >= WEBTOON_MIN_ASPECT then
                    is_wt = true
                    break
                end
            end
        end
        config:saveSetting("comicassistant_wt_book", is_wt)
    end
    if not is_wt then return end
    self._wt_on = true
    self._wt_pages = nil
    self._wt_cur_page, self._wt_seg_idx, self._wt_pending_seg = nil, 1, nil
    config:saveSetting("kopt_page_scroll", 0)
    local z = self.ui.zooming
    local genus, type_ = z and z.mode_to_combo and z:mode_to_combo("pagewidth") or 3, 1
    config:saveSetting("zoom_mode", "pagewidth")
    config:saveSetting("kopt_zoom_mode_genus", genus or 3)
    config:saveSetting("kopt_zoom_mode_type", type_ or 1)
    config:saveSetting("normal_zoom_mode", "pagewidth")
    if self.ui.view then self.ui.view.hinting = false end
    self._preconfigured_webtoon = true
    logger.info("comicassistant: preconfigured webtoon paged/pagewidth before ReadSettings")
end

function ComicAssistant:onReaderReady()
    self:applyPanThreshold()
    if isPaginatedDoc(self.ui) and not (self.ui.paging and self.ui.paging._comicassistant_turn_hooked) then
        self:installSpreadHook()
        self:installPageTurnHook()
    end
    if masterEnabled() and settingEnabled(SETTING_WEBTOON) then
        if self._wt_on and self.ui.view then
            self.ui.view.page_scroll = false
            self:syncWebtoonHinting(true)
            UIManager:setDirty(self.ui.view.dialog or "all", "partial")
        else
            self:scheduleWebtoonInit()
        end
    end
    -- 拼页模式由 drawSpreadPages 自己算 zoom，跳过横屏缩放恢复
    if self._spread_on then return end
    if isLandscape() and self.ui.paging and self.ui.zooming and self.ui.view
       and masterEnabled() and settingEnabled(SETTING_PINCH) then
        local z = self:landscapeFactor(self.ui.zooming)
        if z then self:applyZoomFactor(z) end
    end
end

function ComicAssistant:onSetRotationMode(mode)
    -- 旋转时重算拖动阈值（横屏降低、竖屏恢复），不受缩放相关 early return 影响
    self:applyPanThreshold()
    -- 旋转广播时 ReaderZooming.rotation/dimen 可能尚未同步，setZoom() 会按旧方向算缩放；
    -- 先同步，避免竖屏恢复出横屏的 zoom 造成页宽误差、一页翻两次。
    local zooming = self.ui.zooming
    if zooming and zooming.dimen and self.ui.dimen then
        zooming.dimen = self.ui.dimen
    end
    -- 旋转前已预置缩放模式/比例（或分屏自管/无变化旋转）：不再重复 SetZoomPan/SetZoomMode/setZoom
    if self._rot_zoom_preapplied or self._rot_skip_zoom or self._rot_noop then
        self._rot_zoom_preapplied, self._rot_skip_zoom, self._rot_noop = nil, nil, nil
        return
    end
    -- 拼页模式由 drawSpreadPages 自己算 zoom，跳过缩放恢复
    if self._spread_on then return end
    -- 横屏用插件记忆比例，竖屏恢复系统缩放设置（仅限分页文档且双指缩放已启用）
    if not masterEnabled() or not settingEnabled(SETTING_PINCH) then return end
    if not (self.ui.paging and self.ui.zooming and self.ui.view) then return end
    if isLandscape(mode) then
        local z = self:landscapeFactor(self.ui.zooming)
        if z then self:applyZoomFactor(z) end
    else
        self:restoreSystemZoom()
    end
end

function ComicAssistant:initNative()
    if self.native then return true end
    self.native = loadNativeLib(self.path)
    if self.native then
        -- ca_denoise 是 0.2.0 新增符号：旧版 .so（softfp/x86_64 未重编时）没有它，
        -- dlsym 取不到会抛错，这里探测一次，取不到就回落到 Lua 路径。
        local ok = pcall(function() return self.native.ca_denoise end)
        self._native_denoise = ok and true or false
        logger.info("comicassistant: native helpers loaded"
            .. (self._native_denoise and "" or " (no ca_denoise, use lua denoise)"))
    end
    return self.native ~= nil
end

function ComicAssistant:autoGrayEnabled()
    return settingEnabled(SETTING_AUTO_GRAY)
end

function ComicAssistant:autoGrayStrength()
    local v = G_reader_settings:readSetting(SETTING_AUTO_GRAY_STRENGTH)
    if type(v) ~= "number" then return DEFAULT_AUTO_GRAY_STRENGTH end
    v = math.floor(v + 0.5)
    if v < 0 then return 0 elseif v > 100 then return 100 end
    return v
end

-- 实时自动灰度（黑场校正）：
-- 黑点 = KCC --autolevel 的暗部(0..63)众数，与暗部 8% 分位取较大者
-- （源图已有纯黑时众数为 0，KCC 算法会退化成无操作；用分位兜底让强度旋钮始终有效）。
-- p<=bp 压到 0，其余按 (p-bp)*255/(hi-bp) 拉伸到 255；低对比度页(hi-lo<159)跳过。
-- 强度用原图与结果线性插值。直接作用于目标 bb 的屏幕区域（8bit 灰度 BB），不污染 tile 缓存。
function ComicAssistant:applyAutoGrayRect(bb, x, y, w, h)
    if not self:autoGrayEnabled() then self:_agDiag("skip-disabled") return false end
    local strength = self:autoGrayStrength()
    if strength <= 0 then self:_agDiag("skip-strength0") return false end
    local data, stride, bx0, by0, rw, rh = physicalRegion(bb, x, y, w, h)
    if not data then
        self:_agDiag("skip-region", "type=" .. tostring(bb and bb.getType and bb:getType())
            .. " region=" .. tostring(x) .. "," .. tostring(y) .. "," .. tostring(w) .. "," .. tostring(h))
        return false
    end
    local bx1, by1 = bx0 + rw, by0 + rh
    local inverse = bb.getInverse and bb:getInverse() == 1
    if self.native then
        local ok = self.native.ca_auto_gray(data, stride, bx0, by0, rw, rh, strength, inverse and 1 or 0)
        self:_agDiag(ok ~= 0 and "applied-native" or "skip-native")
        return ok ~= 0
    end

    -- 直方图：隔 2 像素采样，墨色分布足够准且约 1/4 像素量
    local hist = {}
    for i = 0, 255 do hist[i] = 0 end
    for j = by0, by1 - 1, 2 do
        local row = data + stride * j
        for i = bx0, bx1 - 1, 2 do
            local v = row[i]
            if inverse then v = 255 - v end
            hist[v] = hist[v] + 1
        end
    end
    local lo, hi = 0, 255
    while lo < 255 and hist[lo] == 0 do lo = lo + 1 end
    while hi > 0 and hist[hi] == 0 do hi = hi - 1 end
    if hi - lo < 255 - 32 * 3 then
        self:_agDiag("skip-lowcontrast", "lo=" .. lo .. " hi=" .. hi)
        return false
    end
    -- 黑点①：暗部(0..63)出现最多的灰度；并列取更暗（与 h.index 一致）
    local bp, best = 0, -1
    for i = 0, 63 do
        if hist[i] > best then best = hist[i]; bp = i end
    end
    -- 黑点②：暗部 8% 分位（按累计像素数），源图已有纯黑时让黑场校正仍有效果
    local total, cum, target = 0, 0, 0
    for i = 0, 255 do total = total + hist[i] end
    target = total * 0.08
    local bp_tail = 255
    for i = 0, 255 do
        cum = cum + hist[i]
        if cum >= target then bp_tail = i; break end
    end
    if bp_tail > bp then bp = bp_tail end
    if hi <= bp then
        self:_agDiag("skip-hi<=bp", "hi=" .. hi .. " bp=" .. bp)
        return false
    end
    self:_agDiag("applied", "lo=" .. lo .. " hi=" .. hi .. " bp=" .. bp .. " s=" .. strength
        .. " phys=" .. bx0 .. "," .. by0 .. "," .. rw .. "," .. rh)

    local s = strength / 100
    local denom = hi - bp
    local lut = {}
    for r = 0, 255 do
        local d = inverse and (255 - r) or r -- 显示灰度（夜间模式反色）
        local target
        if d <= bp then
            target = 0
        else
            target = math.floor((d - bp) * 255 / denom + 0.5)
            if target > 255 then target = 255 end
        end
        local v = math.floor(d + (target - d) * s + 0.5)
        if v < 0 then v = 0 elseif v > 255 then v = 255 end
        lut[r] = inverse and (255 - v) or v
    end
    for j = by0, by1 - 1 do
        local row = data + stride * j
        for i = bx0, bx1 - 1 do
            row[i] = lut[row[i]]
        end
    end
    return true
end

function ComicAssistant:denoiseEnabled()
    return G_reader_settings:readSetting(SETTING_DENOISE) ~= false
end

-- 降噪两遍（默认关）：第二遍清掉第一遍后线条两侧 2px 内的残留噪点，耗时翻倍
function ComicAssistant:denoiseTwiceEnabled()
    return G_reader_settings:readSetting(SETTING_DENOISE_TWICE) == true
end

function ComicAssistant:denoiseStrength()
    local v = G_reader_settings:readSetting(SETTING_DENOISE_STRENGTH)
    if type(v) ~= "number" then return DEFAULT_DENOISE_STRENGTH end
    v = math.floor(v + 0.5)
    if v < 0 then return 0 elseif v > DENOISE_MAX then return DENOISE_MAX end
    return v
end

-- 实时降噪（保边 σ 滤波，3x3，可 1 或 2 遍）：
-- 每个像素只把「与中心差值 |n-c| <= DENOISE_T」的 8 邻域邻居纳入平均：
--   avg = round(sum / cnt)，out = c + (avg - c) * strength / 100
-- 平坦区邻居全收 → 去纸纹/颗粒/块状噪点；线条与网点跨边差值超阈值 → 被排除，边缘不糊；
-- 线性渐变上对称邻域均值 ≈ 中心 → 渐变与灰阶过渡原样保留；夜间反色下 |n-c| 不变，直接处理原始像素。
-- 边界行列保持原样（与锐化一致）。
function ComicAssistant:applyDenoiseRect(bb, x, y, w, h)
    if not self:denoiseEnabled() then return false end
    local strength = self:denoiseStrength()
    if strength <= 0 then return false end
    local data, stride, bx0, by0, rw, rh = physicalRegion(bb, x, y, w, h)
    if not data or rw < 3 or rh < 3 then return false end
    local passes = self:denoiseTwiceEnabled() and 2 or 1
    if self.native and self._native_denoise then
        self.native.ca_denoise(data, stride, bx0, by0, rw, rh, strength, passes)
        return true
    end
    local need = rw * rh
    local out = self._denoise_buf
    if not out or self._denoise_cap < need then
        out = ffi.new("uint8_t[?]", need)
        self._denoise_buf = out
        self._denoise_cap = need
    end
    local floor = math.floor
    local T, blend = DENOISE_T, strength
    if strength > 100 then
        T = DENOISE_T + floor((strength - 100) * (DENOISE_T_MAX - DENOISE_T) / 100)
        blend = 100
    end
    for _ = 1, passes do
        for r = 1, rh - 2 do
            local row = data + stride * (by0 + r) + bx0
            local up = row - stride
            local dn = row + stride
            local orow = out + rw * r
            for c = 1, rw - 2 do
                local cc = row[c]
                local sum, cnt = cc, 1
                local v = up[c - 1]; if v - cc <= T and cc - v <= T then sum = sum + v; cnt = cnt + 1 end
                v = up[c];         if v - cc <= T and cc - v <= T then sum = sum + v; cnt = cnt + 1 end
                v = up[c + 1];     if v - cc <= T and cc - v <= T then sum = sum + v; cnt = cnt + 1 end
                v = row[c - 1];    if v - cc <= T and cc - v <= T then sum = sum + v; cnt = cnt + 1 end
                v = row[c + 1];    if v - cc <= T and cc - v <= T then sum = sum + v; cnt = cnt + 1 end
                v = dn[c - 1];     if v - cc <= T and cc - v <= T then sum = sum + v; cnt = cnt + 1 end
                v = dn[c];         if v - cc <= T and cc - v <= T then sum = sum + v; cnt = cnt + 1 end
                v = dn[c + 1];     if v - cc <= T and cc - v <= T then sum = sum + v; cnt = cnt + 1 end
                local avg = floor((sum + floor(cnt / 2)) / cnt)
                local d = avg - cc
                local vv
                if d >= 0 then
                    vv = cc + floor((d * blend + 50) / 100)
                else
                    vv = cc - floor((-d * blend + 50) / 100)
                end
                if vv < 0 then vv = 0 elseif vv > 255 then vv = 255 end
                orow[c] = vv
            end
        end
        for r = 1, rh - 2 do
            ffi.copy(data + stride * (by0 + r) + bx0 + 1, out + rw * r + 1, rw - 2)
        end
    end
    return true
end

function ComicAssistant:sharpenEnabled()
    return settingEnabled(SETTING_SHARPEN)
end

function ComicAssistant:sharpenLevel()
    local lv = G_reader_settings:readSetting(SETTING_SHARPEN_LEVEL)
    if type(lv) == "number" and lv >= 1 and lv <= #SHARPEN_LEVELS then
        return math.floor(lv + 0.5)
    end
    -- 迁移旧设置：把旧的百分比收敛到最近挡位
    local v = G_reader_settings:readSetting(SETTING_SHARPEN_STRENGTH)
    if type(v) == "number" then
        local best, best_diff = 1, math.huge
        for i, pct in ipairs(SHARPEN_LEVELS) do
            local diff = math.abs(v - pct)
            if diff < best_diff then best, best_diff = i, diff end
        end
        return best
    end
    return DEFAULT_SHARPEN_LEVEL
end

function ComicAssistant:sharpenStrength()
    return SHARPEN_LEVELS[self:sharpenLevel()]
end

-- 实时锐化（3x3 十字 unsharp）：
-- out = c + a*(c - (l+r+u+d)/4)，强度 s 映射 a = s/64（100% ≈ 1.56，200% ≈ 3.1，500% ≈ 7.8）。
-- 整数实现：out = c + (d*s + 128) >> 8，clamp 查表；上限 500%（NEON 用 int32 乘避免溢出）。
-- 该运算对反色（夜间模式）线性等价，可直接处理原始像素；边界行列保持原样。
function ComicAssistant:applySharpenRect(bb, x, y, w, h)
    if not self:sharpenEnabled() then return false end
    local strength = self:sharpenStrength()
    if strength <= 0 then return false end
    local data, stride, bx0, by0, rw, rh = physicalRegion(bb, x, y, w, h)
    if not data or rw < 3 or rh < 3 then return false end
    if self.native then
        self.native.ca_sharpen(data, stride, bx0, by0, rw, rh, strength)
        return true
    end
    local need = rw * rh
    local out = self._sharpen_buf
    if not out or self._sharpen_cap < need then
        out = ffi.new("uint8_t[?]", need)
        self._sharpen_buf = out
        self._sharpen_cap = need
    end
    local clamp = SHARPEN_CLAMP
    for r = 1, rh - 2 do
        local row = data + stride * (by0 + r) + bx0
        local up = row - stride
        local dn = row + stride
        local orow = out + rw * r
        for c = 1, rw - 2 do
            local cc = row[c]
            local d = 4 * cc - row[c - 1] - row[c + 1] - up[c] - dn[c]
            orow[c] = clamp[cc + bit.arshift(d * strength + 128, 8) + 2048]
        end
    end
    for r = 1, rh - 2 do
        ffi.copy(data + stride * (by0 + r) + bx0 + 1, out + rw * r + 1, rw - 2)
    end
    return true
end

function ComicAssistant:applyEnhanceDirect(bb, x, y, w, h)
    if not masterEnabled() then return false end
    local ag = self:autoGrayEnabled() and self:autoGrayStrength() or 0
    local sh = self:sharpenEnabled() and self:sharpenStrength() or 0
    if ag <= 0 and sh <= 0 then
        self:_agDiag("skip-disabled-direct")
        return false
    end
    local data, stride, bx0, by0, rw, rh = physicalRegion(bb, x, y, w, h)
    if not data then
        self:_agDiag("skip-region-direct")
        return false
    end
    local inverse = bb.getInverse and bb:getInverse() == 1
    if self.native then
        self.native.ca_enhance(data, stride, bx0, by0, rw, rh, ag, inverse and 1 or 0, sh)
        self:_agDiag("applied-cre-native", "ag=" .. ag .. " sh=" .. sh)
        return true
    end
    self:applyAutoGrayRect(bb, x, y, w, h)
    self:applySharpenRect(bb, x, y, w, h)
    return true
end

function ComicAssistant:applyEnhanceRect(bb, x, y, w, h)
    -- 缓存增强开启时 renderPage 返回的 tile 已增强，屏幕端再调会二次锐化/拉伸导致画面脏
    if self:cacheEnhanceEnabled() then return false end
    local ag = self:autoGrayEnabled() and self:autoGrayStrength() or 0
    local dn = self:denoiseEnabled() and self:denoiseStrength() or 0
    local sh = self:sharpenEnabled() and self:sharpenStrength() or 0
    if ag <= 0 and dn <= 0 and sh <= 0 then
        self:_agDiag("skip-disabled")
        return false
    end
    local data, stride, bx0, by0, rw, rh = physicalRegion(bb, x, y, w, h)
    if not data then
        self:_agDiag("skip-region")
        return false
    end
    local inverse = bb.getInverse and bb:getInverse() == 1
    local dn_passes = (dn > 0 and self:denoiseTwiceEnabled()) and 2 or 1
    if self.native then
        if dn > 0 and self._native_denoise then
            self.native.ca_denoise(data, stride, bx0, by0, rw, rh, dn, dn_passes)
        end
        self.native.ca_enhance(data, stride, bx0, by0, rw, rh, ag, inverse and 1 or 0, sh)
        self:_agDiag("applied-native", "ag=" .. ag .. " dn=" .. dn .. " sh=" .. sh)
        return true
    end
    if dn > 0 then self:applyDenoiseRect(bb, x, y, w, h) end
    self:applyAutoGrayRect(bb, x, y, w, h)
    self:applySharpenRect(bb, x, y, w, h)
end

function ComicAssistant:showAutoGrayStrengthDialog()
    local SpinWidget = require("ui/widget/spinwidget")
    local cur = self:autoGrayStrength()
    UIManager:show(SpinWidget:new{
        title_text = L("实时自动灰度强度", "Auto grayscale strength"),
        info_text = L("100% 为完整黑场校正效果；数值越小越接近原图；数值设置较大可能会加剧残影。", "100% applies full black-level correction; lower values stay closer to the original image. Larger values may increase ghosting."),
        value = cur,
        value_min = 0, value_max = 100, value_step = 5, value_hold_step = 10,
        default_value = DEFAULT_AUTO_GRAY_STRENGTH,
        unit = "%",
        ok_text = L("确定", "OK"),
        cancel_text = L("取消", "Cancel"),
        callback = function(widget)
            local v = widget and widget.value or cur
            G_reader_settings:saveSetting(SETTING_AUTO_GRAY_STRENGTH, v)
            if G_reader_settings.flush then G_reader_settings:flush() end
            self:refreshMainMenu()
            self:requestEnhanceRefresh()
        end,
    })
end

function ComicAssistant:showDenoiseStrengthDialog()
    local SpinWidget = require("ui/widget/spinwidget")
    local cur = self:denoiseStrength()
    UIManager:show(SpinWidget:new{
        title_text = L("实时降噪强度", "Denoise strength"),
        info_text = L("0–100%：只平均与中心灰度差 ≤ 24 的邻居，数值越大混合越彻底；100–200%：保持满混合，同时把差值门限从 24 逐步放宽到 48，可清掉文字边缘更淡的压缩噪点/伪影。0% 等同关闭。",
            "0-100%: averages neighbours within ±24 gray levels of the centre, higher blends more. 100-200%: keeps a full blend and widens the gate from 24 up to 48, clearing fainter compression noise/halos around text. 0% equals off."),
        value = cur,
        value_min = 0, value_max = DENOISE_MAX, value_step = 5, value_hold_step = 10,
        default_value = DEFAULT_DENOISE_STRENGTH,
        unit = "%",
        ok_text = L("确定", "OK"),
        cancel_text = L("取消", "Cancel"),
        callback = function(widget)
            local v = widget and widget.value or cur
            G_reader_settings:saveSetting(SETTING_DENOISE_STRENGTH, v)
            if G_reader_settings.flush then G_reader_settings:flush() end
            self:refreshMainMenu()
            self:requestEnhanceRefresh()
        end,
    })
end

function ComicAssistant:showSharpenLevelDialog()
    local SpinWidget = require("ui/widget/spinwidget")
    local cur = self:sharpenLevel()
    UIManager:show(SpinWidget:new{
        title_text = L("实时锐化强度", "Sharpening strength"),
        info_text = L("10 挡：50% ~ 500%，每挡 +50%；100% ≈ 1.56 倍，500% ≈ 7.8 倍。墨水屏上 150-250% 通常较合适。",
            "10 levels: 50% to 500%, +50% per level; 100% ≈ 1.56x, 500% ≈ 7.8x. 150-250% usually works well on e-ink."),
        value_index = cur,
        value_table = SHARPEN_LEVELS,
        default_value = DEFAULT_SHARPEN_LEVEL,
        ok_text = L("确定", "OK"),
        cancel_text = L("取消", "Cancel"),
        callback = function(widget)
            local lv = widget and widget.value_index or cur
            G_reader_settings:saveSetting(SETTING_SHARPEN_LEVEL, lv)
            G_reader_settings:saveSetting(SETTING_SHARPEN_STRENGTH, SHARPEN_LEVELS[lv])
            if G_reader_settings.flush then G_reader_settings:flush() end
            self:refreshMainMenu()
            self:requestEnhanceRefresh()
        end,
    })
end

function ComicAssistant:showAbout()
    local InfoMessage = require("ui/widget/infomessage")
    local meta = dofile(self.path .. "/_meta.lua")
    UIManager:show(InfoMessage:new{
        title_text = L("关于漫画助手", "About Comic Assistant"),
        show_icon = false,
        text = string.format("%s v%s\n\n%s\n\nhttps://github.com/eznas/comicassistant.koplugin",
            L("漫画助手", "Comic Assistant"), meta.version,
            L("漫画阅读辅助插件：支持画质增强（自动灰度/锐化）、手势跨页拼接、长条漫自动分屏、屏幕旋转与横屏缩放拖动；兼容漫画格式：AZW/AZW3/EPUB/MOBI 纯图漫画用 PDF/CBZ 引擎打开。纯运行时实现，不修改系统文件。",
              "Comic reading assistant: image enhancement (auto grayscale/sharpening), gesture spread stitching, webtoon auto-split, screen rotation and landscape zoom/pan; image-comic formats: AZW/AZW3/EPUB/MOBI pure-image comics open with the PDF/CBZ engine. Runs at runtime; modifies no system files.")),
    })
end

-- 右侧旋转统一开关：新键未设置时兼容旧键（任一为显式 false 则视为关），默认开
function ComicAssistant:rotateEdgeEnabled()
    local v = G_reader_settings:readSetting("comicassistant_rotate_edge")
    if v ~= nil then return v == true end
    return G_reader_settings:readSetting(SETTING_ROTATE_DOWN) ~= false
       and G_reader_settings:readSetting(SETTING_ROTATE_UP) ~= false
end

function ComicAssistant:addToMainMenu(menu_items)
    -- 与极速翻页一致：主菜单项自带复选框，点左侧方框直接开关；
    -- 点文字进子菜单（不再单独占一行「启用漫画助手」）。
    menu_items.comicassistant = {
        text = L("漫画助手", "Comic Assistant"),
        sorting_hint = "tools",
        checked_func = function() return masterEnabled() end,
        checkmark_callback = function()
            self:toggleSetting(SETTING_MASTER)
        end,
        help_text = L("点左侧方框启用/关闭漫画助手；关闭后所有手势、画质增强与缓存均不生效。点文字进入设置子菜单。",
            "Tap the left checkbox to enable/disable Comic Assistant; when off, all gestures, image enhancement and caching are inactive. Tap the text to open the settings submenu."),
        sub_item_table = {
            {
                text = L("实时自动灰度（黑场校正）", "Real-time auto grayscale (black-level correction)"),
                help_text = L("按 KCC autolevel 算法对每页实时计算黑点（暗部众数与暗部 8% 分位取较大者），把发灰的墨色拉成纯黑并增强对比。仅在漫画/PDF 等分页文档的分页模式生效；每次翻页/重绘都会重新计算。",
                    "Computes the black point per page using the KCC autolevel algorithm (max of the dark-tone mode and the 8th percentile) to turn washed-out ink into pure black and improve contrast. Only applies to paginated documents (CBZ/PDF, etc.) in paged mode; recomputed on every page turn or redraw."),
                checked_func = function() return self:autoGrayEnabled() end,
                callback = function() self:toggleSetting(SETTING_AUTO_GRAY) end,
            },
            {
                text_func = function()
                    return string.format(L("实时自动灰度强度：%d%%", "Auto grayscale strength: %d%%"), self:autoGrayStrength())
                end,
                help_text = L("100% 为完整黑场校正效果；数值越小越接近原图；数值设置较大可能会加剧残影。", "100% applies full black-level correction; lower values stay closer to the original image. Larger values may increase ghosting."),
                keep_menu_open = true,
                callback = function() self:showAutoGrayStrengthDialog() end,
            },
            {
                text = L("实时降噪（压缩伪影/噪点）", "Real-time denoise (compression artifacts / noise)"),
                help_text = L("对每页做 3x3 保边 σ 滤波（放在灰度与锐化之前）：只平均与中心差值 ≤24 的邻居，平坦区去纸纹、颗粒与块状噪点，线条与网点跨边不参与平均；线性渐变保持不变。仅在漫画/PDF 等分页文档的分页模式生效。",
                    "Applies a 3x3 edge-preserving sigma filter per page (before grayscale and sharpening): only neighbours within ±24 gray levels of the centre are averaged, so flat areas lose grain, speckle and blocking noise while lines and screentones are excluded across edges; linear gradients are preserved. Only applies to paginated documents (CBZ/PDF, etc.) in paged mode."),
                checked_func = function() return self:denoiseEnabled() end,
                callback = function() self:toggleSetting(SETTING_DENOISE) end,
            },
            {
                text_func = function()
                    return string.format(L("实时降噪强度：%d%%", "Denoise strength: %d%%"), self:denoiseStrength())
                end,
                help_text = L("0% 等同关闭；100% 完全取合格邻居（±24）的均值；100% 以上保持满混合并把差值门限放宽至最多 ±48，可清掉文字边缘更淡的压缩伪影。默认 40%；线条偏细的作品可降到 25-30%。",
                    "0% equals off; 100% fully replaces the centre with the mean of qualifying neighbours (±24). Above 100% the blend stays full while the gate widens up to ±48, clearing fainter compression artifacts around text. Default 40%; drop to 25-30% for very fine line work."),
                keep_menu_open = true,
                callback = function() self:showDenoiseStrengthDialog() end,
            },
            {
                text = L("降噪两遍（清除线条旁残留脏边）", "Denoise twice (clear residual halos near lines)"),
                help_text = L("对每页连续做两遍 3x3 保边 σ 滤波：线条两侧 2px 内的残留噪点由第二遍清掉，代价是耗时翻倍（约多 120ms/页），极细的线和小字会略软。需开启上方「实时降噪」才生效。默认为关。",
                    "Runs the 3x3 edge-preserving sigma filter twice per page: the second pass removes the residual noise left within 2px of lines, at twice the cost (about +120 ms/page); very fine lines and small text soften slightly. Requires 'Real-time denoise' above. Off by default."),
                checked_func = function() return self:denoiseTwiceEnabled() end,
                callback = function() self:toggleSetting(SETTING_DENOISE_TWICE) end,
            },
            {
                text = L("实时锐化（线条增强）", "Real-time sharpening (line enhancement)"),
                help_text = L("对每页做 3x3 锐化（unsharp），增强线条与网点边缘。实时计算在 186 上约 120ms/页；仅在漫画/PDF 等分页文档的分页模式生效。",
                    "Applies a 3x3 unsharp mask per page to sharpen lines and halftone edges. About 120 ms/page on Kobo 186; only applies to paginated documents (CBZ/PDF, etc.) in paged mode."),
                checked_func = function() return self:sharpenEnabled() end,
                callback = function() self:toggleSetting(SETTING_SHARPEN) end,
            },
            {
                text_func = function()
                    return string.format(L("实时锐化强度：%d%%（%d/10 挡）", "Sharpening strength: %d%% (%d/10 levels)"), self:sharpenStrength(), self:sharpenLevel())
                end,
                help_text = L("10 挡：50% ~ 500%，每挡 +50%；100% ≈ 1.56 倍，500% ≈ 7.8 倍。墨水屏上 150-250% 通常较合适。",
                    "10 levels: 50% to 500%, +50% per level; 100% ≈ 1.56x, 500% ≈ 7.8x. 150-250% usually works well on e-ink."),
                keep_menu_open = true,
                callback = function() self:showSharpenLevelDialog() end,
            },
            {
                text = L("长条漫自动检测分屏", "Webtoon long-strip auto split"),
                help_text = L("打开长条漫（超高竖图、韩漫条漫）时自动检测，按白缝与墨量动态规划切成整屏页，翻页依次显示各段（算法与 zip2cbz 长条漫裁剪一致）。关闭后恢复原生整页显示。",
                    "Automatically detects long-strip (webtoon) pages and splits them into screen-sized segments at white gaps using dynamic programming (same algorithm as zip2cbz). Pages turn segment by segment. Turn off to restore normal page display."),
                checked_func = function() return settingEnabled(SETTING_WEBTOON) end,
                callback = function() self:toggleSetting(SETTING_WEBTOON) end,
            },
            {
                text_func = function()
                    return string.format(L("分屏系数设定（最小 %d%% / 最大 %d%%）", "Split coefficients (min %d%% / max %d%%)"),
                        self:webtoonMinCoef(), self:webtoonMaxCoef())
                end,
                help_text = L("长条漫每段高度范围：最短 = 屏幕可视高度 × 最小系数（25-75%，默认 50%），最长 = 屏幕可视高度 × 最大系数（100-300%，默认 125%）。点开分别设置。",
                    "Webtoon segment height range: min = viewport height × min coefficient (25-75%, default 50%), max = viewport height × max coefficient (100-300%, default 125%)."),
                sub_item_table = {
                    {
                        text_func = function()
                            return string.format(L("最小分屏系数：%d%%", "Minimum split coefficient: %d%%"), self:webtoonMinCoef())
                        end,
                        keep_menu_open = true,
                        callback = function() self:showWebtoonMinCoefDialog() end,
                    },
                    {
                        text_func = function()
                            return string.format(L("最大分屏系数：%d%%", "Maximum split coefficient: %d%%"), self:webtoonMaxCoef())
                        end,
                        keep_menu_open = true,
                        callback = function() self:showWebtoonMaxCoefDialog() end,
                    },
                },
            },
            {
                text = L("对当前文档重新检测分屏", "Re-detect long-strip for current doc"),
                keep_menu_open = false,
                callback = function()
                    self._wt_pages = {}
                    self._wt_on = false
                    self:tryAutoWebtoon()
                end,
            },
            {
                text = L("漫画手势选项", "Gesture options"),
                help_text = L("集中管理所有手势操作：边缘滑动旋转、双指缩放、单指拖动、捏合拼接、下拉全屏刷新等，点进入子菜单。",
                    "All gesture options in one place: edge-swipe rotate, pinch zoom, drag pan, spread stitching, pull-down refresh, etc."),
                sub_item_table = {
                    {
                        text = L("右侧上/下拉：旋转屏幕", "Right-edge swipe up/down: rotate screen"),
                        help_text = L("在屏幕右侧边缘下拉逆时针旋转屏幕、上拉顺时针旋转屏幕。",
                            "Pull down on the right edge to rotate counter-clockwise, pull up to rotate clockwise."),
                        checked_func = function() return self:rotateEdgeEnabled() end,
                        callback = function()
                            G_reader_settings:saveSetting("comicassistant_rotate_edge", not self:rotateEdgeEnabled())
                            self:refreshMainMenu()
                        end,
                    },
                    {
                        text = L("横屏双指扩大/缩小：缩放页面（记忆横屏比例）", "Landscape pinch zoom: zoom page (remembers landscape level)"),
                        help_text = L("仅在横屏、漫画/PDF 等分页文档生效；旋转回横屏时自动恢复记忆的横屏比例，切回竖屏则恢复系统原本的缩放设置（如适应整页）。",
                            "Only applies in landscape mode to paginated documents (CBZ/PDF, etc.); restores the remembered landscape zoom level when rotating back to landscape and restores the original system setting (e.g. fit page) when returning to portrait."),
                        checked_func = function() return settingEnabled(SETTING_PINCH) end,
                        callback = function() self:toggleSetting(SETTING_PINCH) end,
                    },
                    {
                        text = L("横屏单指拖动：移动视图（松手刷新）", "Landscape single-finger drag: pan view (refresh on release)"),
                        help_text = L("仅在横屏、分页文档的分页模式生效；拖动过程中不刷新屏幕，松手时一次性移动视图并刷新，以适应墨水屏。连续滚动模式下不接管，回落原生行为。",
                            "Only applies in landscape mode to paginated documents in paged mode; no redraw during the drag, with a single pan and refresh on release for e-ink. In continuous scrolling mode, native behavior is kept."),
                        checked_func = function() return settingEnabled(SETTING_DRAG_PAN) end,
                        callback = function() self:toggleSetting(SETTING_DRAG_PAN) end,
                    },
                    {
                        text = L("捏合：转横屏跨页拼接", "Pinch: switch to landscape and stitch spread"),
                        help_text = L("分页文档中双指捏合：保持当前页不变并转横屏，当前页与前一页去白边无缝拼接（翻页一次一对；具体左右顺序由下方「阅读顺序」决定）；双指张开：恢复单页并转回竖屏。仅对 CBZ/PDF 等分页文档生效。",
                            "Pinch in on a paginated document: rotate to landscape and seamlessly stitch the current and previous pages after trimming white margins (one spread per page turn; left/right order set by Reading order below). Spread fingers: return to a single page in portrait. Only applies to paginated documents (CBZ/PDF, etc.)."),
                        checked_func = function() return settingEnabled(SETTING_SPREAD) end,
                        callback = function() self:toggleSetting(SETTING_SPREAD) end,
                    },
                    {
                        text_func = function()
                            return L("阅读顺序：", "Reading order: ") ..
                                (self:spreadOrder() == "rtl"
                                    and L("从右往左（日漫）", "Right to left (Japanese manga)")
                                    or L("从左往右", "Left to right"))
                        end,
                        help_text = L("决定捏合拼接时两页的位置：从右往左＝前一页在右、当前页在左（先读右后读左）；从左往右＝前一页在左、当前页在右（先读左后读右）。点击立即切换并保持菜单打开。",
                            "Sets the page positions when stitching spreads: right to left = previous page on the right, current page on the left; left to right = previous page on the left, current page on the right. Tap to switch immediately without closing the menu."),
                        keep_menu_open = true,
                        callback = function(touch_menu)
                            G_reader_settings:saveSetting(SETTING_SPREAD_ORDER, self:spreadOrder() == "rtl" and "ltr" or "rtl")
                            if touch_menu and touch_menu.updateItems then
                                touch_menu:updateItems()
                            else
                                self:refreshMainMenu()
                            end
                            -- 菜单还开着，只标记待全刷，等用户关闭菜单时统一刷干净
                            if self._spread_on then self._pending_enhance_refresh = true end
                        end,
                    },
                    {
                        text = L("屏幕下方 1/5 下拉全屏刷新", "Bottom 1/5 pull-down full refresh"),
                        help_text = L("在屏幕下方 1/5 区域向下滑动，强制全屏刷新清除墨水屏残影；右侧边缘下拉仍为旋转，互不冲突。",
                            "Swipe down in the bottom 1/5 of the screen to force a full refresh and clear e-ink ghosting; right-edge pull-down still rotates and does not conflict."),
                        checked_func = function() return settingEnabled(SETTING_SWIPE_FULL_REFRESH) end,
                        callback = function() self:toggleSetting(SETTING_SWIPE_FULL_REFRESH) end,
                    },
                },
            },
            {
                text = L("兼容漫画格式（AZW/AZW3/EPUB/MOBI 用 CBZ 引擎打开）", "Image-comic formats (open AZW/AZW3/EPUB/MOBI with the CBZ engine)"),
                help_text = L("纯图漫画（AZW/AZW3/EPUB/MOBI）不再走文字排版引擎：打开时提取图片转成缓存 CBZ，用 PDF/CBZ 引擎渲染，对比度、白色阈值、去水印等分页文档的操作全部可用，拼页/分屏/画质增强也直接生效。首次打开需要转换（耗时与文件大小成正比，缓存约等于原书大小，在 koreader/cache/comicassistant/bridge），之后秒开。出版方漫画里夹带的文字页（目录、版权页、章节标题）用文字引擎排成图片，保留在原来的位置。文字书自动回落原来的引擎。对某本书要强制转换或排除：文件浏览器长按 →「打开方式」选「漫画助手：兼容漫画」或原引擎。修改后对下次打开的书生效。",
                    "Pure-image comics (AZW/AZW3/EPUB/MOBI) no longer go through the text layout engine: on open, the images are extracted into a cached CBZ and rendered by the PDF/CBZ engine, so every paginated-document option (contrast, white threshold, dewatering, ...) works, as do spread stitching, webtoon split and image enhancement. The first open converts the book (time scales with file size; the cache is about the size of the book and lives in koreader/cache/comicassistant/bridge), later opens are instant. Text pages inside such comics (TOC, copyright, chapter titles) are laid out by the text engine and kept in place as image pages. Text books fall back to the original engine automatically. To force or exclude a single book: long-press it in the file browser, Open with, and pick Comic Assistant: image-comic bridge or the original engine. Takes effect on the next book you open."),
                checked_func = function() return G_reader_settings:readSetting(SETTING_COMPAT_FORMATS) ~= false end,
                callback = function()
                    G_reader_settings:saveSetting(SETTING_COMPAT_FORMATS, G_reader_settings:readSetting(SETTING_COMPAT_FORMATS) == false)
                end,
            },
            {
                text = L("关于", "About"),
                separator = true,
                callback = function() self:showAbout() end,
            },
        },
    }
    -- 13 项（含手势子菜单）一页内显示完，不分页
    menu_items.comicassistant.sub_item_table.max_per_page = 15
end

function ComicAssistant:toggleSetting(key)
    local enabled = DEFAULT_OFF_SETTINGS[key]
        and G_reader_settings:readSetting(key) == true
        or (not DEFAULT_OFF_SETTINGS[key] and settingEnabled(key))
    G_reader_settings:saveSetting(key, not enabled)
    local ds = self.ui and self.ui.doc_settings
    if key == SETTING_WEBTOON then
        self._wt_pages = {}
        self._wt_cur_page, self._wt_seg_idx, self._wt_pending_seg = nil, 1, nil
        if not enabled then
            self._wt_on = false
            self:syncWebtoonHinting(false)
            if ds then ds:saveSetting("comicassistant_wt_book", false) end
        else
            if not self:tryAutoWebtoon() and ds then
                ds:saveSetting("comicassistant_wt_book", false)
            end
        end
        UIManager:setDirty(self.ui.view and self.ui.view.dialog or "all", "partial")
    end
    if key == SETTING_MASTER then
        if not masterEnabled() then
            self._wt_on = false
            self:syncWebtoonHinting(false)
        elseif settingEnabled(SETTING_WEBTOON) and not self._wt_on then
            self:scheduleWebtoonInit()
        end
    end
    if key == SETTING_DRAG_PAN or key == SETTING_MASTER then
        self:applyPanThreshold()
    end
    if key == SETTING_MASTER or key == SETTING_AUTO_GRAY
        or key == SETTING_DENOISE or key == SETTING_DENOISE_TWICE or key == SETTING_SHARPEN then
        self:refreshMainMenu()
        self:requestEnhanceRefresh()
    end
end

return ComicAssistant
