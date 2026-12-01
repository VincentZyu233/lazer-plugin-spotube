-- v0.2.5 自动化测试：音频流请求头契约 (去 Range/Connection 等传输层危险头)
-- 背景：宿主 just_audio 在带自定义头加载时启用本地 loopback 代理注入头，
-- 其合并顺序为 "播放器请求头先入、插件头后写覆盖"。插件若下发静态 Range，
-- mpv 每次 seek 的 Range 都会被覆盖回 bytes=0-，触发 MPV: Failed to open。
local mock_storage = {}

-- 纯 Lua 极简 JSON 解析/序列化 (模拟宿主 host.json_decode / host.json_encode)
local function json_decode_impl(str)
  local pos = 1
  local len = #str

  local function skip_ws()
    while pos <= len do
      local b = string.byte(str, pos)
      if b == 32 or b == 9 or b == 10 or b == 13 then pos = pos + 1 else break end
    end
  end

  local function parse_string()
    pos = pos + 1
    local out = {}
    while pos <= len do
      local c = string.sub(str, pos, pos)
      if c == '"' then
        pos = pos + 1
        return table.concat(out)
      elseif c == "\\" then
        local n = string.sub(str, pos + 1, pos + 1)
        if n == "n" then table.insert(out, "\n")
        elseif n == "r" then table.insert(out, "\r")
        elseif n == "t" then table.insert(out, "\t")
        elseif n == "u" then
          local hex = string.sub(str, pos + 2, pos + 5)
          local code = tonumber(hex, 16) or 63
          pos = pos + 4
          if code < 128 then
            table.insert(out, string.char(code))
          elseif code < 2048 then
            table.insert(out, string.char(192 + math.floor(code / 64), 128 + (code % 64)))
          else
            table.insert(out, string.char(224 + math.floor(code / 4096), 128 + (math.floor(code / 64) % 64), 128 + (code % 64)))
          end
        else
          table.insert(out, n)
        end
        pos = pos + 1
      else
        table.insert(out, c)
        pos = pos + 1
      end
    end
    return table.concat(out)
  end

  local function parse_value()
    skip_ws()
    local c = string.sub(str, pos, pos)
    if c == "{" then
      pos = pos + 1
      local obj = {}
      skip_ws()
      if string.sub(str, pos, pos) == "}" then pos = pos + 1 return obj end
      while true do
        skip_ws()
        local key = parse_string()
        skip_ws()
        pos = pos + 1 -- skip ':'
        obj[key] = parse_value()
        skip_ws()
        local nc = string.sub(str, pos, pos)
        pos = pos + 1
        if nc == "}" then return obj end
      end
    elseif c == "[" then
      pos = pos + 1
      local arr = {}
      skip_ws()
      if string.sub(str, pos, pos) == "]" then pos = pos + 1 return arr end
      while true do
        table.insert(arr, parse_value())
        skip_ws()
        local nc = string.sub(str, pos, pos)
        pos = pos + 1
        if nc == "]" then return arr end
      end
    elseif c == '"' then
      return parse_string()
    elseif c == "t" then
      pos = pos + 4
      return true
    elseif c == "f" then
      pos = pos + 5
      return false
    elseif c == "n" then
      pos = pos + 4
      return nil
    else
      local start = pos
      while pos <= len do
        local b = string.byte(str, pos)
        if b == 44 or b == 125 or b == 93 then break end
        pos = pos + 1
      end
      return tonumber(string.sub(str, start, pos - 1)) or 0
    end
  end

  return parse_value()
end

local function json_encode_impl(v)
  local t = type(v)
  if t == "nil" then return "null"
  elseif t == "boolean" then return v and "true" or "false"
  elseif t == "number" then
    local n = math.floor(v)
    if n == v then return tostring(n) end
    return tostring(v)
  elseif t == "string" then
    return '"' .. v:gsub('[%c"\\]', function(c)
      if c == '"' then return '\\"' end
      if c == "\\" then return "\\\\" end
      if c == "\n" then return "\\n" end
      if c == "\r" then return "\\r" end
      if c == "\t" then return "\\t" end
      return string.format("\\u%04x", string.byte(c))
    end) .. '"'
  elseif t == "table" then
    local is_arr = (#v > 0)
    local buf = {}
    if is_arr then
      for _, item in ipairs(v) do table.insert(buf, json_encode_impl(item)) end
      return "[" .. table.concat(buf, ",") .. "]"
    else
      for k, item in pairs(v) do
        table.insert(buf, '"' .. tostring(k) .. '":' .. json_encode_impl(item))
      end
      return "{" .. table.concat(buf, ",") .. "}"
    end
  end
  return "null"
end

-- 模拟宿主环境 (与 test_v024 相同的契约：host.http(req) 返回 {status, body})
local last_player_vid = nil
local PLAYER_BODY = [==[
{"playabilityStatus":{"status":"OK"},"streamingData":{"adaptiveFormats":[{"itag":251,"mimeType":"audio/webm; codecs=\"opus\"","url":"https://rr1---sn-mock.googlevideo.com/videoplayback?itag=251&mock=1","bitrate":147614,"contentLength":"12345"}]}}
]==]
local YTM_SESSION_BODY = '{"responseContext":{"visitorData":"mock-visitor"}}'
local YTM_SEARCH_BODY = [==[
{"contents":{"tabbedSearchResultsRenderer":{"tabs":[{"tabRenderer":{"content":{"sectionListRenderer":{"contents":[{"musicShelfRenderer":{"contents":[{"musicResponsiveListItemRenderer":{"playlistItemData":{"videoId":"mock"},"flexColumns":[{"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Contract Song"},{"text":"Contract Artist"},{"text":"•"},{"text":"3:20"}]}}}]}}]}}]}}}}]}}}
]==]

