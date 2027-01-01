-- 兼容漫画格式（comicbridge）自检：在真实 KOReader 运行环境里跑（WSL 模拟器或设备的 luajit），
-- 用真实 libarchive + MuPDF + crengine 验证：provider 注册、EPUB/AZW3/MOBI 纯图漫画 → CBZ → MuPDF、
-- 页序与原始页一致、文字书回落 crengine、开关关闭回落、「打开方式」强制模式、ReaderUI 端到端。
--
-- 在 koreader 发布目录（含内嵌 Lua bundle，如 WSL 的 koreader-emu/lib/koreader）里跑：
--   cd <koreader 目录> && ./luajit <插件目录>/test_comicbridge.lua <fixtures 目录> <插件目录> <comic.epub 页数>
-- fixtures 目录需含（生成脚本见工作区 ca_bridge_test/make_fixtures.sh）：
--   comic.epub 纯图漫画    novel.epub 文字书
--   comic.azw3 (KF8)       comic.mobi (MOBI7+KF8 双格式)   ← 页图与 pages/001.jpg… 逐字节相同
--   novel.azw3             novel.mobi

local fixtures, plugin_dir, epub_pages = arg[1], arg[2], tonumber(arg[3])

pcall(require, "setupkoenv") -- 源码树里才有这个文件；发布目录由内嵌 bundle 提供
package.path = plugin_dir .. "/?.lua;" .. package.path
G_defaults = require("luadefaults"):open()
require("datastorage")
G_reader_settings = require("luasettings"):open("/tmp/ca_bridge_settings.lua")
local Device = require("device")
_G.Device = Device
local CanvasContext = require("document/canvascontext")
CanvasContext:init(Device)
local Screen = Device.screen
_G.Screen = Screen
_G.UIManager = require("ui/uimanager")
_G.Event = require("ui/event")
local ffi = require("ffi")
local lfs = require("libs/libkoreader-lfs")
local time = require("ui/time")
local function now_ms() return time.to_ms(time.now()) end
local function check(cond, msg)
    if not cond then error("FAIL: " .. tostring(msg), 2) end
end
local function readfile(path)
    local f = assert(io.open(path, "rb"))
    local d = f:read("*a")
    f:close()
    return d
end

-- 测试数据只加载被测插件
package.loaded["readhistory"] = {
    addItem = function() end, removeItem = function() end, getItem = function() end,
}
local PluginLoader = require("pluginloader")
PluginLoader._discover = function()
    return {{ main = plugin_dir .. "/main.lua", meta = plugin_dir .. "/_meta.lua", path = plugin_dir,
              disabled = false, name = "comicassistant" }}
end

-- 1. 插件模块加载即注册 provider，四种扩展名都解析到它
assert(fixtures and plugin_dir and epub_pages, "usage: test_comicbridge.lua <fixtures> <plugin_dir> <epub_pages>")
dofile(plugin_dir .. "/main.lua")
local DocumentRegistry = require("document/documentregistry")
local KEY = "comicassistant_comicbridge"
check(DocumentRegistry.known_providers[KEY], "provider registered at plugin load")
for _, ext in ipairs({ "epub", "mobi", "azw", "azw3" }) do
    local p = DocumentRegistry:getProvider(fixtures .. "/x." .. ext)
    check(p and p.provider == KEY, "." .. ext .. " resolves to comic bridge, got " .. tostring(p and p.provider))
end
local Build = require("comicbridge/build")
local Provider = require("comicbridge/provider")
local CreDocument = require("document/credocument")
local timings = {}

