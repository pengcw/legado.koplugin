local lfs = require("libs/libkoreader-lfs")
local sha = require("ffi/sha2")
local url = require("socket.url")
local image_meta = require("Legado.Helper.image_meta")

local Cache = {}
Cache.__index = Cache
local MAX_ITEM, MAX_TOTAL, MAX_META, MAX_AGE = 5*1024*1024, 500*1024*1024, 16384, 86400

local function failure(kind, message)
    return nil, {kind = kind, message = message}
end

local function finite(n)
    return type(n) == "number" and n == n and n > -math.huge and n < math.huge
end

local function digest(s)
    return type(s) == "string" and #s == 64 and s:match("^[0-9a-f]+$") ~= nil
end

local function directory(path, create)
    local info = lfs.symlinkattributes(path)
    if not info and create then
        lfs.mkdir(path)
        info = lfs.symlinkattributes(path)
    end
    return info and info.mode == "directory"
end

local function read_file(path, limit)
    local info = lfs.symlinkattributes(path)
    if not info or info.mode ~= "file" or info.size > limit then return end
    local file = io.open(path, "rb")
    if not file then return end
    local data = file:read(limit + 1)
    file:close()
    if data and #data <= limit then return data end
end

local function verify_image(path, size, hash)
    local info = lfs.symlinkattributes(path)
    if not info or info.mode ~= "file" or info.size ~= size then return false end
    local file = io.open(path, "rb")
    if not file then return false end
    local ok, valid = pcall(function()
        local feeder, total = sha.sha256(), 0
        while true do
            local chunk = file:read(64 * 1024)
            if not chunk then break end
            total = total + #chunk
            if total > size then return false end
            feeder = feeder(chunk)
        end
        return total == size and feeder() == hash
    end)
    file:close()
    return ok and valid == true
end

local function acquire_lock(dir)
    local lock, err = lfs.lock_dir(dir, 300)
    if lock then return lock end
    local path = dir .. "/lockfile.lfs"
    if err == nil then return nil end
    if err == "File exists" then
        local info = lfs.symlinkattributes(path)
        if not info or info.mode ~= "directory" then return nil end
    end
    if not require("Legado.Helper.FS").tryAcquireDirectoryLock(path, 300) then return nil end
    return {free = function() lfs.rmdir(path) end}
end

local function with_lock(dir, operation)
    local lock = acquire_lock(dir)
    if not lock then return failure("cache_busy", "resource cache is busy") end
    local ok, result, err = pcall(operation)
    lock:free()
    if not ok then return failure("cache_unavailable", "resource cache operation failed") end
    return result, err
end

local months = {Jan=1, Feb=2, Mar=3, Apr=4, May=5, Jun=6,
    Jul=7, Aug=8, Sep=9, Oct=10, Nov=11, Dec=12}
local function http_date(value)
    if type(value) ~= "string" then return end
    local day, month, year, hour, minute, second =
        value:match("^%a%a%a, (%d%d?) (%a%a%a) (%d%d%d%d) (%d%d):(%d%d):(%d%d) GMT$")
    if not day or not months[month] then return end
    local parts = {year=tonumber(year), month=months[month], day=tonumber(day),
        hour=tonumber(hour), min=tonumber(minute), sec=tonumber(second), isdst=false}
    if parts.day < 1 or parts.day > 31 or parts.hour > 23 or parts.min > 59 or parts.sec > 59 then return end
    local stamp = os.time(parts)
    if not stamp then return end
    local utc = os.date("!*t", stamp)
    utc.isdst = false
    return stamp + os.difftime(stamp, os.time(utc))
end

local function headers_lower(headers)
    local result = {}
    for name, value in pairs(headers or {}) do
        if type(name) == "string" and type(value) == "string" then
            result[name:lower()] = value
        end
    end
    return result
end

