# 📦 Spotube 音乐插件更新日志 (CHANGELOG)

本文件记录了 `community.spotube.music`（Spotube 音乐网关插件）的所有关键版本演进、核心特性增加、架构演进与底层缺陷修复。

---

## 🔧 v0.2.5 (2026-12-01) - MPV 引擎 loopback 代理崩溃止血（音频流请求头契约）

### 🩹 背景：nextgen 开发版 MPV 引擎 × Spotube 的组合崩溃
- Lazer nextgen（`de4e8b9` 起）加入 MPV 引擎切换后，带自定义请求头的音源加载会激活宿主 `just_audio` 的本地 loopback 头注入代理，播放 URL 被改写为 `http://127.0.0.1:<port>/videoplayback?...`。
- 代理合并头时"播放器请求头先入、插件头后写覆盖"，旧版插件下发的静态 `Range: bytes=0-` 会覆盖 mpv 每次 seek 的 `Range: bytes=N-`，流校验失败报 `MPV: [error] stream: Failed to open http://127.0.0.1:...`，经 AutoMix essential 操作队列级联放大为整个播放器崩溃。

### 🧹 音频流请求头契约（stream.lua）
- 新增 `sanitize_stream_headers`：下发前剥离传输层危险头（`Range` / `Connection` / `Accept-Encoding` / `Content-Length` / `Host` / `Transfer-Encoding` / `Cookie` / `Authorization`）。
- 保留 `User-Agent` / `Origin` / `Referer` 身份头 —— googlevideo 风控仍依赖它们。
- mpv / ffmpeg 的 http 协议与宿主下载器本就自管 Range，插件不再越俎代庖。

### 🧯 读取侧缓存净化（cache.lua）
- 新增 `sanitize_cached_headers`：L1 / L2 缓存命中时就地净化危险头。
- 升级后 2 小时 TTL 内的旧版本缓存条目**立即安全**，无需用户清理缓存或重启。

### ✅ 测试
- `test_v025.lua` 新增 5 个用例：静态契约校验、端到端解析输出头、L1/L2 旧缓存净化、全危险头收敛为 nil。
- 兼容性：纯 Lua 字节流操作（无 `string.match` / `%d` 模式），旧版宿主（2.0.210+）与 nextgen 开发版均可直接使用；不改版本号契约外的任何行为。

---

## 🚀 v0.2.4 (2026-11-29) - YouTube 搜索解析重构、官方音频兜底与插件超时根治

### ⚡ 根治“音乐插件无响应”（Lua 指令预算 25 万）
- Lazer 2.1.0 对每次 `plugin.call` 仅授予 **250,000 条 Lua 指令**，`Lua instruction limit exceeded` 会被映射为超时并重启插件（界面即“音乐插件无响应，请在插件管理中重新启用”）。
- 旧版 YouTube 候选解析要求同一节点同时具备 `videoId` 与 `title`，与真实结构（`playlistItemData.videoId` + `flexColumns`）不符，导致每次搜索都递归遍历整棵 JSON（YouTube Music 约 7,400 节点 / Web 约 14,300 节点），极易耗尽预算。
- 已改为**按已知路径直接解析**（`musicResponsiveListItemRenderer` / `videoRenderer`）；结构变化时仅执行最多 1,500 个节点的**有界兜底**，彻底避免指令预算爆炸。

### 🎯 官方视频兜底与歌手硬熔断
- 新增 `official audio` 二次查询：主查询得分不足 0.75 时自动补搜，解决普通查询被同名他歌/无关视频占据排名的问题（《Russian Roulette》可精准命中作者官方 Lyric Video `qVtbUKuYcY8`）。
- 匹配器新增**歌手硬熔断**：上传者与标题都不包含目标主歌手时直接 0 分，杜绝 Astrale 等同名他歌被误播。
- 修复多歌手曲目（如 `Porter Robinson, Madeon`）按主歌手进行匹配与熔断。
- **本地化标题兜底**：Spotify 中文标题与 YouTube 日/英译名不一致时（如《挪德卡莱》/`ナド・クライ`），若 YTM 首条候选歌手匹配且时长误差 ≤8s，则直接采纳，避免误判无源或触发慢速 Web 搜索。
- **宿主 Unicode code unit 兼容**：`lua_dardo_plus` 的 `string.byte` 可能返回 UTF-16 code unit（>255），`matcher.normalize` 改用 `string.sub` 保留原字符，避免 `string.char` 越界；修复中日文标题在匹配阶段崩溃。
- **《挪德卡莱》验证**：修复本地化标题与宿主 Unicode code unit 兼容后，可正常加载 YouTube 官方音轨（`UGyfT2hGUD8`），并按预期显示“无歌词”：

