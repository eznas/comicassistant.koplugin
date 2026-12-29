--[[--
漫画助手 (comicassistant)

- 屏幕右侧边缘下拉/上拉：顺时针/逆时针旋转屏幕（任何界面可用）
- 双指扩大/缩小：仅在横屏缩放漫画/PDF 等分页文档（原生 manual 模式 + zoom_factor），
  只记忆横屏比例，旋转回横屏时自动恢复；竖屏时双指手势回落给原生行为
- 横屏单指拖动：移动视图位置，拖动中不刷新（墨水屏特性），松手时一次性刷新；
  竖屏/流式文档回落原生行为
- 菜单可分别开关上述手势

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
local SETTING_MASTER = "comicassistant_master"
local SETTING_SWIPE_FULL_REFRESH = "comicassistant_swipe_full_refresh"
-- 默认关闭的开关（其余开关默认开启；下拉全刷默认开）
local DEFAULT_OFF_SETTINGS = {
    [SETTING_AUTO_GRAY] = true,
    [SETTING_SHARPEN] = true,
}
-- 记录插件接管前的系统缩放设置（竖屏恢复用）
local SETTING_SYSTEM_ZOOM_MODE = "comicassistant_system_zoom_mode"
local SETTING_SYSTEM_ZOOM_FACTOR = "comicassistant_system_zoom_factor"

local MIN_ZOOM = 0.1
local MAX_ZOOM = 10
local ZOOM_STEP = 0.1
local DEFAULT_PAN_THRESHOLD = 30 -- dp，横屏拖动触发阈值（原生 35dp）
local DEFAULT_AUTO_GRAY_STRENGTH = 100 -- 百分比，100 = KCC autolevel 完整效果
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
    self:installPageTurnHook()
    self:installMenuCloseHook()
    self:installRenderPageHook()
    if self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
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
    local sh = self:sharpenEnabled() and self:sharpenStrength() or 0
    return "ca|" .. ag .. "|" .. sh .. "|" .. (inv or 0)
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
    local sh = self:sharpenEnabled() and self:sharpenStrength() or 0
    if ag <= 0 and sh <= 0 then
        return orig(d, pageno, rect, zoom, rotation, gamma, saturation, hinting)
    end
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
        self.native.ca_enhance(ffi.cast(UINT8P, copy.data), tonumber(copy.stride),
            0, 0, w, h, ag, inverse and 1 or 0, sh)
    else
        self:applyEnhanceRect(copy, 0, 0, w, h)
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
    local n = self.ui.paging.number_of_pages or 0
    if n <= 0 then n = 999999 end
    local target = diff > 0 and (cur + 2) or (cur - 2)
    -- 从右页 cur=2 往前退一对应到 cur=1 的「(空,1)」视图，保持不重复读页
    if target < 1 then target = 1 end
    if target > n then target = n end
    return target
end

function ComicAssistant:installPageTurnHook()
    local paging = self.ui.paging
    if not paging or paging._comicassistant_turn_hooked then return end
    local orig = paging.onGotoViewRel
    paging._comicassistant_orig_onGotoViewRel = orig
    paging._comicassistant_turn_hooked = true
    local plugin = self
    paging.onGotoViewRel = function(p, diff, no_page_turn)
        if plugin:spreadActive() and type(diff) == "number" and diff ~= 0 then
            local target = plugin:spreadTurnTarget(p.current_page, diff)
            p:setPagePosition(target, 0)
            if target == p.current_page then
                if plugin.ui.handleEvent then
                    plugin.ui:handleEvent(Event:new("PageUpdate", p.current_page))
                end
            else
                p:_gotoPage(target)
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
    if not view or view._comicassistant_spread_hooked then return end
    local orig = view.drawSinglePage
    view._comicassistant_orig_drawSinglePage = orig
    view._comicassistant_spread_hooked = true
    local plugin = self
    view.drawSinglePage = function(v, bb, x, y)
        if plugin:spreadActive() and v.document then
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

function ComicAssistant:spreadActive()
    return masterEnabled() and settingEnabled(SETTING_SPREAD)
        and self._spread_on
        and isLandscape()   -- 拼页时已自动切横屏
        and self.ui.paging and self.ui.view and self.ui.view.document
end

local function spreadPageCount(plugin)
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
    self:applyEnhanceRect(bb, px, py, w, h)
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

    -- 渲染整页到目标 zoom 并求墨迹裁剪框（drawPage 传同一 zoom 会命中同一 tile 缓存）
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
        -- 额外压掉靠近画面边缘的残余窄白边（最多再收 6% 宽）
        return crop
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
            doc:drawPage(bb, x0, y_l, cl, p_left_pg, z, rotation, gamma, saturation)
            doc:drawPage(bb, x0 + cl.w + GAP, y_r, cr, p_right_pg, z, rotation, gamma, saturation)
            self:applyEnhanceRect(bb, x0, math.min(y_l, y_r), cl.w + GAP + cr.w, math.max(cl.h, cr.h))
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
        doc:drawPage(bb, px, py, cl, cur, z, rotation, gamma, saturation)
        self:applyEnhanceRect(bb, px, py, cl.w, cl.h)
    end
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
                if ges.direction ~= "south" or not masterEnabled()
                   or not self:rotateEdgeEnabled() then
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
                if ges.direction ~= "north" or not masterEnabled()
                   or not self:rotateEdgeEnabled() then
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
    if not (self.ui.paging and self.ui.view) then return false end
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
    if not (self.ui.paging and self.ui.view) then return false end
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
    if not (self.ui.paging and self.ui.zooming and self.ui.view) then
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
    return math.abs(dy) > math.abs(dx)
end

function ComicAssistant:onDragPan(ges)
    if self:tryBottomPullFullRefresh(ges) then return true end
    if self:skipSystemGestureZone(ges, "onDragPan") then
        self._drag_dx, self._drag_dy = nil, nil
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

-- 漫画分页文档下屏蔽系统长按选词/OCR 复制；返回 true 消费手势（不触发 ReaderHighlight）。
function ComicAssistant:blockHold()
    if not masterEnabled() or not self.ui.paging then return false end
    self:_diag("block system hold (OCR/text selection)")
    return true
end

function ComicAssistant:onDragSwipe(ges)
    if self:onSwipeFullRefresh(ges) then return true end
    self._bottom_pull_fr_done = nil
    self:_diag("onDragSwipe called")
    if not self:dragPanActive() then return false end
    if self:skipSystemGestureZone(ges, "onDragSwipe") then return false end
    -- 方向分流：左右滑=翻页，放行原生；上下滑=拖动视图
    local sdx, sdy = gesDelta(ges)
    self._drag_dx, self._drag_dy = nil, nil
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
    if not (self.ui.paging and self.ui.view and self.ui.view.document) then return false end
    local want_on = (ges.ges == "pinch")
    if self._spread_on == want_on then return true end -- 状态没变，吞掉避免误缩放
    self._spread_on = want_on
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
function ComicAssistant:onReaderReady()
    self:applyPanThreshold()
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
    if zooming and mode ~= nil then
        zooming.rotation = mode
    end
    if zooming and zooming.dimen and self.ui.dimen then
        zooming.dimen = self.ui.dimen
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
        logger.info("comicassistant: native helpers loaded")
    end
    return self.native ~= nil
end

function ComicAssistant:autoGrayEnabled()
    return G_reader_settings:readSetting(SETTING_AUTO_GRAY) == true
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

function ComicAssistant:sharpenEnabled()
    return G_reader_settings:readSetting(SETTING_SHARPEN) == true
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

function ComicAssistant:applyEnhanceRect(bb, x, y, w, h)
    -- 缓存增强开启时 renderPage 返回的 tile 已增强，屏幕端再调会二次锐化/拉伸导致画面脏
    if self:cacheEnhanceEnabled() then return false end
    local ag = self:autoGrayEnabled() and self:autoGrayStrength() or 0
    local sh = self:sharpenEnabled() and self:sharpenStrength() or 0
    if ag <= 0 and sh <= 0 then
        self:_agDiag("skip-disabled")
        return false
    end
    local data, stride, bx0, by0, rw, rh = physicalRegion(bb, x, y, w, h)
    if not data then
        self:_agDiag("skip-region")
        return false
    end
    local inverse = bb.getInverse and bb:getInverse() == 1
    if self.native then
        self.native.ca_enhance(data, stride, bx0, by0, rw, rh, ag, inverse and 1 or 0, sh)
        self:_agDiag("applied-native", "ag=" .. ag .. " sh=" .. sh)
        return true
    end
    self:applyAutoGrayRect(bb, x, y, w, h)
    self:applySharpenRect(bb, x, y, w, h)
end

function ComicAssistant:showAutoGrayStrengthDialog()
    local SpinWidget = require("ui/widget/spinwidget")
    local cur = self:autoGrayStrength()
    UIManager:show(SpinWidget:new{
        title_text = L("实时自动灰度强度", "Auto grayscale strength"),
        info_text = L("100% 为完整黑场校正效果；数值越小越接近原图。", "100% applies full black-level correction; lower values stay closer to the original image."),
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

function ComicAssistant:showSharpenLevelDialog()
    local SpinWidget = require("ui/widget/spinwidget")
    local cur = self:sharpenLevel()
    UIManager:show(SpinWidget:new{
        title_text = L("实时锐化强度", "Sharpening strength"),
        info_text = L("10 挡：50% ~ 500%，每挡 +50%；100% ≈ 1.56 倍，500% ≈ 7.8 倍。墨水屏上 200-350% 通常较合适。",
            "10 levels: 50% to 500%, +50% per level; 100% ≈ 1.56x, 500% ≈ 7.8x. 200-350% usually works well on e-ink."),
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
        text = string.format("%s v%s\n\n%s",
            L("漫画助手", "Comic Assistant"), meta.version,
            L("漫画阅读辅助插件：右侧边缘上下滑旋转、横屏双指缩放记忆、横屏单指拖动、捏合拼页、实时自动灰度黑场校正与 3x3 锐化（NEON 原生加速 + DocCache 增强页缓存）、屏幕下方 1/5 下拉全屏刷新。\n纯运行时实现，不修改系统文件。",
              "A comic reading assistant: right-edge swipe rotation, landscape pinch zoom memory, landscape single-finger drag, pinch-to-stitch spreads, real-time auto grayscale (black-level correction) and 3x3 sharpening (C/NEON native acceleration + DocCache enhanced-page cache), and bottom 1/5 pull-down full refresh.\nRuns entirely at runtime; modifies no system files.")),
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
                help_text = L("100% 为完整黑场校正效果；数值越小越接近原图。", "100% applies full black-level correction; lower values stay closer to the original image."),
                keep_menu_open = true,
                callback = function() self:showAutoGrayStrengthDialog() end,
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
                help_text = L("10 挡：50% ~ 500%，每挡 +50%；100% ≈ 1.56 倍，500% ≈ 7.8 倍。墨水屏上 200-350% 通常较合适。",
                    "10 levels: 50% to 500%, +50% per level; 100% ≈ 1.56x, 500% ≈ 7.8x. 200-350% usually works well on e-ink."),
                keep_menu_open = true,
                callback = function() self:showSharpenLevelDialog() end,
            },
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
            {
                text = L("关于", "About"),
                separator = true,
                callback = function() self:showAbout() end,
            },
        },
    }
    menu_items.comicassistant.sub_item_table.max_per_page = 12 -- 让 11 项在一页内全部显示，不分页
end

function ComicAssistant:toggleSetting(key)
    local enabled
    if key == SETTING_MASTER then
        enabled = masterEnabled()
    elseif DEFAULT_OFF_SETTINGS[key] then
        enabled = G_reader_settings:readSetting(key) == true
    else
        enabled = settingEnabled(key)
    end
    G_reader_settings:saveSetting(key, not enabled)
    if key == SETTING_DRAG_PAN or key == SETTING_MASTER then
        self:applyPanThreshold()
    end
    if key == SETTING_MASTER or DEFAULT_OFF_SETTINGS[key] then
        self:refreshMainMenu()
        self:requestEnhanceRefresh()
    end
end

return ComicAssistant