-- 2. EPUB 纯图漫画 → CBZ → MuPDF
local comic, novel = fixtures .. "/comic.epub", fixtures .. "/novel.epub"
local cache_dir = require("datastorage"):getDataDir() .. "/cache/comicassistant/bridge"
pcall(function() -- 清掉上次运行留下的缓存，从冷转换开始测
    require("util").makePath(cache_dir)
    for f in lfs.dir(cache_dir) do os.remove(cache_dir .. "/" .. f) end
end)
local t0 = now_ms()
local info, err = Build.get(comic)
timings["epub comic build (38MB, 402 pages)"] = now_ms() - t0
check(info, "comic.epub bridged: " .. tostring(err))
check(info.pages == epub_pages, string.format("epub pages %d == %d", info.pages, epub_pages))
check(info.meta.title and info.meta.title ~= "", "epub title carried over: " .. tostring(info.meta.title))
t0 = now_ms()
local hit = Build.get(comic)
timings["epub comic cache hit"] = now_ms() - t0
check(hit and hit.cbz == info.cbz and hit.pages == nil, "second open is a cache hit")
check(hit.meta.title == info.meta.title, "cache hit still has title")

local doc = DocumentRegistry:openDocument(info.cbz)
check(doc and doc.info.number_of_pages == epub_pages, "MuPDF opens the CBZ with every page")
local dim = doc:getPageDimensions(5, 1, 0)
-- MuPDF 给无 DPI 信息的图片按 96dpi 折算成点：800x1137 px → 600x853 pt
check(math.abs(dim.w / dim.h - 800 / 1137) < 0.01 and dim.w >= 500 and dim.w <= 800,
    string.format("page 5 keeps the source aspect (800x1137 px), got %dx%d pt", dim.w, dim.h))
doc:close()

-- 3. 文字书 EPUB：判定为非纯图 → nil
t0 = now_ms()
local n, ne = Build.get(novel)
timings["epub novel reject"] = now_ms() - t0
check(n == nil and tostring(ne):find("not a pure%-image comic"), "novel.epub rejected: " .. tostring(ne))

-- 4. provider 端到端：漫画变 PdfDocument 但 file 仍是原书；文字书回落 crengine
local d1 = DocumentRegistry:openDocument(comic)
check(d1 and d1.is_pdf and d1.file == comic and d1.info.number_of_pages == epub_pages, "comic.epub opened as paged doc on original path")
check(d1.provider == KEY and d1._comicbridge_meta.title == info.meta.title, "bridged doc keeps provider key and source title")
check(d1:getDocumentProps().title == info.meta.title, "getDocumentProps carries source title")
d1:close()
local d2 = DocumentRegistry:openDocument(novel)
check(getmetatable(d2) == CreDocument and d2.provider == "crengine", "novel.epub falls back to crengine")
d2:close()

-- 5. 开关关闭：漫画也一律回落
G_reader_settings:saveSetting("comicassistant_compat_formats", false)
local d3 = DocumentRegistry:openDocument(comic)
check(getmetatable(d3) == CreDocument, "setting off → comic.epub goes to crengine")
d3:close()
G_reader_settings:saveSetting("comicassistant_compat_formats", true)

-- 6. 强制模式：「打开方式」选了本 provider → 文字书也转；自动模式不会命中强制缓存
DocumentRegistry:setProvider(novel, { provider = KEY })
local fi, fe = Provider.open(novel)
check(fi and fi.pages and fi.pages >= 1 and fi.cbz:find("_f%.cbz$"), "forced novel bridged: " .. tostring(fe))
DocumentRegistry:setProvider(novel) -- 清除关联
local auto, auto_err = Provider.open(novel)
check(auto == nil, "auto mode must not reuse the forced cache: " .. tostring(auto and auto.cbz))
os.remove(fi.cbz)
os.remove((fi.cbz:gsub("%.cbz$", ".lua")))

-- 7. MOBI 家族：KF8-only AZW3、MOBI7+KF8 双格式 → 页序与原始页逐字节一致
local Archiver = require("ffi/archiver")
local mobi_pages = 0
for name in lfs.dir(fixtures .. "/pages") do
    if name:match("%.jpg$") then mobi_pages = mobi_pages + 1 end
