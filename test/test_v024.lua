-- v0.2.4 自动化测试：YouTube 解析重写 / 官方查询兜底 / 歌手硬熔断 / 调试埋点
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
        pos = pos + 2
      else
        table.insert(out, c)
        pos = pos + 1
      end
    end
    error("unterminated string")
  end

  local function parse_number()
    local s = pos
    while pos <= len do
      local b = string.byte(str, pos)
      if (b >= 48 and b <= 57) or b == 45 or b == 43 or b == 46 or b == 101 or b == 69 then
        pos = pos + 1
      else
        break
      end
    end
    return tonumber(string.sub(str, s, pos - 1))
  end

  local parse_value

  local function parse_array()
    pos = pos + 1
    local arr = {}
    skip_ws()
    if string.sub(str, pos, pos) == "]" then pos = pos + 1; return arr end
    while pos <= len do
      table.insert(arr, parse_value())
      skip_ws()
      local c = string.sub(str, pos, pos)
      if c == "," then pos = pos + 1
      elseif c == "]" then pos = pos + 1; return arr
      else error("bad array") end
    end
    return arr
  end

  local function parse_object()
    pos = pos + 1
    local obj = {}
    skip_ws()
    if string.sub(str, pos, pos) == "}" then pos = pos + 1; return obj end
    while pos <= len do
      skip_ws()
      local key = parse_string()
      skip_ws()
      pos = pos + 1
      obj[key] = parse_value()
      skip_ws()
      local c = string.sub(str, pos, pos)
      if c == "," then pos = pos + 1
      elseif c == "}" then pos = pos + 1; return obj
      else error("bad object") end
    end
    return obj
  end

  parse_value = function()
    skip_ws()
    local c = string.sub(str, pos, pos)
    if c == "{" then return parse_object() end
    if c == "[" then return parse_array() end
    if c == '"' then return parse_string() end
    if string.sub(str, pos, pos + 3) == "true" then pos = pos + 4; return true end
    if string.sub(str, pos, pos + 4) == "false" then pos = pos + 5; return false end
    if string.sub(str, pos, pos + 3) == "null" then pos = pos + 4; return nil end
    return parse_number()
  end

  return parse_value()
end

local function json_encode_impl(v)
  local t = type(v)
  if t == "nil" then return "null" end
  if t == "boolean" then return v and "true" or "false" end
  if t == "number" then return tostring(v) end
  if t == "string" then
    local out = { '"' }
    for i = 1, #v do
      local c = string.sub(v, i, i)
      if c == '"' then table.insert(out, '\\"')
      elseif c == "\\" then table.insert(out, "\\\\")
      elseif c == "\n" then table.insert(out, "\\n")
      elseif c == "\r" then table.insert(out, "\\r")
      elseif c == "\t" then table.insert(out, "\\t")
      else table.insert(out, c) end
    end
    table.insert(out, '"')
    return table.concat(out)
  end
  if t == "table" then
    local is_arr = true
    local n = 0
    for k in pairs(v) do
      n = n + 1
      if type(k) ~= "number" then is_arr = false end
    end
    if is_arr then
      local parts = {}
      for i = 1, n do table.insert(parts, json_encode_impl(v[i])) end
      return "[" .. table.concat(parts, ",") .. "]"
    end
    local parts = {}
    for k, val in pairs(v) do
      table.insert(parts, json_encode_impl(tostring(k)) .. ":" .. json_encode_impl(val))
    end
    return "{" .. table.concat(parts, ",") .. "}"
  end
  return "null"
end

local last_player_vid = nil
local web_searches = {}

local YTM_SESSION_BODY = '{"responseContext":{"visitorData":"mock-visitor"}}'