local function ttl(headers, current)
    local max_age
    for part in (headers["cache-control"] or ""):gmatch("[^,]+") do
        local name, amount = part:match("^%s*([^=]+)=%s*(.-)%s*$")
        if name and name:gsub("%s+$", ""):lower() == "max-age" then
            amount = amount:match('^"?(%d+)"?$')
            local seconds = amount and tonumber(amount)
            if finite(seconds) then max_age = math.min(max_age or seconds, seconds) end
        end
    end
    local response_date = http_date(headers.date)
    local expiry = http_date(headers.expires)
    local lifetime = max_age
    if not lifetime and expiry then lifetime = math.max(0, expiry - (response_date or current)) end
    lifetime = lifetime or MAX_AGE
    local age = tonumber(headers.age) or 0
    if not finite(age) or age < 0 then age = 0 end
    local elapsed = math.max(age, response_date and math.max(0, current-response_date) or 0)
    if not max_age and expiry and not response_date then elapsed = 0 end
    return math.max(0, math.min(MAX_AGE, lifetime-elapsed))
end

local function resolve(reference, base)
    local raw = reference:match("^%s*(.-)%s*$")
    if raw:sub(1, 1) == "#" or raw:lower():match("^data:") then
        return nil, nil, raw
    end
    if raw == "" or #raw > 8192 or raw:find("[%c%s]") then return end
    local absolute = url.absolute(base or "", raw)
    local parsed = absolute and url.parse(absolute)
    if not parsed then return end
    parsed.scheme = parsed.scheme and parsed.scheme:lower()
    if (parsed.scheme ~= "http" and parsed.scheme ~= "https")
        or not parsed.host or parsed.host == "" or parsed.userinfo
        or parsed.user or parsed.password then return end
    local fragment = parsed.fragment
    parsed.fragment = nil
    parsed.host = parsed.host:lower()
    if not parsed.path or parsed.path == "" then parsed.path = "/" end
    return url.build(parsed), fragment
end

local function filename(kind, hash, format)
    if kind == "css" then return "raw-css-" .. hash .. ".body" end
    if image_meta.FORMAT_EXTENSION[format] then return "image-" .. hash .. "." .. format end
end

local function result_for(entry, dir, data)
    return {filename = entry.filename, path = dir .. "/" .. entry.filename,
        final_url = entry.final_url, kind = entry.kind, data = entry.kind == "css" and data or nil}
end

local function display(result, fragment)
    local copy = {}
    for key, value in pairs(result) do copy[key] = value end
    copy.fragment = fragment
    copy.reference = result.filename .. (fragment ~= nil and "#" .. fragment or "")
    return copy
end

function Cache.new(options)
    options = options or {}
    local root = options.root
    assert(type(root) == "string" and root:sub(1, 1) == "/" and not root:find("%c"), "trusted absolute root required")
    for part in root:gmatch("[^/]+") do assert(part ~= "..", "invalid root") end
    root = root:gsub("/+$", "")
    return setmetatable({root = root ~= "" and root or "/", download = options.download, revalidate = options.revalidate,
        clock = options.clock or os.time, json = options.json or require("rapidjson"),
        limits = options.limits, requests = 0, bytes = 0, results = {}}, Cache)
end

function Cache:_directory(create)
    if not directory(self.root, false) then return end
    local parent = self.root:gsub("/+$", "") .. "/resources"
    if not directory(parent, create) then return end
    local dir = parent .. "/preview"
    if directory(dir, create) then return dir end
end

local function mark_in_use(dir)
    local path = dir .. "/.preview-session"
    local token = require("Legado/PlgState").preview_session
    return read_file(path, 128) == token or require("Legado.Helper.FS").writeAtomic(path, token, nil, false)
end

