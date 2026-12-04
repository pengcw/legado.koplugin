
local ok_rjson, rjson = pcall(require, "rapidjson")
local lua_json
local function get_lua_json()
    if not lua_json then lua_json = require("json") end
    return lua_json
end

local function strip_null(v, null_sentinel)
    if null_sentinel == nil then return v end
    if v == null_sentinel then return nil end
    if type(v) == "table" then
        for k, child in pairs(v) do
            if type(k) == "string" and child == null_sentinel then
                v[k] = nil
            elseif type(child) == "table" then
                strip_null(child, null_sentinel)
            end
        end
    end
    return v
end

local M = {
    null = ok_rjson and rjson and rjson.null or nil,
}

function M.decode(str)
    if ok_rjson and rjson then
        local val, err = rjson.decode(str)
        if val == nil then return nil, err end
        return strip_null(val, rjson.null)
    end
    local lj = get_lua_json()
    local val, err = lj.decode(str)
    if val == nil then return nil, err end
    return strip_null(val, lj.util and lj.util.null)
end

function M.encode(value, opts)
    if ok_rjson and rjson then
        return rjson.encode(value, opts)
    end
    return get_lua_json().encode(value)
end

return M
