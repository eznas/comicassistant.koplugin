--[[--
兼容漫画格式：把 AZW/AZW3/EPUB/MOBI 里的纯图漫画物化成缓存 CBZ，
交给 KOReader 的 PDF/CBZ 引擎（MuPDF）渲染，于是对比度/白色阈值/去水印等
分页文档的操作全部可用。入口是 Build.get(file)。

各格式的「列出图片」模块都返回同一个 plan 结构：
  images   按阅读顺序排列的图片引用（记录号或 zip 条目路径），不含数据
  metadata { title, author/authors, language }
  is_comic 是否判定为纯图漫画
  fetch(i) 返回第 i 张图的字节串和扩展名
  close()  释放底层文件/zip
可选：
  items    混排书的阅读顺序条目 { img = 资源名 } / { text = HTML 片段 }，有则取代 images；
           文字条目由 textpage.lua 用 crengine 排成 BMP 页（zip deflate 压缩）插在原位置（目录、版权页等）
  fetch_name(name) / rec / sections / head  配合 items 取资源、取排版用的 <head> 内容
]]

local bit = require("bit")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local util = require("util")
local time = require("ui/time")

local M = {}

M.MIN_PAGES = 8 -- 少于这么多张图不算漫画（强制模式下为 1）
M.CACHE_VERSION = 3 -- 缓存格式变了就加一，旧缓存按同前缀自动清掉（v2：文字页；v3：侧车里的章节目录；文字页 BMP 与 v3 内容等价不必升）

-- FNV-1a 32 位：文件路径 → 缓存名前缀（同一路径不同版本的缓存共用前缀，便于清理）
local function pathHash(path)
    local h = 0x811c9dc5
    for i = 1, #path do
        h = (bit.bxor(h, path:byte(i)) * 0x01000193) % 0x100000000
    end
    return string.format("%08x", h)
end
M.pathHash = pathHash

local function cacheDir()
    local data = require("datastorage"):getDataDir()
    if data == "." then data = lfs.currentdir() end -- KOReader 在 Kindle 上 dataDir 就是 "."，补成绝对路径
    local dir = data .. "/cache/comicassistant/bridge"
    -- Kindle 新固件的 /mnt/us 是用户态 fuse 代理（fsp），写入只有 ~2.5MB/s；同一文件系统的内核 vfat
    -- 挂在 /mnt/base-us（noexec，存数据无妨）。两个视图互相可见才用，否则原样返回。
    local fast = dir:gsub("^/mnt/us/", "/mnt/base-us/")
    if fast ~= dir and lfs.attributes("/mnt/base-us", "mode") == "directory" then
        util.makePath(fast)
        if lfs.attributes(dir, "mode") == "directory" then return fast end
    end
    util.makePath(dir)
    return dir
end

local function listEpub(file, opts)
    local plan, err = require("comicbridge/epub").list(file, opts)
    if not plan then error(err or "cannot list EPUB images") end
    return plan
end

local function listMobi(file, opts)
    local K = require("comicbridge/kf8extractor")
    local Mobi = require("comicbridge/mobi")
    -- 先只看记录 0：KF8（版本 8）走 SKEL/DIV 重建，旧版走 recindex 扫描
    local probe = K.open_sections(file)
    local header = probe[1]
    local ok_hdr = header and #header >= 0x70 and header:sub(17, 20) == "MOBI"
    local version = ok_hdr and K.u32(header, 36) or nil
    local encrypted = ok_hdr and K.u16(header, 12) ~= 0
    probe.close()
    if not version then error("BOOKMOBI has no MOBI header") end
    if encrypted then error("DRM-encrypted book") end
    if version == 8 then
        local res = K.extract(file, opts)
        -- KCC/kindling 生成的 KF8 把书名放在 MOBI 头的 Full Name 而不是 EXTH 503
        res.metadata = Mobi.meta(file)
        res.close = function() res.sections:close() end
        res.fetch = function(_, i)
            local data = res.sections[res.images[i].sec0 + 1]
            return data, data and K.image_ext(data)
        end
        res.fetch_name = function(_, name)
            local data = res.rec[name] and res.sections[res.rec[name] + 1]
            return data, data and K.image_ext(data)
        end
        return res
    end
    return Mobi.list(file, opts)