![无歌词 · HOYO-MiX / AURORA - 挪德卡莱](docs/images/preview/lyrics.lrclib.aurora.genshin.nod-krai.png)

> HOYO-MiX / AURORA - 挪德卡莱：官方音轨正常加载，LRCLib 无歌词 → 界面按预期显示“这首歌暂未提供歌词”

- **加强部分曲目的 YouTube 音频匹配**：以 Porter Robinson《Russian Roulette》为例，普通搜索容易被同名他歌（Astrale，6:34）或无关视频占据；加入 `official audio` 兜底、歌手硬熔断与时长熔断后，可稳定命中作者官方 Lyric Video（`qVtbUKuYcY8`），并正常展示 LRCLib 逐行同步歌词：

![LRCLib 同步歌词 · Porter Robinson - Russian Roulette](docs/images/preview/lyrics.lrclib.porter-robinson.russian-roulette.png)

> Porter Robinson - Russian Roulette：官方 Lyric Video 音轨 + LRCLib 同步歌词

### 🖼️ 首页、音乐库与推荐歌单
- 首页“编辑精选 / 排行榜 / 猜你喜欢”与音乐库“我的音乐 / 推荐歌单”均正确显示封面；6 大动态电台使用真实 Spotify 封面，AURORA 电台改用官方头像，Pogo 保留其兔子头像。
- 音乐库支持自建歌单与 This Is 艺人精选并列展示，封面与曲目数量完整。

![首页推荐与 6 大动态电台](docs/images/preview/homepage.png)

> 首页：编辑精选、排行榜与“猜你喜欢”中的 6 大动态电台封面正常显示

![音乐库 · 我的音乐与推荐歌单](docs/images/preview/library.png)

> 音乐库：我的音乐（自建歌单）与 This Is 推荐歌单，封面与曲目数量完整

### 🧭 主页 Feed 字段 ↔ Spotify API

| Feed 字段 | 对应展架 | Spotify 数据来源 / API | 说明 |
| --- | --- | --- | --- |
| `recommended` | 猜你喜欢 / 推荐电台 | Pathfinder GraphQL `searchDesktop`（`searchV2.tracksV2`）按种子歌手搜索真实曲目；卡片使用真实艺人头像 | 6 大电台；30 分钟内存缓存；失败回退内置池 |
| `editorialPlaylists` | 编辑精选 | 官方 Playlist ID + Pathfinder GraphQL `fetchPlaylist`（`playlistV2`）；失败降级 `open.spotify.com/embed/playlist/<id>` | 每周新发现、Top 50 Global / USA / Japan；每周新发现可自动生成 30 首 |
| `charts` | 排行榜 | 官方 Top 50 Playlist ID + `fetchPlaylist` / Embed 兜底；封面来自 `charts-images.scdn.co` | Global / USA / Japan 三大榜单 |
| `playlists` | This Is 系列 | 官方 This Is Playlist ID + `fetchPlaylist` / Embed 兜底；封面来自 Pickasso `thisisv3` | Porter Robinson / Pogo / 周杰伦 / Madeon / Jacoo / AURORA |
| `quick` | 快捷入口 | 预留字段，当前为空 | 不发起 Spotify API |
| `daily` | 每日推荐 | 预留字段，当前为空 | 不发起 Spotify API |

> Pathfinder GraphQL 端点：`https://api-partner.spotify.com/pathfinder/v2/query`；Embed 兜底：`https://open.spotify.com/embed/playlist/<id>`。主页展架返回真实 Spotify ID、艺人/歌单封面与元数据；点击后按需拉取真实曲目，避免首屏阻塞。

