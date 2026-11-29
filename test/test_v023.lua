-- Mock Host 环境
local mock_storage = {}
local mock_http_responses = {}

-- 纯 Lua 极简 JSON 解析/序列化 (模拟宿主 host.json_decode / host.json_encode)
local function json_decode_impl(str)
  local pos = 1
  local len = #str

  local function skip_ws()
    while pos <= len do
      local b = string.byte(str, pos)
      if b == 32 or b == 9 or b == 10 or b == 13 then
        pos = pos + 1
      else
        break
      end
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
        elseif n == "b" then table.insert(out, "\b")
        elseif n == "f" then table.insert(out, "\f")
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
    if string.sub(str, pos, pos) == "]" then
      pos = pos + 1
      return arr
    end
    while pos <= len do
      table.insert(arr, parse_value())
      skip_ws()
      local c = string.sub(str, pos, pos)
      if c == "," then
        pos = pos + 1
      elseif c == "]" then
        pos = pos + 1
        return arr
      else
        error("bad array")
      end
    end
    return arr
  end

  local function parse_object()
    pos = pos + 1
    local obj = {}
    skip_ws()
    if string.sub(str, pos, pos) == "}" then
      pos = pos + 1
      return obj
    end
    while pos <= len do
      skip_ws()
      local key = parse_string()
      skip_ws()
      pos = pos + 1 -- ':'
      obj[key] = parse_value()
      skip_ws()
      local c = string.sub(str, pos, pos)
      if c == "," then
        pos = pos + 1
      elseif c == "}" then
        pos = pos + 1
        return obj
      else
        error("bad object")
      end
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

  local v = parse_value()
  return v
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
    for pattern, resp in pairs(mock_http_responses) do
      if string.find(url, pattern, 1, true) then
        return resp
      end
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
print("     v0.2.3 自动化测试验收套件 (Fix & Verification)     ")
print("==================================================")

print(">>> [Test 1] 验证 manifest.json 版本号已升级至 0.2.x")
local f = io.open("manifest.json", "r")
assert(f, "manifest.json 必须存在")
local content = f:read("*a")
f:close()

assert(string.find(content, '"version": "0.2.', 1, true), "manifest 版本号应为 0.2.x")
print("  ✓ [Test 1 通过] manifest 0.2.x 格式校验通过")

print(">>> [Test 2] 验证纯音乐感知与防串词 (Jacoo - Towards the Light)")
local lyrics = require("spotube.services.lyrics")

-- 模拟 LRCLib 返回 Jacoo 纯音乐条目
mock_http_responses["api/get?track_name=Towards%20the%20Light&artist_name=Jacoo"] = {
  status = 200,
  body = '{"id":1001,"trackName":"Towards The Light","artistName":"Jacoo","instrumental":true,"syncedLyrics":null}'
}

