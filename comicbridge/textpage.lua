--[[--
兼容漫画格式：混排书里的文字段（目录、版权页、作者介绍…）用 KOReader 自带的
crengine 排版，每页编码成一张 8 位灰度 BMP，由 build.lua 交给 zip deflate 压缩后
插回图片序列的原位置（MuPDF 能直接解码 CBZ 里的 BMP）。
页面尺寸 = 屏幕原生尺寸，字号/字体/边距跟随用户的文字书设置，显示效果与用
crengine 读同一本书一致。入口 TextPage.render(dir, name, head, htmls)。
]]

local M = {}

local ffi = require("ffi")
local Blitbuffer = require("ffi/blitbuffer")
local logger = require("logger")
local time = require("ui/time")

local function le32(n)
    return string.char(n % 256, math.floor(n / 256) % 256, math.floor(n / 65536) % 256, math.floor(n / 16777216) % 256)
end

local function le16(n)
    return string.char(n % 256, math.floor(n / 256) % 256)
end

--- 8 位灰度调色板 BMP（自下而上）。ppm = 像素/米，MuPDF 据此定页面的物理尺寸。
--- 不在这里压缩：LodePNG 编码在 KPW3 要 0.3s/页，拼 BMP 只要 18ms，压缩交给 zip（libarchive deflate 0.11s/页）。
local function bmp_gray(mem, w, h, ppm)
    local row = math.ceil(w / 4) * 4 -- BMP 的行要 4 字节对齐
    local data_size, offset = row * h, 14 + 40 + 1024
    local out = { "BM", le32(offset + data_size), le32(0), le32(offset),
        le32(40), le32(w), le32(h), le16(1), le16(8), le32(0), le32(data_size), le32(ppm), le32(ppm), le32(256), le32(0) }
    local pal = {}
    for i = 0, 255 do pal[#pal + 1] = string.char(i, i, i, 0) end
    out[#out + 1] = table.concat(pal)
    local pad = row ~= w and string.rep("\0", row - w) or ""
    for y = h - 1, 0, -1 do out[#out + 1] = ffi.string(mem + y * w, w) .. pad end
    return table.concat(out)
end

--- 所有文字段合成一个文档排版（每段强制从新页开始，用 xpointer 反查各段起始页）：
--- 开一次 crengine 要几百毫秒，逐段各开一个文档在大段目录上会慢到十几秒。
--- 在 dir 里写 name.html（引用的图片需已放在 dir）。
--- on_page(done, total)：每画完一页上报一次（转换阻塞 UI，靠它 + forceRePaint 刷进度），可省。
--- 返回 { 第 1 段 { BMP 字串, ... }, 第 2 段 {...}, ... }，失败返回 nil, 原因。
function M.render(dir, name, head, htmls, on_page)
    local Screen = require("device").screen
    local path = string.format("%s/%s.html", dir, name)
    local body = {}
    for k, html in ipairs(htmls) do
        -- 类名不能叫 azw-part：书的样式表把紧跟其后的 div[style] 压成 0 高
        body[k] = (k > 1 and '<div class="ca-text" style="page-break-before:always">' or '<div class="ca-text">')
            .. html .. "</div>"
    end
    local f = io.open(path, "w")
    if not f then return nil, "cannot write " .. path end
    f:write('<!DOCTYPE html><html xmlns="http://www.w3.org/1999/xhtml"><head><meta charset="utf-8" />',
        head or "", "</head><body>", table.concat(body), "</body></html>")
    f:close()

    local w, h = Screen:getWidth(), Screen:getHeight()
    local margin = Screen:scaleBySize(15)
    local ppm = math.floor(Screen:getDPI() / 0.0254 + 0.5) -- 页面物理尺寸 = 屏幕尺寸
    local bb, dump = Blitbuffer.new(w, h), Blitbuffer.new(w, h, Blitbuffer.TYPE_BB8, nil, w, w)
    local t0 = time.now()
    local doc = require("document/documentregistry"):openDocument(path, require("document/credocument"))
    local result -- 先声明：pcall 的返回值变量在自己的初始化表达式里还不可见
    local t_load, t_layout, t_lookup
    local ok = pcall(function()
        if not doc then error("cannot open " .. path) end
        doc:setupDefaultView()
        doc._document:setIntProperty("crengine.cache.filesize.min", 1000000000) -- 临时文件不进 cr3 缓存
        if not doc:loadDocument() then error("crengine cannot load the text pages") end
        t_load = time.to_ms(time.since(t0))
        local t1 = time.now()
        doc:setViewDimen{ w = w, h = h }
        doc:setVisiblePageCount(1)
        doc._document:setStringProperty("window.status.line", "1") -- 不要 crengine 自己的页眉（0=显示 1=隐藏）
        doc:setEmbeddedStyleSheet(1)
        doc:setFontFace(G_reader_settings:readSetting("cre_font") or doc.default_font)
        doc:setFontSize(Screen:scaleBySize(G_reader_settings:readSetting("copt_font_size") or 22))
        doc:setPageMargins(margin, margin, margin, margin)
        doc:render()
        t_layout = time.to_ms(time.since(t1))

        local n_pages = doc:getPageCount()
        local starts, ordered = {}, true
        for k = 1, #htmls do
            local p = tonumber(doc:getPageFromXPointer(string.format("/html/body/div[%d]", k)))
            if not p or p < 1 or p > n_pages or (k > 1 and p <= starts[k - 1]) then
                ordered = false -- 反查失败（非法下标一律给 1）：各段只能分开排
                break
            end
            starts[k] = p
        end
        t_lookup = time.to_ms(time.since(t1)) - t_layout
        if not ordered then
            logger.info("comicassistant: text pages laid out one by one (page lookup failed)")
            result = {}
            for k, html in ipairs(htmls) do
                local pages, err = M.render(dir, name .. "_" .. k, head, { html }, on_page)
                if not pages then error(err) end
                result[k] = pages[1]
            end
            return
        end

        local t2 = time.now()
        local drawn, out = 0, {}
        for k = 1, #htmls do
            out[k] = {}
            for p = starts[k], (starts[k + 1] or n_pages + 1) - 1 do
                doc:drawCurrentViewByPage(bb, 0, 0, { w = w, h = h }, p)
                dump:blitFrom(bb) -- 8 位灰度、无行填充的拷贝
                local mem = ffi.cast("uint8_t*", dump.data)
                local ink -- 整页全白（只剩分页符撑出来的空页）不要
                for i = 0, w * h - 1 do
                    if mem[i] < 250 then
                        ink = true
                        break
                    end
                end
                if ink then out[k][#out[k] + 1] = bmp_gray(mem, w, h, ppm) end
                mem = nil
                drawn = drawn + 1
                if on_page then pcall(on_page, drawn, n_pages) end
            end
        end
        local produced = 0
        for k = 1, #out do produced = produced + #out[k] end
        logger.info(string.format(
            "comicassistant: textpage open+load %d ms, layout %d ms, lookup %d ms, draw+bmp %d ms, %d/%d pages",
            t_load, t_layout, t_lookup, time.to_ms(time.since(t2)), produced, drawn))
        result = out
    end)
    os.remove(path)
    bb:free()
    dump:free()
    if doc then doc:close() end
    if ok then return result end
    return nil, result
end

return M
