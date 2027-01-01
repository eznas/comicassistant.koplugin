--[[--
兼容漫画格式：AZW/AZW3/EPUB/MOBI 的纯图漫画用 KOReader 的 PDF/CBZ 引擎打开。

做法是注册一个文档 provider（权重高于 crengine / MuPDF / azw3reader），打开文件时：
  - 是纯图漫画 → 把图片序列转成缓存 CBZ（comicbridge/build.lua），本对象改挂
    PdfDocument 的元表去打开那个 CBZ；file 字段仍是原文件，所以 .sdr、书架、
    阅读进度、缓存键都跟着原书走；
  - 不是（文字书、DRM、解析失败、开关关闭）→ 改挂原生 provider 的元表，行为与没装本功能完全一致。
于是对比度/白色阈值/去水印/重排等分页文档操作全部可用，漫画助手的拼页/分屏/增强也直接生效。

用户在文件浏览器「打开方式」里明确选了本项 → force 模式：不做纯图判定，有多少图转多少。
]]

local Document = require("document/document")
local DocumentRegistry = require("document/documentregistry")
local PdfDocument = require("document/pdfdocument")
local logger = require("logger")

local M = {}

M.PROVIDER_KEY = "comicassistant_comicbridge"
M.SETTING = "comicassistant_compat_formats"
M.EXTENSIONS = { "epub", "mobi", "azw", "azw3" }
M.L = function(_, en) return en end -- main.lua 注入中英切换

-- 打开缓存 CBZ 的 PdfDocument：只在 MuPDF 打开那一刻换成 CBZ 路径
local BridgedPdf = PdfDocument:extend{
    provider = M.PROVIDER_KEY,
}

function BridgedPdf:init()
    local file = self.file
    self.file = self._cbz_path
    PdfDocument.init(self)
    self.file = file
end

-- CBZ 自己没有书名/作者，用原书的
function BridgedPdf:getDocumentProps()
    local props = PdfDocument.getDocumentProps(self) or {}
    local meta = self._comicbridge_meta or {}
    for k, v in pairs({ title = meta.title, authors = meta.authors, author = meta.author, language = meta.language }) do
        if v and v ~= "" and (not props[k] or props[k] == "") then props[k] = v end
    end
    return props
end

-- CBZ 没有大纲，章节目录是 build 转换时从原书 NCX 映射到页码、存在侧车里的
function BridgedPdf:getToc()
    local meta = self._comicbridge_meta
    if meta and meta.toc and #meta.toc > 0 then return meta.toc end
    return PdfDocument.getToc(self)
end

local ComicBridgeDocument = Document:extend{
    provider = M.PROVIDER_KEY,
}

function M.enabled()
    return G_reader_settings:readSetting(M.SETTING) ~= false
end

function M.isForced(file)
    local key = M.PROVIDER_KEY
    return DocumentRegistry:getAssociatedProviderKey(file, false) == key
        or DocumentRegistry:getAssociatedProviderKey(file, true) == key
end

function M.nativeProvider(file)
    for _, p in ipairs(DocumentRegistry:getProviders(file) or {}) do
        if p.provider.provider ~= M.PROVIDER_KEY then return p.provider end
    end
end

function M.open(file)
    if not M.enabled() then return nil, "disabled" end
    -- 首次转换期间 UI 会静默阻塞几十秒（用户明确不要任何进度提示）；转换进度回调
    -- （on_build/on_progress）在 build.lua 里保留，想恢复提示只需在这里重新接上
    return require("comicbridge/build").get(file, { force = M.isForced(file) })
end

function ComicBridgeDocument:init()
    local ok, info = pcall(M.open, self.file)
    if ok and info then
        self._cbz_path = info.cbz
        self._comicbridge_meta = info.meta
        -- 改挂 PdfDocument 系元表（Document:extend 会顺带设好 __index），再按 CBZ 打开
        return BridgedPdf:new(self)
    end
    logger.info("comicassistant: comic bridge not used for", self.file, "-", info)
    local native = M.nativeProvider(self.file)
    if not native then error(info) end
    -- 同理改挂原生 provider：行为与直接用它打开完全一致
    return native:new(self)
end

--- 在插件模块加载时调用（任何文档被打开之前，含文件浏览器后台提取封面）
function M.register()
    if DocumentRegistry.known_providers[M.PROVIDER_KEY] then return end
    ComicBridgeDocument.provider_name = M.L("漫画助手：兼容漫画（CBZ 引擎）", "Comic Assistant: image-comic bridge (CBZ engine)")
    local mimetypes = {
        epub = "application/epub+zip",
        mobi = "application/x-mobipocket-ebook",
        azw = "application/vnd.amazon.mobi8-ebook",
        azw3 = "application/vnd.amazon.mobi8-ebook",
    }
    for _, ext in ipairs(M.EXTENSIONS) do
        -- 权重高于 crengine(90/100)、MuPDF(50/80) 与 azw3reader(120)
        DocumentRegistry:addProvider(ext, mimetypes[ext], ComicBridgeDocument, 130)
    end
end

return M