### ⏱️ 超时保护与可观测性
- `stream` 全流程加入 25 秒软预算：超过后主动放弃后续网络请求并返回可捕获错误，避免击穿宿主预算被杀进程。
- `stream` 外层新增 `pcall` 崩溃捕获：异常写入 `debug_stream_crash`，返回可捕获错误，不再直接表现为“无响应”。
- `lyrics` 各检索阶段加入 4 / 5 / 6.5 秒阈值，超过后主动收手，保护 10 秒回调预算。
- 新增 `debug_stream_latest` 埋点（步骤耗时、候选数量、选中视频、player 结果、最终错误），便于定位线上问题。
- 实测确认：音频 `googlevideo` 直连不可达、走系统代理正常；宿主 2.1.0 原生音频缓存已使用系统代理，无需插件额外处理。

### 🧯 规避宿主 lua_dardo_plus 的 string.gmatch 缺陷
- Lazer 2.1.0 内置 Lua 解释器的 `string.gmatch` 实现有缺陷（推进位置计算错误）：对 `"6:30"` 这类时长会抛 RangeError，被宿主包装成 `PluginException` 并显示“音乐插件无响应”。未缓存歌曲的搜索解析因此全部失败，而命中流缓存的歌曲不受影响。
- 已移除 `stream.lua` / `lyrics.lua` 中全部 `string.gmatch`，改为纯字符串切分（`MM:SS` / `HH:MM:SS` 与文本分行）。
- 同时修复 `resolve_artist` 的 `gsub` trim 与 Topic 频道匹配在宿主正则下的失效问题。
- 新增静态回归守卫测试：插件源码禁止再出现 `string.gmatch`。

### 📦 其他
- 版本号升级至 `0.2.4`；新增 `test/test_v024.lua`，覆盖解析重写、官方兜底、歌手熔断与调试埋点。
- `stream` 新增单曲级 `debug_stream:<trackId>` 埋点与失败日志，便于定位个别曲目的解析异常。

---

## 🚀 v0.2.3 (2026-11-29) - 纯音乐防串词拦截、流媒体防超时熔断与动态算法电台曲目填充

### 🎵 歌词引擎防借词与纯音乐状态识别 (`lyrics.lua`, `main.lua`)
- **纯音乐（Instrumental）优先识别**：
  - 针对此前 Jacoo 的氛围纯音乐《Towards the Light》被强加芬兰金属乐队 Crimson Sun 同名摇滚歌词的问题，在多阶查询中优先校验 LRCLib 的 `instrumental == true` 属性，一旦判定为纯音乐立即返回纯音乐状态，绝不放行至后续阶段盲抓其他同名歌词。
- **艺人兼容性严格过滤与防跨歌手套用 (`is_artist_compatible`)**：
  - 在全局搜索与多阶检索中增加歌手严格校验，标题相同但歌手完全不一致时严禁采纳，彻底杜绝跨歌手误套用。
- **空歌手禁盲搜 + 时长熔断**：
  - 缺少歌手信息时直接返回无歌词，杜绝“同名盲搜”把他人歌词写进宿主缓存；所有候选新增时长熔断（与原曲差 > 35 秒且 > 18% 直接丢弃）。
- **纯音乐状态向 Lazer 宿主优雅下发**：
  - 在 `main.lua` 的 `lyrics` 回调中支持感知 `pureMusic = true` 属性，确保歌词面板呈现纯净状态，不再出现尴尬错词。
- **⚠️ 升级提示**：Lazer 宿主会按 `lyrics:<trackId>` 缓存歌词 7 天，旧版本写入的错误歌词会继续顶替插件。升级后请运行 `tools/clear_lazer_cache.ps1`（关闭 Lazer 后执行）清理旧歌词缓存。

### ⚡ 流媒体防超时熔断与受限单曲优雅降级 (`stream.lua`)
- **剔除导致超时崩溃的慢速/失效 Piped 网关**：
  - 针对播放受限单曲（如 Porter Robinson《Russian Roulette》）时串行阻塞在不可达 Piped 节点导致击穿 Lazer 10 秒硬超时、触发“音乐插件无响应，请在插件管理中重新启用”的致命缺陷，移除死锁式外部节点重试，全流程耗时死死锁在 5 秒以内，彻底杜绝插件被宿主杀进程。
