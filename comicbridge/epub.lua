--[[--
EPUB 纯图漫画的图片序列：container.xml → OPF → spine，按 spine 顺序扫描每个 XHTML 里的
<img src> / <svg><image xlink:href>，解析成 zip 条目路径。zip 读取走 KOReader 自带的
ffi/archiver（libarchive），一次只在内存里放一个条目。
]]

local Archiver = require("ffi/archiver")

local M = {}

local IMAGE_EXT = { jpg = "jpg", jpeg = "jpg", png = "png", gif = "gif", bmp = "bmp" }
local MIN_PAGE_BYTES = 4096 -- 更小的多半是图标/分隔线，不当一页
local TEXT_PER_IMAGE = 40  -- 平均每张图允许的可见文字数；纯图漫画为 0
local PROBE_TEXT = 3000    -- 累计可见文字超过它且图片不超过 2 张 → 判定为文字书，提前退出

-- 取标签属性值（属性名不区分大小写，值区分；单双引号都认）
local function attr(attrs, name)
    -- 属性名里的每个字母变成 [aA] 类；- : . 是模式魔法字符，要转义
    local key = name:gsub("%a", function(c) return "[" .. c:lower() .. c:upper() .. "]" end)
        :gsub("([%-%:%.])", "%%%1")
    return attrs:match(key .. '%s*=%s*"([^"]*)"') or attrs:match(key .. "%s*=%s*'([^']*)'")
end

local function percent_decode(s)
    if not s:find("%", 1, true) then return s end
    return (s:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

local function normalize(path)
    local out = {}
    for seg in path:gmatch("[^/]+") do
        if seg == ".." then
            out[#out] = nil
        elseif seg ~= "." then
            out[#out + 1] = seg
        end
    end
    return table.concat(out, "/")
end

-- 相对路径 → zip 条目路径；外链/data URI 返回 nil
local function resolve(base_dir, href)
    href = href:match("^[^#]*")
    if href == "" or href:match("^data:") or href:match("^%a[%w+.-]*://") then return nil end
    return normalize((href:match("^/") and "" or base_dir) .. href)
end

local function visible_len(s)
    s = s:gsub("<script[^>]*>.-</script>", ""):gsub("<style[^>]*>.-</style>", "")
    s = s:gsub("<[^>]+>", ""):gsub("&%w+;", ""):gsub("%s+", "")
    return #s
end

--- 打开 zip 并走完一遍目录（Reader:next 会把条目登记进 arc.entries[路径]；libarchive 只能顺序读，
--- 之后 extractToMemory 需要回头时会自动重开）
local function open(file)
    local arc = Archiver.Reader:new()
    if not arc:open(file) then
        return nil, arc.err or "cannot open archive"
    end
    for _ in arc:iterate() do end
    if arc.err then
        local err = arc.err
        arc:close()
        return nil, err
    end
    return arc
end

local function entry_of(arc, path)
    if not path then return end
    local e = arc.entries[path] or arc.entries[percent_decode(path)]
    return e and e.mode == "file" and e or nil
end

local function readOpf(arc)
    local container = arc:extractToMemory("META-INF/container.xml")
    if not container then return nil, "EPUB has no META-INF/container.xml" end
    local opf_path = normalize(attr(container:match("<rootfile%s[^>]*>") or "", "full-path") or "")
    local opf = opf_path ~= "" and arc:extractToMemory(opf_path) or nil
    if not opf then return nil, "EPUB has no " .. opf_path end
    return opf, opf_path
end

local function parseMeta(opf)
    local meta = {}
    meta.title = opf:match("<dc:title[^>]*>([^<]*)</dc:title>")
    local authors = {}
    for v in opf:gmatch("<dc:creator[^>]*>([^<]*)</dc:creator>") do authors[#authors + 1] = v end
    if #authors > 0 then
        meta.authors = authors
        meta.author = table.concat(authors, "\n")
    end
    meta.language = opf:match("<dc:language[^>]*>([^<]*)</dc:language>")
    return meta
end

--- 只读书名/作者/语言（缓存命中时用，不解压任何正文和图片）
function M.meta(path)
    local arc = open(path)
    if not arc then return {} end
    local ok, opf = pcall(readOpf, arc)
    arc:close()
    return ok and opf and parseMeta(opf) or {}
end

--- 返回 plan 表（images/metadata/is_comic/fetch/close，见 build.lua），打不开 zip 时返回 nil, err
function M.list(path, opts)
    local arc, open_err = open(path)
    if not arc then return nil, open_err end
    local plan = { images = {}, metadata = {}, is_comic = false }
    plan.close = function() arc:close() end
    plan.fetch = function(_, i) -- 用 plan:fetch(i) 调用，首个参数是 plan 自身
        local data = arc:extractToMemory(plan.images[i].path)
        return data, data and IMAGE_EXT[plan.images[i].path:match("%.(%w+)$") or ""]
    end
    local ok, err = pcall(function()
        local opf, opf_path = readOpf(arc)
        if not opf then error(opf_path) end
        local opf_dir = opf_path:match("^(.*)/[^/]*$")
        opf_dir = opf_dir and opf_dir .. "/" or ""
        plan.metadata = parseMeta(opf)

        local by_id = {}
        for item in opf:gmatch("<item%s[^>]*>") do
            local id, href = attr(item, "id"), attr(item, "href")
            if id and href then by_id[id] = { href = href, mt = attr(item, "media-type") } end
        end

        local function is_page_image(e)
            return e and e.size >= MIN_PAGE_BYTES and IMAGE_EXT[e.path:match("%.(%w+)$") or ""]
        end
        local text_len, last = 0, nil
        local function push(e)
            if e.path ~= last then
                last = e.path
                plan.images[#plan.images + 1] = { path = e.path }
            end
        end
        for ref in opf:gmatch("<itemref%s[^>]*>") do
            if attr(ref, "linear") ~= "no" then
                local it = by_id[attr(ref, "idref")]
                local e = it and entry_of(arc, resolve(opf_dir, it.href))
                if is_page_image(e) then
                    push(e) -- spine 直接列图片（少见）
                elseif e then
                    -- XHTML/SVG 文档：按出现顺序收集 <img src> 与 <image xlink:href>
                    local doc = arc:extractToMemory(e.path) or ""
                    local base_dir = e.path:match("^(.*)/[^/]*$")
                    base_dir = base_dir and base_dir .. "/" or ""
                    text_len = text_len + visible_len(doc)
                    -- 小说在前几章就能判定：已累计成段文字而图只有零星几张（封面/插图），不再扫后面的章节
                    if not opts.force and text_len > PROBE_TEXT and #plan.images <= 2 then return end
                    for name, attrs in doc:gmatch("<([%w:]+)([^>]*)>") do
                        local ln = name:lower()
                        local href = (ln == "img" and attr(attrs, "src"))
                            or (ln == "image" and (attr(attrs, "xlink:href") or attr(attrs, "href")))
                        local target = href and entry_of(arc, resolve(base_dir, href))
                        if is_page_image(target) then push(target) end
                    end
                end
            end
        end
        local n = #plan.images
        plan.is_comic = n >= (opts.min_pages or 8) and (opts.force or text_len <= n * TEXT_PER_IMAGE)
    end)
    if not ok then
        arc:close()
        return nil, err
    end
    return plan
end

return M
