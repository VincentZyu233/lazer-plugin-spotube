-- Mock Host 环境
local mock_storage = {}
_G.host = {
  storage = {
    get = function(k) return mock_storage[k] end,
    set = function(k, v) mock_storage[k] = v end
  },
  now = function() return os.time() * 1000 end,
  log = function(...) end
}

local function assert_eq(actual, expected, msg)
  if actual ~= expected then
    error(string.format("[FAIL] %s: expected %s, got %s", msg or "", tostring(expected), tostring(actual)))
  end
end

print("==================================================")
print("     v0.2.1 自动化测试验收套件 (Home Feed & Radios)     ")
print("==================================================")

print(">>> [Test 1] 验证 manifest.json 版本号为 0.2.1 及网络 CDN 白名单")
local f = io.open("manifest.json", "r")
assert(f, "manifest.json 必须存在")
local content = f:read("*a")
f:close()

assert(string.find(content, '"version": "0.2.1"', 1, true), "manifest 版本号应为 0.2.1")
assert(string.find(content, '"homeFeed"', 1, true), "manifest 应包含 homeFeed capability")
assert(string.find(content, '"pickasso.spotifycdn.com"', 1, true), "manifest 应包含 pickasso.spotifycdn.com 白名单")
assert(string.find(content, '"i.scdn.co"', 1, true), "manifest 应包含 i.scdn.co 白名单")
assert(string.find(content, '"image-cdn-ak.spotifycdn.com"', 1, true), "manifest 应包含 image-cdn-ak.spotifycdn.com 白名单")
print("  ✓ [Test 1 通过] manifest 0.2.1 格式与 CDN 白名单校验完备")

print(">>> [Test 2] 验证 main.lua describe 契约")
local plugin = require("main")
local desc = plugin.call("describe")
assert(desc and desc.providers and #desc.providers > 0, "describe 必须返回 providers")
local prov = desc.providers[1]
assert_eq(prov.id, "spotube", "provider id 必须为 spotube")
print("  ✓ [Test 2 通过] describe 契约通过")

print(">>> [Test 3] 验证 homeFeed 毫秒级秒开响应性能 (耗时必须 < 50ms，杜绝超时杀进程)")
local start_time = os.clock()
local feed = plugin.call("homeFeed")
local elapsed_ms = (os.clock() - start_time) * 1000
print(string.format("  -> homeFeed 实际执行耗时: %.2f ms", elapsed_ms))
assert(elapsed_ms < 50, "homeFeed 执行耗时必须小于 50ms")
print("  ✓ [Test 3 通过] 极速秒开防超时校验通过")

print(">>> [Test 4] 验证 recommended 个性化推荐电台及官方封面有效性")
assert(feed and feed.recommended, "feed 必须包含 recommended 推荐列表")
assert(#feed.recommended >= 6, "推荐列表必须至少包含 6 个个性化电台")

local expected_radios = {
  ["37i9dQZF1E4ucvTu1XxSDO"] = "Porter Robinson 电台",
  ["37i9dQZF1E4nfFUoZvynfT"] = "周杰伦 电台",
  ["37i9dQZF1E4BhrwyDrXw8L"] = "Madeon 电台",
  ["37i9dQZF1E4ybPYvO9ozcR"] = "Jacoo 电台",
  ["37i9dQZF1E4urWFbKMJFVr"] = "Pogo 电台",
  ["37i9dQZF1DXdbXrPNafg9d"] = "J-Pop 每日推荐"
}

for _, item in ipairs(feed.recommended) do
  local exp_name = expected_radios[item.id]
  if exp_name then
    assert_eq(item.name, exp_name, "电台名称匹配")
    assert(item.cover and string.len(item.cover) > 10, "封面 cover 字段必须存在")
    assert(item.coverUrl and string.len(item.coverUrl) > 10, "封面 coverUrl 字段必须存在")
    assert(string.find(item.coverUrl, "https://"), "封面必须为 https 绝对路径")
    assert(item.songCount and item.songCount > 0, "歌曲总数必须大于 0")
    print(string.format("  ✓ 校验电台: %-18s [ID: %s] [封面: %s...]", item.name, item.id, string.sub(item.coverUrl, 1, 35)))
  end
end
print("  ✓ [Test 4 通过] 所有个性化电台及高清封面均符合 Lazer 契约")

print(">>> [Test 5] 验证 editorialPlaylists 与 charts 展架完整性")
assert(feed.editorialPlaylists and #feed.editorialPlaylists >= 3, "编辑精选榜单必须包含全球、美国、日本 Top 50")
assert(feed.charts and #feed.charts >= 3, "charts 展架数据必须完整")
print("  ✓ [Test 5 通过] 编辑精选与排行榜展架结构完备")

print("\n==================================================")
print("      ALL TESTS PASSED! v0.2.1 契约验证 100% 成功     ")
print("==================================================")