function Cache:_read(dir, address, kind, allow_stale)
    local encoded = read_file(dir .. "/resource-" .. sha.sha256(address) .. ".meta", MAX_META)
    if not encoded then return end
    local ok, entry = pcall(self.json.decode, encoded)
    if not ok or type(entry) ~= "table" or entry.version ~= 1
        or entry.url ~= address or entry.kind ~= kind or not digest(entry.hash)
        or not finite(entry.size) or entry.size < 0 or entry.size % 1 ~= 0 or entry.size > MAX_ITEM
        or not finite(entry.fetched_at) or not finite(entry.expires_at)
        or entry.expires_at < entry.fetched_at or entry.expires_at-entry.fetched_at > MAX_AGE
        or (not allow_stale and entry.expires_at <= self.clock())
        or type(entry.final_url) ~= "string" then return end
    local final = resolve(entry.final_url)
    local expected = filename(kind, entry.hash, entry.format)
    if not final or not expected or expected ~= entry.filename then return end
    local path = dir .. "/" .. expected
    local data
    if kind == "image" then
        if not verify_image(path, entry.size, entry.hash) then return end
    else
        data = read_file(path, entry.size)
        if not data or #data ~= entry.size or sha.sha256(data) ~= entry.hash then return end
    end
    if not mark_in_use(dir) then return end
    return result_for(entry, dir, data), entry
end

local function refresh(entry, headers, now)
    local saved = entry.validation or {}
    if headers.date then saved.age = nil end
    for _, key in ipairs({"etag", "last-modified", "cache-control", "expires", "date", "age"}) do
        local v = headers[key]
        if v and #v <= 1024 and not v:find("%c") then saved[key] = v end
    end
    if saved.etag or saved["last-modified"] then entry.validation = saved end
    entry.fetched_at, entry.expires_at = now, now + ttl(saved, now)
end

