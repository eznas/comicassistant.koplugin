-- 漫画助手自检：桩掉 KOReader 模块，验证横屏 0.1 步长缩放、视图位置保持、横屏记忆、开关与方向映射
-- 运行：luajit test_comicassistant.lua（在插件目录内）

local SAVED = { language = "zh_CN" } -- 菜单文案断言按中文界面，双语切换在末尾单独测
local SCREEN_MODE = 0

G_reader_settings = {
    readSetting = function(_, k) return SAVED[k] end,
    saveSetting = function(_, k, v) SAVED[k] = v end,
    delSetting = function(_, k) SAVED[k] = nil end,
}
local DEFAULT_ZONES = {
    DSWIPE_ZONE_RIGHT_EDGE = { x = 7 / 8, y = 0, w = 1 / 8, h = 1 },
    DTAP_ZONE_MENU = { x = 0, y = 0, w = 1, h = 1 / 8 },
    DTAP_ZONE_MENU_EXT = { x = 1 / 4, y = 0, w = 2 / 4, h = 1 / 5 },
    DTAP_ZONE_CONFIG = { x = 0, y = 7 / 8, w = 1, h = 1 / 8 },
    DTAP_ZONE_CONFIG_EXT = { x = 1 / 4, y = 4 / 5, w = 2 / 4, h = 1 / 5 },
}
G_defaults = {
    readSetting = function(_, key) return DEFAULT_ZONES[key] end,
}

local GD = { PAN_THRESHOLD = 35 }  -- 模拟 GestureDetector（原生 35dp）
local DEVICE_STUB = {
    screen = {
        getRotationMode = function() return SCREEN_MODE end,
        getDPI = function() return 160 end,
        getWidth = function() return 1000 end,
        getHeight = function() return 2000 end,
    },
    input = { gesture_detector = GD },
}
package.preload["device"] = function()
    return DEVICE_STUB
end
package.preload["ui/event"] = function()
    return { new = function(_, name, arg1, arg2) return { name = name, arg = arg1, arg2 = arg2, orig = arg2 } end }