end

local LISTERS = {
    epub = listEpub,
    mobi = listMobi,
    azw = listMobi,
    azw3 = listMobi,
}

--- 把 plan 里的条目按顺序写成 stored（不再压缩）的 zip，条目名 p000001.ext 保证 MuPDF 按名排序即阅读顺序。
--- 有 items 的混排书：图片条目原样写入，文字条目连同它引用的图片放进临时目录、由 textpage.lua 排版成 BMP 页。
--- 写 zip 用 KOReader 自带的 ffi/archiver（libarchive）。
--- on_progress(text)：分段进度回调（每 ~2s 最多一次），转换期间 UI 阻塞，靠它 + forceRePaint 刷屏。
function M.writeCbz(path, plan, on_progress)
    local K = require("comicbridge/kf8extractor")
    local Archiver = require("ffi/archiver")
    local w = Archiver.Writer:new()
    if not w:open(path, "zip") then error(w.err or ("cannot write " .. path)) end
    local textdir = path .. ".d"
    -- 分段进度：转换阻塞 UI 事件循环，屏幕更新全靠回调里 forceRePaint；eink 刷新是异步的
    -- 不占 CPU，限 ~2s 一次防进度条闪成灯。pct = 进度条百分比（0–1）。
    local t_last = 0
    local function progress(text, force, pct)
        if not on_progress then return end
        local t = os.time()
        if force or t - t_last >= 2 then
            t_last = t
            pcall(on_progress, text, pct) -- 显示出问题也不能打断转换
        end
    end
    local starts -- 先声明：初始化表达式里声明的局部变量在闭包里不可见
    local ok, result = pcall(function()
        if not w:setZipCompression("store") then error(w.err or "cannot select store") end
        local n = 0
        starts = {} -- 条目序号 → 该条目第一页的页号（文字条目排完版才知道占几页）
        local function add(data, ext)
            ext = ext or (data and K.image_ext(data))
            if data and #data > 0 and ext then
                local deflate = ext == "bmp" -- 文字页没压缩过，交给 zip；图片本身已是 JPEG/PNG，store
                if deflate and not w:setZipCompression("deflate") then error(w.err or "cannot select deflate") end
                n = n + 1
                if not w:addFileFromMemory(string.format("p%06d.%s", n, ext), data) then error(w.err or "short write") end
                if deflate and not w:setZipCompression("store") then error(w.err or "cannot select store") end
            end
        end
        local texts = {} -- 文字条目，按出现顺序；它们合成一个文档排版，结果再按位置插回
        for _, item in ipairs(plan.items or {}) do
            if item.text then texts[#texts + 1] = item.text end
        end
        local t0 = time.now()
        local text_pages, t_text = nil, 0
        if #texts > 0 then
            util.makePath(textdir)
            progress("正在排版文字页…", true, 0.02) -- 排版期间没有页数信息，条先停在小刻度
            local written = {}
            for _, html in ipairs(texts) do
                for name in html:gmatch('src="(res%d+%.[a-z]+)"') do
                    local out = textdir .. "/" .. name
                    if plan.rec[name] and not written[name] then
                        written[name] = true
                        local f = io.open(out, "wb")
                        if f then
                            f:write(plan.sections[plan.rec[name] + 1] or "")
                            f:close()
                        end
                    end
                end
            end
            local t1 = time.now()
            local ok_text, pages = pcall(require("comicbridge/textpage").render, textdir, "text", plan.head, texts,
                function(done, total)
                    -- 文字阶段占整条的前 40%（按真机实测 12s/21s）：排版 3% + 绘制 40%
                    progress(string.format("正在绘制文字页 %d/%d…", done, total), false, 0.03 + 0.40 * done / total)
                end)
            t_text = time.to_ms(time.since(t1))
            if ok_text then
                text_pages = pages
            else
                logger.warn("comicassistant: text pages skipped:", pages)
            end
        end
        local total_imgs = 0
        if plan.items then
            for _, item in ipairs(plan.items) do
                if item.img then total_imgs = total_imgs + 1 end
            end
        else
            total_imgs = #plan.images
        end
        local text_count = 0
        if text_pages then
            for _, tp in ipairs(text_pages) do text_count = text_count + #tp end
        end
        -- 图片写盘阶段：有文字页时占整条的后 60%，纯图漫画 0–100%
        local function img_pct()
            if #texts > 0 then return 0.43 + 0.57 * n / (total_imgs + text_count) end
            return n / total_imgs
        end
        progress("正在写入图片页…", true, img_pct())
        local k = 0
        for i, item in ipairs(plan.items or {}) do
            starts[i] = n + 1
            if item.img then
                add(plan:fetch_name(item.img))
                if n % 32 == 0 then progress(string.format("正在写入图片页 %d/%d…", n, total_imgs), false, img_pct()) end
            else
                k = k + 1
                for _, page in ipairs(text_pages and text_pages[k] or {}) do add(page, "bmp") end
            end
        end
        if not plan.items then
            for i = 1, #plan.images do
                add(plan:fetch(i))
                if n % 32 == 0 then progress(string.format("正在写入图片页 %d/%d…", n, total_imgs), false, img_pct()) end
            end
        end
        if n == 0 then error("no decodable images") end
        -- 阶段计时：文字排版 / 其余（读原图 + 写 zip）分开，方便在真机上定位瓶颈
        logger.info(string.format("comicassistant: writeCbz %d ms (text %d ms, images+zip %d ms) %d pages -> %s",
            time.to_ms(time.since(t0)), t_text, time.to_ms(time.since(t0)) - t_text, n, path))
        return n
    end)
    w:close()
    if lfs.attributes(textdir, "mode") == "directory" then
        for f in lfs.dir(textdir) do os.remove(textdir .. "/" .. f) end
        lfs.rmdir(textdir)
    end
    if not ok then error(result) end
    return result, starts
end

--- 侧车缺失/损坏时的兜底：只读书名/作者，不碰正文和图片
function M.readMeta(file, ext)
    local ok, meta = pcall(function()
        if ext == "epub" then
            return require("comicbridge/epub").meta(file)
        end
        return require("comicbridge/mobi").meta(file)
    end)
    return ok and meta or {}
end

-- 元数据侧车：<cbz>.lua，转换时写一次，缓存命中时直接读，不用再开原书（开 zip 目录在 Kindle 上要 1s+）
local function metaPath(cbz)
    return (cbz:gsub("%.cbz$", ".lua"))
end

local function readMetaSidecar(cbz)
    local ok, meta = pcall(dofile, metaPath(cbz))
    return ok and type(meta) == "table" and meta or nil
end

local function writeMetaSidecar(cbz, meta)
    local tmp = metaPath(cbz) .. ".tmp"
    local f = io.open(tmp, "w")
    if not f then return end
    f:write("return ", require("dump")(meta or {})) -- require("dump") 返回的是函数本身
    f:close()
    os.rename(tmp, metaPath(cbz))
end

--- 返回 { cbz = 缓存 CBZ 路径, meta = 元数据, pages = 页数（仅新转换时有） }，或 nil, 原因。
--- opts.force   不做纯图判定，有多少图转多少（用户在「打开方式」里明确选了本 provider）
--- opts.on_build 开始转换前的回调（显示「正在转换」提示）
function M.get(file, opts)
    opts = opts or {}
    local ext = util.getFileNameSuffix(file):lower()
    local lister = LISTERS[ext]
    if not lister then return nil, "not an AZW/AZW3/EPUB/MOBI file" end
    local st = lfs.attributes(file)
    if not st then return nil, "file not found" end

    local hash = pathHash(file)
    local dir = cacheDir()
    local base = string.format("%s_%d_%d_v%d", hash, st.size, math.floor(st.modification), M.CACHE_VERSION)
    local cbz = string.format("%s/%s.cbz", dir, base)
    local cbz_forced = string.format("%s_f.cbz", cbz:sub(1, -5)) -- force 模式专用：不能让自动模式命中
    local function cached(path)
        local size = lfs.attributes(path, "size")
        if not size or size == 0 then return end -- 0 字节 = 转换中途被杀留下的空壳
        return { cbz = path, meta = readMetaSidecar(path) or M.readMeta(file, ext) }
    end
    local hit = cached(cbz) or (opts.force and cached(cbz_forced))
    if hit then return hit end
    local target = opts.force and cbz_forced or cbz

    local list_opts = { force = opts.force, min_pages = opts.force and 1 or M.MIN_PAGES }
    local t0 = time.now()
    local ok, plan, err = pcall(lister, file, list_opts)
    local t_list = time.to_ms(time.since(t0))
    if not ok then return nil, plan end
    if not plan then return nil, err or "cannot list images" end
    if not plan.is_comic then
        plan.close()
        return nil, string.format("not a pure-image comic (%d images)", #plan.images)
    end
    if opts.on_build then opts.on_build() end
    t0 = time.now()
    local built, pages, starts = pcall(M.writeCbz, target .. ".part", plan, opts.on_progress)
    local t_write = time.to_ms(time.since(t0))
    plan.close()
    if not built then
        os.remove(target .. ".part")
        return nil, pages
    end
    os.rename(target .. ".part", target)
    plan.metadata = plan.metadata or {}
    plan.metadata.src = file -- 侧车记下原书路径，sweepOrphans 反查删书后自动清缓存
    -- 章节目录：提取器给每个 NCX 条目标了它落在第几个条目，这里换算成页码，阅读器的目录功能才有东西可跳
    if plan.toc then
        local toc = {}
        for _, entry in ipairs(plan.toc) do
            if entry.item then
                toc[#toc + 1] = { title = entry.title, depth = entry.depth or 1,
                    page = starts and starts[entry.item] or entry.item }
            end
        end
        if #toc > 0 then plan.metadata.toc = toc end
    end
    writeMetaSidecar(target, plan.metadata)
    -- 同一本书被替换后（size/mtime 变了）的旧缓存顺手清掉
    local prefix = hash .. "_"
    for f in lfs.dir(dir) do
        if f:sub(1, #prefix) == prefix and f:sub(1, #base) ~= base then os.remove(dir .. "/" .. f) end
    end
    logger.info(string.format("comicassistant: bridged %s list %d ms + write %d ms = %d ms, %d pages, cache %s",
        file, t_list, t_write, t_list + t_write, pages, dir))
    return { cbz = target, meta = plan.metadata or {}, pages = pages }
end

--- 删书后自动清理孤儿缓存：逐个读侧车里的原书路径（src），原书已不存在则删 CBZ + 侧车。
--- 旧版侧车没有 src 字段，无法反查，保留不动；返回清理的 CBZ 数。
function M.sweepOrphans()
    local dir = cacheDir()
    if lfs.attributes(dir, "mode") ~= "directory" then return 0 end
    local n = 0
    for f in lfs.dir(dir) do
        if f:sub(-4) == ".lua" then -- 排除 .lua.tmp（残留临时文件由重建覆盖）
            local ok, meta = pcall(dofile, dir .. "/" .. f)
            if ok and type(meta) == "table" and type(meta.src) == "string"
                and lfs.attributes(meta.src) == nil then
                os.remove(dir .. "/" .. f)
                os.remove(dir .. "/" .. f:sub(1, -5) .. ".cbz")
                n = n + 1
            end
        end
    end
    if n > 0 then logger.info("comicassistant: swept", n, "orphan comic cache entries") end
    return n
end

return M