function Cache:_publish(address, final_url, kind, data, headers, format)
    local current, hash = self.clock(), sha.sha256(data)
    local entry = {version=1, url=address, final_url=final_url, kind=kind, hash=hash,
        size=#data, fetched_at=current, expires_at=current+ttl(headers, current), format=format}
    if self.revalidate then refresh(entry, headers, current) end
    entry.filename = filename(kind, hash, format)
    local encoded = self.json.encode(entry)
    if #encoded > MAX_META then return failure("limit_exceeded", "resource metadata too large") end
    local path, err = self:_store(entry.filename, data, "resource-" .. sha.sha256(address) .. ".meta",
        encoded, kind == "image" and hash or nil)
    if not path then return nil, err end
    return result_for(entry, path:match("^(.*)/[^/]+$"), data)
end

local function reclaim(dir, total, target, keep, clock, json, cold)
    local refs, raw = {}, {}
    for name in lfs.dir(dir) do
        local key = name:match("^resource%-([0-9a-f]+)%.meta$")
        local hash = name:match("^raw%-css%-([0-9a-f]+)%.body$")
        if digest(key) then
            local bytes = read_file(dir .. "/" .. name, MAX_META)
            local ok, meta = pcall(json.decode, bytes or "")
            if ok and type(meta) == "table" then
                if finite(meta.expires_at) and meta.expires_at <= clock and os.remove(dir .. "/" .. name) then
                    total = total - #bytes
                elseif type(meta.filename) == "string" then
                    refs[meta.filename] = true
                end
            end
        else
            local css = cold and digest(name:match("^css%-([0-9a-f]+)%.css$"))
            local image, ext = name:match("^image%-([0-9a-f]+)%.([a-z]+)$")
            if css then
                local data = read_file(dir .. "/" .. name, MAX_ITEM)
                if not data then return total end
                for ref in data:gmatch("[%w%-]+%.[a-z]+") do refs[ref] = true end
            end
            if name ~= keep and (digest(hash) or css or (cold and digest(image) and image_meta.FORMAT_EXTENSION[ext])) then
                local info = lfs.symlinkattributes(dir .. "/" .. name)
                if info and info.mode == "file" then raw[#raw+1] = {name=name, size=info.size, age=info.modification or 0} end
            end
        end
    end
    table.sort(raw, function(a,b) return a.age < b.age end)
    local now = os.time()
    for _, file in ipairs(raw) do
        if total <= target then break end
        local fresh = not cold and file.age > 0 and (now - file.age) <= 60
        if not refs[file.name] and not fresh and os.remove(dir .. "/" .. file.name) then total = total - file.size end
    end
    return total
end

local function directory_size(dir)
    local total = 0
    for name in lfs.dir(dir) do
        local info = lfs.symlinkattributes(dir .. "/" .. name)
        if info and info.mode == "file" then total = total + info.size end
    end
    return total
end

function Cache:clean_startup()
    local dir = self:_directory(false)
    if not dir then return end
    return with_lock(dir, function()
        local total = directory_size(dir)
        if total < 450*1024*1024 then return total end
        local cold = read_file(dir .. "/.preview-session", 128) ~= require("Legado/PlgState").preview_session
        return reclaim(dir, total, 400*1024*1024, nil, self.clock(), self.json, cold)
    end)
end

function Cache:_store(name, data, meta_name, encoded, image_hash)
    local dir = self:_directory(true)
    if not dir then return failure("cache_unavailable", "resource directory unavailable") end
    if not mark_in_use(dir) then return failure("cache_unavailable", "session marker unavailable") end
    local target = dir .. "/" .. name
    local matches = image_hash and verify_image(target, #data, image_hash)
        or (not image_hash and read_file(target, MAX_ITEM) == data)
    local write_body = not matches
    if not write_body and not encoded then return target end
    local total = directory_size(dir)
    local pending = (write_body and #data or 0) + (encoded and #encoded or 0)
    if total + pending > MAX_TOTAL then
        local reclaimed, err = with_lock(dir, function()
            local locked_total = directory_size(dir)
            if locked_total + pending > MAX_TOTAL then
                locked_total = reclaim(dir, locked_total, 450*1024*1024 - pending, name, self.clock(), self.json)
            end
            return locked_total
        end)
        if not reclaimed then return nil, err end
        total = reclaimed
    end
    if total + pending > MAX_TOTAL then
        return failure("limit_exceeded", "resource directory quota exceeded")
    end
    local writeAtomic = require("Legado.Helper.FS").writeAtomic
    if write_body and not writeAtomic(target, data, nil, false) then
        return failure("cache_unavailable", "resource body write failed")
    end
    if encoded and not writeAtomic(dir .. "/" .. meta_name, encoded, nil, false) then
        return failure("cache_unavailable", "resource metadata write failed")
    end
    return target
end

function Cache:store_css(data)
    if type(data) ~= "string" then return failure("invalid_argument", "CSS bytes required") end
    if #data > MAX_ITEM then return failure("limit_exceeded", "derived CSS too large") end
    local name = "css-" .. sha.sha256(data) .. ".css"
    local path, err = self:_store(name, data)
    if not path then return nil, err end
    return {filename=name, reference=name, path=path, kind="css", data=data}
end

function Cache:_fetch(address, kind)
    local dir = self:_directory(false)
    local stale
    if dir then
        local hit, entry = self:_read(dir, address, kind, self.revalidate)
        if hit then
            if entry.expires_at > self.clock() then
                hit.disk_cache_hit = true
                return hit
            end
            if entry.validation then stale = entry end
        end
    end
    local limits = self.limits
    if limits == false then
        self.requests, self.bytes = 0, 0
        limits = {max_requests = 6, max_bytes = MAX_ITEM, deadline = self.clock() + 30}
    end
    if type(self.download) ~= "function" then return failure("unavailable", "resource downloader unavailable") end
    if type(limits) ~= "table" or not finite(limits.max_requests)
        or limits.max_requests < 1 or limits.max_requests % 1 ~= 0
        or not finite(limits.max_bytes) or limits.max_bytes < 1 or limits.max_bytes % 1 ~= 0
        or not finite(limits.deadline) then
        return failure("invalid_budget", "resource download limits required")
    end
    if self.requests >= limits.max_requests or self.bytes >= limits.max_bytes
        or self.clock() >= limits.deadline then
        return failure("limit_exceeded", "resource preparation budget exhausted")
    end
    local allowance = math.min(MAX_ITEM, limits.max_bytes-self.bytes)
    self.requests = self.requests + 1
    local ok, response, err = pcall(self.download, address, kind,
        {max_bytes=allowance, deadline=limits.deadline, conditional=stale,
            max_requests=limits.max_requests-self.requests+1})
    local data = ok and type(response) == "table" and response.data
    local accounting=ok and (type(response)=="table" and response or type(err)=="table" and err)
    local request_count=accounting and accounting.requests
    if finite(request_count) and request_count>=0 and request_count%1==0 then
        self.requests=self.requests+request_count-1
    end
    local received=accounting and accounting.bytes_received
    if received==nil then received=type(data)=="string" and #data end
    if type(data)=="string" and finite(received) then received=math.max(received,#data) end
    if not finite(received) or received < 0 then received = allowance end
    self.bytes = self.bytes + received
    if not ok or type(data) ~= "string" or response.complete == false then
        local kind=ok and type(err)=="table" and err.kind=="limit_exceeded" and "limit_exceeded" or "download_failed"
        return failure(kind, "resource download failed")
    end
    if #data > allowance or self.bytes > limits.max_bytes or self.requests > limits.max_requests
        or self.clock() >= limits.deadline then
        return failure("limit_exceeded", "resource download exceeded preparation budget")
    end
    if type(response.final_url) ~= "string" or type(response.headers) ~= "table" then
        return failure("invalid_response", "complete resource response required")
    end
    local final_url = resolve(response.final_url)
    if not final_url then return failure("invalid_response", "invalid final resource URL") end
    local headers = headers_lower(response.headers)
    if response.code == 304 then
        if not stale or final_url ~= stale.final_url then return failure("invalid_response", "unexpected 304") end
        local hit, entry = self:_read(dir, address, kind, true)
        if not hit or entry.hash ~= stale.hash then return failure("unavailable", "validated image unavailable") end
        refresh(entry, headers, self.clock())
        local meta = dir .. "/resource-" .. sha.sha256(address) .. ".meta"
        if not require("Legado.Helper.FS").writeAtomic(meta, self.json.encode(entry), nil, false) then
            return failure("cache_unavailable", "resource metadata write failed")
        end
        hit.revalidated = true
        return hit
    end
    local mime = (headers["content-type"] or ""):lower():match("^%s*([^;%s]+)") or ""
    local format
    if kind == "image" then
        if mime ~= "" and mime ~= "application/octet-stream" and mime:sub(1, 6) ~= "image/" then
            return failure("invalid_response", "resource is not an image")
        end
        format = image_meta.sniff_format(data)
        if not format or not image_meta.is_valid_image(data) then
            if mime == "image/svg+xml" and data:sub(1, 1024):match("<svg[%s>]") then
                format = "svg"
            else
                return failure("invalid_response", "invalid image bytes")
            end
        end
    elseif mime ~= "" and mime ~= "text/css" and mime ~= "application/octet-stream" then
        return failure("invalid_response", "resource is not a stylesheet")
    end
    return self:_publish(address, final_url, kind, data, headers, format)
end

function Cache:fetch(reference, base_url, kind)
    if type(reference) ~= "string" or (kind ~= "image" and kind ~= "css") then
        return failure("invalid_argument", "resource reference and kind required")
    end
    local ok, address, fragment, passthrough = pcall(resolve, reference, base_url)
    if not ok then return failure("invalid_argument", "invalid resource URL") end
    if passthrough then return {reference=passthrough, passthrough=true, kind=kind} end
    if not address then return failure("invalid_argument", "only HTTP(S) resources are supported") end
    local key = kind .. ":" .. address
    local saved = self.results[key]
    if not saved then
        local success, resource, err = pcall(self._fetch, self, address, kind)
        if not success then resource, err = failure("cache_unavailable", "resource preparation failed") end
        saved = {resource=resource, error=err}
        self.results[key] = saved
    end
    if saved.resource then return display(saved.resource, fragment) end
    return nil, saved.error
end

function Cache.publicImage(reference, base, options)
    local cache = Cache.new{
        root = require("Legado.Helper.Env").getTempDirectory(),
        limits = false, revalidate = true,
        download = options and options.allow_download == true and require("Legado.resource_cache.downloader").new() or nil,
    }
    local resource, err = cache:fetch(reference, base, "image")
    if resource and resource.revalidated then
        require("Legado.Helper.Probe").event("Cover", "封面缓存复验命中", resource.filename)
    elseif resource and resource.disk_cache_hit then
        require("Legado.Helper.Probe").event("Cover", "封面缓存命中", resource.filename)
    end
    return resource, err
end

return Cache