end
local DIRTIES = {}
package.preload["ui/uimanager"] = function()
    return { setDirty = function(_, region, mode) DIRTIES[#DIRTIES + 1] = { region, mode } end }
end
package.preload["ui/geometry"] = function()
    return { new = function(_, o) return o or {} end }
end
package.preload["ui/widget/container/widgetcontainer"] = function()
    local WC = {}
    WC.__index = WC
    function WC:extend(o)
        o = o or {}
        o.__index = o
        return o
    end
    return WC
end
package.preload["logger"] = function()
    return { info = function() end, warn = function() end }
end
package.preload["gettext"] = function()
    return function(s) return s end
end

local ComicAssistant = dofile("main.lua")
local meta = dofile("_meta.lua")

assert(type(meta.version) == "string" and #meta.version > 0, "meta version missing")

-- 模拟 Geom：offsetWithin 把 visible_area 钳制在 page_area 内
local function offsetWithin(va, pa, dx, dy)
    va.x = va.x + dx
    va.y = va.y + dy
    if va.x < pa.x then va.x = pa.x end
    if va.y < pa.y then va.y = pa.y end
    if va.x + va.w > pa.x + pa.w then va.x = pa.x + pa.w - va.w end
    if va.y + va.h > pa.y + pa.h then va.y = pa.y + pa.h - va.h end
end

local function newInstance()
    local events = {}
    local pans = {}
    local zooming = {
        zoom = 1,
        kopt_zoom_factor = 1,
        zoom_overlap_h = 40,
        zoom_overlap_v = 40,
        zoom_mode = "contentwidth",
        getNumberOf = function() return 1 end,
        -- 模拟 getZoom 返回 zoom, zoom_w, zoom_h（一页一屏高 → 两屏 factor=2）
        getZoom = function() return nil, 1, 1 end,
        current_page = 1,
        setZoom = function(self) self.zoom_called = true end,
    }
    local draws = {}
    local doc = {
        getNextPage = function(_, p) return p < 10 and p + 1 or 0 end,
        getPrevPage = function(_, p) return p > 1 and p - 1 or 0 end,
        getPageCount = function() return 10 end,
        getPageDimensions = function(_, p, zoom) return { w = 800 * zoom, h = 1200 * zoom } end,
        drawPage = function(_, target, px, py, rect, pageno, zoom)
            draws[#draws + 1] = { px = px, py = py, w = rect.w, h = rect.h, page = pageno, zoom = zoom }
        end,
    }
    local view = {
        -- 初始：page 0..2000 宽，可视窗 0..800（中心在页首 20%）
        visible_area = { x = 0, y = 0, w = 800, h = 600 },
        page_area = { x = 0, y = 0, w = 2000, h = 2000 },
        page_scroll = false,
        dimen = { w = 800, h = 1200 },
        document = doc,
        state = { page = 1, zoom = 1, rotation = 0, gamma = 1, saturation = 1,
                  offset = { x = 0, y = 0 } },
        drawSinglePage = function() draws[#draws + 1] = { orig = true } end,  -- 桩，稍后由 installSpreadHook 包装
    }
    view._draws = draws
    function view:PanningUpdate(dx, dy)
        pans[#pans + 1] = { dx, dy }
        offsetWithin(self.visible_area, self.page_area, dx, dy)
    end
    local goto_calls = {}
    local paging = {
        current_page = 1,
        number_of_pages = 10,
        onGotoViewRel = function(_, diff)
            goto_calls[#goto_calls + 1] = { native = diff, overlap_h = zooming.zoom_overlap_h }
        end,
        setPagePosition = function() end,
        _gotoPage = function(_, page)
            goto_calls[#goto_calls + 1] = { target = page }
            view.state.page = page
        end,
    }
    local ui = {
        paging = paging,
        zooming = zooming,
        view = view,
        handleEvent = function(_, ev)
            events[#events + 1] = ev
            if ev.name == "SetZoomMode" then zooming.zoom_mode = ev.arg end
            if ev.name == "SetZoomPan" and ev.arg and ev.arg.kopt_zoom_factor then
                zooming.kopt_zoom_factor = ev.arg.kopt_zoom_factor
                -- 模拟 recalculate + 重绘：缩放后 page_area 随比例放大，visible_area 回到页首
                view.page_area.w = 2000 * ev.arg.kopt_zoom_factor
                view.page_area.h = 2000 * ev.arg.kopt_zoom_factor
                view.visible_area.x = view.page_area.x
                view.visible_area.y = view.page_area.y
            end
            return true
        end,
        menu = { registerToMainMenu = function() end,
                 onCloseReaderMenu = function() end },
    }
    ui.registerTouchZones = function(_, zones) ui.zones = zones end
    ui._goto_calls = goto_calls
    return setmetatable({ ui = ui }, ComicAssistant), ui, events, pans
end

-- 1) 竖屏双指：不缩放、不写横屏记忆（拼页开关关闭时回落原生）
do
    SAVED.comicassistant_spread_pages = false
    local inst, ui = newInstance()
    SCREEN_MODE = 0
    assert(inst:onPinchZoom({ ges = "spread", start_span = 100, span = 150 }) == false, "portrait pinch must fall through when spread disabled")
    assert(ui.zooming.kopt_zoom_factor == 1, "portrait must not zoom")
    assert(SAVED.comicassistant_zoom_landscape == nil, "portrait must not save")
    SAVED.comicassistant_spread_pages = nil
end

-- 2) 横屏双指扩大一次：+0.1 → 1.1，记到横屏键，切到 manual；位置保持
do
    local inst, ui, events, pans = newInstance()
    SCREEN_MODE = 1
    assert(inst:onPinchZoom({ ges = "spread", start_span = 100, span = 900 }) == true)
    assert(math.abs(ui.zooming.kopt_zoom_factor - 1.1) < 1e-9, "one spread should be +0.1 => 1.1")
    assert(SAVED.comicassistant_zoom_landscape == 1.1, "landscape zoom not saved")
    local has_mode = false
    for _, ev in ipairs(events) do
        if ev.name == "SetZoomMode" and ev.arg == "manual" then has_mode = true end
    end
    assert(has_mode, "must switch to manual mode (not free)")
    -- 缩放前中心 x=(0+400)/2000=0.2；缩放后 page_area.w=2200，期望中心 x=440
    -- recalculate 把 visible_area 重置到页首(0)，插件应平移 +440-(0+400)=40
    assert(#pans == 1, "must pan to restore position")
    local va = ui.view.visible_area
    local cx = (va.x + va.w / 2 - ui.view.page_area.x) / ui.view.page_area.w
    assert(math.abs(cx - 0.2) < 0.01, "view center ratio must be preserved, got " .. cx)
end

-- 3) 每次固定步长：与手势幅度无关，第二次仍只 +0.1（1.1 → 1.2）
do
    local inst, ui = newInstance()
    SCREEN_MODE = 1
    inst:onPinchZoom({ ges = "spread", start_span = 100, span = 900 })
    inst:onPinchZoom({ ges = "spread", start_span = 500, span = 510 })
    assert(math.abs(ui.zooming.kopt_zoom_factor - 1.2) < 1e-9, "each gesture is exactly +0.1")
end

-- 4) 横屏缩小一次：-0.1 → 1.1，浮点毛刺规范化
do
    local inst, ui = newInstance()
    SCREEN_MODE = 1
    inst:onPinchZoom({ ges = "spread", start_span = 100, span = 900 })  -- 1.1
    inst:onPinchZoom({ ges = "spread", start_span = 100, span = 900 })  -- 1.2
    inst:onPinchZoom({ ges = "pinch", start_span = 100, span = 90 })    -- 1.1
    assert(math.abs(ui.zooming.kopt_zoom_factor - 1.1) < 1e-9, "1.2-0.1 must be 1.1")
end

-- 5) 开关关闭 / 非分页文档：不拦截手势
do
    local inst = newInstance()
    SCREEN_MODE = 1
    SAVED.comicassistant_pinch_zoom = false
    assert(inst:onPinchZoom({ ges = "spread", start_span = 100, span = 200 }) == false, "disabled pinch must fall through")
    SAVED.comicassistant_pinch_zoom = nil

    local inst2, ui2 = newInstance()
    ui2.paging = false
    assert(inst2:onPinchZoom({ ges = "spread", start_span = 100, span = 200 }) == false, "EPUB must fall through")
end

-- 6) 旋转恢复：横屏优先恢复记忆比例，竖屏恢复系统设置
do
    -- 明确设定系统快照（模拟插件接管前的系统设置：适应整页 page + 比例 1.5）
    SAVED.comicassistant_system_zoom_mode = "page"
    SAVED.comicassistant_system_zoom_factor = 1.5
    SAVED.comicassistant_zoom_landscape = 2.5

    local inst, ui, events = newInstance()
    inst:onSetRotationMode(1)  -- 横屏
    -- 有记忆值 2.5 → 必须恢复记忆，不能被一页两屏默认(2)覆盖
    assert(math.abs(ui.zooming.kopt_zoom_factor - 2.5) < 1e-9, "landscape must restore memorized factor 2.5")
    assert(ui.zooming.zoom_mode == "manual")

    -- 竖屏：恢复系统设置 page/1.5，且 SetZoomMode 带 orig="koptlistener" 不污染系统模式
    local inst2, ui2, events2 = newInstance()
    ui2.zooming.zoom_mode = "manual"  -- 模拟从横屏切过来
    ui2.zooming.kopt_zoom_factor = 2.5
    local dirty_before = #DIRTIES
    inst2:onSetRotationMode(0)
    assert(ui2.zooming.zoom_mode == "page", "portrait must restore system zoom mode (page)")
    assert(math.abs(ui2.zooming.kopt_zoom_factor - 1.5) < 1e-9, "portrait must restore system zoom factor")
    -- 关键修复：恢复后必须强制 setZoom + 重绘，否则首次旋转画面不撑满
    assert(ui2.zooming.zoom_called, "restore must force setZoom() to recalc view")
    assert(#DIRTIES > dirty_before, "restore must setDirty")
    local last = DIRTIES[#DIRTIES]
    assert(last[1] == "all" and last[2] == "partial", "restore must repaint window stack with mergeable partial refresh")
    local mode_ev
    for _, ev in ipairs(events2) do
        if ev.name == "SetZoomMode" then mode_ev = ev end
    end
    assert(mode_ev and mode_ev.orig == "koptlistener", "restored mode must carry koptlistener orig")

    SAVED.comicassistant_pinch_zoom = false
    local inst3, ui3 = newInstance()
    ui3.zooming.zoom_mode = "manual"
    inst3:onSetRotationMode(1)
    assert(ui3.zooming.kopt_zoom_factor == 1, "landscape restore must be gated by toggle")
    SAVED.comicassistant_pinch_zoom = nil
end

-- 7) 右侧边缘手势：下拉=逆时针，上拉=顺时针，方向不符/关闭时回落
do
    local inst, ui, events = newInstance()
    inst:registerComicTouchZones()
    assert(#ui.zones == 12, "should register 12 touch zones")
    local menu_z, down, up = ui.zones[1], ui.zones[2], ui.zones[3]
    assert(menu_z.id == "comicassistant_menu_swipe", "menu swipe zone first (highest priority)")
    local menu_calls = 0
    ui.menu.onSwipeShowMenu = function(_, ges) menu_calls = menu_calls + 1; return true end
    SAVED.activate_menu = "swipe"
    assert(menu_z.handler({ direction = "south", start_pos = { x = 300, y = 100 }, pos = { x = 300, y = 300 } }) == true)
    assert(menu_calls == 1, "top swipe down calls ReaderMenu:onSwipeShowMenu")
    assert(menu_z.handler({ direction = "north", start_pos = { x = 300, y = 100 } }) == false, "top swipe up ignored")
    SAVED.activate_menu = "tap"
    assert(menu_z.handler({ direction = "south", start_pos = { x = 300, y = 100 } }) == false, "tap activation ignores menu zone")
    SAVED.activate_menu = nil

    SAVED.comicassistant_rotate_down = nil
    assert(down.handler({ direction = "north", pos = { x = 950, y = 1500 }, end_pos = { x = 950, y = 1200 } }) == false, "down zone ignores north")
    assert(down.handler({ direction = "south", pos = { x = 950, y = 500 }, end_pos = { x = 950, y = 900 } }) == true, "down zone should rotate")
    assert(events[#events].name == "IterateRotation" and events[#events].arg == true, "down = CCW")

    SAVED.comicassistant_rotate_up = nil
    assert(up.handler({ direction = "south", pos = { x = 950, y = 500 }, end_pos = { x = 950, y = 900 } }) == false, "up zone ignores south")
    assert(up.handler({ direction = "north", pos = { x = 950, y = 900 }, end_pos = { x = 950, y = 500 } }) == true, "up zone should rotate")
    assert(events[#events].name == "IterateRotation" and events[#events].arg == false, "up = CW")

    -- 阈值：短距离边缘滑动不得误触发旋转
    local ev_count = #events
    assert(down.handler({ direction = "south", pos = { x = 950, y = 500 }, end_pos = { x = 950, y = 600 } }) == false,
           "short edge swipe must not rotate (too sensitive)")
    assert(up.handler({ direction = "north", pos = { x = 950, y = 900 }, end_pos = { x = 950, y = 800 } }) == false,
           "short edge swipe up must not rotate")
    assert(#events == ev_count, "short swipe must not emit rotation event")

    -- 拼接模式（横竖屏均）禁用旋转手势（允许翻页和捏合/张开恢复）
    SCREEN_MODE = 0
    inst._spread_on = true
    assert(down.handler({ direction = "south", pos = { x = 950, y = 500 }, end_pos = { x = 950, y = 900 } }) == false,
           "portrait spread mode disables rotate gesture")
    assert(up.handler({ direction = "north", pos = { x = 950, y = 900 }, end_pos = { x = 950, y = 500 } }) == false,
           "portrait spread mode disables rotate up gesture")
    SCREEN_MODE = 1
    assert(down.handler({ direction = "south", pos = { x = 950, y = 500 }, end_pos = { x = 950, y = 900 } }) == false,
           "landscape spread mode disables rotate gesture")
    assert(up.handler({ direction = "north", pos = { x = 950, y = 900 }, end_pos = { x = 950, y = 500 } }) == false,
           "landscape spread mode disables rotate up gesture")
    SCREEN_MODE = 0
    assert(inst:onDragSwipe({ pos = { x = 100, y = 500 }, end_pos = { x = 400, y = 500 } }) == false,
           "portrait spread mode still allows horizontal page-turn swipe")
    assert(inst:onSpreadGesture({ ges = "spread" }) == true and inst._spread_on == false,
           "portrait spread mode can restore via spread gesture")
    inst._spread_on = nil
    SCREEN_MODE = 0

    SAVED.comicassistant_rotate_down = false
    assert(down.handler({ direction = "south", pos = { x = 950, y = 500 }, end_pos = { x = 950, y = 900 } }) == false, "disabled rotate must fall through")
    SAVED.comicassistant_rotate_down = nil
end

-- 8) 横屏单指拖动：拖动中不刷新（只记录），松手一次性 PanningUpdate
do
    local inst, ui, events, pans = newInstance()
    SCREEN_MODE = 1
    SAVED.comicassistant_drag_pan = nil
    -- 垂直 pan 才接管，只记录不刷新
    assert(inst:onDragPan({ relative = { x = 20, y = 100 } }) == true)
    assert(#pans == 0, "onPan must not refresh/move view")
    assert(inst._drag_dy == 100, "onPan must record vertical displacement")
    -- 水平 pan 放行翻页，不记录
    assert(inst:onDragPan({ relative = { x = 100, y = 10 } }) == false, "horizontal pan must fall through")
    assert(inst._drag_dy == nil, "horizontal pan must clear recorded displacement")
    -- 顶部菜单角区/右侧旋转区/底部配置角区的 pan 必须放行原生（activate_menu=swipe 呼出菜单）
    assert(inst:onDragPan({ start_pos = { x = 500, y = 100 }, relative = { x = 0, y = 120 } }) == false,
           "top menu corner pan must fall through to ReaderMenu")
    assert(inst:onDragPan({ start_pos = { x = 950, y = 900 }, relative = { x = 0, y = 120 } }) == false,
           "right edge pan must fall through to rotate")
    assert(inst:onDragPan({ start_pos = { x = 500, y = 1800 }, relative = { x = 0, y = -120 } }) == false,
           "bottom config corner pan must fall through")
    assert(inst:onDragPan({ relative = { x = 20, y = 120 } }) == true)
    -- onPanRelease 一次性移动视图：手指向下拖 → visible_area 上移（取负），x 不动
    assert(inst:onDragPanRelease({ pos = { x = 0, y = 0 } }) == true)
    assert(#pans == 1, "onPanRelease must PanningUpdate once")
    assert(pans[1][1] == 0 and pans[1][2] == -120, "view moves vertically, opposite to finger")
    assert(inst._drag_dy == nil, "displacement cleared after release")
end

-- 9) 拖动回落：竖屏 / 连续滚动模式 / 开关关闭 → 不接管
do
    SAVED.comicassistant_drag_pan = nil
    local inst, ui = newInstance()
    SCREEN_MODE = 0  -- 竖屏
    assert(inst:onDragPan({ relative = { x = 100, y = 50 } }) == false, "portrait falls through")
    assert(inst:onDragPanRelease({}) == false)

    SCREEN_MODE = 1
    local inst2, ui2 = newInstance()
    ui2.view.page_scroll = true  -- 连续模式
    assert(inst2:onDragPan({ relative = { x = 100, y = 50 } }) == false, "scroll mode falls through")

    local inst3, ui3 = newInstance()
    SAVED.comicassistant_drag_pan = false
    assert(inst3:onDragPan({ relative = { x = 100, y = 50 } }) == false, "disabled falls through")
    SAVED.comicassistant_drag_pan = nil

    local inst4, ui4 = newInstance()
    ui4.paging = false  -- EPUB
    assert(inst4:onDragPan({ relative = { x = 100, y = 50 } }) == false, "EPUB falls through")
end

-- 10) pan 阈值：横屏降到 30dp，竖屏恢复原生 35dp，开关关闭恢复
do
    local inst = newInstance()
    SCREEN_MODE = 1  -- 横屏
    SAVED.comicassistant_drag_pan = nil
    GD.PAN_THRESHOLD = 35
    inst:applyPanThreshold()
    assert(GD.PAN_THRESHOLD == 30, "landscape must lower pan threshold to 30 (dpi=160)")

    SCREEN_MODE = 0  -- 竖屏
    inst:applyPanThreshold()
    assert(GD.PAN_THRESHOLD == 35, "portrait must restore native pan threshold")

    SCREEN_MODE = 1
    SAVED.comicassistant_drag_pan = false
    inst:applyPanThreshold()
    assert(GD.PAN_THRESHOLD == 35, "disabled drag must restore native threshold")
    SAVED.comicassistant_drag_pan = nil
end

-- 11) swipe 接管：pan 后松手通常发 swipe 而非 pan_release，swipe 必须能提交移动
do
    local inst, ui, events, pans = newInstance()
    SCREEN_MODE = 1
    SAVED.comicassistant_drag_pan = nil
    -- 模拟真实流程：pan 记录位移，然后松手发 swipe（无 pan_release）
    inst:onDragPan({ relative = { x = 20, y = -300 } })
    assert(#pans == 0, "still no move during pan")
    assert(inst:onDragSwipe({ start_pos = { x = 100, y = 500 }, pos = { x = 120, y = 200 } }) == true)
    assert(#pans == 1, "swipe must commit the move")
    assert(pans[1][1] == 0 and pans[1][2] == 300, "only vertical displacement, x untouched")
    assert(inst._drag_dy == nil, "displacement cleared")

    -- 无 pan 记录时，用 swipe 起终点计算（垂直）
    local inst2, ui2, events2, pans2 = newInstance()
    SCREEN_MODE = 1
    assert(inst2:onDragSwipe({ start_pos = { x = 100, y = 500 }, pos = { x = 150, y = 400 } }) == true)
    assert(#pans2 == 1, "swipe must commit using start/end pos")
    assert(pans2[1][1] == 0 and pans2[1][2] == 100, "fallback to vertical swipe delta")

    -- 水平 swipe = 翻页，放行原生
    local instH, uiH, eventsH, pansH = newInstance()
    SCREEN_MODE = 1
    assert(instH:onDragSwipe({ start_pos = { x = 100, y = 500 }, pos = { x = 600, y = 510 } }) == false, "horizontal swipe must fall through to page turn")
    assert(#pansH == 0, "horizontal swipe must not move view")

    -- 竖屏 swipe 不接管，回落原生（翻页）
    local inst3 = newInstance()
    SCREEN_MODE = 0
    assert(inst3:onDragSwipe({ start_pos = { x = 100, y = 500 }, pos = { x = 150, y = 400 } }) == false, "portrait swipe falls through")
end

-- 12) 区域放行：右侧旋转区/顶底菜单角的 swipe 不能被拖动吞掉（回归修复）
do
    SAVED.comicassistant_drag_pan = nil
    local function swipeAt(x, y)
        local inst, ui, events, pans = newInstance()
        SCREEN_MODE = 1
        return inst, inst:onDragSwipe({ start_pos = { x = x, y = y }, pos = { x = x, y = y - 100 } }), pans
    end
    -- 右侧边缘 x>875 → 放行
    local _, r = swipeAt(950, 1000)
    assert(r == false, "right edge swipe must fall through to rotate")
    -- 顶部菜单角 y<250 → 放行
    local _, t = swipeAt(500, 100)
    assert(t == false, "top menu corner swipe must fall through")
    -- 底部配置角 y>1750 → 放行
    local _, b = swipeAt(500, 1900)
    assert(b == false, "bottom config corner swipe must fall through")
    -- 中间区域 → 拖动接管
    local inst2, ui2, e2, pans2 = newInstance()
    SCREEN_MODE = 1
    assert(inst2:onDragSwipe({ start_pos = { x = 400, y = 1000 }, pos = { x = 420, y = 900 } }) == true, "center swipe must be drag")
    assert(#pans2 == 1, "center swipe must move view")
end

-- 13) ReaderReady：开书即为横屏时恢复记忆比例；无记忆值才用一页两屏默认
do
    SAVED.comicassistant_pinch_zoom = nil
    -- 有记忆值 → 恢复记忆
    SAVED.comicassistant_zoom_landscape = 2.5
    local inst, ui = newInstance()
    SCREEN_MODE = 1  -- 开书即横屏
    inst:onReaderReady()
    assert(math.abs(ui.zooming.kopt_zoom_factor - 2.5) < 1e-9, "ReaderReady must restore memorized factor")
    assert(ui.zooming.zoom_called, "ReaderReady must refresh zoom")

    -- 无记忆值 → 一页两屏默认（桩 getZoom 返回 1,1 → factor=2）
    SAVED.comicassistant_zoom_landscape = nil
    local inst2, ui2 = newInstance()
    SCREEN_MODE = 1
    inst2:onReaderReady()
    assert(math.abs(ui2.zooming.kopt_zoom_factor - 2) < 1e-9, "no memory → two-screen default")

    local inst3, ui3 = newInstance()
    SCREEN_MODE = 0  -- 开书竖屏不干预
    inst3:onReaderReady()
    assert(ui3.zooming.kopt_zoom_factor == 1, "ReaderReady portrait must not change zoom")
end

-- 14) 捏合：转横屏 + 左右拼页（当前页左半、下一页右半），张开恢复单页+转竖屏
do
    SAVED.comicassistant_spread_pages = nil
    local inst, ui, events, pans = newInstance()
    SCREEN_MODE = 0  -- 竖屏
    inst:installSpreadHook()

    -- 初始关闭：drawSinglePage 走原函数
    ui.view:drawSinglePage({}, 0, 0)
    assert(#ui.view._draws == 1 and ui.view._draws[1].orig, "spread off → original single page")

    -- 捏合：开启拼页 + 发旋转事件（竖→横）
    local ev_before = #events
    assert(inst:onSpreadGesture({ ges = "pinch" }) == true)
    assert(inst._spread_on == true, "pinch must turn spread on")
    assert(ui.view.document.configurable.trim_page == 3, "spread mode bypasses auto-bbox scan")
    assert(inst._spread_orig_trim == nil or inst._spread_orig_trim == 1, "spread mode saves original trim_page")
    assert(events[ev_before + 1].name == "IterateRotation" and events[ev_before + 1].arg == false, "pinch must rotate to landscape (CW)")
    SCREEN_MODE = 1  -- 模拟旋转完成（桩不真的改屏）

    local ffi = require("ffi")
    local saved_render0 = ui.view.document.renderPage
    local function stubRender15()
        return function(_, p, rect, zoom)
            local w, h = rect.w, rect.h
            local buf = ffi.new("uint8_t[?]", w * h)
            for i = 0, w * h - 1 do buf[i] = 255 end
            local x0, x1 = math.floor(w * 0.15), math.ceil(w * 0.85)
            local y0, y1 = math.floor(h * 0.12), math.ceil(h * 0.88)
            for yy = y0, y1 do
                for xx = x0, x1 do buf[yy * w + xx] = 0 end
            end
            return { bb = { data = buf, stride = w, getType = function() return 1 end,
                            getWidth = function() return w end, getHeight = function() return h end,
                            getRotation = function() return 0 end },
                     excerpt = { x = rect.x or 0, y = rect.y or 0 } }
        end
    end
    ui.view.document.renderPage = stubRender15()
    local clears = {}
    local fake_bb = {
        paintRect = function(_, px, py, pw, ph) clears[#clears + 1] = { px, py, pw, ph } end,
        blitFrom = function(_, src, px, py, sx, sy, w, h)
            ui.view._draws[#ui.view._draws + 1] = { px = px, py = py, w = w, h = h, page = src.page or 1 }
        end,
    }
    -- 让 renderPage 桩附带页码，供 blitFrom 断言
    local function tagPage(renderer)
        return function(_, p, rect, zoom)
            local t = renderer(_, p, rect, zoom)
            t.bb.page = p
            return t
        end
    end
    ui.view.document.renderPage = tagPage(ui.view.document.renderPage)
    for i = #ui.view._draws, 1, -1 do ui.view._draws[i] = nil end
    ui.view:drawSinglePage(fake_bb, 0, 0)
    assert(#clears >= 1 and clears[1][3] == ui.view.dimen.w and clears[1][4] == ui.view.dimen.h,
           "spread draw must clear full canvas background before drawing")
    assert(#ui.view._draws == 1, "page 1 drawn once (no prev page)")
    assert(ui.view._draws[1].page == 1, "page 1 drawn once on right (no prev page)")
    assert(ui.view._draws[1].px >= 400, "page 1 alone drawn in right half (rtl first-read side)")

    -- 第 3 页：左=当前页(3)，右=前一页(2)；注入 15% 白边的伪渲染页，验证接缝白边被裁掉
    local ffi = require("ffi")
    local saved_render = ui.view.document.renderPage
    ui.view.document.renderPage = tagPage(function(_, p, rect, zoom)
        local w, h = rect.w, rect.h
        local buf = ffi.new("uint8_t[?]", w * h)
        for i = 0, w * h - 1 do buf[i] = 255 end
        local x0, x1 = math.floor(w * 0.15), math.ceil(w * 0.85)
        local y0, y1 = math.floor(h * 0.12), math.ceil(h * 0.88)
        for yy = y0, y1 do
            for xx = x0, x1 do buf[yy * w + xx] = 0 end
        end
        return { bb = { data = buf, stride = w, getType = function() return 1 end,
                        getWidth = function() return w end, getHeight = function() return h end,
                        getRotation = function() return 0 end },
                 excerpt = { x = rect.x or 0, y = rect.y or 0 } }
    end)
    for i = #ui.view._draws, 1, -1 do ui.view._draws[i] = nil end
    ui.view.state.page = 3
    clears = {}
    ui.view:drawSinglePage(fake_bb, 0, 0)
    assert(#clears >= 1, "two-page spread also clears canvas first")
    ui.view.document.renderPage = saved_render
    assert(#ui.view._draws == 2, "spread on → two drawPage calls")
    assert(ui.view._draws[1].page == 3 and ui.view._draws[2].page == 2, "left = current page (cur), right = prev page (cur-1)")
    local d1, d2 = ui.view._draws[1], ui.view._draws[2]
    assert(d1.px < d2.px, "left page drawn before/left of right page")
    local gap = d2.px - (d1.px + d1.w)
    assert(gap <= 8, "seam gap must be tiny after margin crop, got gap=" .. gap .. " (px1=" .. d1.px .. " w1=" .. d1.w .. " px2=" .. d2.px .. ")")
    -- 整页缩放后宽约 444px，15% 白边被裁后净宽约 320px（远小于 444），且两页之间几乎无缝
    assert(d1.w < 380 and d1.w > 280 and d2.w < 380, "white margins must be cropped, got w1=" .. d1.w .. " w2=" .. d2.w)
    assert(d1.px >= 0 and d2.px + d2.w <= 800, "cropped spread stays within screen width")

    -- 阅读顺序切到从左往右 (ltr)：左=前一页(2)，右=当前页(3)
    SAVED.comicassistant_spread_order = "ltr"
    assert(inst:spreadOrder() == "ltr", "spreadOrder ltr")
    local saved_r2 = ui.view.document.renderPage
    ui.view.document.renderPage = tagPage(function(_, p, rect, zoom)
        local w, h = rect.w, rect.h
        local buf = ffi.new("uint8_t[?]", w * h, 255)
        return { bb = { data = buf, stride = w, getType = function() return 1 end,
                        getWidth = function() return w end, getHeight = function() return h end,
                        getRotation = function() return 0 end },
                 excerpt = { x = 0, y = 0 } }
    end)
    for i = #ui.view._draws, 1, -1 do ui.view._draws[i] = nil end
    ui.view:drawSinglePage(fake_bb, 0, 0)
    ui.view.document.renderPage = saved_r2
    assert(#ui.view._draws == 2 and ui.view._draws[1].page == 2 and ui.view._draws[2].page == 3,
           "ltr order: left = prev (cur-1), right = current (cur)")
    assert(ui.view._draws[1].px < ui.view._draws[2].px, "ltr prev page on left of current page")
    SAVED.comicassistant_spread_order = nil

    -- 拼页翻页一次一对：cur±2
    inst:installPageTurnHook()
    ui.paging.current_page = 3
    ui.paging.onGotoViewRel(ui.paging, 1)
    assert(ui._goto_calls[#ui._goto_calls].target == 5, "forward turn from 3 jumps to 5")
    ui.paging.current_page = 5
    ui.paging.onGotoViewRel(ui.paging, -1)
    assert(ui._goto_calls[#ui._goto_calls].target == 3, "backward turn from 5 jumps to 3")
    assert(inst:spreadTurnTarget(2, -1) == 1 and inst:spreadTurnTarget(1, 1) == 3, "spread turn bounds and page 1 step")

    -- 原生宽跨页（宽高比 >= 1.4）整幅显示不再拼接
    local doc_orig = ui.view.document.getPageDimensions
    ui.view.document.getPageDimensions = function(_, p, z) return p == 3 and { w = 1800 * z, h = 1200 * z } or doc_orig(_, p, z) end
    for i = #ui.view._draws, 1, -1 do ui.view._draws[i] = nil end
    ui.view.state.page = 3
    ui.view:drawSinglePage({}, 0, 0)
    assert(#ui.view._draws == 1 and ui.view._draws[1].w == 800, "wide native spread drawn full without pairing")
    ui.view.document.getPageDimensions = doc_orig
    ui.view.state.page = 1

    -- 张开：关闭拼页 + 发旋转事件（横→竖）
    ev_before = #events
    ui.zooming.zoom_called = false
    SAVED.comicassistant_system_zoom_mode = "page"
    SAVED.comicassistant_system_zoom_factor = 1.5
    assert(inst:onSpreadGesture({ ges = "spread" }) == true)
    assert(inst._spread_on == false, "spread gesture must turn spread off")
    assert(events[ev_before + 1].name == "IterateRotation" and events[ev_before + 1].arg == true, "spread must rotate to portrait (CCW)")
    SCREEN_MODE = 0  -- 模拟旋转完成
    for i = #ui.view._draws, 1, -1 do ui.view._draws[i] = nil end
    ui.view:drawSinglePage({}, 0, 0)
    assert(#ui.view._draws == 1 and ui.view._draws[1].orig, "spread off → original single page")
end

-- 14b) 漫画分页文档屏蔽系统长按选词/OCR，流式文档与总开关关闭时回落
do
    local inst, ui = newInstance()
    inst:registerComicTouchZones()
    local hold_zones = {}
    for _, z in ipairs(ui.zones) do
        if z.ges == "hold" or z.ges == "hold_release" or z.ges == "hold_pan" then
            hold_zones[z.ges] = z
        end
    end
    assert(hold_zones.hold and hold_zones.hold_release and hold_zones.hold_pan, "hold zones registered")
    assert(hold_zones.hold.handler() == true, "paging doc consumes hold")
    assert(hold_zones.hold_release.handler() == true, "paging doc consumes hold_release")
    assert(hold_zones.hold_pan.handler() == true, "paging doc consumes hold_pan")
    SAVED.comicassistant_master = false
    assert(hold_zones.hold.handler() == false, "master off falls through to native hold")
    SAVED.comicassistant_master = true
    local ui2 = newInstance()
    ui2.ui.paging = false -- EPUB
    local inst2 = setmetatable({ ui = ui2.ui }, { __index = inst })
    assert(inst2:blockHold() == false, "reflowable doc falls through to native hold")

    -- 长按角区在 KOReader 手势设置里绑定了动作（如截图）时必须放行，
    -- 否则全局 hold 屏蔽区会先吞掉事件，角区手势永远收不到。
    local function inBottomRight(ev)
        return ev and ev.pos and ev.pos.x > 700 and ev.pos.y > 1100
    end
    ui._zones = {
        hold_bottom_right_corner = { gs_range = { match = function(_, ev) return inBottomRight(ev) end } },
        hold_top_left_corner = { gs_range = { match = function() return false end } },
    }
    ui.gestures = {
        ignore_hold_corners = false,
        gestures = { hold_top_right_corner = { { action = "refresh_content" } } },
    }
    local corner_hold = { ges = "hold", pos = { x = 790, y = 1190 } }
    assert(inst:blockHold(corner_hold) == true, "configured gesture in another corner does not disable blocking here")
    ui.gestures.gestures.hold_bottom_right_corner = { { action = "screenshot" } }
    assert(inst:blockHold(corner_hold) == false, "configured hold-corner gesture must be let through (screenshot)")
    assert(hold_zones.hold.handler(corner_hold) == false, "registered hold zone handler must also let it through")
    assert(inst:blockHold({ ges = "hold", pos = { x = 400, y = 600 } }) == true, "hold outside configured corner still blocked")
    ui.gestures.ignore_hold_corners = true
    assert(inst:blockHold(corner_hold) == true, "ignore_hold_corners on -> gesture will not run, block again")
    ui.gestures.ignore_hold_corners = false
    assert(inst:blockHold({ ges = "hold" }) == true, "hold without pos still blocked")
end

-- 15) 普通横屏翻页：临时清零 zoom_overlap 让每次平移整屏，调用后恢复
do
    SAVED.comicassistant_spread_pages = nil  -- 拼页关闭
    local inst, ui, events, pans = newInstance()
    SCREEN_MODE = 1  -- 普通横屏
    inst:installPageTurnHook()
    assert(ui.zooming.zoom_overlap_h == 40, "initial overlap 40")
    ui.paging.onGotoViewRel(ui.paging, 1)
    assert(#ui._goto_calls == 1, "native turn called")
    assert(ui._goto_calls[1].overlap_h == 0, "overlap must be zero during turn (full-screen pan)")
    assert(ui.zooming.zoom_overlap_h == 40, "overlap restored after turn")
    assert(ui.zooming.zoom_overlap_v == 40, "vertical overlap restored after turn")
end

-- 15b) 横屏拖动：relative 未旋转时仍按起终点位移判方向与移动（219 实测坑）
do
    local inst, ui, events, pans = newInstance()
    SCREEN_MODE = 1
    SAVED.comicassistant_drag_pan = nil
    -- 横屏手指上下拖，KOReader 旋转后 relative 仍为 x 轴，但 start_pos/pos 已旋转
    assert(inst:onDragPan({ start_pos = { x = 400, y = 1000 }, pos = { x = 400, y = 800 },
                            relative = { x = 200, y = 0 } }) == true,
           "landscape pan must use start/end delta even when relative is rotated")
    assert(inst._drag_dy == -200, "drag dy must come from start/end delta")
    assert(inst:onDragPanRelease({ pos = { x = 400, y = 800 } }) == true)
    assert(#pans == 1 and pans[1][1] == 0 and pans[1][2] == 200, "drag must move view vertically")
    -- 横屏手指左右滑，relative 显示 y 轴但 start/end 显示 x 轴 → 应放行翻页
    local inst2 = newInstance()
    SCREEN_MODE = 1
    assert(inst2:onDragPan({ start_pos = { x = 400, y = 1000 }, pos = { x = 700, y = 1000 },
                             relative = { x = 0, y = 300 } }) == false,
           "horizontal pan must fall through to page turn")
    -- pan overrides 必须压过系统菜单角区 pan zone
    inst:registerComicTouchZones()
    local pan_zones = {}
    for _, z in ipairs(ui.zones) do
        if z.ges == "pan" then pan_zones[z.id] = z.overrides end
    end
    for _, id in ipairs({ "readermenu_pan", "readermenu_ext_pan" }) do
        local found = false
        for _, ov in ipairs(pan_zones.comicassistant_drag_pan or {}) do
            if ov == id then found = true end
        end
        assert(found, "pan zone must override " .. id)
    end
end

-- 15c) 拼页恢复竖屏：进入拼页时按竖屏当前设置重抓系统缩放，恢复后 visible_area 按新 dimen 复位
do
    SAVED.comicassistant_spread_pages = true
    SAVED.comicassistant_system_zoom_mode = "manual"
    SAVED.comicassistant_system_zoom_factor = 2.5
    SAVED.comicassistant_zoom_landscape = nil
    local inst, ui, events = newInstance()
    SCREEN_MODE = 0  -- 竖屏进入拼页
    ui.zooming.zoom_mode = "page"
    ui.zooming.kopt_zoom_factor = 1.5
    assert(inst:onSpreadGesture({ ges = "pinch" }) == true, "pinch enters spread")
    assert(SAVED.comicassistant_system_zoom_mode == "page", "must capture portrait system zoom mode on spread enter")
    assert(math.abs(SAVED.comicassistant_system_zoom_factor - 1.5) < 1e-9, "must capture portrait system zoom factor")
    -- 退出拼页回竖屏（桩不真的改屏，补发 SetRotationMode 模拟旋转广播）
    SCREEN_MODE = 1
    assert(inst:onSpreadGesture({ ges = "spread" }) == true, "spread exits spread")
    assert(inst._spread_orig_trim == nil, "exit spread clears saved trim_page")
    ui.zooming.zoom_called = false
    SCREEN_MODE = 0
    inst:onSetRotationMode(0)
    assert(ui.zooming.zoom_mode == "page", "portrait must restore captured mode")
    assert(math.abs(ui.zooming.kopt_zoom_factor - 1.5) < 1e-9, "portrait must restore captured factor")
    assert(ui.zooming.zoom_called, "portrait restore must force setZoom")
    SAVED.comicassistant_spread_pages = nil
    SAVED.comicassistant_system_zoom_mode = nil
    SAVED.comicassistant_system_zoom_factor = nil
end

-- 16) 实时自动灰度：黑点拉伸、强度插值、低对比跳过、夜间反色、绘制钩子接入
do
    local ffi = require("ffi")
    pcall(ffi.cdef, "typedef unsigned char uint8_t;")
    local function makeBB(w, h, fill)
        local buf = ffi.new("uint8_t[?]", w * h)
        for i = 0, w * h - 1 do buf[i] = fill end
        local bb = {
            data = ffi.cast("void*", buf),
            w = w, h = h, stride = w,
            getType = function() return 1 end,
            getInverse = function() return 0 end,
            getWidth = function() return w end,
            getHeight = function() return h end,
        }
        bb._buf = buf
        return bb
    end

    -- 墨色 45 占多数、白底 255：黑点 bp=45 → 墨色压成 0，白底保持 255
    SAVED.comicassistant_auto_gray = true
    SAVED.comicassistant_auto_gray_strength = 100
    local inst = newInstance()
    local bb = makeBB(64, 64, 45)
    for i = 0, 63 do bb._buf[i] = 255 end -- 顶行白底
    assert(inst:applyAutoGrayRect(bb, 0, 0, 64, 64) == true, "auto gray should process")
    assert(bb._buf[64] == 0, "ink 45 must become pure black 0, got " .. bb._buf[64])
    assert(bb._buf[0] == 255, "white must stay 255, got " .. bb._buf[0])

    -- 强度 50%：45 与 0 之间插值（约 23）
    SAVED.comicassistant_auto_gray_strength = 50
    local bb2 = makeBB(64, 64, 45)
    for i = 0, 63 do bb2._buf[i] = 255 end
    assert(inst:applyAutoGrayRect(bb2, 0, 0, 64, 64) == true)
    local v50 = bb2._buf[64]
    assert(v50 > 15 and v50 < 30, "strength 50 must interpolate (expected ~23), got " .. v50)
    assert(bb2._buf[0] == 255, "white must stay 255 at 50%")

    -- 关闭时不动像素
    SAVED.comicassistant_auto_gray = false
    local bb3 = makeBB(64, 64, 45)
    assert(inst:applyAutoGrayRect(bb3, 0, 0, 64, 64) == false, "disabled must skip")
    assert(bb3._buf[64] == 45, "disabled must not modify pixels")

    -- 低对比度页（100/200，差值 100 < 159）跳过
    SAVED.comicassistant_auto_gray = true
    SAVED.comicassistant_auto_gray_strength = 100
    local bb4 = makeBB(64, 64, 100)
    for i = 0, 63 do bb4._buf[i] = 200 end
    assert(inst:applyAutoGrayRect(bb4, 0, 0, 64, 64) == false, "low contrast must skip")
    assert(bb4._buf[64] == 100, "low contrast pixels untouched")

    -- 夜间模式反色：raw 210 = 显示 45 → 处理后 raw 255 = 显示 0；raw 0 = 显示 255 保持
    local bb5 = makeBB(64, 64, 210)
    for i = 0, 63 do bb5._buf[i] = 0 end
    bb5.getInverse = function() return 1 end
    assert(inst:applyAutoGrayRect(bb5, 0, 0, 64, 64) == true)
    assert(bb5._buf[64] == 255, "inverse ink must become raw 255 (displayed 0), got " .. bb5._buf[64])
    assert(bb5._buf[0] == 0, "inverse white must stay raw 0, got " .. bb5._buf[0])

    -- 绘制钩子：drawSinglePage 后自动处理可见区域（缓存强制启用时走 renderPage 路径，
    -- 这里临时关闭缓存以覆盖 Screen.bb 的 Lua 兜底路径）
    SAVED.comicassistant_spread_pages = false
    local inst2, ui2 = newInstance()
    inst2.cacheEnhanceEnabled = function() return false end
    inst2:installSpreadHook()
    local bb6 = makeBB(800, 600, 45)
    for i = 0, 799 do bb6._buf[i] = 255 end
    ui2.view:drawSinglePage(bb6, 0, 0)
    assert(bb6._buf[800] == 0, "drawSinglePage hook must apply auto gray")

    -- 源图已有纯黑（暗部众数=0）时用暗部 8% 分位兜底：70 应被压成纯黑
    local bb7 = makeBB(100, 100, 255)
    for i = 0, 49 do bb7._buf[i] = 0 end
    for i = 50, 99 do bb7._buf[i] = 30 end
    for j = 1, 9 do
        for i = 0, 99 do bb7._buf[j * 100 + i] = 70 end
    end
    SAVED.comicassistant_auto_gray = true
    SAVED.comicassistant_auto_gray_strength = 100
    assert(inst:applyAutoGrayRect(bb7, 0, 0, 100, 100) == true)
    assert(bb7._buf[100] == 0, "fallback dark-percentile must crush 70 to 0, got " .. bb7._buf[100])
    assert(bb7._buf[9500] == 255, "white stays 255")

    -- 默认开启；开关切换
    SAVED.comicassistant_auto_gray = nil
    local inst3 = newInstance()
    assert(inst3:autoGrayEnabled() == true, "auto gray default on")
    inst3:toggleSetting("comicassistant_auto_gray")
    assert(inst3:autoGrayEnabled() == false, "toggle must turn off")
    inst3:toggleSetting("comicassistant_auto_gray")
    assert(inst3:autoGrayEnabled() == true, "toggle must turn on")
end

-- 17) 实时锐化：十字 unsharp、边界不动、强度与开关、绘制钩子接入
do
    local ffi = require("ffi")
    pcall(ffi.cdef, "typedef unsigned char uint8_t;")
    local function makeBB(w, h, fill)
        local buf = ffi.new("uint8_t[?]", w * h)
        for i = 0, w * h - 1 do buf[i] = fill end
        local bb = {
            data = ffi.cast("void*", buf),
            w = w, h = h, stride = w,
            getType = function() return 1 end,
            getInverse = function() return 0 end,
            getWidth = function() return w end,
            getHeight = function() return h end,
        }
        bb._buf = buf
        return bb
    end
    local function edgeBB(w, h)
        local bb = makeBB(w, h, 50)
        for r = 0, h - 1 do
            for c = math.floor(w / 2), w - 1 do
                bb._buf[r * w + c] = 200
            end
        end
        return bb
    end

    SAVED.comicassistant_auto_gray = false
    SAVED.comicassistant_sharpen = true
    SAVED.comicassistant_sharpen_strength = 100
    local inst = newInstance()
    local bb = edgeBB(64, 64)
    assert(inst:applySharpenRect(bb, 0, 0, 64, 64) == true, "sharpen should process")
    -- 边缘两侧：暗侧 50 → 0，亮侧 200 → 255
    assert(bb._buf[10 * 64 + 31] == 0, "dark side of edge must clamp to 0, got " .. bb._buf[10 * 64 + 31])
    assert(bb._buf[10 * 64 + 32] == 255, "bright side of edge must clamp to 255, got " .. bb._buf[10 * 64 + 32])
    -- 平坦区与边界行列不变
    assert(bb._buf[10 * 64 + 10] == 50, "flat area untouched")
    assert(bb._buf[10 * 64 + 0] == 50, "left border untouched")
    assert(bb._buf[0 * 64 + 31] == 50, "top border untouched")

    -- 强度可超过 100%（上限 500%）：300% 正常工作且数值合法
    SAVED.comicassistant_sharpen_strength = 300
    local bb2b = edgeBB(64, 64)
    assert(inst:applySharpenRect(bb2b, 0, 0, 64, 64) == true)
    assert(bb2b._buf[10 * 64 + 31] == 0 and bb2b._buf[10 * 64 + 32] == 255, "300% sharpen clamps edges")
    assert(bb2b._buf[10 * 64 + 10] == 50, "300% flat area untouched")
    SAVED.comicassistant_sharpen_strength = 600
    assert(inst:sharpenStrength() == 500, "strength clamps to 500")
    SAVED.comicassistant_sharpen_strength = 100

    -- 关闭：不动像素
    SAVED.comicassistant_sharpen = false
    local bb3 = edgeBB(64, 64)
    assert(inst:applySharpenRect(bb3, 0, 0, 64, 64) == false, "disabled must skip")
    assert(bb3._buf[10 * 64 + 31] == 50, "disabled untouched")
    SAVED.comicassistant_sharpen = true

    -- 绘制钩子：drawSinglePage 后自动锐化
    SAVED.comicassistant_sharpen = true
    SAVED.comicassistant_spread_pages = false
    local inst2, ui2 = newInstance()
    inst2.cacheEnhanceEnabled = function() return false end
    inst2:installSpreadHook()
    local bb4 = edgeBB(800, 600)
    ui2.view:drawSinglePage(bb4, 0, 0)
    assert(bb4._buf[10 * 800 + 399] == 0, "drawSinglePage hook must apply sharpen")

    -- 默认开启；开关切换
    SAVED.comicassistant_sharpen = nil
    local inst3 = newInstance()
    inst3:installMenuCloseHook()
    assert(inst3:sharpenEnabled() == true, "sharpen default on")
    inst3:toggleSetting("comicassistant_sharpen")
    assert(inst3:sharpenEnabled() == false, "toggle must turn sharpen off")
    inst3:toggleSetting("comicassistant_sharpen")
    assert(inst3:sharpenEnabled() == true, "toggle must turn sharpen on")

    -- 模拟菜单打开状态：强度改变先挂起刷新，菜单关闭后才真正 setDirty
    inst3.ui.menu.menu_container = { { updateItems = function() end } }
    inst3:toggleSetting("comicassistant_sharpen")
    assert(inst3._pending_enhance_refresh == true, "menu open: defer refresh until close")
    local before = #DIRTIES
    inst3.ui.menu.onCloseReaderMenu(inst3.ui.menu)
    assert(inst3._pending_enhance_refresh == false, "menu close: clear pending")
    assert(#DIRTIES > before and DIRTIES[#DIRTIES][1] == "all" and DIRTIES[#DIRTIES][2] == "full",
        "menu close must trigger full screen refresh")
    inst3.ui.menu.menu_container = nil
    inst3:toggleSetting("comicassistant_sharpen")
end

-- 17b) 锐化 10 挡：50..500% 步长 50，旧百分比设置迁移到最近挡
do
    local inst = newInstance()
    SAVED.comicassistant_sharpen_level = nil
    SAVED.comicassistant_sharpen_strength = nil
    assert(inst:sharpenLevel() == 4 and inst:sharpenStrength() == 200, "default level 4 = 200%")
    SAVED.comicassistant_sharpen_strength = 350
    assert(inst:sharpenLevel() == 7 and inst:sharpenStrength() == 350, "legacy 350%% → level 7")
    SAVED.comicassistant_sharpen_strength = 330
    assert(inst:sharpenLevel() == 7, "legacy 330%% → nearest level 7 (350%%)")
    SAVED.comicassistant_sharpen_level = 10
    SAVED.comicassistant_sharpen_strength = 500
    assert(inst:sharpenStrength() == 500, "level 10 = 500%")
    SAVED.comicassistant_sharpen_level = 1
    SAVED.comicassistant_sharpen_strength = 50
    assert(inst:sharpenStrength() == 50, "level 1 = 50%")
end

-- 17c) 实时降噪（Lua 回退路径）：平坦区噪点收敛、边缘/渐变/边界保持、强度插值、默认开启
do
    local ffi = require("ffi")
    pcall(ffi.cdef, "typedef unsigned char uint8_t;")
    local function makeBB(w, h)
        local buf = ffi.new("uint8_t[?]", w * h)
        local bb = {
            data = ffi.cast("void*", buf),
            w = w, h = h, stride = w,
            getType = function() return 1 end,
            getInverse = function() return 0 end,
            getWidth = function() return w end,
            getHeight = function() return h end,
        }
        bb._buf = buf
        return bb
    end

    SAVED.comicassistant_denoise = true
    SAVED.comicassistant_denoise_strength = 100
    SAVED.comicassistant_denoise_twice = nil
    local inst = newInstance()
    assert(inst.native == nil, "lua fallback path expected here")

    -- 平坦噪声区：128 ± 12 伪随机 → 强度 100 后每点趋近 3x3 合格邻居均值，中心点不变（已是均值附近）
    local w, h = 64, 64
    local bb = makeBB(w, h)
    math.randomseed(7)
    for i = 0, w * h - 1 do bb._buf[i] = 128 + math.random(-12, 12) end
    local src = ffi.new("uint8_t[?]", w * h)
    ffi.copy(src, bb._buf, w * h)
    assert(inst:applyDenoiseRect(bb, 0, 0, w, h) == true, "denoise should process")
    local changed, reduced = 0, 0
    for i = 0, w * h - 1 do
        if bb._buf[i] ~= src[i] then changed = changed + 1 end
    end
    assert(changed > w * h * 0.8, "strength 100 must smooth most noisy pixels, changed=" .. changed)
    -- 边界行列不动
    for x = 0, w - 1 do
        assert(bb._buf[x] == src[x], "top border untouched")
        assert(bb._buf[(h - 1) * w + x] == src[(h - 1) * w + x], "bottom border untouched")
    end
    for y = 0, h - 1 do
        assert(bb._buf[y * w] == src[y * w], "left border untouched")
        assert(bb._buf[y * w + w - 1] == src[y * w + w - 1], "right border untouched")
    end

    -- 边缘保持：40 | 210 硬边，跨边邻居差值 170 > 24 被排除 → 两侧原值不变
    local be = makeBB(64, 64)
    for y = 0, 63 do for x = 0, 63 do be._buf[y * 64 + x] = (x < 32) and 40 or 210 end end
    assert(inst:applyDenoiseRect(be, 0, 0, 64, 64) == true)
    assert(be._buf[10 * 64 + 31] == 40 and be._buf[10 * 64 + 32] == 210, "hard edge preserved")

    -- 线性渐变：对称邻域均值等于中心 → 完全不变
    local br = makeBB(64, 32)
    for y = 0, 31 do for x = 0, 63 do br._buf[y * 64 + x] = x * 4 end end
    local rc = ffi.new("uint8_t[?]", 64 * 32)
    ffi.copy(rc, br._buf, 64 * 32)
    assert(inst:applyDenoiseRect(br, 0, 0, 64, 32) == true)
    for y = 1, 30 do for x = 1, 62 do
        assert(br._buf[y * 64 + x] == rc[y * 64 + x], "linear ramp must stay untouched at " .. x .. "," .. y)
    end end

    -- 强度 50%：向均值插值一半，变化幅度应小于 100%
    SAVED.comicassistant_denoise_strength = 50
    local bs = makeBB(64, 64)
    math.randomseed(7)
    for i = 0, 64 * 64 - 1 do bs._buf[i] = 128 + math.random(-12, 12) end
    assert(inst:applyDenoiseRect(bs, 0, 0, 64, 64) == true)
    local same_as_full, total = 0, 0
    for y = 1, 62 do for x = 1, 62 do
        total = total + 1
        if bs._buf[y * 64 + x] == bb._buf[y * 64 + x] then same_as_full = same_as_full + 1 end
    end end
    assert(same_as_full < total * 0.5, "50% blend must differ from 100% on most pixels")

    -- 强度 0：等同关闭，不改像素
    SAVED.comicassistant_denoise_strength = 0
    local bz = makeBB(64, 64)
    for i = 0, 64 * 64 - 1 do bz._buf[i] = 120 + (i % 7) end
    assert(inst:applyDenoiseRect(bz, 0, 0, 64, 64) == false, "strength 0 must skip")

    -- 上限 200：超过按 200 处理
    SAVED.comicassistant_denoise_strength = 250
    assert(inst:denoiseStrength() == 200, "denoise strength clamps to 200 (got " .. tostring(inst:denoiseStrength()) .. ")")
    SAVED.comicassistant_denoise_strength = 200
    -- 100 以上不再线性过冲，而是放宽差值门限：竖条纹 200/160 交替（差 40）
    -- 中心 200：100% 时门限 24 跨门被排除 → 保持 200；200% 时门限 48 纳入 160 邻居 → 降到 173
    local function stripes()
        local b = makeBB(32, 32)
        for y = 0, 31 do for x = 0, 31 do b._buf[y * 32 + x] = (x % 2 == 0) and 200 or 160 end end
        return b
    end
    SAVED.comicassistant_denoise_strength = 100
    local b100 = stripes()
    assert(inst:applyDenoiseRect(b100, 0, 0, 32, 32) == true)
    assert(b100._buf[10 * 32 + 10] == 200, "100%% keeps gate 24: 40-level neighbour excluded, got " .. b100._buf[10 * 32 + 10])
    SAVED.comicassistant_denoise_strength = 200
    local b200 = stripes()
    assert(inst:applyDenoiseRect(b200, 0, 0, 32, 32) == true)
    assert(b200._buf[10 * 32 + 10] == 173, "200%% widens gate to 48: neighbour averaged, got " .. b200._buf[10 * 32 + 10])
    -- 150%：门限 36，差 40 的邻居仍被排除（保持 200）
    SAVED.comicassistant_denoise_strength = 150
    local b150 = stripes()
    assert(inst:applyDenoiseRect(b150, 0, 0, 32, 32) == true)
    assert(b150._buf[10 * 32 + 10] == 200, "150%% gate 36 still excludes 40-level neighbour")
    -- 200% 不会越过均值：平坦随机噪声区输出应落在邻居均值附近（不再是 100% 的过冲反相）
    SAVED.comicassistant_denoise_strength = 200
    local bo = makeBB(64, 64)
    math.randomseed(7)
    for i = 0, 64 * 64 - 1 do bo._buf[i] = 128 + math.random(-12, 12) end
    assert(inst:applyDenoiseRect(bo, 0, 0, 64, 64) == true)
    local sum200 = 0
    for y = 1, 62 do for x = 1, 62 do
        local v = bo._buf[y * 64 + x]
        assert(v >= 116 and v <= 140, "200%% must not overshoot on flat noise (got " .. v .. ")")
        sum200 = sum200 + v
    end end
    local mean200 = sum200 / (62 * 62)
    assert(math.abs(mean200 - 128) < 1.5, "200%% flat noise mean must stay ~128, got " .. mean200)
    SAVED.comicassistant_denoise_strength = 40

    -- 默认开启；开关切换
    SAVED.comicassistant_denoise = nil
    SAVED.comicassistant_denoise_strength = nil
    local inst3 = newInstance()
    assert(inst3:denoiseEnabled() == true, "denoise default on")
    assert(inst3:denoiseStrength() == 40, "denoise default strength 40")
    inst3:toggleSetting("comicassistant_denoise")
    assert(inst3:denoiseEnabled() == false, "toggle must turn denoise off")
    inst3:toggleSetting("comicassistant_denoise")
    assert(inst3:denoiseEnabled() == true, "toggle must turn denoise back on")

    -- 两遍降噪（A+）：默认关闭，勾选/取消可切换
    assert(inst3:denoiseTwiceEnabled() == false, "denoise twice default off")
    inst3:toggleSetting("comicassistant_denoise_twice")
    assert(inst3:denoiseTwiceEnabled() == true, "toggle must turn denoise twice on")
    inst3:toggleSetting("comicassistant_denoise_twice")
    assert(inst3:denoiseTwiceEnabled() == false, "toggle must turn denoise twice off")

    -- 两遍 == 同一像素缓冲上连续单遍跑两次（逐像素一致）
    SAVED.comicassistant_denoise = true
    SAVED.comicassistant_denoise_strength = 40
    SAVED.comicassistant_denoise_twice = true
    local b2 = makeBB(64, 64)
    math.randomseed(31)
    for i = 0, 64 * 64 - 1 do b2._buf[i] = 128 + math.random(-12, 12) end
    -- 混入一条硬边，检验边缘附近第二遍行为
    for y = 0, 63 do for x = 40, 63 do b2._buf[y * 64 + x] = 200 end end
    local b1 = makeBB(64, 64)
    ffi.copy(b1._buf, b2._buf, 64 * 64)
    assert(inst:applyDenoiseRect(b2, 0, 0, 64, 64) == true, "two-pass denoise should process")
    SAVED.comicassistant_denoise_twice = false
    assert(inst:applyDenoiseRect(b1, 0, 0, 64, 64) == true, "first single pass")
    assert(inst:applyDenoiseRect(b1, 0, 0, 64, 64) == true, "second single pass")
    local pdiff, pdiff_from_src = 0, 0
    for i = 0, 64 * 64 - 1 do
        if b2._buf[i] ~= b1._buf[i] then pdiff = pdiff + 1 end
    end
    assert(pdiff == 0, "two-pass must equal two sequential single passes, diffs=" .. pdiff)
    -- 两遍比单遍改动更多像素（第二遍清理 2px 范围内残留）
    SAVED.comicassistant_denoise_twice = false
    local bsingle = makeBB(64, 64)
    math.randomseed(31)
    for i = 0, 64 * 64 - 1 do bsingle._buf[i] = 128 + math.random(-12, 12) end
    for y = 0, 63 do for x = 40, 63 do bsingle._buf[y * 64 + x] = 200 end end
    assert(inst:applyDenoiseRect(bsingle, 0, 0, 64, 64) == true)
    local srcB = makeBB(64, 64)
    math.randomseed(31)
    for i = 0, 64 * 64 - 1 do srcB._buf[i] = 128 + math.random(-12, 12) end
    for y = 0, 63 do for x = 40, 63 do srcB._buf[y * 64 + x] = 200 end end
    local ch1, ch2 = 0, 0
    for i = 0, 64 * 64 - 1 do
        if bsingle._buf[i] ~= srcB._buf[i] then ch1 = ch1 + 1 end
        if b2._buf[i] ~= srcB._buf[i] then ch2 = ch2 + 1 end
    end
    assert(ch2 > ch1, "two-pass must change more pixels than single pass: " .. ch2 .. " vs " .. ch1)
    -- 两遍也保持边界行列不动
    for x = 0, 63 do
        assert(b2._buf[x] == srcB._buf[x], "two-pass top border untouched")
        assert(b2._buf[63 * 64 + x] == srcB._buf[63 * 64 + x], "two-pass bottom border untouched")
    end
    for y = 0, 63 do
        assert(b2._buf[y * 64] == srcB._buf[y * 64], "two-pass left border untouched")
        assert(b2._buf[y * 64 + 63] == srcB._buf[y * 64 + 63], "two-pass right border untouched")
    end
    SAVED.comicassistant_denoise_twice = nil
end

-- 18) 原生加速库：存在则验证与 Lua 路径结果一致（cwd 应为插件目录）
do
    local ffi = require("ffi")
    pcall(ffi.cdef, "typedef unsigned char uint8_t;")
    local function makeBB(w, h, fill)
        local buf = ffi.new("uint8_t[?]", w * h)
        for i = 0, w * h - 1 do buf[i] = fill end
        local bb = {
            data = ffi.cast("void*", buf),
            w = w, h = h, stride = w,
            getType = function() return 1 end,
            getInverse = function() return 0 end,
            getWidth = function() return w end,
            getHeight = function() return h end,
        }
        bb._buf = buf
        return bb
    end
    SAVED.comicassistant_auto_gray = false
    SAVED.comicassistant_sharpen = true
    SAVED.comicassistant_sharpen_level = 7  -- 350%
    SAVED.comicassistant_sharpen_strength = 350
    local inst = newInstance()
    inst.path = "."
    if inst:initNative() then
        -- 锐化：与 Lua 路径同样的边缘结果
        local bb = makeBB(64, 64, 50)
        for r = 0, 63 do
            for c = 32, 63 do bb._buf[r * 64 + c] = 200 end
        end
        assert(inst:applySharpenRect(bb, 0, 0, 64, 64) == true)
        assert(bb._buf[10 * 64 + 31] == 0, "native sharpen dark side → 0, got " .. bb._buf[10 * 64 + 31])
        assert(bb._buf[10 * 64 + 32] == 255, "native sharpen bright side → 255, got " .. bb._buf[10 * 64 + 32])
        assert(bb._buf[0 * 64 + 31] == 50, "native sharpen top border untouched")

        -- 自动灰度：墨色 45 → 0，白底保持 255
        SAVED.comicassistant_auto_gray = true
        SAVED.comicassistant_auto_gray_strength = 100
        local bb2 = makeBB(64, 64, 45)
        for i = 0, 63 do bb2._buf[i] = 255 end
        assert(inst:applyAutoGrayRect(bb2, 0, 0, 64, 64) == true)
        assert(bb2._buf[64] == 0, "native auto gray ink → 0, got " .. bb2._buf[64])
        assert(bb2._buf[0] == 255, "native auto gray white stays 255")

        -- 降噪：原生（C/NEON）与 Lua 回退逐像素一致
        SAVED.comicassistant_denoise = true
        SAVED.comicassistant_denoise_strength = 40
        local inst_lua = newInstance()
        inst_lua.native = nil
        local bn = makeBB(64, 64, 0)
        local bn_ref = makeBB(64, 64, 0)
        math.randomseed(99)
        for i = 0, 64 * 64 - 1 do
            local v = 130 + math.random(-20, 20)
            bn._buf[i] = v; bn_ref._buf[i] = v
        end
        if inst._native_denoise then
            assert(inst:applyDenoiseRect(bn, 0, 0, 64, 64) == true, "native denoise should process")
        else
            assert(inst:applyDenoiseRect(bn, 0, 0, 64, 64) == true, "lua denoise fallback should process")
        end
        assert(inst_lua:applyDenoiseRect(bn_ref, 0, 0, 64, 64) == true)
        local ndiff = 0
        for i = 0, 64 * 64 - 1 do
            if bn._buf[i] ~= bn_ref._buf[i] then ndiff = ndiff + 1 end
        end
        assert(ndiff == 0, "native denoise must equal lua path, diffs=" .. ndiff)

        -- 两遍降噪：原生与 Lua 回退同样逐像素一致（含边界与内部）
        SAVED.comicassistant_denoise_twice = true
        local bn2 = makeBB(64, 64, 0)
        local bn2_ref = makeBB(64, 64, 0)
        math.randomseed(77)
        for i = 0, 64 * 64 - 1 do
            local v = 130 + math.random(-20, 20)
            bn2._buf[i] = v; bn2_ref._buf[i] = v
        end
        for r = 0, 63 do for c = 44, 63 do bn2._buf[r * 64 + c] = 220; bn2_ref._buf[r * 64 + c] = 220 end end
        assert(inst:applyDenoiseRect(bn2, 0, 0, 64, 64) == true, "native two-pass denoise should process")
        assert(inst_lua:applyDenoiseRect(bn2_ref, 0, 0, 64, 64) == true)
        local ndiff2 = 0
        for i = 0, 64 * 64 - 1 do
            if bn2._buf[i] ~= bn2_ref._buf[i] then ndiff2 = ndiff2 + 1 end
        end
        assert(ndiff2 == 0, "native two-pass denoise must equal lua path, diffs=" .. ndiff2)
        SAVED.comicassistant_denoise_twice = nil

        -- 150% / 200%（门限放宽路径）：原生 NEON 与 Lua 回退同样逐像素一致
        SAVED.comicassistant_denoise_twice = nil
        for _, st in ipairs({ 150, 200 }) do
            SAVED.comicassistant_denoise_strength = st
            local bx = makeBB(64, 64, 0)
            local bx_ref = makeBB(64, 64, 0)
            math.randomseed(123 + st)
            for i = 0, 64 * 64 - 1 do
                local v = 140 + math.random(-30, 30)
                bx._buf[i] = v; bx_ref._buf[i] = v
            end
            assert(inst:applyDenoiseRect(bx, 0, 0, 64, 64) == true, "native denoise " .. st .. "% should process")
            assert(inst_lua:applyDenoiseRect(bx_ref, 0, 0, 64, 64) == true)
            local dx = 0
            for i = 0, 64 * 64 - 1 do
                if bx._buf[i] ~= bx_ref._buf[i] then dx = dx + 1 end
            end
            assert(dx == 0, "native denoise at " .. st .. "% must equal lua path, diffs=" .. dx)
        end
        SAVED.comicassistant_denoise_strength = 40
    end
end

-- 19) 增强页缓存：DocCache 命中直接返回已增强 tile，强度变化时签名失效
do
    local cache = {}
    local deletes = {}
    package.preload["document/doccache"] = function()
        return {
            check = function(_, key) return cache[key] end,
            insert = function(_, key, item) cache[key] = item end,
            cache = { delete = function(_, key) deletes[#deletes + 1] = key; cache[key] = nil end },
        }
    end
    package.preload["cacheitem"] = function()
        return {
            extend = function(self, o)
                o = o or {}
                o.__index = self
                return setmetatable(o, { __index = self })
            end,
            new = function(self, o)
                o = o or {}
                return setmetatable(o, { __index = self })
            end,
        }
    end
    package.preload["ffi/blitbuffer"] = function()
        return { new = function() return nil end }
    end
    -- 重新 dofile 使 require 生效
    local CI = dofile("main.lua")
    -- 桩 Screen（dofile 重置了 package.preload["device"]，需补一个屏幕表）
    _G.Screen = { night_mode = false }
    local inst = setmetatable({ ui = {}, path = "." }, CI)
    inst.native = { ca_enhance = function() end }
    -- 默认强制启用增强页缓存，且菜单入口挂在 tools 根目录
    SAVED.comicassistant_cache_enhance = false
    assert(inst:cacheEnhanceEnabled() == true, "enhance cache must be always enabled")
    local menu_items = {}
    inst:addToMainMenu(menu_items)
    assert(menu_items.comicassistant.sorting_hint == "tools", "menu must be in tools root")
    for _, item in ipairs(menu_items.comicassistant.sub_item_table) do
        assert(not item.text or not item.text:find("缓存增强页面"), "cache toggle must be removed")
    end
    SAVED.comicassistant_auto_gray = false
    SAVED.comicassistant_sharpen = true
    SAVED.comicassistant_sharpen_level = 4  -- 200%
    SAVED.comicassistant_denoise = false
    local render_calls = 0
    local bb_stub = { getType = function() return 1 end, getWidth = function() return 64 end,
                      getHeight = function() return 64 end, getInverse = function() return 0 end,
                      copy = function() return { data = nil, stride = 64 } end }
    local doc = {
        getFullPageHash = function() return "basehash|1" end,
        renderPage = function(_, p, rect, zoom, rotation, gamma, saturation)
            render_calls = render_calls + 1
            return { bb = bb_stub, excerpt = { w = 64, h = 64 }, size = 64 }
        end,
    }
    inst.ui.view = { document = doc }
    inst:installRenderPageHook()
    assert(inst:cacheEnhanceEnabled() == true, "cache enhance default on when explicitly enabled")
    local sig = inst:enhanceSig(0)
    assert(sig == "ca|0|0|200|0|0", "signature must encode ag/denoise/sh/twice/inverse, got " .. sig)
    SAVED.comicassistant_denoise = true
    SAVED.comicassistant_denoise_twice = nil
    assert(inst:enhanceSig(0):find("|40|200|0|0$"), "twice off keeps tw=0 in signature")
    SAVED.comicassistant_denoise_twice = true
    assert(inst:enhanceSig(0):find("|40|200|1|0$"), "twice on flips tw=1 in signature (cache invalidated)")
    SAVED.comicassistant_denoise = false
    assert(inst:enhanceSig(0):find("|0|200|0|0$"), "twice ignored when denoise is off")
    SAVED.comicassistant_denoise_twice = nil

    -- 第一次：渲染 + 增强 + 缓存；第二次：命中缓存不再渲染
    local t1 = doc:renderPage(1, nil, 1, 0, 1, 1)
    assert(render_calls == 1 and t1._comicassistant_enhanced, "first call must render & cache enhanced tile")
    assert(cache["basehash|1|" .. sig] == t1, "enhanced tile stored under enhanced key")
    assert(deletes[1] == "basehash|1", "original base tile deleted")
    local t2 = doc:renderPage(1, nil, 1, 0, 1, 1)
    assert(render_calls == 1 and t2 == t1, "second call must hit cache without re-rendering")

    -- 强度变化后签名变化 → 缓存失效重建
    SAVED.comicassistant_sharpen_level = 5  -- 250%
    local t3 = doc:renderPage(1, nil, 1, 0, 1, 1)
    assert(render_calls == 2, "strength change must invalidate cache")
    assert(t3._comicassistant_enhanced, "rebuilt tile must be enhanced")
end

-- 20) 总开关、屏幕下方 1/5 下拉全刷、关于菜单
do
    SAVED.comicassistant_master = nil
    SAVED.comicassistant_swipe_full_refresh = nil
    local inst, ui = newInstance()
    inst:registerComicTouchZones()
    local sw = ui.zones[#ui.zones]
    assert(sw.id == "comicassistant_swipe_full_refresh" and sw.ges == "swipe", "bottom 1/5 swipe zone registered")
    assert(sw.screen_zone.ratio_x == 0 and sw.screen_zone.ratio_y == 4/5
           and sw.screen_zone.ratio_w == 1 and sw.screen_zone.ratio_h == 1/5,
           "swipe zone is bottom 1/5 full width")

    -- 默认开启全刷选项；下拉触发 full 刷新
    local ev = { direction = "south", start_pos = { x = 300, y = 1600 }, pos = { x = 300, y = 1850 } }
    assert(sw.handler(ev) == true, "swipe full refresh default on")
    local before = #DIRTIES
    assert(sw.handler(ev) == true, "swipe full refresh active")
    assert(DIRTIES[#DIRTIES][1] == "all" and DIRTIES[#DIRTIES][2] == "full", "swipe triggers full refresh")
    assert(#DIRTIES == before + 1, "swipe triggers exactly one refresh")
    -- 上滑 / 右侧旋转区不抢
    assert(sw.handler({ direction = "north", start_pos = { x = 300, y = 1850 }, pos = { x = 300, y = 1600 } }) == false, "up swipe falls through")
    assert(sw.handler({ direction = "south", start_pos = { x = 950, y = 1600 }, pos = { x = 950, y = 1850 } }) == false, "right edge rotate takes priority")
    assert(sw.handler({ direction = "south", start_pos = { x = 300, y = 800 }, pos = { x = 300, y = 1100 } }) == false, "non-bottom-1/5 start falls through")

    -- 慢下拉被判成 pan：底部 1/5 起点的向下 pan 也要触发全刷，且只刷一次
    SCREEN_MODE = 1
    local dbefore = #DIRTIES
    local pan_start = { start_pos = { x = 300, y = 1700 } }
    inst:onDragPan({ start_pos = { x = 300, y = 1700 }, pos = { x = 300, y = 1730 }, relative = { x = 0, y = 30 } })
    assert(#DIRTIES == dbefore, "below threshold must not trigger full refresh")
    assert(inst:onDragPan({ start_pos = { x = 300, y = 1700 }, pos = { x = 300, y = 1800 }, relative = { x = 0, y = 100 } }) == true, "bottom pull pan triggers full refresh")
    assert(#DIRTIES == dbefore + 1, "bottom pull pan triggers one full refresh")
    assert(inst:onDragPan({ start_pos = { x = 300, y = 1700 }, pos = { x = 300, y = 1850 }, relative = { x = 0, y = 150 } }) == true, "further pan consumed without double refresh")
    assert(#DIRTIES == dbefore + 1, "no duplicate refresh in same pull")
    inst:onDragPanRelease(pan_start)
    -- 非底部起点 pan 不受影响（横屏正常拖视图）
    assert(inst:onDragPan({ start_pos = { x = 300, y = 800 }, pos = { x = 300, y = 950 }, relative = { x = 0, y = 150 } }) == true)
    assert(#DIRTIES == dbefore + 1, "non-bottom pan moves view without full refresh")
    SAVED.comicassistant_swipe_full_refresh = false
    assert(sw.handler(ev) == false, "swipe full refresh can be disabled")
    SAVED.comicassistant_swipe_full_refresh = nil

    -- 总开关关闭：所有功能回落原生
    SAVED.comicassistant_master = false
    assert(sw.handler(ev) == false, "master off disables swipe full refresh")
    assert(inst:dragPanActive() == false, "master off disables drag pan")
    assert(inst:spreadActive() == false, "master off disables spread")
    assert(inst:onPinchZoom({ ges = "spread" }) == false, "master off disables pinch")
    assert(inst:onSetRotationMode(1) == nil, "master off skips rotation zoom")
    SAVED.comicassistant_master = true
    assert(sw.handler(ev) == true, "master on restores swipe full refresh")

    -- 主菜单项自带复选框（总开关），子菜单第一项不再是「启用漫画助手」，末项「关于」
    local menu_items = {}
    inst:addToMainMenu(menu_items)
    local root = menu_items.comicassistant
    assert(root.checked_func() == true and type(root.checkmark_callback) == "function",
        "master toggle on root menu checkbox")
    assert(root.sub_item_table[1].text ~= "启用漫画助手", "no duplicate master toggle in submenu")
    local last = root.sub_item_table[#root.sub_item_table]
    assert(last.text == "关于" and type(last.callback) == "function", "about item last")
    root.checkmark_callback()
    SAVED.comicassistant_master = true
    assert(root.checked_func() == true, "checkmark_callback toggles master")
    local has_swipe_item = false
    for _, item in ipairs(root.sub_item_table) do
        for _, sub in ipairs(item.sub_item_table or {}) do
            if sub.text == "屏幕下方 1/5 下拉全屏刷新" then has_swipe_item = true end
        end
    end
    assert(has_swipe_item, "swipe full refresh menu item present")
    local st = root.sub_item_table
    assert(#st == 13 and st.max_per_page >= #st, "submenu items: 6 quality (auto gray/denoise/twice/sharpen + strengths) + webtoon + split coef + re-detect + gesture submenu + compat formats + about, got " .. #st)
    -- 兼容漫画格式：在手势子菜单之后、关于之前，默认开，点击切换设置键（provider 未在桩环境加载时菜单仍可用）
    SAVED.comicassistant_compat_formats = nil
    assert(st[12].text:find("兼容漫画格式") and st[12].checked_func() == true, "compat formats item before about, default on")
    st[12].callback()
    assert(SAVED.comicassistant_compat_formats == false and st[12].checked_func() == false, "compat formats toggle off")
    st[12].callback()
    assert(SAVED.comicassistant_compat_formats == true, "compat formats toggle back on")
    SAVED.comicassistant_auto_gray = true
    SAVED.comicassistant_denoise = true
    SAVED.comicassistant_denoise_twice = nil
    SAVED.comicassistant_sharpen = true
    assert(st[1].checked_func() == true and type(st[2].text_func) == "function" and st[2].text_func():find("强度"),
           "auto gray strength right after auto gray")
    assert(st[3].checked_func() == true and type(st[4].text_func) == "function" and st[4].text_func():find("强度"),
           "denoise strength right after denoise")
    assert(st[5].text:find("降噪两遍") and st[5].checked_func() == false, "denoise twice toggle right after denoise strength, off by default")
    st[5].callback()
    assert(inst:denoiseTwiceEnabled() == true and st[5].checked_func() == true, "denoise twice menu callback turns it on")
    st[5].callback()
    assert(inst:denoiseTwiceEnabled() == false and st[5].checked_func() == false, "denoise twice menu callback turns it off")
    SAVED.comicassistant_denoise_twice = nil
    assert(st[6].checked_func() == true and type(st[7].text_func) == "function" and st[7].text_func():find("强度"),
           "sharpen strength right after sharpen")
    SAVED.comicassistant_auto_gray = false
    assert(st[8].text == "长条漫自动检测分屏" and st[8].checked_func, "webtoon auto split menu item at index 8")
    -- 分屏系数设定：单菜单项收拢两项，顶层显示当前值，子菜单分别设置
    local coef = st[9]
    assert(coef.text_func():find("分屏系数设定（最小 50%% / 最大 125%%）") and type(coef.sub_item_table) == "table"
        and #coef.sub_item_table == 2, "webtoon split coef item defaults 50/125")
    assert(coef.sub_item_table[1].text_func():find("最小分屏系数：50%%")
        and coef.sub_item_table[2].text_func():find("最大分屏系数：125%%"), "coef submenu shows both values")
    -- 手势子菜单：6 个手势项收拢到 st[11]
    local gs = st[11].sub_item_table
    assert(st[11].text == "漫画手势选项" and type(gs) == "table" and #gs == 6, "gesture submenu with 6 items before compat formats")
    local gs_texts = {}
    for _, it in ipairs(gs) do gs_texts[it.text_func and it.text_func() or it.text] = true end
    assert(gs_texts["右侧上/下拉：旋转屏幕"] and gs_texts["横屏双指扩大/缩小：缩放页面（记忆横屏比例）"]
        and gs_texts["横屏单指拖动：移动视图（松手刷新）"] and gs_texts["捏合：转横屏跨页拼接"]
        and gs_texts["屏幕下方 1/5 下拉全屏刷新"]
        and next(gs_texts) ~= nil and (gs_texts["阅读顺序：从右往左（日漫）"] or gs_texts["阅读顺序：从左往右"]),
        "gesture submenu collects all 6 gesture items")
    assert(gs[1].text == "右侧上/下拉：旋转屏幕" and gs[1].checked_func, "rotate menu item first in gesture submenu")
    SAVED.comicassistant_rotate_edge = nil
    assert(inst:rotateEdgeEnabled() == true, "rotate edge default on")
    assert(gs[1].checked_func() == true, "gesture rotate checked_func on")
    gs[1].callback()
    assert(inst:rotateEdgeEnabled() == false and SAVED.comicassistant_rotate_edge == false, "gesture rotate toggle off")
    SAVED.comicassistant_rotate_edge = nil
end

-- 双语菜单：非中文界面语言自动切英文
do
    local bi = newInstance()
    local menu_items = {}
    SAVED.language = "en"
    bi:addToMainMenu(menu_items)
    assert(menu_items.comicassistant.text == "Comic Assistant", "English main menu title")
    assert(menu_items.comicassistant.sub_item_table[12].text:find("Image%-comic formats"), "English submenu item (compat formats)")
    assert(menu_items.comicassistant.sub_item_table[1].text:find("Real%-time auto grayscale"), "English submenu item")
    SAVED.language = "zh_CN"
    bi:addToMainMenu(menu_items)
    assert(menu_items.comicassistant.text == "漫画助手", "Chinese main menu title")
end

-- 长条漫白缝 DP 分页与分段翻页自检
do
    local plan = ComicAssistant.webtoonPlanPages
    -- 构造 4000 行：4 块 900 行墨区 + 3 条 80 行白缝，宽 800、屏 800x1200（目标段高 1200）
    local n = 4000
    local ink = {}
    for y = 0, n - 1 do
        local in_gap = (y >= 900 and y < 980) or (y >= 1880 and y < 1960) or (y >= 2860 and y < 2940)
        ink[y] = in_gap and 0.0 or 0.8
    end
    local pages = plan(ink, n, 1200)
    assert(#pages >= 3 and #pages <= 5, "expected ~4 pages, got " .. #pages)
    for i = 1, #pages - 1 do
        local gap = pages[i][2]
        assert(ink[gap - 1] < 0.005 and ink[gap] < 0.005, "cut should land in white seam: " .. gap)
    end
    assert(pages[1][1] >= 0 and pages[#pages][2] == n, "pages must cover full strip")

    -- 接入实例：第 2 页为 800x4000 长条，其余为普通 800x1200
    local inst = newInstance()
    local st_ref = inst.ui.view.state
    local orig_dims = inst.ui.view.document.getPageDimensions
    inst.ui.view.document.getPageDimensions = function(d, p, z)
        if p == 2 then return { w = 800 * z, h = 4000 * z } end
        return orig_dims(d, p, z)
    end
    inst.extractPageInk = function(_, p)
        local h = (p == 2) and 4000 or 1200
        local out = {}
        for y = 0, h - 1 do out[y] = 0.8 end
        if p == 2 then
            for y = 900, 979 do out[y] = 0 end
            for y = 1880, 1959 do out[y] = 0 end
            for y = 2860, 2939 do out[y] = 0 end
        end
        return out
    end
    assert(inst:ensureWebtoonPagePlan(1) == nil, "normal page not treated as webtoon")
    local info = inst:ensureWebtoonPagePlan(2)
    assert(info and #info.segs >= 3, "long strip page split into multiple segments")

    assert(inst:tryAutoWebtoon() == true and inst._wt_on == true, "auto webtoon turns on for strip doc")
    assert(inst:webtoonActive() == true, "webtoon mode active")
    local paging = inst.ui.paging
    st_ref.page = 1
    local orig_goto = paging._gotoPage
    paging._gotoPage = function(p, num)
        p.current_page = num
        st_ref.page = num
    end

    assert(inst:webtoonTurn(paging, 1) == true and st_ref.page == 2 and inst._wt_seg_idx == 1,
        "turn from 1-seg page 1 advances to page 2 seg 1")
    inst:webtoonTurn(paging, 1)
    assert(st_ref.page == 2 and inst._wt_seg_idx == 2, "page 2 seg 2")

    st_ref.rotation = 0
    inst._wt_cur_page = 2
    inst._wt_seg_idx = 2
    inst:locateWebtoonView(inst.ui.view)
    -- 保持原比例等比缩放（按段截断，不重叠）：宽撑满屏，超屏段等比缩到一屏高
    local seg2 = info.segs[2]
    local seg_h2 = seg2.y1 - seg2.y0
    local expected_zoom = math.min(800 / info.pw, 1200 / seg_h2)
    assert(math.abs(st_ref.zoom - expected_zoom) < 1e-6, "uniform zoom preserves aspect ratio")
    assert(math.abs(inst.ui.view.visible_area.w / inst.ui.view.visible_area.h - info.pw / seg_h2) < 0.01,
        "visible_area aspect ratio matches segment aspect ratio")
    assert(inst.ui.view.visible_area.w <= 800 and inst.ui.view.visible_area.h <= 1200,
        "segment fits within screen bounds")

    SAVED.comicassistant_webtoon_split = false
    assert(inst:webtoonActive() == false, "webtoon setting off disables mode")
    SAVED.comicassistant_webtoon_split = true
    inst._wt_on = true
    inst:webtoonTurn(paging, -1)
    assert(st_ref.page == 2 and inst._wt_seg_idx == 1, "backward turn goes back a segment")
    paging._gotoPage = orig_goto
end

-- 旋转提速：SetRotationMode 期间合并重复 full 刷新、屏蔽旋转气泡、结束后还原 setDirty/Notification
do
    local inst, ui = newInstance()
    local UM = require("ui/uimanager")
    ui.handleEvent = function(u, ev)
        UM:setDirty(nil, "full")
        UM:setDirty("all", "partial")
        UM:setDirty("all", "full")
        return true
    end
    inst:installRotationHook()
    local before = #DIRTIES
    ui:handleEvent({ handler = "onSetRotationMode", args = { 1 } })
    assert(#DIRTIES == before + 3, "dirty still marks widgets for repaint")
    local modes = {}
    for i = before + 1, #DIRTIES do modes[#modes + 1] = DIRTIES[i][2] end
    assert(modes[1] == "full" and modes[2] == "ui" and modes[3] == "ui",
        "rotation coalesces multiple full refreshes into one")
    local b2 = #DIRTIES
    ui:handleEvent({ handler = "onPageUpdate", args = { 2 } })
    assert(DIRTIES[#DIRTIES][2] == "full" and #DIRTIES == b2 + 3, "non-rotation events untouched")

    ui.view.rotate = function(v)
        v._trim_seen_in_rotate = v.document.configurable and v.document.configurable.trim_page or nil
    end
    ui.view._comicassistant_rotate_hooked = nil
    ui._comicassistant_rotate_hooked = nil
    ui.view.document.configurable = { trim_page = 1, text_wrap = 0 }
    ui.zooming.zoom_mode = "rows"
    inst:installRotationHook()
    ui.view:rotate(1, 0)
    assert(ui.view._trim_seen_in_rotate == 3, "rotate bypasses auto-bbox scan")
    assert(ui.view.document.configurable.trim_page == 1, "trim_page restored after rotate")
end

-- 旋转前预置缩放：SetRotationMode 派发前写好 zoom_mode/kopt_zoom_factor/rotation，
-- 原生 setZoom 一次算对；插件 onSetRotationMode 不再重复 SetZoomPan/SetZoomMode/setZoom
do
    SCREEN_MODE = 0
    SAVED.comicassistant_system_zoom_mode = "page"
    SAVED.comicassistant_system_zoom_factor = 1.5
    SAVED.comicassistant_zoom_landscape = 2.5
    local inst, ui = newInstance()
    local setzoom_calls = 0
    local seen = nil
    ui.zooming._updateConfigurable = function() end
    ui.doc_settings = { saveSetting = function() end }
    ui.view.document.configurable = { zoom_factor = 1 }
    ui.view.zoom_mode = "page"
    ui.zooming.zoom_mode = "page"
    ui.zooming.setZoom = function(self)
        setzoom_calls = setzoom_calls + 1
        seen = { mode = self.zoom_mode, factor = self.kopt_zoom_factor, rotation = self.rotation }
        self.zoom_called = true
    end
    -- 模拟原生事件链：SetRotationMode → SetDimensions → zooming:setZoom，随后插件 onSetRotationMode
    ui.handleEvent = function(u, ev)
        u.zooming:setZoom()
        inst:onSetRotationMode(ev.args[1])
        return true
    end
    inst:installRotationHook()
    ui:handleEvent({ handler = "onSetRotationMode", args = { 1 } })
    assert(setzoom_calls == 1, "landscape rotation calls setZoom exactly once")
    assert(seen and seen.mode == "manual" and seen.factor == 2.5 and seen.rotation ~= 1,
        "preapplied landscape zoom mode/factor visible while zooming.rotation keeps page angle unit")
    assert(ui.zooming.zoom_mode == "manual" and ui.zooming.kopt_zoom_factor == 2.5,
        "plugin onSetRotationMode does not re-apply zoom after preapply")

    SCREEN_MODE = 1
    setzoom_calls = 0
    ui:handleEvent({ handler = "onSetRotationMode", args = { 0 } })
    assert(setzoom_calls == 1, "portrait rotation calls setZoom exactly once")
    assert(ui.zooming.zoom_mode == "page" and ui.zooming.kopt_zoom_factor == 1.5,
        "preapplied portrait system zoom restored without extra setZoom")
    SCREEN_MODE = 0
end

print("comicassistant self-check: all assertions passed")
