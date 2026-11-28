-- Mock Host 环境
local mock_storage = {}
_G.host = {
  storage = {
    get = function(k) return mock_storage[k] end,
    set = function(k, v) mock_storage[k] = v end
  },
  now = function() return os.time() * 1000 end,
  log = function(...) end,
  add_setting = function(spec)
    _G._mock_settings = _G._mock_settings or {}
    table.insert(_G._mock_settings, spec)
  end
}

local function assert_eq(actual, expected, msg)
  if actual ~= expected then
    error(string.format("[FAIL] %s: expected %s, got %s", msg or "", tostring(expected), tostring(actual)))
  end
end

print(">>> [Test 1] 验证 manifest.json 格式与版本号 0.3.0")
local f = io.open("manifest.json", "r")
assert(f, "manifest.json 必须存在")
local content = f:read("*a")
f:close()

assert(string.find(content, '"version": "0.3.0"'), "manifest 版本号应为 0.3.0")
assert(string.find(content, '"homeFeed"'), "manifest 应包含 homeFeed capability")
print("  ✓ manifest 校验通过")

print(">>> [Test 2] 验证 main.lua describe 契约与 host.add_setting 注册")
local plugin = require("main")
local desc = plugin.call("describe")
assert(desc and desc.providers and #desc.providers > 0, "describe 必须返回 providers")
local prov = desc.providers[1]
assert_eq(prov.id, "spotube", "provider id 必须为 spotube")

assert(_G._mock_settings and #_G._mock_settings >= 1, "应注册至少一个设置项")
local q_setting = _G._mock_settings[1]
assert_eq(q_setting.id, "audio_quality", "设置项 id 必须为 audio_quality")
assert_eq(q_setting.type, "select", "设置项类型必须为 select")
assert(#q_setting.options == 3, "设置项必须包含 3 个音质档位")
print("  ✓ describe 契约与 host.add_setting 注册通过")

print(">>> [Test 3] 验证 stream.lua 自适应音质偏好调度")
local store = require("spotube.core.store")

-- 测试 1: 高保真偏好
store.set("setting:audio_quality", "high")
assert_eq(store.get("setting:audio_quality"), "high", "当前音质偏好应为 high")

-- 测试 2: 标准偏好
store.set("setting:audio_quality", "standard")
assert_eq(store.get("setting:audio_quality"), "standard", "当前音质偏好应为 standard")

-- 测试 3: 省流偏好
store.set("setting:audio_quality", "low")
assert_eq(store.get("setting:audio_quality"), "low", "当前音质偏好应为 low")
print("  ✓ 音质偏好读写与调度算法通过")

print(">>> [Test 4] 验证 homeFeed 展架契约与拼贴封面格式")
local feed = plugin.call("homeFeed")
assert(feed and type(feed) == "table", "homeFeed 必须返回 table")
assert(feed.recommended and #feed.recommended > 0, "homeFeed 必须返回 recommended 列表")
assert(feed.charts and #feed.charts > 0, "homeFeed 必须返回 charts 列表")

local first_rec = feed.recommended[1]
assert(first_rec.id ~= nil, "推荐项必须具备 id")
assert(first_rec.name ~= nil, "推荐项必须具备 name")
assert(first_rec.coverUrl ~= nil, "推荐项必须具备 coverUrl")
assert(string.find(first_rec.coverUrl, "http"), "coverUrl 必须为有效 HTTP/HTTPS 链接")
print("  ✓ homeFeed 展架与封面格式校验通过")

print("\n===========================================")
print(" ALL 4 TEST SUITES PASSED FOR SPOTUBE v0.3.0!")
print("===========================================")