- **YouTube 审查与登录限制检测 (LOGIN_REQUIRED)**：
  - 显式检测 VisionOS API 返回的 `LOGIN_REQUIRED` 与 `UNPLAYABLE`，支持在受限时极速降级尝试次优候选音轨，若不可播则迅速返回明确错误原因，保持播放器常驻存活。

### 📻 动态算法电台（37i9dQZF1E...）运行时真实曲目拉取 (`spotify.lua`)
- **杜绝主页推荐电台“还没有可播放曲目”与封面空白**：
  - Spotify 官方专有的动态算法电台（ID: `37i9dQZF1E...`）在公开免登录 Embed 接口中不包含静态歌曲列表。
  - 运行时通过 Pathfinder `searchDesktop` + 艺人 Top 代表作动态构建真实曲目池：**真实 22 位 Spotify ID + 官方专辑封面 + 准确时长**，修正此前假 ID 导致封面全为占位符、以及重启后队列无法恢复播放的问题。
  - 30 分钟内存缓存：首次打开约 0.5~2 秒网络拉取，再次打开毫秒级秒开；网络受限时自动回退内置静态池，界面绝不空白。
  - 覆盖 6 大核心推荐电台（AURORA、Jacoo、Porter Robinson、Pogo、周杰伦、Madeon）。


---

## 🚀 v0.2.2 (2026-11-29) - 音频匹配双通道调度、时长硬熔断防串曲与图片协议解压修复

### 🎯 高精度音轨匹配引擎与防“张冠李戴”加固
- **时长严重偏差硬熔断机制 (`matcher.lua`)**：
  - 针对此前因 YouTube Music 屏蔽敏感词导致同歌手其他热门曲目（如 Porter Robinson 的 6分半长曲《Russian Roulette》误匹配为 3分20秒的《Everything Goes On》）的恶性串曲问题，新增时长偏差硬熔断：当原曲时长有效时，若候选时长与原曲差异 > 35 秒且误差比率 > 18%，直接一票否决（0.0 分），彻底淘汰。
  - 标题相关性硬约束：候选标题若与原曲核心关键词无任何交集（0 重合），置信度一票否决为 0.0 分，坚决杜绝“仅凭同一歌手就错误采纳”的逻辑漏洞。
  - 废除盲目保底：剔除 `best_cand = candidates[1]` 的低分强塞逻辑，设置严格门槛保护（>= 0.45 分），宁缺毋滥。
- **YouTube Music + YouTube Web 双通道检索调度 (`stream.lua`)**：
  - 新增 YouTube Web 全局搜索兜底通道：当歌曲在 YouTube Music 遭遇敏感词屏蔽或无高分候选时，毫秒级降级触发 YouTube Web 全局检索（可直接命中官方 Lyric Video / Audio 资源）。
  - 精准结构化提取与去重机制：彻底重构搜索结果树状遍历，杜绝抓取页面推荐位与快捷播放按钮，严格保障搜索候选的唯一性与准确性。

### 🖼️ 宿主图片加载网关与 CDN 协议修复
- **强制禁用 CDN Gzip 压缩响应 (`main.lua`)**：
  - 针对 Lazer 客户端关闭自动解压（`autoUncompress = false`）导致 `pickasso.spotifycdn.com` 返回的 gzip 字节流触发 Flutter 解码器崩溃报错显示音符占位符的底层冲突，在 `describe.media` 中注入 `accept-encoding: identity` 显式请求头，强制 CDN 返回原始未压缩的 JPEG 二进制流，根治《每周新发现》与官方拼贴封面加载失败。

---

## 🚀 v0.2.1 (2026-11-28) - 登录用户个性化主页推荐展架、官方大字封面与左侧资料库彻底解绑

### 🌟 主页与资料库架构重塑 (Personalized Home Feed & Shelves)
- **主页个性化多梯队展架映射**：
  - **编辑精选 (`editorialPlaylists`)**：置顶展示千人千面的《每周新发现》（置顶首位），智能联动三大官方榜单（Top 50 - Global / USA / Japan）。
  - **猜你喜欢 (`recommended`)**：呈现用户最常听歌手的专属个性化推荐电台（Jacoo、Porter Robinson、AURORA、Pogo、周杰伦、Madeon 等）。
  - **推荐歌单 (`playlists`)**：呈现在“音乐库”展架中，精选官方 This Is 热门全纪录歌单，并全面绑定真实官方 Pickasso 拼贴大字封面。
