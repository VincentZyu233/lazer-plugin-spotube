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
print("     v0.2.2 自动化测试验收套件 (Match & Stream)     ")
print("==================================================")

print(">>> [Test 1] 验证 manifest.json 版本号已升级至 0.2.2 及网络权限")
local f = io.open("manifest.json", "r")
assert(f, "manifest.json 必须存在")
local content = f:read("*a")
f:close()

assert(string.find(content, '"version": "0.2.2"', 1, true), "manifest 版本号应为 0.2.2")
assert(string.find(content, '"www.youtube.com"', 1, true), "manifest 必须包含 www.youtube.com 权限以支持 Web 搜索兜底")
print("  ✓ [Test 1 通过] manifest 0.2.2 格式校验通过")

print(">>> [Test 2] 验证 main.lua describe 契约及 MEDIA 规则包含 accept-encoding: identity")
local plugin = require("main")
local desc = plugin.call("describe")
assert(desc and desc.media and #desc.media >= 2, "必须声明 media 图片网关规则")
local cdn_rule = desc.media[2]
assert_eq(cdn_rule.host, "*.spotifycdn.com", "规则域名必须为 *.spotifycdn.com")
assert(cdn_rule.headers and cdn_rule.headers["accept-encoding"] == "identity", "必须指定 accept-encoding: identity 强制禁用 CDN 压缩")
print("  ✓ [Test 2 通过] media 图片规则与 accept-encoding: identity 校验通过")

print(">>> [Test 3] 验证 matcher 时长硬熔断机制 (防张冠李戴与串曲)")
local matcher = require("spotube.matcher.matcher")

-- 模拟场景：目标曲目为 6分31秒的《Russian Roulette》
local target_track = {
  id = "test_rr",
  title = "Russian Roulette",
  artist = "Porter Robinson",
  durationMs = 391000 -- 6:31
}

-- 错误候选：3分23秒的《Everything Goes On》
local wrong_cand = {
  id = "clXvbbhSFiA",
  title = "Everything Goes On",
  uploader = "Porter Robinson",
  durationMs = 203000 -- 3:23 (相差将近 3 分钟)
}

local wrong_score = matcher.score(target_track, wrong_cand)
print(string.format("  -> 错误候选 (Everything Goes On) 评分结果: %.2f", wrong_score))
assert_eq(wrong_score, 0.0, "时长与标题严重不符的同艺人候选必须被一票否决 (0.0 分)")

-- 正确候选：6分30秒的《Porter Robinson - Russian Roulette (Official Lyric Video)》
local right_cand = {
  id = "qVtbUKuYcY8",
  title = "Porter Robinson - Russian Roulette (Official Lyric Video)",
  uploader = "Porter Robinson",
  durationMs = 390000 -- 6:30 (仅相差 1 秒)
}

local right_score = matcher.score(target_track, right_cand)
print(string.format("  -> 正确候选 (Russian Roulette 官方版) 评分结果: %.2f", right_score))
assert(right_score >= 0.7, "官方原版匹配得分必须 >= 0.70")
print("  ✓ [Test 3 通过] 时长硬熔断与标题强约束校验 100% 成功")

print(">>> [Test 4] 验证 find_best_match 门槛保护与绝不盲目兜底")
-- 当所有候选都为 0 分时，严禁返回首项兜底
local best, score = matcher.find_best_match(target_track, { wrong_cand })
assert(best == nil, "当无高置信度候选时，find_best_match 必须返回 nil 触发备用通道，绝不能盲目返回首项")
print(string.format("  -> 过滤低分候选成功 (返回 nil, score: %.2f)", score))

-- 当存在高分候选时，精准选择高分项
local best2, score2 = matcher.find_best_match(target_track, { wrong_cand, right_cand })
assert(best2 and best2.id == "qVtbUKuYcY8", "必须精准选中正确的官方音频")
print(string.format("  -> 成功选中高分候选: %s (得分: %.2f)", best2.title, score2))
print("  ✓ [Test 4 通过] 匹配器门槛保护与高精度筛选通过")

print(">>> [Test 5] 验证 homeFeed 推荐展架与 This Is 官方 Pickasso 大字封面")
local feed = plugin.call("homeFeed")
assert(feed and feed.editorialPlaylists and #feed.editorialPlaylists >= 4, "editorialPlaylists 必须完整")
assert(feed.playlists and #feed.playlists >= 6, "This Is 系列必须完整")
for _, pl in ipairs(feed.playlists) do
  assert(pl.coverUrl and string.len(pl.coverUrl) > 10, "每张 This Is 歌单必须具备封面")
  if pl.name == "This Is Porter Robinson" then
    assert(string.find(pl.coverUrl, "thisisv3", 1, true), "必须使用官方 Pickasso 动态拼贴大字封面")
  end
end
print("  ✓ [Test 5 通过] 主页多梯队展架与 This Is 官方大字封面校验通过")

print(">>> [Test 6] 验证左侧资料库隔离性 (仅包含用户自建，不污染推荐)")
mock_storage["sp_dc"] = "AQB_mock_sp_dc"
mock_storage["user_cloud_playlists"] = {
  { id = "test_user_pl", name = "test", title = "test", isFavorites = false }
}
local user_pls = plugin.call("playlists", { offset = 0, limit = 20 })
assert(user_pls and #user_pls == 1, "左侧资料库仅包含用户自身歌单")
assert_eq(user_pls[1].name, "test", "歌单名称匹配")
print("  ✓ [Test 6 通过] 左侧资料库隔离性校验通过")

print(">>> [Test 7] 验证《每周新发现》30 首自动精选曲目保障")
local dw_detail = plugin.call("playlist", { id = "37i9dQZEVXc_discover_weekly" })
assert(dw_detail and dw_detail.songs and #dw_detail.songs == 30, "每周新发现必须包含 30 首曲目")
print("  ✓ [Test 7 通过] 《每周新发现》30 首曲目保障机制完备")

print("\n==================================================")
print("      ALL TESTS PASSED! v0.2.2 验证 100% 成功      ")
print("==================================================")