_G.host = {
  storage = {
    get = function(k) return mock_storage[k] end,
    set = function(k, v) mock_storage[k] = v end
  },
  now = function() return os.time() * 1000 end,
  log = function(...) end,
  json_decode = function(s)
    local ok, v = pcall(json_decode_impl, s)
    if ok then return v end
    return nil
  end,
  json_encode = function(v)
    local ok, s = pcall(json_encode_impl, v)
    if ok then return s end
    return "{}"
  end,
  http = function(req)
    local url = req.url or ""
    local body = req.body or ""

    if string.find(url, "youtubei/v1/player", 1, true) then
      local vid = string.match(body, '"videoId"%s*:%s*"([^"]+)"')
      last_player_vid = vid
      return { status = 200, body = PLAYER_BODY }
    end

    if string.find(url, "music.youtube.com/youtubei/v1/search", 1, true) then
      if string.find(body, '"query":"music"', 1, true) then
        return { status = 200, body = YTM_SESSION_BODY }
      end
      return { status = 200, body = YTM_SEARCH_BODY }
    end

    return { status = 404, body = "{}" }
  end
}

local function assert_eq(actual, expected, msg)
  if actual ~= expected then
    error(string.format("[FAIL] %s: expected %s, got %s", msg or "", tostring(expected), tostring(actual)))
  end
end

print("==================================================")
print("   v0.2.5 自动化测试套件 (音频流请求头契约)      ")
print("==================================================")

print(">>> [Test 1] stream.lua 输出头契约静态校验")
local f = io.open("spotube/services/stream.lua", "r")
assert(f, "stream.lua 必须存在")
local src = f:read("*a")
f:close()
assert(string.find(src, "sanitize_stream_headers({", 1, true), "stream.lua 下发头必须经 sanitize_stream_headers 包裹")
assert(string.find(src, '["Range"] = "bytes=0-"', 1, true) == nil, "stream.lua 不得再下发静态 Range 头")
assert(string.find(src, '"keep-alive"', 1, true) == nil, "stream.lua 不得再下发 Connection: keep-alive")
for _, kw in ipairs({ "range", "connection", "accept-encoding", "content-length", "host", "transfer-encoding" }) do
  assert(string.find(src, '["' .. kw .. '"] = true', 1, true), "危险头黑名单必须包含 " .. kw)
end
print("  ✓ [Test 1 通过] stream.lua 静态契约校验通过")

print(">>> [Test 2] cache.lua 读取侧净化契约静态校验")
local cf = io.open("spotube/core/cache.lua", "r")
assert(cf, "cache.lua 必须存在")
local csrc = cf:read("*a")
cf:close()
assert(string.find(csrc, "sanitize_cached_headers", 1, true), "cache.lua 必须实现 sanitize_cached_headers")
assert(string.find(csrc, 'FORBIDDEN_HEADER_NAMES', 1, true), "cache.lua 必须声明危险头黑名单")
print("  ✓ [Test 2 通过] cache.lua 读取侧净化契约存在")

print(">>> [Test 3] resolve_stream 端到端：最终下发头已净化、身份头保留")
local stream = require("spotube.services.stream")
local cache = require("spotube.core.cache")
-- 清空缓存，强制走完整解析链 (session mock -> player mock)
cache._l1 = {}
local res = stream.resolve_stream({
  id = "",
  title = "Contract Song",
  artist = "Contract Artist",
  durationMs = 200000
})
assert(type(res) == "table" and res.url ~= nil, "resolve_stream 应成功返回直链")
assert_eq(last_player_vid, "mock", "应命中 mock player 响应")
assert(type(res.headers) == "table", "应返回 headers 表")
assert(res.headers["Range"] == nil, "最终下发头不得包含 Range")
assert(res.headers["Connection"] == nil, "最终下发头不得包含 Connection")
assert(res.headers["Accept-Encoding"] == nil, "最终下发头不得包含 Accept-Encoding")
assert(res.headers["User-Agent"] ~= nil, "最终下发头必须保留 User-Agent 身份头")
assert(res.headers["Referer"] == "https://www.youtube.com/", "最终下发头必须保留 Referer 身份头")
assert(res.headers["Origin"] == "https://www.youtube.com", "最终下发头必须保留 Origin 身份头")
print("  ✓ [Test 3 通过] 端到端输出头已净化")