- **左侧资料库彻底解绑与资产隔离 (`main.lua`)**：
  - 严格解绑主页推荐与左侧导航资料库，左侧仅展示属于用户个人所有的自建歌单与收藏歌单，消除任何第三方推荐对个人歌单区域的污染。
- **《每周新发现》智能保底算法与防空歌单机制 (`spotify.lua`)**：
  - 为防止 Spotify API 区域限制导致《每周新发现》歌曲列表为空，内置智能聚合引擎：基于用户关注的核心核心歌手，自动聚合 30 首精选好歌填补，杜绝空列表。

---

## 🚀 v0.2.0 (2026-11-28) - P0 核心能力落地：云端歌单、艺人主页全生态、公共榜单合并与双层秒开缓存

### ✨ 核心功能与生态链路打通 (P0 Capabilities)
- **用户云端个人歌单同步 (`userPlaylists` / `playlists`)**：
  - 接入 Spotify 内部 Pathfinder `libraryV3` 协议，深度支持用户账号下自建与收藏的完整歌单列表，完美保留四宫格自建封面、自建歌单可编辑属性（`canEditItems`）及曲目总数。
  - 在 Lazer 原生 `playlists` 契约中合并官方精选公共榜单（Top 50 - Global / USA / Japan）与自建歌单，自建与订阅分区双轨并存。
- **艺人主页全生态体系 (`artist` / `artistSongs` / `artistAlbums`)**：
  - **艺人基本资料 (`artist`)**：对接 Pathfinder `queryArtistOverview`，提取高清艺人肖像壁纸、官方简介文案以及全球月听众数统计（如 `47.0K`、`466.2K`）。
  - **艺人热门单曲 (`artistSongs`)**：呈现官方代表作 Top 10，自动适配 `albumOfTrack.coverArt.sources` 提取 640x640 高清唱片封面与精准音轨时长。
  - **艺人全量专辑作品集 (`artistAlbums` / `browseAlbums`)**：按唱片类型（Album / Single / EP）无缝聚合，0 次额外网络请求极速秒开。
- **规范插件 ID 固化 (`community.spotube.music`)**：
  - 严格保持标准规范 ID `community.spotube.music`，无缝继承老用户本地凭据与更新链。

### ⚡ 播放性能与防风控重构
- **双层音频流缓存与 VideoID 永久记忆机制 (`spotube/core/cache.lua`)**：
  - **L1 内存 LRU 队列 (64 槽)**：单会话切歌、上一首、下一首 `<1ms` 0 延迟秒开。
  - **L2 本地持久化缓存 (TTL 7200s / 2h)**：跨会话直链缓存，严格控制在 YouTube 6 小时过期限制内，杜绝 403 播放中途中断。
  - **L3 永久 VideoID 记忆**：持久化沉淀已匹配最佳视频映射（`matched_vid:<id>`），直链过期后重放永久跳过 YouTube 搜索与复杂加权打分，大幅节省 CPU 并有效规避 HTTP 429 速率限制。
  - **安全降级容错**：播放失败或遇到直链失效时提供主动 `invalidate` 淘汰接口，自动触发降级重新检索。

---

## 🚀 v0.1.5 (2026-11-27) - 插件 ID 标准化对齐与生态矩阵统一

### 🏷️ 规范演进与包名重构
- **插件唯一标识升级为 `lazer.spotube`**：
  - 对标 `lazer.kugou`、`lazer.youtube` 与 `lazer.ws.bridge`，将插件 ID 从 `community.spotube.music` 正式升级为 `lazer.spotube`。
  - 构建产物标准化命名为 `lazer.spotube.zip`，全面纳入 `lazer.*` 核心官方/认证级扩展矩阵。

---

## 🚀 v0.1.4 (2026-11-27) - 会话注销机制修复与文档图片重构

