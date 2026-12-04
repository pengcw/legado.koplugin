local Backend = require("Legado/Backend")
local CoverMenu = require("Legado.book_list.init")
local M = CoverMenu:extend{}

local function cleanField(v)
    if type(v) ~= "string" then return "" end
    return v:gsub("[\r\n\t]+", " "):gsub("^%s+", ""):gsub("%s+$", "")
end

function M.bookItem(book)
    local author = cleanField(book.author)
    local parts = {}
    if author ~= "" then parts[#parts + 1] = author end
    local kind = cleanField(book.kind)
    if kind ~= "" then parts[#parts + 1] = kind:match("^[^,，]+") or kind end
    local latest = cleanField(book.latestChapterTitle or book.lastChapter)
    if latest ~= "" then
        parts[#parts + 1] = latest
    else
        local intro = cleanField(book.intro)
        if intro ~= "" then parts[#parts + 1] = intro end
    end
    local text = book.name .. (author ~= "" and ("(" .. author .. ")") or "")
    return {
        text = text,
        _list_text = text,
        book_row = { title = book.name, subtitle = table.concat(parts, " · ") },
        cover_url = type(book.coverUrl) == "string" and book.coverUrl ~= "" and book.coverUrl or nil,
        cover_base_url = book.bookUrl,
    }
end

function M:init()
    self.display_mode = Backend:getSettings().shelf_layout == "list" and "list" or "cover"
    CoverMenu.init(self)
end

function M.load_cover(item, online)
    local resource = require("Legado.resource_cache.store").publicImage(item.cover_url, item.cover_base_url, {allow_download = online})
    if resource and resource.path then return resource.path end
    return false, "cover_unavailable"
end

return M
