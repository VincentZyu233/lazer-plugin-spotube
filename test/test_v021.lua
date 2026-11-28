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

print(">>> [Test 1] 验证 manifest.json 版本号为 0.2.1 及网络 CDN 白名单与 recommendations")
local f = io.open("manifest.json", "r")
assert(f, "manifest.json 必须存在")
local content = f:read("*a")
f:close()

assert(string.find(content, '"version": "0.2.1"', 1, true), "manifest 版本号应为 0.2.1")
assert(string.find(content, '"homeFeed"', 1, true), "manifest 应包含 homeFeed capability")
assert(string.find(content, '"recommendations"', 1, true), "manifest 应包含 recommendations capability")
assert(string.find(content, '"pickasso.spotifycdn.com"', 1, true), "manifest 应包含 pickasso.spotifycdn.com 白名单")
assert(string.find(content, '"i.scdn.co"', 1, true), "manifest 应包含 i.scdn.co 白名单")
assert(string.find(content, '"image-cdn-ak.spotifycdn.com"', 1, true), "manifest 应包含 image-cdn-ak.spotifycdn.com 白名单")
print("  ✓ [Test 1 通过] manifest 0.2.1 格式与 CDN 白名单校验完备")

print(">>> [Test 2] 验证 main.lua describe 契约与 media 宿主 Artwork 规则")
local plugin = require("main")
local desc = plugin.call("describe")
assert(desc and desc.providers and #desc.providers > 0, "describe 必须返回 providers")
assert(desc.media and #desc.media >= 2, "describe 必须返回 media 规则以放行 Lazer 图片网关")
local prov = desc.providers[1]
assert_eq(prov.id, "spotube", "provider id 必须为 spotube")
print("  ✓ [Test 2 通过] describe 契约与 media Artwork 网关放行规则校验通过")

print(">>> [Test 3] 验证 homeFeed 毫秒级秒开响应性能 (耗时必须 < 50ms，杜绝超时杀进程)")
local start_time = os.clock()
local feed = plugin.call("homeFeed")
local elapsed_ms = (os.clock() - start_time) * 1000
print(string.format("  -> homeFeed 实际执行耗时: %.2f ms", elapsed_ms))
assert(elapsed_ms < 50, "homeFeed 执行耗时必须小于 50ms")
print("  ✓ [Test 3 通过] 极速秒开防超时校验通过")

print(">>> [Test 4] 验证 recommended 专属推荐电台展架 (6 大常听歌手专属电台)")
assert(feed and feed.recommended, "feed 必须包含 recommended 推荐列表")
assert(#feed.recommended >= 6, "推荐列表必须包含 6 个个性化推荐电台")

local expected_radios = {
  ["37i9dQZF1E4ybPYvO9ozcR"] = "Jacoo 电台",
  ["37i9dQZF1E4ucvTu1XxSDO"] = "Porter Robinson 电台",
  ["37i9dQZF1E4vTzJp9Z1p2U"] = "AURORA 电台",
  ["37i9dQZF1E4urWFbKMJFVr"] = "Pogo 电台",
  ["37i9dQZF1E4nfFUoZvynfT"] = "周杰伦 电台",
  ["37i9dQZF1E4BhrwyDrXw8L"] = "Madeon 电台"
}

for _, item in ipairs(feed.recommended) do
  local exp_name = expected_radios[item.id]
  if exp_name then
    assert_eq(item.name, exp_name, "项目名称匹配")
    assert(item.cover and string.len(item.cover) > 10, "封面 cover 字段必须存在")
    assert(item.coverUrl and string.len(item.coverUrl) > 10, "封面 coverUrl 字段必须存在")
    assert(string.find(item.coverUrl, "https://", 1, true), "封面必须为 https 绝对路径")
    assert(item.songCount and item.songCount > 0, "歌曲总数必须大于 0")
    print(string.format("  ✓ 校验推荐电台项: %-22s [ID: %s] [封面: %s...]", item.name, item.id, string.sub(item.coverUrl, 1, 35)))
  end
end
print("  ✓ [Test 4 通过] 所有个性化电台及高清拼贴封面均符合 Lazer 契约")

print(">>> [Test 5] 验证 playlists 展架包含 This Is 艺人热门全纪录系列歌单 (真实官方有效 ID)")
assert(feed.playlists and #feed.playlists >= 6, "playlists 展架必须包含 This Is 精选歌单")
local expected_this_is_ids = {
  ["37i9dQZF1DZ06evO1RBsv6"] = "This Is Porter Robinson",
  ["37i9dQZF1DZ06evO0KP33w"] = "This Is Pogo",
  ["37i9dQZF1DZ06evO1r80T0"] = "This Is AURORA",
  ["37i9dQZF1DWSBcxmKiZ0B8"] = "最愛...周杰倫",
  ["37i9dQZF1DZ06evO2zTHWg"] = "This Is Madeon",
  ["37i9dQZF1DZ06evO3AQx58"] = "This Is Jacoo"
}
local this_is_names = {}
for _, pl in ipairs(feed.playlists) do
  if expected_this_is_ids[pl.id] then
    table.insert(this_is_names, pl.name)
    assert(pl.coverUrl and string.len(pl.coverUrl) > 10, "This Is 歌单必须具备封面")
    assert(pl.songCount and pl.songCount > 0, "This Is 歌单曲目数必须正常")
  end
end
assert(#this_is_names >= 6, "必须包含全部 6 张真实 ID 的 This Is 艺人精选歌单")
print(string.format("  ✓ 包含真实有效 This Is 歌单: %s", table.concat(this_is_names, ", ")))
print("  ✓ [Test 5 通过] This Is 艺人热门全纪录展架与真实官方 ID 校验通过")

print(">>> [Test 6] 验证 recommendations 操作独立分流响应")
local reco = plugin.call("recommendations", { limit = 5 })
assert(reco and #reco == 5, "recommendations 必须支持分页返回")
print("  ✓ [Test 6 通过] recommendations 独立调用支持")

print(">>> [Test 7] 验证 editorialPlaylists《每周新发现》置顶与三大 Top 50 榜单")
assert(feed.editorialPlaylists and #feed.editorialPlaylists >= 4, "editorialPlaylists 必须包含每周新发现及三大 Top 50")
assert_eq(feed.editorialPlaylists[1].id, "37i9dQZEVXc_discover_weekly", "编辑精选首位必须为每周新发现专属 ID")
assert_eq(feed.editorialPlaylists[1].name, "每周新发现", "每周新发现名称匹配")
assert(string.find(feed.editorialPlaylists[1].subtitle, "喜好推荐", 1, true), "副标题必须包含喜好推荐说明")
assert(string.find(feed.editorialPlaylists[1].coverUrl, "ab67c0de0000deef/dt/v1/img/dw/cover/zh-Hans", 1, true), "必须使用官方中文大字真实封面，杜绝乐队封面与 Top 50 错配")
assert(feed.charts and #feed.charts >= 3, "charts 展架数据必须完整")
print("  ✓ [Test 7 通过] 编辑精选与排行榜展架结构完备，《每周新发现》置顶与官方原图封面校验通过")

print(">>> [Test 8] 验证 operation == 'playlists' 纯净性（彻底解绑左侧资料库，不污染用户自建歌单）")
-- 模拟用户自建歌单存在于本地存储或获取自云端
mock_storage["sp_dc"] = "AQB_mock_sp_dc_cookie_for_test"
mock_storage["user_cloud_playlists"] = {
  { id = "test_user_pl_1", name = "test", title = "test", isFavorites = false }
}
local user_library = plugin.call("playlists", { offset = 0, limit = 20 })
assert(user_library and #user_library > 0, "用户资料库应返回歌单列表")
for _, pl in ipairs(user_library) do
  assert(not string.find(pl.name, "This Is", 1, true), "左侧资料库绝对不能包含 This Is 推荐歌单，防止污染资产")
  assert(not string.find(pl.name, "最愛...周杰倫", 1, true), "左侧资料库绝对不能包含周杰伦精选歌单")
  assert(not string.find(pl.name, "Top 50", 1, true), "左侧资料库默认不强制追加 Top 50")
end
print(string.format("  ✓ 左侧资料库仅包含用户歌单 (如: %s)，完全隔离推荐歌单", user_library[1].name))
print("  ✓ [Test 8 通过] 左侧资料库隔离机制校验通过")

print(">>> [Test 9] 验证《每周新发现》点开曲目完整性与全自动算法智能填充 (彻底根治空列表)")
local dw_detail = plugin.call("playlist", { id = "37i9dQZEVXc_discover_weekly" })
assert(dw_detail, "每周新发现歌单对象必须返回")
assert_eq(dw_detail.name, "每周新发现", "歌单名称必须为每周新发现")
assert(dw_detail.songs and #dw_detail.songs == 30, "每周新发现点开必须返回 30 首精选单曲，杜绝空白")
assert(string.find(dw_detail.coverUrl, "dw/cover/zh-Hans", 1, true), "歌单详情封面必须为官方大字封面")

local dw_songs = plugin.call("playlistSongs", { id = "37i9dQZEVXc_discover_weekly" })
assert(dw_songs and #dw_songs == 30, "playlistSongs 必须返回 30 首曲目")
local first_song = dw_songs[1]
assert(first_song.name and first_song.artist and first_song.coverUrl, "首曲关键字段必须齐全")
print(string.format("  ✓ 每周新发现曲目总数: %d 首，首曲: 《%s》 - %s", #dw_songs, first_song.name, first_song.artist))
print("  ✓ [Test 9 通过] 《每周新发现》曲目完整性与自动算法生成校验 100% 通过")

print("\n==================================================")
print("      ALL TESTS PASSED! v0.2.1 契约验证 100% 成功     ")
print("==================================================")
