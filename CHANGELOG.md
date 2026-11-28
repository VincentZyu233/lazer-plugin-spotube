# 📦 Spotube 音乐插件更新日志 (CHANGELOG)

本文件记录了 `community.spotube.music`（Spotube 音乐网关插件）的所有关键版本演进、核心特性增加、架构演进与底层缺陷修复。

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