end
check(mobi_pages >= 10, "fixture pages present: " .. mobi_pages)
for _, spec in ipairs({ { "comic.azw3", "azw3 comic build (KF8)" }, { "comic.mobi", "mobi comic build (dual)" } }) do
    local path = fixtures .. "/" .. spec[1]
    t0 = now_ms()
    local mi, me = Build.get(path)
    timings[spec[2]] = now_ms() - t0
    check(mi, spec[1] .. " bridged: " .. tostring(me))
    check(mi.pages == mobi_pages, string.format("%s pages %d == %d", spec[1], mi.pages, mobi_pages))
    check(mi.meta.title and mi.meta.title ~= "", spec[1] .. " title: " .. tostring(mi.meta.title))
    local arc = Archiver.Reader:new()
    assert(arc:open(mi.cbz), "open built cbz")
    local i = 0
    for e in arc:iterate() do -- 顺序读：条目名必须按页号递增，内容与原始页一致（kindling 会改 JFIF 头里一个密度字节，跳过前 64 字节）
        i = i + 1
        local got, want = arc:extractToMemory(e.path), readfile(string.format("%s/pages/%03d.jpg", fixtures, i))
        check(e.path == string.format("p%06d.jpg", i) and got and #got == #want and got:sub(64) == want:sub(64),
            spec[1] .. " page order mismatch at " .. i .. " (" .. tostring(e.path) .. ")")
    end
    arc:close()
    check(i == mobi_pages, spec[1] .. " cbz entry count " .. i)
    local mdoc = DocumentRegistry:openDocument(path)
    check(mdoc and mdoc.is_pdf and mdoc.info.number_of_pages == mobi_pages, spec[1] .. " opens as paged doc via provider")
    mdoc:close()
end

-- 8. MOBI 家族文字书：KF8 走 head_is_prose 提前退出，旧版走 recindex 扫描提前退出，都要快
for _, spec in ipairs({ { "novel.azw3", "azw3 novel reject" }, { "novel.mobi", "mobi novel reject" } }) do
    local path = fixtures .. "/" .. spec[1]
    t0 = now_ms()
    local ni, nerr = Build.get(path)
    local dt = now_ms() - t0
    timings[spec[2]] = dt
    check(ni == nil, spec[1] .. " rejected: " .. tostring(nerr))
    check(dt < 3000, spec[1] .. " reject took " .. dt .. "ms")
end

