
local CopasRuntime = require("Legado.Helper.CopasRuntime")

local copas_http_mod
local ltn12_mod

local m = {}

function m.call(args, req)
    if not CopasRuntime.is_copas() then
        return nil
    end
    if not copas_http_mod then
        copas_http_mod = require("Legado.vendor.copas.http")
    end
    if not ltn12_mod then
        ltn12_mod = require("ltn12")
    end

    req:finalize()

    local headers = {}
    if type(req.headers) == "table" then
        for k, v in pairs(req.headers) do
            if type(k) == "string" then
                headers[k] = v
            end
        end
    end

    local payload = req.env and req.env.spore and req.env.spore.payload
    local source
    if type(payload) == "string" then
        source = ltn12_mod.source.string(payload)
        if not headers["content-length"] and not headers["Content-Length"] then
            headers["content-length"] = tostring(#payload)
        end
    end

    local co = coroutine.running()
    local timeouts = args and args.app and args.app._co_timeouts and co and args.app._co_timeouts[co]
    local timeout = timeouts and {
        connect = timeouts[1] or 10,
        send = timeouts[1] or 10,
        receive = timeouts[2] or timeouts[1] or 20,
    } or 20

    local chunks = {}
    local ok, code, resp_headers = copas_http_mod.request({
        url = req.url,
        method = (req.env and req.env.REQUEST_METHOD) or "GET",
        headers = headers,
        source = source,
        sink = ltn12_mod.sink.table(chunks),
        timeout = timeout,
    })

    if not ok then
        error(tostring(code or "network error"), 0)
    end

    local lower_headers = {}
    if type(resp_headers) == "table" then
        for k, v in pairs(resp_headers) do
            if type(k) == "string" then
                lower_headers[k:lower()] = v
            end
        end
    end

    return {
        request = req,
        status = tonumber(code) or code,
        headers = lower_headers,
        body = table.concat(chunks),
    }
end

return m
