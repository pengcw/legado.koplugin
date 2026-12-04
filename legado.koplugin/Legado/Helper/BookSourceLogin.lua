
local M = {}

function M.hasNonemptyValue(value)
    if type(value) == "string" then return value:match("%S") ~= nil end
    if type(value) == "number" then return value ~= 0 end
    if type(value) ~= "table" then return false end
    for _, child in pairs(value) do
        if M.hasNonemptyValue(child) then return true end
    end
    return false
end

local function has_login_ui(value)
    if type(value) ~= "string" then return false end
    local trimmed = value:match("^%s*(.-)%s*$")
    return trimmed ~= "" and not trimmed:match("^%[%s*%]$")
        and not trimmed:match("^{%s*}$") and trimmed ~= "null"
end

local function has_http_login_url(source)
    local value = source.loginUrl
    if type(value) ~= "string" or value == "" then return false end
    local first_line = value:match("([^\r\n]*)") or value
    local candidate = first_line:match("^%s*(.-)%s*$")
    if candidate == "" or candidate:find("%s")
            or candidate:match("^<js>") or candidate:match("^@js:") or candidate:match("^js:") then
        return false
    end
    candidate = candidate:gsub("[;,%.]+$", "")

    local ok, socket_url = pcall(require, "socket.url")
    if not ok then return false end
    local resolved = candidate
    if not candidate:lower():match("^https?://") then
        local base_url = source.bookSourceUrl
        if type(base_url) ~= "string" or not base_url:match("^https?://") then return false end
        local resolved_ok, absolute = pcall(socket_url.absolute, base_url, candidate)
        if not resolved_ok or type(absolute) ~= "string" then return false end
        resolved = absolute
    end
    local parsed_ok, parsed = pcall(socket_url.parse, resolved)
    return parsed_ok and type(parsed) == "table"
        and type(parsed.scheme) == "string" and parsed.scheme:lower():match("^https?$") ~= nil
        and type(parsed.host) == "string" and parsed.host ~= ""
end

local function mask_value(value)
    local text = tostring(value or ""):match("^%s*(.-)%s*$")
    if text == "" then return nil end
    local chars = require("util").splitToChars(text)
    if #chars <= 4 then return chars[1] .. "***" end
    local n = #chars <= 8 and 2 or 3
    return table.concat(chars, "", 1, n) .. (n == 2 and "***" or "****") .. table.concat(chars, "", #chars - n + 1)
end

function M.summarizeCredential(form_data, login_ui_fields, updated_at)
    local summary
    if type(form_data) == "table" and type(login_ui_fields) == "table" then
        for _, field in ipairs(login_ui_fields) do
            if type(field) == "table" and field.type ~= "password" and field.type ~= "button" then
                local key = field.name or field.key
                local val = key and form_data[key]
                if type(val) == "string" and val:match("%S") then
                    summary = mask_value(val)
                    if summary then break end
                end
            end
        end
    end
    local ts = tonumber(updated_at) or 0
    if summary then
        return ts > 0 and string.format("%s · %s", summary, os.date("%m-%d", ts)) or summary
    end
    return ts > 0 and os.date("已保存登录 · %m-%d %H:%M", ts) or "已保存登录"
end

function M.hasLogin(source)
    if type(source) ~= "table" then return false end
    return has_login_ui(source.loginUi)
        or has_http_login_url(source)
        or M.hasNonemptyValue(source.session)
        or M.hasNonemptyValue(source.loginData)
end

return M