-- 8b. 真实出版方样本（本地有才测）：目录/版权页是文字、按章节分大块 part 的漫画要走全书
-- 文字密度判定被转换，文字段（前情提要、目录…）用 crengine 排成 BMP 页（zip deflate）插在原位置；
-- 纯文字书与插图商业书都要被快速拒绝
for _, spec in ipairs({
    { "biaoren_1.azw3", 271, "biaoren mixed comic" },
    { "real_novel1.azw3", nil, "real novel reject" },
    { "real_novel2.azw3", nil, "real illustrated book reject" },
}) do
    local path = fixtures .. "/" .. spec[1]
    if lfs.attributes(path) then
        t0 = now_ms()
        local ri, rerr = Build.get(path)
        timings[spec[3]] = now_ms() - t0
        check(spec[2] and ri and ri.pages == spec[2] or not spec[2] and ri == nil,
            spec[3] .. ": " .. (ri and ri.pages or tostring(rerr)))
        check(timings[spec[3]] < 3000, spec[3] .. " took " .. timings[spec[3]] .. "ms")
        if spec[2] then -- 254 张图 + 17 张文字页：封面 jpg 之后紧跟「前情提要」「目录」两张 PNG
            local arc = Archiver.Reader:new()
            assert(arc:open(ri.cbz), "open mixed cbz")
            local paths, png = {}, 0
            for e in arc:iterate() do
                paths[#paths + 1] = e.path
                if e.path:match("%.bmp$") then png = png + 1 end
            end
            arc:close()
            check(paths[1] == "p000001.jpg" and paths[2] == "p000002.bmp" and paths[3] == "p000003.bmp"
                and png == 17, "text pages interleaved after the cover (bmp=" .. png .. ")")
            -- 章节目录：NCX 条目映射到标题页所在页码，侧车里也有（缓存命中不丢），provider 的 getToc 返回它
            local toc = ri.meta.toc or {}
            check(#toc == 12 and toc[1].title == "前情提要" and toc[1].page == 2, "mixed book TOC mapped to pages (" .. #toc .. ")")
            check(toc[4] and toc[4].title:find("第九回") and toc[4].page == 29, "TOC 第九回 -> title page 29, got " .. tostring(toc[4] and toc[4].page))
            local hit = Build.get(path)
            check(hit and hit.pages == nil and hit.meta.toc and #hit.meta.toc == 12, "TOC kept in the sidecar on cache hit")
            local tdoc = DocumentRegistry:openDocument(path)
            check(tdoc:getToc()[1].page == 2, "provider getToc returns the mapped TOC")
            tdoc:close()
            -- 分段进度：清掉本书缓存后强制重转一次，on_progress 应按阶段收到消息（排版文字页 → 写图片页）
            local hash = Build.pathHash(path)
            local cache_dir = ri.cbz:match("^(.*/)")
            for f in lfs.dir(cache_dir) do
                if f:sub(1, #hash) == hash then os.remove(cache_dir .. "/" .. f) end
            end
            local msgs, pcts = {}, {}
            Build.get(path, { force = true, on_progress = function(t, p)
                msgs[#msgs + 1] = t
                pcts[#pcts + 1] = p
            end })
            check(#msgs >= 2 and msgs[1]:find("文字页") and msgs[#msgs]:find("图片页")
                and type(pcts[#pcts]) == "number" and pcts[#pcts] > 0 and pcts[#pcts] <= 1,
                "conversion streams progress with pct (" .. #msgs .. ")")
        end
    end
end

-- 9. ReaderUI 端到端：用真实阅读器打开 AZW3 漫画，画一页到私有 Blitbuffer 检查有墨
local ui_doc = DocumentRegistry:openDocument(fixtures .. "/comic.azw3")
local ReaderUI = require("apps/reader/readerui")
local ui = ReaderUI:new{ dimen = Screen:getSize(), covers_fullscreen = true, document = ui_doc }
check(ui and ui.paging and ui.zooming, "ReaderUI on bridged AZW3 is a paging reader")
check(ui.document.info.number_of_pages == mobi_pages, "ReaderUI sees every page")
local Blitbuffer = require("ffi/blitbuffer")
local bb = Blitbuffer.new(Screen:getWidth(), Screen:getHeight(), Screen.bb:getType())
ui.paging:_gotoPage(3)
ui.view:paintTo(bb, 0, 0)
local data = ffi.cast("uint8_t*", bb.data)
local bpp = bb:getType() == Blitbuffer.TYPE_BB8 and 1 or 4
local dark = 0
for y = 0, bb:getHeight() - 1, 8 do
    for x = 0, bb:getWidth() - 1, 8 do
        local v = data[y * bb.stride + x * bpp]
        if v < 128 then dark = dark + 1 end
    end
end
check(dark > 200, "painted page has ink, dark samples=" .. dark)
bb:free()

-- 10. 孤儿缓存清理：侧车记原书路径，sweepOrphans 删书后自动清掉 CBZ + 侧车，原书还在则保留
local function fake_cbz(name, src)
    local f = io.open(cache_dir .. "/" .. name .. ".cbz", "w"); f:write("x"); f:close()
    f = io.open(cache_dir .. "/" .. name .. ".lua", "w")
    f:write("return { src = ", require("dump")(src), " }")
    f:close()
end
fake_cbz("orphan_gone", cache_dir .. "/no_such_book.epub")
fake_cbz("orphan_keep", fixtures .. "/novel.epub")
local swept = Build.sweepOrphans()
check(lfs.attributes(cache_dir .. "/orphan_gone.cbz") == nil
    and lfs.attributes(cache_dir .. "/orphan_gone.lua") == nil,
    "orphan cache removed after source deleted")
check(lfs.attributes(cache_dir .. "/orphan_keep.cbz") ~= nil,
    "cache kept while source exists, swept=" .. tostring(swept))
os.remove(cache_dir .. "/orphan_keep.cbz")
os.remove(cache_dir .. "/orphan_keep.lua")

for k, v in pairs(timings) do
    print(string.format("TIME %-36s %7d ms", k, v))
end
print(string.format("comicbridge self-check: all assertions passed (cbz=%s)", info.cbz))
os.exit(0) -- 不走 onClose：避免写阅读进度/历史
