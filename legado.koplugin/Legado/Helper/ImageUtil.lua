local util = require("util")
local logger = require("logger")
local ffi
local H = require("Legado/Helper")
local FS = require("Legado.Helper.FS")
local Env = require("Legado.Helper.Env")
local httpReq = require("Legado.Helper.Http")
local Probe = require("Legado.Helper.Probe")
local image_meta = require("Legado.Helper.image_meta")

local LEGADO_ERR_PREFIX = '{"isSuccess":false'
local function detect_server_error(data)
    if type(data) ~= "string" or #data < 4 then return nil end
    if #data >= #LEGADO_ERR_PREFIX
            and data:sub(1, #LEGADO_ERR_PREFIX) == LEGADO_ERR_PREFIX then
        return data:match('"errorMsg"%s*:%s*"([^"]*)"') or "legado 代理返回错误响应"
    end
    local head = data:sub(1, 128):lower()
    if head:find("<!doctype html", 1, true) or head:find("<html", 1, true) then
        return "服务器返回 HTML 页面（非图片）"
    end
    if head:find("404", 1, true) and head:find("not found", 1, true) then
        return "服务器返回 404 文本（非图片）"
    end
    return nil
end

local M = {}

local LOCAL_DEBUG_SAVE_INVALID = false

local function debug_save_invalid(data, reason, url)
    if not LOCAL_DEBUG_SAVE_INVALID then return end
    if type(data) ~= "string" or #data == 0 then return end
    local ok = pcall(function()
        local dir = Env.getTempDirectory()
        FS.checkAndCreateFolder(FS.joinPath(dir, "invalid_covers"))
        local name = string.format("%s_%s.raw", reason, H.md5(url or tostring(#data)))
        local path = FS.joinPath(FS.joinPath(dir, "invalid_covers"), name)
        util.writeToFile(data, path, true)
        logger.warn("download_image: 无效图片数据已保留供分析 ->", path,
            "size=", #data, "url=", tostring(url))
    end)
    if not ok then
        logger.warn("download_image: 无效图片数据保留失败")
    end
end

local libz
local zlib_initialized = false
local function init_zlib()
    if zlib_initialized then return end
    ffi = require("ffi")
    if not pcall(ffi.typeof, "z_stream") then
        ffi.cdef[[
            typedef void *(*z_alloc_func)(void *opaque, unsigned int items, unsigned int size);
            typedef void (*z_free_func)(void *opaque, void *address);
            typedef struct z_stream_s {
                const unsigned char *next_in;
                unsigned int avail_in;
                unsigned long total_in;
                unsigned char *next_out;
                unsigned int avail_out;
                unsigned long total_out;
                const char *msg;
                void *state;
                z_alloc_func zalloc;
                z_free_func zfree;
                void *opaque;
                int data_type;
                unsigned long adler;
                unsigned long reserved;
            } z_stream;
        ]]
    end
    pcall(ffi.cdef, "const char *zlibVersion(void);")
    pcall(ffi.cdef, "int inflateInit2_(z_stream *strm, int windowBits, const char *version, int stream_size);")
    pcall(ffi.cdef, "int inflate(z_stream *strm, int flush);")
    pcall(ffi.cdef, "int inflateEnd(z_stream *strm);")
    if pcall(ffi.typeof, "z_stream") then
        local ok, lib = pcall(function() return ffi.loadlib("z", 1) end)
        if not (ok and lib) then
            ok, lib = pcall(ffi.load, "z")
        end
        libz = ok and lib or nil
    end
    zlib_initialized = true
end

local Z_NO_FLUSH = 0
local Z_OK = 0
local Z_STREAM_END = 1
local GUNZIP_CHUNK_SIZE = 32 * 1024
local MAX_IMAGE_DOWNLOAD = 128 * 1024 * 1024
local MAX_GUNZIP_OUTPUT = 64 * 1024 * 1024

local function get_zlib_version()
    if not libz then return nil end
    local ok, version = pcall(function()
        return ffi.string(libz.zlibVersion())
    end)
    return ok and version or nil
end

function M.gunzip(data, options)
    local max_output = options and options.max_output or MAX_GUNZIP_OUTPUT
    if type(max_output) ~= "number" or max_output % 1 ~= 0
        or max_output < 1 or max_output > MAX_GUNZIP_OUTPUT then
        return nil, "invalid inflate output limit"
    end
    if type(data) ~= "string" or data:sub(1, 2) ~= "\x1f\x8b" then
        return nil, "not gzip"
    end
    init_zlib()
    if not libz then return nil, "zlib unavailable" end

    local version = get_zlib_version()
    if not version then return nil, "zlib version unavailable" end

    local strm = ffi.new("z_stream")
    strm.next_in = ffi.cast("const unsigned char*", data)
    strm.avail_in = #data

    local ret = libz.inflateInit2_(strm, 31, version, ffi.sizeof("z_stream"))
    if ret ~= Z_OK then
        return nil, "inflateInit2 failed: " .. tostring(ret)
    end

    local chunks = {}
    local total = 0
    while true do
        local out = ffi.new("unsigned char[?]", GUNZIP_CHUNK_SIZE)
        strm.next_out = out
        strm.avail_out = GUNZIP_CHUNK_SIZE

        ret = libz.inflate(strm, Z_NO_FLUSH)
        local produced = GUNZIP_CHUNK_SIZE - tonumber(strm.avail_out)
        if produced > 0 then
            total = total + produced
            if total > max_output then
                libz.inflateEnd(strm)
                return nil, "inflate output too large"
            end
            chunks[#chunks + 1] = ffi.string(out, produced)
        end

        if ret == Z_STREAM_END then
            if options and options.strict and strm.avail_in ~= 0 then
                libz.inflateEnd(strm)
                return nil, "trailing gzip data"
            end
            break
        end
        if ret ~= Z_OK then
            local err = strm.msg ~= nil and ffi.string(strm.msg) or tostring(ret)
            libz.inflateEnd(strm)
            return nil, "inflate failed: " .. err
        end
    end

    libz.inflateEnd(strm)
    return table.concat(chunks)
end

function M.findCustomCoverFileInDir(cover_path_no_ext)
    if not H.is_str(cover_path_no_ext) then return nil end
    local dir, image_filename = util.splitFilePathName(cover_path_no_ext)
    if not (dir and image_filename) then
        logger.err(string.format("findCustomCoverFileInDir: invalid name (%s, %s)", tostring(dir),
            tostring(image_filename)))
        return nil
    end
    if not util.pathExists(dir) then return nil end
    local extensions = image_meta.IMAGE_EXTENSIONS
    for _, ext in ipairs(extensions) do
        local cover_full_path = string.format("%s.%s", cover_path_no_ext, ext)
        if util.fileExists(cover_full_path) then
            return cover_full_path, string.format("%s.%s", image_filename, ext)
        end
    end
    return nil
end

function M.get_default_cover_cache(book_cache_id)
    if not (H.is_str(book_cache_id) and book_cache_id ~= "") then
        return nil
    end
    local cover_path_no_ext = Env.getCoverCacheFilePath(book_cache_id)
    local path, name = M.findCustomCoverFileInDir(cover_path_no_ext)
    if path then Probe.event("Cover", "封面缓存命中", book_cache_id) end
    return path, name
end

local function withCoverLock(cover_path_no_ext, operation)
    local lock = cover_path_no_ext .. ".lock"
    if not FS.tryAcquireDirectoryLock(lock, 60) then return nil end
    local ok, path, name = pcall(operation)
    if not require("libs/libkoreader-lfs").rmdir(lock) then
        logger.warn("cover: failed to release lock", lock)
    end
    if not ok then
        logger.warn("cover: operation failed", path)
        return nil
    end
    return path, name
end

function M.copyCachedCover(book_cache_id, source, ext)
    if not (H.is_str(book_cache_id) and book_cache_id ~= ""
            and H.is_str(source) and source ~= ""
            and H.is_str(ext) and ext:match("^[a-z0-9]+$")) then
        return nil
    end
    local cover_path_no_ext = Env.getCoverCacheFilePath(book_cache_id)
    return withCoverLock(cover_path_no_ext, function()
        local path, name = M.get_default_cover_cache(book_cache_id)
        if path then return path, name end
        local dest = cover_path_no_ext .. "." .. ext
        if FS.copyAtomic(source, dest) then return dest, "cover." .. ext end
    end)
end

function M.download_cover(book_cache_id, img_src, is_force, opts)
    if not (H.is_str(book_cache_id) and book_cache_id ~= ""
            and H.is_str(img_src) and img_src ~= "") then
        logger.err("download_cover: invalid parameter", book_cache_id, img_src)
        return nil, nil
    end

    if not is_force then
        local cover_full_path = M.get_default_cover_cache(book_cache_id)
        if H.is_str(cover_full_path) then
            local _, image_filename = util.splitFilePathName(cover_full_path)
            return cover_full_path, image_filename
        end
    end

    local cover_path_no_ext = Env.getCoverCacheFilePath(book_cache_id)
    local dir = util.splitFilePathName(cover_path_no_ext)
    FS.checkAndCreateFolder(dir)
    local tmp, ext, size = M.stageImageDownload(img_src, cover_path_no_ext, opts)
    if not tmp then
        logger.dbg("download_cover: failed", img_src, ext)
        return nil
    end
    if size < 1024 then
        os.remove(tmp)
        return nil
    end

    local published_path, published_name = withCoverLock(cover_path_no_ext, function()
        if not is_force then
            local path, name = M.get_default_cover_cache(book_cache_id)
            if path then return path, name end
        end
        local final_img_path = cover_path_no_ext .. "." .. ext
        if not os.rename(tmp, final_img_path) then return nil end
        tmp = nil
        for _, old_ext in ipairs(image_meta.IMAGE_EXTENSIONS) do
            local old_path = cover_path_no_ext .. "." .. old_ext
            if old_ext ~= ext and util.fileExists(old_path) then util.removeFile(old_path) end
        end
        local _, image_filename = util.splitFilePathName(final_img_path)
        return final_img_path, image_filename
    end)
    if tmp then os.remove(tmp) end
    return published_path, published_name
end

function M.extract_urls_from_html(content, proxy_resolver_func)
    if type(content) ~= "string" then
        return {}
    end

    local img_sources = {}
    local img_pattern = '<img[^>]-src%s*=%s*["\']?([^"\'>%s]+)["\']?[^>]*>'

    for src in content:gmatch(img_pattern) do
        if src and src ~= "" then
            if type(proxy_resolver_func) == "function" then
                src = proxy_resolver_func(src)
            end
            table.insert(img_sources, src)
        end
    end

    return img_sources
end

function M.get_url_extension(url)
    local socket_url = require("socket.url")
    if type(url) ~= "string" or url == "" then
        return ""
    end
    local parsed = socket_url.parse(url)
    local path = parsed and parsed.path
    if not path or path == "" then
        return ""
    end
    path = socket_url.unescape(path):gsub("/+$", "")

    local filename = path:match("([^/]+)$") or ""
    local ext = image_meta.get_image_ext(filename)
    return ext or "", filename
end

local function validate_image(data, url)
    if data:sub(1, 2) == "\x1f\x8b" then
        local raw, gerr = M.gunzip(data)
        if not raw then
            return nil, "gunzip failed: " .. tostring(gerr)
        end
        data = raw
    end

    local ext = image_meta.sniff_format(data)
    if not image_meta.is_valid_image(data) then
        local srv_err = detect_server_error(data)
        if srv_err then
            logger.warn("download_image: 服务器错误响应 ->", srv_err, "url=", tostring(url))
            debug_save_invalid(data, "server", url)
            return nil, "server error: " .. srv_err
        end
        if ext ~= nil then
            debug_save_invalid(data, "struct", url)
            return nil, "invalid image data"
        end
        local ok2, bb = pcall(function()
            local RenderImage = require("ui/renderimage")
            return RenderImage:renderImageData(data, #data)
        end)
        if not ok2 or not bb then
            debug_save_invalid(data, "mupdf", url)
            return nil, "invalid image data"
        end
        ext = "img"
    end
    return data, ext
end

function M.download_image(url, opts)
    if type(url) ~= "string" or url == "" then
        return nil, "invalid image url"
    end
    opts = opts or {}

    local ok, resp = httpReq({
        url = url,
        timeout = opts.timeout or 60,
        headers = opts.headers,
        is_pic = true,
    }, true)
    if not ok or type(resp) ~= "table" or not resp['data'] then
        return nil, (type(resp) == "string" and resp) or "image download failed"
    end

    return validate_image(resp.data, url)
end

function M.download_image_to(url, path, opts)
    if type(url) ~= "string" or url == "" then
        return nil, "invalid image url"
    end
    opts = opts or {}
    local file, err = io.open(path, "wb")
    if not file then return nil, err end
    local function fail(reason)
        os.remove(path)
        return nil, reason
    end
    local ok, resp = httpReq({url = url, timeout = opts.timeout or 60, headers = opts.headers,
        is_pic = true, file = file, max_bytes = MAX_IMAGE_DOWNLOAD}, true)
    if not ok then return fail(resp) end
    file, err = io.open(path, "rb")
    if not file then return fail(err) end
    local size = file:seek("end")
    local headers = type(resp) == "table" and resp.headers or {}
    local length = not headers["transfer-encoding"] and tonumber(headers["content-length"])
    if not size or (length and size ~= length) then
        file:close()
        return fail("incomplete image")
    end
    file:seek("set")
    local head = file:read(64 * 1024) or ""
    if image_meta.is_valid_image(head, size) then
        file:close()
        return image_meta.sniff_format(head), size
    end
    if size > MAX_GUNZIP_OUTPUT then
        file:close()
        return fail("image fallback too large")
    end
    local data = size == #head and head or head .. (file:read("*a") or "")
    file:close()
    local valid, ext = validate_image(data, url)
    if not valid then return fail(ext) end
    if valid ~= data and not FS.writeAtomic(path, valid) then return fail("image write failed") end
    return ext, #valid
end

function M.stageImageDownload(url, prefix, opts)
    local tmp = FS.createTempFile(prefix .. ".tmp-XXXXXX")
    if not tmp then return nil, "无法创建图片临时文件" end
    local ok, ext, size = pcall(M.download_image_to, url, tmp, opts)
    if not ok or not ext then
        os.remove(tmp)
        return nil, ok and size or ext
    end
    return tmp, ext, size
end

return M