print(">>> [Test 4] cache L2 旧缓存命中时就地净化危险头 (升级后 2h TTL 兼容)")
-- 直接构造旧版本写入的缓存结构：带静态 Range/Connection/Accept-Encoding
-- (store.set 与宿主一致：Lua table 直接进 storage mock，无需 JSON 编解码)
local cache2 = package.loaded["spotube.core.cache"] or cache
cache2._l1 = {}
local store = require("spotube.core.store")
store.set("stream_cache:test_old_track", {
  stream = {
    url = "https://rr1---sn-test.googlevideo.com/videoplayback?id=old",
    bitRate = 128000,
    suffix = "webm",
    headers = {
      ["User-Agent"] = "com.google.ios.youtube/19.29.1",
      ["Origin"] = "https://youtube.com",
      ["Referer"] = "https://youtube.com/",
      ["Range"] = "bytes=0-",
      ["Accept"] = "*/*",
      ["Accept-Encoding"] = "identity",
      ["Connection"] = "keep-alive"
    }
  },
  video_id = "oldVid",
  expire_at = (math.floor(os.time()) + 7200)
})
-- 清掉 store 内存 cache 与 L1，强制走 host.storage.get -> L2 命中
store.clear_cache()
cache2._l1 = {}
local s, vid, tier = cache2.get_stream("test_old_track")
assert(s and s.url, "L2 旧缓存应命中")
assert_eq(tier, "L2", "应从 L2 层命中")
assert(s.headers["Range"] == nil, "旧缓存的静态 Range 头必须被净化掉")
assert(s.headers["Accept-Encoding"] == nil, "旧缓存的 Accept-Encoding 头必须被净化掉")
assert(s.headers["Connection"] == nil, "旧缓存的 Connection 头必须被净化掉")
assert(s.headers["User-Agent"] == "com.google.ios.youtube/19.29.1", "身份头 User-Agent 必须保留")
assert(s.headers["Origin"] == "https://youtube.com", "身份头 Origin 必须保留")
assert(s.headers["Referer"] == "https://youtube.com/", "身份头 Referer 必须保留")
assert(s.headers["Accept"] == "*/*", "非危险头 Accept 保留")
print("  ✓ [Test 4 通过] L2 旧缓存命中时危险头被净化、身份头保留")

print(">>> [Test 5] L1 旧条目命中同样净化；全危险头条目 headers 收敛为 nil")
cache2._l1["test_l1_track"] = {
  stream = {
    url = "https://rr1---sn-test.googlevideo.com/videoplayback?id=l1",
    headers = {
      ["User-Agent"] = "UA-keep",
      ["Range"] = "bytes=0-",
      ["Connection"] = "keep-alive"
    }
  },
  video_id = "l1Vid",
  expire_at = (math.floor(os.time()) + 7200)
}
local s2 = cache2.get_stream("test_l1_track")
assert(s2 and s2.url, "L1 应命中")
assert(s2.headers["Range"] == nil, "L1 旧条目的静态 Range 头必须被净化掉")
assert(s2.headers["Connection"] == nil, "L1 旧条目的 Connection 头必须被净化掉")
assert(s2.headers["User-Agent"] == "UA-keep", "身份头 User-Agent 必须保留")

cache2._l1["test_allbad"] = {
  stream = {
    url = "https://rr1---sn-test.googlevideo.com/videoplayback?id=allbad",
    headers = {
      ["Range"] = "bytes=0-",
      ["Connection"] = "keep-alive",
      ["Accept-Encoding"] = "identity"
    }
  },
  video_id = "allbadVid",
  expire_at = (math.floor(os.time()) + 7200)
}
local s3 = cache2.get_stream("test_allbad")
assert(s3 and s3.url, "全危险头条目本身应命中")
assert(s3.headers == nil, "全部为危险头时 headers 应收敛为 nil (宿主回退默认 UA)")
print("  ✓ [Test 5 通过] L1 净化与全危险头收敛校验通过")

print("==================================================")
print("     v0.2.5 全部测试用例 (5/5) 100% 成功通过!      ")
print("==================================================")