local YTM_RUNAWAY_BODY = [==[
{"contents":{"tabbedSearchResultsRenderer":{"tabs":[{"tabRenderer":{"content":{"sectionListRenderer":{"contents":[{"musicShelfRenderer":{"contents":[{"musicResponsiveListItemRenderer":{"playlistItemData":{"videoId":"BRpS93I8_Jk"},"flexColumns":[{"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Runaway"},{"text":"AURORA"},{"text":"•"},{"text":"All My Demons Greeting Me As A Friend"},{"text":"•"},{"text":"4:08"}]}}}]}}]}}]}}}}]}}}
]==]

local YTM_RUSSIAN_BODY = [==[
{"contents":{"tabbedSearchResultsRenderer":{"tabs":[{"tabRenderer":{"content":{"sectionListRenderer":{"contents":[{"musicShelfRenderer":{"contents":[{"musicResponsiveListItemRenderer":{"playlistItemData":{"videoId":"7E60JZuCaFI"},"flexColumns":[{"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Russian Roulette"},{"text":"Astrale"},{"text":"•"},{"text":"Russian Roulette"},{"text":"•"},{"text":"6:34"}]}}}]}}]}}]}}}}]}}}
]==]

local YTM_NODKRAI_BODY = [==[
{"contents":{"tabbedSearchResultsRenderer":{"tabs":[{"tabRenderer":{"content":{"sectionListRenderer":{"contents":[{"musicShelfRenderer":{"contents":[{"musicResponsiveListItemRenderer":{"playlistItemData":{"videoId":"UGyfT2hGUD8"},"flexColumns":[{"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"ナド・クライ"},{"text":"HOYO-MiX"},{"text":"&"},{"text":"AURORA"},{"text":"•"},{"text":"4:21"}]}}}]}}]}}]}}}}]}}}
]==]

local WEB_PLAIN_BODY = [==[
{"contents":{"twoColumnSearchResultsRenderer":{"primaryContents":{"sectionListRenderer":{"contents":[{"itemSectionRenderer":{"contents":[{"videoRenderer":{"videoId":"7E60JZuCaFI","title":{"runs":[{"text":"Russian Roulette"}]},"ownerText":{"runs":[{"text":"Astrale"}]},"lengthText":{"simpleText":"6:34"}}},{"videoRenderer":{"videoId":"clXvbbhSFiA","title":{"runs":[{"text":"Porter Robinson - Everything Goes On"}]},"ownerText":{"runs":[{"text":"Porter Robinson"}]},"lengthText":{"simpleText":"3:23"}}}]}}]}}}}}
]==]

local WEB_OFFICIAL_BODY = [==[
{"contents":{"twoColumnSearchResultsRenderer":{"primaryContents":{"sectionListRenderer":{"contents":[{"itemSectionRenderer":{"contents":[{"videoRenderer":{"videoId":"qVtbUKuYcY8","title":{"runs":[{"text":"Porter Robinson - Russian Roulette (Official Lyric Video)"}]},"ownerText":{"runs":[{"text":"Porter Robinson"}]},"lengthText":{"simpleText":"6:30"}}},{"videoRenderer":{"videoId":"UpGE_iUAFu0","title":{"runs":[{"text":"Porter Robinson - Russian Roulette (Lyrics)"}]},"ownerText":{"runs":[{"text":"WaveMusic"}]},"lengthText":{"simpleText":"3:32"}}}]}}]}}}}}
]==]

local PLAYER_BODY = [==[
{"playabilityStatus":{"status":"OK"},"streamingData":{"adaptiveFormats":[{"itag":251,"mimeType":"audio/webm; codecs=\"opus\"","url":"https://rr1---sn-mock.googlevideo.com/videoplayback?itag=251&mock=1","bitrate":147614,"contentLength":"12345"}]}}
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
      elseif string.find(body, "HOYO-MiX", 1, true) then
        return { status = 200, body = YTM_NODKRAI_BODY }
      elseif string.find(body, "Russian Roulette", 1, true) then
        return { status = 200, body = YTM_RUSSIAN_BODY }
      end
      return { status = 200, body = YTM_RUNAWAY_BODY }
    end

    if string.find(url, "www.youtube.com/youtubei/v1/search", 1, true) then
      table.insert(web_searches, body)
      if string.find(body, "official audio", 1, true) then
        return { status = 200, body = WEB_OFFICIAL_BODY }
      end
      return { status = 200, body = WEB_PLAIN_BODY }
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
print("   v0.2.4 自动化测试套件 (YouTube 解析 / 熔断 / 埋点)   ")
print("==================================================")

print(">>> [Test 1] 验证 manifest.json 版本号已升级至 0.2.4")
local f = io.open("manifest.json", "r")
assert(f, "manifest.json 必须存在")
local content = f:read("*a")
f:close()
assert(string.find(content, '"version": "0.2.4"', 1, true), "manifest 版本号应为 0.2.4")
print("  ✓ [Test 1 通过] manifest 0.2.4 校验通过")

print(">>> [Test 1b] 静态守卫：禁止使用宿主有缺陷的 string.gmatch")
local source_files = {
  "main.lua",
  "spotube/core/cache.lua",
  "spotube/core/constants.lua",
  "spotube/core/crypto.lua",
  "spotube/core/http.lua",
  "spotube/core/store.lua",
  "spotube/matcher/matcher.lua",
  "spotube/services/auth.lua",
  "spotube/services/lyrics.lua",
  "spotube/services/spotify.lua",
  "spotube/services/stream.lua"
}
for _, path in ipairs(source_files) do
  local sf = assert(io.open(path, "r"), "缺少源文件: " .. path)
  local src = sf:read("*a")
  sf:close()
  assert(not string.find(src, "string.gmatch", 1, true), "禁止使用 string.gmatch (宿主 lua_dardo_plus 实现有缺陷): " .. path)
end
print("  ✓ [Test 1b 通过] 全部源文件均未使用 string.gmatch")

print(">>> [Test 2] 验证歌手硬熔断 (Astrale 同名歌必须 0 分)")
local matcher = require("spotube.matcher.matcher")
local rr_track = { title = "Russian Roulette", artist = "Porter Robinson", durationMs = 388000 }
local astrale = { id = "7E60JZuCaFI", title = "Russian Roulette", uploader = "Astrale", durationMs = 394000 }
local official = { id = "qVtbUKuYcY8", title = "Porter Robinson - Russian Roulette (Official Lyric Video)", uploader = "Porter Robinson", durationMs = 390000 }
local s_astrale = matcher.score(rr_track, astrale)
local s_official = matcher.score(rr_track, official)
print(string.format("  -> Astrale 同名歌得分: %.2f, 官方视频得分: %.2f", s_astrale, s_official))
assert_eq(s_astrale, 0.0, "同名但非目标歌手的候选必须被硬熔断")
assert(s_official >= 0.9, "官方视频必须获得高分")
local multi_track = { title = "Shelter", artist = "Porter Robinson, Madeon", durationMs = 219000 }
local multi_cand = { id = "abc", title = "Porter Robinson & Madeon - Shelter", uploader = "Porter Robinson", durationMs = 219000 }
assert(matcher.score(multi_track, multi_cand) >= 0.7, "多歌手曲目取主歌手后仍应匹配")
assert(matcher.artist_matches("HOYO-MiX, AURORA", "HOYO-MiX", "ナド・クライ"), "本地化标题兜底应识别主歌手")
print("  ✓ [Test 2 通过] 歌手硬熔断与多歌手主歌手匹配通过")

print(">>> [Test 2b] 模拟宿主 string.byte 返回 Unicode code unit (非 0-255)")
local orig_byte = string.byte
string.byte = function(_, _) return 12490 end
local ok_norm, norm_out = pcall(matcher.normalize, "ナド・クライ")
string.byte = orig_byte
assert(ok_norm, "matcher.normalize 在 Unicode code unit 下不得抛错: " .. tostring(norm_out))
assert(type(norm_out) == "string" and #norm_out > 0, "normalize 应返回非空字符串")
print("  ✓ [Test 2b 通过] Unicode code unit 兼容校验通过")

print(">>> [Test 3] 验证 YouTube Music 已知路径解析 (AURORA - Runaway)")
local stream = require("spotube.services.stream")
mock_storage["yt_visitor_data"] = nil
last_player_vid = nil
web_searches = {}
local res_runaway = stream.resolve_stream({
  id = "",
  title = "Runaway",
  artist = "AURORA",
  durationMs = 248000
})
assert(type(res_runaway) == "table" and res_runaway.url ~= nil, "AURORA Runaway 应成功解析音频直链")
assert_eq(last_player_vid, "BRpS93I8_Jk", "应选用 YouTube Music 官方音轨")
assert_eq(#web_searches, 0, "YT Music 已强匹配时不得触发 Web 搜索")
local dbg_runaway = mock_storage["debug_stream_latest"]
assert(type(dbg_runaway) == "table", "必须写入 debug_stream_latest 调试埋点")
assert_eq(dbg_runaway.ok, true, "调试埋点应标记成功")
print(string.format("  -> 解析成功: %s, 调试步骤数: %d", tostring(res_runaway.url), #(dbg_runaway.steps or {})))
print("  ✓ [Test 3 通过] YT Music 已知路径解析与埋点通过")

print(">>> [Test 4] 验证官方查询兜底 (Russian Roulette -> qVtbUKuYcY8)")
last_player_vid = nil
web_searches = {}
local res_rr = stream.resolve_stream({
  id = "",
  title = "Russian Roulette",
  artist = "Porter Robinson",
  durationMs = 388000
})
assert(type(res_rr) == "table" and res_rr.url ~= nil, "Russian Roulette 应成功解析音频直链")
assert_eq(last_player_vid, "qVtbUKuYcY8", "应命中原作者官方 Lyric Video")
assert(#web_searches >= 2, "应发起普通 Web 搜索与 official audio 兜底搜索")
local has_official_query = false
for _, b in ipairs(web_searches) do
  if string.find(b, "official audio", 1, true) then has_official_query = true end
end
assert(has_official_query, "official audio 兜底查询必须被发起")
local dbg_rr = mock_storage["debug_stream_latest"]
local has_official_step = false
for _, s in ipairs(dbg_rr.steps or {}) do
  if s.step == "official_search" then has_official_step = true end
end
assert(has_official_step, "调试埋点应包含 official_search 步骤")
print(string.format("  -> 选中官方视频: %s, Web 搜索次数: %d", tostring(last_player_vid), #web_searches))
print("  ✓ [Test 4 通过] 官方查询兜底与调试埋点通过")

print(">>> [Test 5] 验证本地化标题兜底 (Spotify 中文名 vs YouTube 日文名)")
mock_storage["meta:TEST_NODKRAI_ID"] = {
  title = "挪德卡莱",
  name = "挪德卡莱",
  artist = "HOYO-MiX, AURORA",
  durationMs = 260318,
  coverUrl = "https://i.scdn.co/image/ab67616d0000b273c379325088c2845fe85cd70a"
}
last_player_vid = nil
web_searches = {}
local res_nod = stream.resolve_stream({ id = "TEST_NODKRAI_ID" })
assert(type(res_nod) == "table" and res_nod.url ~= nil, "本地化标题歌曲应成功解析")
assert_eq(last_player_vid, "UGyfT2hGUD8", "应选择 YouTube Music 首条官方音轨")
assert_eq(#web_searches, 0, "兜底命中后不应触发 Web/official 慢搜索")
local dbg_nod = mock_storage["debug_stream_latest"]
local has_translated = false
for _, s in ipairs(dbg_nod.steps or {}) do
  if s.step == "translated_title_fallback" then has_translated = true end
end
assert(has_translated, "调试埋点应包含 translated_title_fallback")
print("  ✓ [Test 5 通过] 本地化标题兜底与慢搜索跳过校验通过")

print("==================================================")
print("     🎉 v0.2.4 全部测试用例 (7/7) 100% 成功通过!     ")
print("==================================================")