local res_pure = lyrics.get_lyrics("Towards the Light", "Jacoo", "Release Your Mind", 237)
assert(res_pure ~= nil, "纯音乐判定结果不得为 nil")
assert_eq(res_pure.pureMusic, true, "必须识别为 pureMusic == true 纯音乐")
assert_eq(#res_pure.lines, 0, "纯音乐行数必须为 0")
assert_eq(res_pure.raw_lrc, "", "纯音乐 raw_lrc 必须为空字符串")
print("  ✓ [Test 2 通过] 纯音乐状态识别与空歌词保障通过")

print(">>> [Test 3] 验证跨歌手歌词拦截机制 (杜绝 Crimson Sun 借词给 Jacoo)")
-- 模拟第二阶段：LRCLib 搜索只返回了 Crimson Sun 的同名歌曲
mock_http_responses["api/get?track_name=Towards%20the%20Light&artist_name=Jacoo"] = { status = 404, body = "{}" }
mock_http_responses["api/search?q=Towards%20the%20Light%20Jacoo"] = {
  status = 200,
  body = '[{"id":2001,"trackName":"Towards the Light","artistName":"Crimson Sun","instrumental":false,"syncedLyrics":"[00:15.00]Every single game\\n[00:18.00]Never caved me in"}]'
}

local res_prevent = lyrics.get_lyrics("Towards the Light", "Jacoo", "Release Your Mind", 237)
assert(res_prevent == nil, "当搜索候选与目标歌手不兼容时，必须拦截舍弃，绝不可套用他人歌词")
print("  ✓ [Test 3 通过] 跨歌手盗用他人歌词拦截校验 100% 成功")

print(">>> [Test 3b] 验证同歌手但时长严重不符的候选被熔断拒绝")
mock_http_responses["api/get?track_name=Towards%20the%20Light&artist_name=Jacoo"] = { status = 404, body = "{}" }
mock_http_responses["api/search?q=Towards%20the%20Light%20Jacoo"] = {
  status = 200,
  body = '[{"id":2002,"trackName":"Towards the Light","artistName":"Jacoo","instrumental":false,"duration":100.0,"syncedLyrics":"[00:15.00]Wrong version lyrics"}]'
}
local res_dur = lyrics.get_lyrics("Towards the Light", "Jacoo", "Release Your Mind", 237)
assert(res_dur == nil, "同歌手但时长差 137 秒的候选必须被时长熔断拒绝")
print("  ✓ [Test 3b 通过] 时长熔断拒绝错误版本通过")

print(">>> [Test 3c] 验证缺少歌手信息时严禁盲搜 (返回 nil 而非套用他人歌词)")
mock_http_responses["api/search?q=Towards%20the%20Light"] = {
  status = 200,
  body = '[{"id":2003,"trackName":"Towards the Light","artistName":"Someone Else","instrumental":false,"syncedLyrics":"[00:15.00]Wrong lyrics"}]'
}
local res_noartist = lyrics.get_lyrics("Towards the Light", "", nil, 237)
assert(res_noartist == nil, "歌手信息缺失时必须返回 nil，绝不盲搜写错词")
print("  ✓ [Test 3c 通过] 空歌手禁盲搜校验通过")

print(">>> [Test 4] 验证 main.lua lyrics 调用对纯音乐的封装")
local plugin = require("main")
mock_http_responses["api/get?track_name=Towards%20the%20Light&artist_name=Jacoo"] = {
  status = 200,
  body = '{"id":1001,"trackName":"Towards The Light","artistName":"Jacoo","instrumental":true,"syncedLyrics":null}'
}

local lrc_out = plugin.call("lyrics", {
  title = "Towards the Light",
  artist = "Jacoo",
  duration = 237
})
assert(type(lrc_out) == "table", "lyrics 必须返回 table")
assert(#lrc_out == 1, "lyrics 列表应包含 1 个状态对象")
assert_eq(lrc_out[1].pureMusic, true, "宿主层必须透传 pureMusic == true")
assert_eq(lrc_out[1].lrc, "", "歌词文本必须为空")
print("  ✓ [Test 4 通过] main.lua 纯音乐回调契约校验通过")

print(">>> [Test 5] 验证 6 大动态算法电台 (37i9dQZF1E...) 运行时拉取真实 ID 与专辑封面")
local spotify_svc = require("spotube.services.spotify")

-- 用确定性的假数据替换网络搜索，模拟 Pathfinder searchDesktop 返回真实曲目
local mock_search_calls = 0
local function mock_songs_for(seed_name, n, offset)
  offset = offset or 0
  local out = {}
  for i = 1, n do
    local idx = offset + i
    local id = string.format("%s%019d", "TRK", idx)
    id = string.sub(id, 1, 22)
    out[i] = {
      id = id,
      title = seed_name .. " Song " .. tostring(idx),
      name = seed_name .. " Song " .. tostring(idx),
      artist = seed_name,
      artists = { { id = "artist_" .. seed_name, name = seed_name } },
      album = seed_name .. " Album " .. tostring(idx % 7),
      albumName = seed_name .. " Album " .. tostring(idx % 7),
      coverUrl = "https://i.scdn.co/image/ab67616d0000b273" .. string.format("%016d", idx),
      cover = "https://i.scdn.co/image/ab67616d0000b273" .. string.format("%016d", idx),
      duration = 180 + (idx % 60),
      durationMs = (180 + (idx % 60)) * 1000,
      provider = "spotube"
    }
  end
  return { songs = out, albums = {}, playlists = {}, artists = {} }
end

-- 仅为电台种子歌手返回模拟曲目，其它查询返回空
local radio_seed_names = { AURORA = true, Jacoo = true, ["Porter Robinson"] = true, Pogo = true, ["周杰伦"] = true, Madeon = true }
spotify_svc.search = function(query_text, limit, offset)
  mock_search_calls = mock_search_calls + 1
  if radio_seed_names[query_text] then
    return mock_songs_for(query_text, limit or 50, offset or 0)
  end
  return { songs = {}, albums = {}, playlists = {}, artists = {} }
end
spotify_svc.get_artist_top_tracks = function() return {} end

local radio_cases = {
  { id = "37i9dQZF1E4vTzJp9Z1p2U", expected_name = "AURORA 电台", min_songs = 40, seed = "AURORA" },
  { id = "37i9dQZF1E4ybPYvO9ozcR", expected_name = "Jacoo 电台", min_songs = 40, seed = "Jacoo" },
  { id = "37i9dQZF1E4ucvTu1XxSDO", expected_name = "Porter Robinson 电台", min_songs = 40, seed = "Porter Robinson" },
  { id = "37i9dQZF1E4urWFbKMJFVr", expected_name = "Pogo 电台", min_songs = 40, seed = "Pogo" },
  { id = "37i9dQZF1E4nfFUoZvynfT", expected_name = "周杰伦 电台", min_songs = 40, seed = "周杰伦" },
  { id = "37i9dQZF1E4BhrwyDrXw8L", expected_name = "Madeon 电台", min_songs = 40, seed = "Madeon" }
}

local function assert_valid_cover(url, msg)
  assert(type(url) == "string" and string.len(url) > 20, msg)
  assert(string.find(url, "https://", 1, true) == 1, msg)
  assert(string.find(url, "scdn.co", 1, true) or string.find(url, "spotifycdn.com", 1, true), msg)
end

for _, rc in ipairs(radio_cases) do
  local pl = plugin.call("playlist", { id = rc.id })
  assert(pl ~= nil, "电台详情不得为 nil")
  assert_eq(pl.name, rc.expected_name, "电台标题必须正确")
  assert(pl.songCount >= rc.min_songs, string.format("%s 歌曲数 (%d) 必须 >= %d", rc.expected_name, pl.songCount, rc.min_songs))
  assert(pl.cover ~= nil and string.len(pl.cover) > 10, "电台必须具备官方封面")

  for _, s in ipairs(pl.songs) do
    assert(not string.find(s.id, "radio_", 1, true), "动态电台不得再使用假 ID: " .. tostring(s.id))
    assert(string.len(s.id) == 22, "曲目必须为 22 位真实 Spotify ID: " .. tostring(s.id))
    assert_valid_cover(s.coverUrl, "单曲必须具备真实专辑封面: " .. tostring(s.title))
    assert(s.coverUrl ~= pl.cover, "单曲封面不得复用电台歌单大图")
    assert(s.title and string.len(s.title) > 0, "歌曲必须具备有效标题")
    assert(s.artist and string.len(s.artist) > 0, "歌曲必须具备有效艺人")
    assert(s.duration > 0, "歌曲时长必须有效")
  end
  print(string.format("  -> %s 动态真实曲目池秒开成功 (共 %d 首歌曲)", rc.expected_name, #pl.songs))
end

-- 二次打开必须命中 30 分钟内存缓存，不再重复网络搜索
local before_calls = mock_search_calls
plugin.call("playlist", { id = radio_cases[1].id })
assert_eq(mock_search_calls, before_calls, "二次打开电台必须命中内存缓存，不得重复搜索")
print("  -> 内存缓存命中校验通过")
print("  ✓ [Test 5 通过] 6 大电台动态真实 ID/封面与缓存校验全部通过")

print(">>> [Test 5b] 验证网络搜索为空时静态内置池回退 (界面不空白)")
spotify_svc.clear_radio_cache()
spotify_svc.search = function() return { songs = {}, albums = {}, playlists = {}, artists = {} } end
spotify_svc.get_artist_top_tracks = function() return {} end
local fallback_pl = plugin.call("playlist", { id = "37i9dQZF1E4vTzJp9Z1p2U" })
assert(fallback_pl ~= nil and #fallback_pl.songs > 0, "动态拉取失败时必须回退静态池，绝不返回空列表")
assert(string.find(fallback_pl.songs[1].id, "radio_", 1, true) == 1, "静态回退应使用内置占位 ID")
print(string.format("  -> 静态回退成功 (共 %d 首歌曲)", #fallback_pl.songs))
print("  ✓ [Test 5b 通过] 离线静态池回退校验通过")

print(">>> [Test 6] 验证流媒体极速防超时与受限单曲优雅降级")
local stream = require("spotube.services.stream")

-- 模拟 YouTube VisionOS 针对敏感歌曲返回 LOGIN_REQUIRED
mock_http_responses["youtubei/v1/player"] = {
  status = 200,
  body = '{"playabilityStatus":{"status":"LOGIN_REQUIRED","reason":"Sign in to confirm you’re not a bot"}}'
}

-- 模拟搜索单曲
mock_http_responses["youtubei/v1/search"] = {
  status = 200,
  body = '{"contents":{"sectionListRenderer":{"contents":[]}}}'
}

local start_t = os.clock()
local stream_res, stream_err = stream.resolve_stream({
  title = "Russian Roulette",
  artist = "Porter Robinson",
  durationMs = 388000
})
local elapsed = os.clock() - start_t

assert(stream_res == nil, "受限歌曲提取应优雅失败")
assert(stream_err ~= nil, "必须返回明确失败原因")
print(string.format("  -> 错误捕获响应: '%s', 耗时: %.3f 秒", stream_err, elapsed))
assert(elapsed < 2.0, "解析响应必须在 2 秒以内极速完成，决不允许长时间阻塞击穿 10 秒看门狗")
print("  ✓ [Test 6 通过] 流媒体防超时熔断与安全退出校验通过")

print("==================================================")
print("     🎉 v0.2.3 全部测试用例 (6/6) 100% 成功通过!     ")
print("==================================================")
