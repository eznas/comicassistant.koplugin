--[[--
旧版 MOBI（MOBI 版本 < 8，非 KF8；常见于 .mobi / .azw / .prc）纯图漫画的图片序列。

旧版 MOBI 的正文记录就是 HTML 片段，图片用 <img recindex="N"> 引用，
N 是相对「首个图片记录」的 1 基序号。这里只做两件事：
  1. 解压正文记录，统计可见文字与 <img>，判断是不是纯图漫画（小说在前几条记录就会提前退出）；
  2. 按 <img recindex> 的出现顺序给出图片记录号。
解压器与记录读取复用 comicbridge/kf8extractor 导出的函数。
]]

local K = require("comicbridge/kf8extractor")

local M = {}

local NULL_INDEX = 0xFFFFFFFF
local PROBE_RECORDS = 16   -- 连续这么多条正文记录都没有 <img> 且已有成段文字 → 判定为小说，提前退出
local PROBE_TEXT = 300
local TEXT_PER_IMAGE = 40  -- 平均每张图允许的可见文字数；纯图漫画接近 0

local function visible_len(s)
    s = s:gsub("<script[^>]*>.-</script>", ""):gsub("<style[^>]*>.-</style>", "")
    s = s:gsub("<[^>]+>", ""):gsub("&%w+;", ""):gsub("%s+", "")
    return #s
end

-- EXTH 书名/作者，旧文件回落 MOBI 头里的 Full Name
local function header_meta(header)
    local metadata = K.parse_exth(header)
    if not metadata.title or metadata.title == "" then
        local off, len = K.u32(header, 84), K.u32(header, 88)
        if len > 0 and off + len <= #header then metadata.title = header:sub(off + 1, off + len) end
    end
    return metadata
end

--- 只读书名/作者（缓存命中时用，不解压任何正文和图片；KF8 与旧版通用）
function M.meta(path)
    local sections = K.open_sections(path)
    local header = sections[1]
    sections.close()
    if not header or header:sub(17, 20) ~= "MOBI" then return {} end
    return header_meta(header)
end

--- 返回 plan 表（images/metadata/is_comic/fetch/close，见 build.lua）；
--- 版本 >= 8 或有 DRM 时报错，由调用方决定回落。
function M.list(path, opts)
    local sections = K.open_sections(path)
    local header = sections[1]
    if not header or header:sub(17, 20) ~= "MOBI" then
        sections.close()
        error("BOOKMOBI has no MOBI header")
    end
    local version = K.u32(header, 36)
    local encryption = K.u16(header, 12)
    if version >= 8 then
        sections.close()
        error("KF8 book must go through the KF8 extractor")
    end
    if encryption ~= 0 then
        sections.close()
        error("DRM-encrypted MOBI is not supported")
    end

    local compression = K.u16(header, 0)
    local text_records = K.u16(header, 8)
    local extra_flags = (#header >= 0xF4) and K.u16(header, 0xF2) or 0
    local first_image = K.u32(header, 108)
    local huff_offset = (#header >= 0x78) and K.u32(header, 0x70) or NULL_INDEX
    local huff_count = (#header >= 0x78) and K.u32(header, 0x74) or 0
    local huff = compression == 0x4448 and K.make_huff_reader(sections, huff_offset, huff_count) or nil

    local metadata = header_meta(header)

    -- 书里的图片记录总数是图片数的上界：文字累计一旦超过「上界 × 每图允许文字」，就不可能再是纯图漫画，
    -- 插图小说也能在开头几条记录内退出，不必把整本书解压完
    local has_resources = first_image ~= NULL_INDEX and first_image < sections.count
    local bail_text = TEXT_PER_IMAGE * (has_resources and (sections.count - first_image) or 0)
    local pieces, n_txt, n_img = {}, 0, 0
    local plan = { images = {}, metadata = metadata, is_comic = false }
    plan.close = function() sections.close() end
    plan.fetch = function(_, i)
        local data = sections[plan.images[i].sec0 + 1]
        return data, data and K.image_ext(data)
    end
    for sec0 = 1, text_records do
        local data = sections[sec0 + 1]
        if not data then
            sections.close()
            error("missing text record " .. sec0)
        end
        local ts = K.trailing_size(data, extra_flags)
        if ts > 0 then data = data:sub(1, #data - ts) end
        if compression == 2 then
            data = K.palmdoc_decompress(data)
        elseif compression == 0x4448 then
            data = K.huff_unpack(huff, data)
        elseif compression ~= 1 then
            sections.close()
            error("unknown MOBI compression " .. compression)
        end
        pieces[#pieces + 1] = data
        n_txt = n_txt + visible_len(data)
        n_img = n_img + select(2, data:gsub("<[iI][mM][gG]", ""))
        if not opts.force and (n_txt > bail_text or (sec0 >= PROBE_RECORDS and n_img == 0 and n_txt > PROBE_TEXT)) then
            return plan -- 文字书：images 为空，调用方 close() 后回落原生引擎
        end
    end

    -- 正文 <img recindex="N"> 的出现顺序即阅读顺序
    if n_img > 0 then
        local lower = table.concat(pieces):lower()
        for attrs in lower:gmatch("<img([^>]*)>") do
            local idx = tonumber(attrs:match('recindex%s*=%s*["\']?(%d+)'))
            if idx and idx > 0 then
                local sec0 = first_image + idx - 1
                local head = has_resources and sections:head(sec0 + 1, 16) or nil
                if head and K.image_ext(head) then plan.images[#plan.images + 1] = { sec0 = sec0 } end
            end
        end
    end
    -- 兜底：正文没引用（或只引用了少数）图片，但图片记录本身成规模、文字极少 → 按记录顺序全收
    if has_resources and #plan.images < (opts.min_pages or 8) then
        local all = {}
        for sec0 = first_image, sections.count - 1 do
            local head = sections:head(sec0 + 1, 16)
            if head and K.image_ext(head) then all[#all + 1] = { sec0 = sec0 } end
        end
        if #all > #plan.images and (opts.force or n_txt <= #all * TEXT_PER_IMAGE) then
            plan.images = all
        end
    end
    local n = #plan.images
    plan.is_comic = n >= (opts.min_pages or 8) and (opts.force or n_txt <= n * TEXT_PER_IMAGE)
    return plan
end

return M