### 🐛 缺陷修复与认证增强
- **彻底根治退出登录失效与假用户残留**：
  - 剔除 `spotube/services/auth.lua` 中在缺少凭据或网络异常时兜底回退的静态虚拟用户（`fallback_user = "VincentZyu"`），未登录或 `sp_dc` 凭据缺失时严格返回 `nil`，消除登出后左下角仍显示已登录的假状态。
  - 完善 `auth.logout()` 注销实现：同步清空 `sp_dc`、`sp_access_token`、`sp_token_exp` 和 `sp_user` 本地持久化凭据，主动调用 `store.clear_cache()` 彻底清理各层内存缓存，重置待处理会话通道，并主动切断本地自动登录监听服务（`127.0.0.1:28795`），确保退出登录彻底干净。

### 🎨 文档体验与排版重构
- **实测预览图层级重组与直列排版**：
  - 将所有实测高清截图集中归档至 `docs/images/preview/` 目录，移除双列压缩表格排版，改为自上而下的纵向平铺展示，呈现沉浸式视觉预览。
- **新增 Chrome 开发者工具 Cookie 提取全流程图文指引**：
  - 新增 `docs/images/tutorial/chrome_sp_dc.png` 实操截图，详尽阐述如何在现代浏览器（Chrome/Edge）的 Application -> Cookies 面板中秒级提取 `sp_dc` 并粘贴登录。
- **Mermaid 架构流程图渲染修复**：
  - 修正 README 中 Mermaid 流程图的边属性语法，为连线标注增加严格双引号包裹，消除不同 Markdown 解析器因空格和中文导致的 `got 'PS'` 语法报错。

---

## 🚀 v0.1.2 (2026-11-27) - Spotify 云端我喜欢的音乐 (Pathfinder GraphQL) 接入

### ✨ 重大功能特性
- **「我喜欢」云端红心曲库实时双向同步（Favorites / Liked Songs）**：
  - 深度逆向对接 Spotify 内部 Pathfinder GraphQL 协议（`fetchLibraryTracks` 端点与 clientToken 机制），实现与个人 Spotify 账号云端红心曲库的无感双向同步。
  - 自动提纯并精确解析音轨时长（`trackDuration.totalMilliseconds`）、多位艺人列表及高清封面图，并动态挂载内部 `_uri` 标识。
- **红心收藏与取消收藏契约打通（`setFavorite`）**：
  - 完整实现 Lazer 底栏与播放详情页的收藏契约，点击红心秒级向 Spotify 云端下发收藏/取消指令，曲库即时联动。

---

## 🚀 v0.1.1 (2026-11-27) - 专辑详情、歌手头像与首页推荐货架重构

### ✨ 体验优化与特性补充
- **专辑详情与整张试听（Album Details & Tracks）**：
  - 完整接入 `albumDetails` 与 `albumSongs` 契约，支持提取唱片发行年份、唱片制作公司版权信息与全盘音轨清单。
- **歌手圆形头像提取修复**：
  - 优化歌手卡片与头像提取逻辑，过滤默认占位符，支持高清歌手肖像渲染。
- **主页推荐展架结构优化**：
  - 规范化主页编辑精选与热门榜单分类货架，自适应渲染多语言榜单卡片。

---

## 🎉 v0.1.0 (2026-11-26) - 初始版本：双轨互补架构与无缝播放

### ✨ 核心功能
- **双源混合架构（Spotube = Spotify + YouTube）**：
  - 对标开源项目 Spotube，将 Spotify 官方权威元数据与 YouTube 纯净音频流无缝融合，免登录畅享全球公共曲库、算法歌单与官方榜单。
- **原生置信度智能转接（Confidence Matcher）**：
  - 严谨的标题词归一化、歌手交叉验证与 $\le 10s$ 录音室原版时长容差比对，优先挂接 YouTube 官方 "- Topic" 纯音频音轨，消除 MV 杂音。
- **LRCLIB 毫秒级逐行滚动歌词**：
  - 对接公开免鉴权同步歌词源，呈现毫秒级精准高亮与流光背景。
- **双重登录体验与自动化配套工具**：
  - 原生网页授权唤起与 Cookie 快捷导入；配套提供纯原生 Node.js 自动化助手（`tools/get_cookie.js`），支持 CDP 抓取并通过本地 Socket 自动秒登。
- **轻量独立**：纯 Lua 实现，免外部重型动态依赖，打包体积仅数十 KB。
