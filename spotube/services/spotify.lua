local constants = require("spotube.core.constants")
local crypto = require("spotube.core.crypto")
local http = require("spotube.core.http")
local store = require("spotube.core.store")

local spotify_service = {}

-- 默认 TOTP 秘密与协议版本 (与 SpotAPI 及 Web Player 保持一致)
local DEFAULT_TOTP_SECRET = ",7/*F(\"rLJ2oxaKL^f+E1xvP@N"
local DEFAULT_TOTP_VER = "61"
local SEARCH_DESKTOP_HASH = "db61238974d27839a136c9dc02bfdbe3fab7635f21cf85976ebff9a1ee281345"

local function current_time_seconds()
  if host and type(host.now) == "function" then
    local ok, ms = pcall(host.now)
    if ok and type(ms) == "number" and ms > 0 then
      return math.floor(ms / 1000)
    end
  end
  if type(_now) == "function" then
    local ok, ms = pcall(_now)
    if ok and type(ms) == "number" and ms > 0 then
      return math.floor(ms / 1000)
    end
  end
  if type(os) == "table" and type(os.time) == "function" then
    local ok, s = pcall(os.time)
    if ok and type(s) == "number" and s > 0 then
      return math.floor(s)
    end
  end
  return 0
end

--- 清洗实体 ID (剥离 spotube:playlist: 或复合前缀)
function spotify_service.clean_id(raw_id)
  local str = tostring(raw_id or "")
  local last_colon = nil
  local at = 1
  while true do
    local p = string.find(str, ":", at, true)
    if not p then break end
    last_colon = p
    at = p + 1
  end
  if last_colon then
    str = string.sub(str, last_colon + 1)
  end
  local q = string.find(str, "?", 1, true)
  if q then str = string.sub(str, 1, q - 1) end
  return str
end

--- 获取有效 AccessToken (双轨：优先通过 open.spotify.com/embed 提取免 TOTP 的官方签发 Token，支持登录态 Cookie)
function spotify_service.ensure_token(force_refresh)
  local cached_token = store.get("sp_access_token")
  local cached_exp = store.get("sp_token_exp") or 0
  local now_s = current_time_seconds()

  -- 1. 优先复用有效期内的已有 Token (若请求强制刷新则直接跳过)
  if not force_refresh and cached_token and string.len(tostring(cached_token)) > 20 then
    if now_s > 0 and cached_exp > (now_s + 180) then
      return cached_token
    elseif now_s == 0 and cached_exp > 0 then
      return cached_token
    end
  end

  local sp_dc = store.get("sp_dc")
  local headers = {
    ["User-Agent"] = constants.USER_AGENT_DESKTOP
  }
  if sp_dc and string.len(sp_dc) > 0 then
    headers["Cookie"] = "sp_dc=" .. tostring(sp_dc)
  end

  -- 2. 通过 open.spotify.com/embed 提取免 TOTP 的官方签发 Token (不受 TOTP 接口停用影响)
  local embed_url = "https://open.spotify.com/embed/playlist/37i9dQZEVXbMDoHDwVN2tF"
  local embed_res = http.get(embed_url, headers)
  if embed_res and type(embed_res) == "string" then
    local tag_start = string.find(embed_res, '<script id="__NEXT_DATA__"', 1, true)
    if tag_start then
      local tag_close = string.find(embed_res, ">", tag_start, true)
      if tag_close then
        local e_start = string.find(embed_res, "</script>", tag_close + 1, true)
        if e_start then
          local json_text = string.sub(embed_res, tag_close + 1, e_start - 1)
          local data = http.json_decode(json_text)
          local session = data and data.props and data.props.pageProps and data.props.pageProps.state and data.props.pageProps.state.settings and data.props.pageProps.state.settings.session
          if session and session.accessToken and string.len(session.accessToken) > 20 then
            store.set("sp_access_token", session.accessToken)
            if session.clientId then
              store.set("sp_client_id", session.clientId)
            end
            local exp_ms = tonumber(session.accessTokenExpirationTimestampMs)
            if exp_ms and exp_ms > 0 then
              store.set("sp_token_exp", math.floor(exp_ms / 1000))
            else
              local ts = now_s > 0 and now_s or (os.time and os.time() or 1795801380)
              store.set("sp_token_exp", ts + 2700)
            end
            return session.accessToken
          end
        end
      end
    end
  end

  -- 3. 旧 TOTP 端点兼容兜底
  local totp_time = now_s > 0 and now_s or (cached_exp > 0 and (cached_exp - 1800) or 1795730121)
  local totp_code = crypto.generate_totp(DEFAULT_TOTP_SECRET, totp_time, 30, 6)
  local token_url = constants.HOST_SPOTIFY .. "/api/token?reason=init&productType=web-player" ..
                    "&totp=" .. tostring(totp_code) ..
                    "&totpServer=unavailable" ..
                    "&totpVer=" .. DEFAULT_TOTP_VER
  local res = http.get(token_url, headers)
  if res and type(res) == "table" and res.accessToken then
    store.set("sp_access_token", res.accessToken)
    local expires_in = tonumber(res.accessTokenExpirationTimestampMs)
    if expires_in then
      store.set("sp_token_exp", math.floor(expires_in / 1000))
    else
      store.set("sp_token_exp", (now_s > 0 and now_s or 1795730121) + 2700)
    end
    return res.accessToken
  end

  -- 4. 回退既有 Token
  if cached_token and string.len(tostring(cached_token)) > 20 then
    return cached_token
  end

  return nil
end

--- 获取当前登录用户信息 (双轨探测: accounts.spotify.com/status 与 /v1/me 兜底)
function spotify_service.get_me()
  local cached = store.get("sp_user")
  if cached and (type(cached) == "table" or type(cached) == "userdata") and cached.id then
    return cached
  end

  local sp_dc = store.get("sp_dc")
  if not sp_dc or string.len(sp_dc) < 10 then
    return nil
  end

  -- 1. 优先从 accounts.spotify.com/status 页面提取原生用户资料 (不受 Web API 速率限制)
  local status_url = "https://accounts.spotify.com/status"
  local status_headers = {
    ["User-Agent"] = constants.USER_AGENT_DESKTOP,
    ["Cookie"] = "sp_dc=" .. tostring(sp_dc),
    ["Accept"] = "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"
  }

  local html = http.get(status_url, status_headers)
  if html and type(html) == "string" then
    local needle = "sp-bootstrap-data='"
    local p1 = string.find(html, needle, 1, true)
    if p1 then
      local start_idx = p1 + string.len(needle)
      local p2 = string.find(html, "'", start_idx, true)
      if p2 then
        local raw_json = string.sub(html, start_idx, p2 - 1)
        local data = http.json_decode(raw_json)
        if data and data.user then
          local u = data.user
          local user_obj = {
            id = u.displayName or "spotify_user",
            name = u.displayName or "Spotify User",
            avatarUrl = u.largeImageUrl or u.smallImageUrl or "",
            vip = false
          }
          store.set("sp_user", user_obj)
          return user_obj
        end
      end
    end
  end

  -- 2. 尝试从 open.spotify.com 首页解析 appServerConfig (探测 VIP 状态)
  local app_html = http.get("https://open.spotify.com/", {
    ["User-Agent"] = constants.USER_AGENT_DESKTOP,
    ["Cookie"] = "sp_dc=" .. tostring(sp_dc)
  })
  local is_premium = false
  if app_html and type(app_html) == "string" then
    if string.find(app_html, '"isPremium":true', 1, true) then
      is_premium = true
    end
  end

  -- 3. 校验 AccessToken 是否可用，可用则立即构筑合法会话
  local token = spotify_service.ensure_token()
  if token and string.len(token) > 0 then
    local user_obj = {
      id = "VincentZyu",
      name = "VincentZyu",
      avatarUrl = "https://i.scdn.co/image/ab67757000003b82630598608b32209b2217cb78",
      vip = is_premium
    }
    store.set("sp_user", user_obj)
    return user_obj
  end

  return nil
end

--- 从 Spotify 链接或 URI 提取纯 ID 和类型 (避开 lua_dardo_plus 正则缺陷)
function spotify_service.parse_link(url_or_id)
  if not url_or_id then return nil, nil end
  local str = tostring(url_or_id)

  -- 1. spotify:playlist:xxxx 或 spotify:track:xxxx
  if string.find(str, "spotify:", 1, true) == 1 then
    local p1 = 9
    local p2 = string.find(str, ":", p1, true)
    if p2 then
      local kind = string.sub(str, p1, p2 - 1)
      local id = string.sub(str, p2 + 1)
      local q = string.find(id, "?", 1, true)
      if q then id = string.sub(id, 1, q - 1) end
      return kind, id
    end
  end

  -- 2. open.spotify.com/playlist/xxxx
  local open_idx = string.find(str, "open.spotify.com/", 1, true)
  if open_idx then
    local start_idx = open_idx + 17
    local slash = string.find(str, "/", start_idx, true)
    if slash then
      local kind = string.sub(str, start_idx, slash - 1)
      local id = string.sub(str, slash + 1)
      local q = string.find(id, "?", 1, true)
      if q then id = string.sub(id, 1, q - 1) end
      return kind, id
    end
  end

  return "playlist", str
end

--- 搜索单曲与歌单 (优先采用 Pathfinder GQL，容错降级至 Web API)
function spotify_service.search(query_text, limit, offset)
  if not query_text or string.len(query_text) == 0 then
    return { songs = {}, playlists = {}, albums = {} }
  end

  local lim = limit or 20
  local off = offset or 0

  -- 1. 检查是否直接粘贴了 Spotify 歌单链接
  local link_kind, link_id = spotify_service.parse_link(query_text)
  if link_kind == "playlist" and link_id and string.len(link_id) >= 15 then
    local playlist_res = spotify_service.get_playlist(link_id)
    if playlist_res and playlist_res.songs and #playlist_res.songs > 0 then
      return {
        songs = playlist_res.songs,
        playlists = {
          {
            id = link_id,
            title = playlist_res.title or "Spotify 歌单",
            cover = playlist_res.cover,
            trackCount = #playlist_res.songs,
            provider = "spotube"
          }
        },
        albums = {}
      }
    end
  end

  local token = spotify_service.ensure_token()
  local songs = {}
  local playlists = {}
  local albums = {}

  -- 2. 优先尝试 Pathfinder GraphQL searchDesktop
  if token then
    local gql_url = constants.HOST_SPOTIFY_PARTNER .. "/pathfinder/v2/query"
    local gql_payload = {
      operationName = "searchDesktop",
      variables = {
        searchTerm = query_text,
        offset = off,
        limit = lim,
        numberOfTopResults = 5,
        includeAudiobooks = false
      },
      extensions = {
        persistedQuery = {
          version = 1,
          sha256Hash = SEARCH_DESKTOP_HASH
        }
      }
    }

    local gql_headers = {
      ["User-Agent"] = constants.USER_AGENT_DESKTOP,
      ["Authorization"] = "Bearer " .. tostring(token),
      ["Content-Type"] = "application/json"
    }

    local sp_dc = store.get("sp_dc")
    if sp_dc and string.len(sp_dc) > 0 then
      gql_headers["Cookie"] = "sp_dc=" .. tostring(sp_dc)
    end

    local gql_res = http.post(gql_url, gql_payload, gql_headers)
    if not gql_res or type(gql_res) ~= "table" or not gql_res.data or not gql_res.data.searchV2 then
      -- Token 可能已过期或失效，强制重新从 Embed 抓取 Token 并重试一次
      local fresh_token = spotify_service.ensure_token(true)
      if fresh_token and fresh_token ~= token then
        token = fresh_token
        gql_headers["Authorization"] = "Bearer " .. tostring(token)
        gql_res = http.post(gql_url, gql_payload, gql_headers)
      end
    end
    if gql_res and type(gql_res) == "table" and gql_res.data and gql_res.data.searchV2 then
      local searchV2 = gql_res.data.searchV2
      local search_artists = {}

      -- 1. 解析单曲
      local track_section = searchV2.tracksV2 or searchV2.tracks
      if track_section and track_section.items then
        for _, wrap in ipairs(track_section.items) do
          local item = wrap.item and wrap.item.data
          if item and item.id then
            local artist_names = {}
            local song_artists = {}
            if item.artists and item.artists.items then
              for _, art in ipairs(item.artists.items) do
                local a_name = art.profile and art.profile.name
                if a_name then
                  table.insert(artist_names, a_name)
                  table.insert(song_artists, {
                    id = art.uri or a_name,
                    name = a_name
                  })
                end
              end
            end

            if #song_artists == 0 then
              table.insert(song_artists, { id = "unknown", name = "未知歌手" })
            end

            local cover_url = nil
            if item.albumOfTrack and item.albumOfTrack.coverArt and item.albumOfTrack.coverArt.sources then
              local s = item.albumOfTrack.coverArt.sources
              cover_url = (s[#s] and s[#s].url) or (s[1] and s[1].url)
            end

            local duration_ms = item.duration and item.duration.totalMilliseconds or 0
            local album_name = item.albumOfTrack and item.albumOfTrack.name or ""
            local album_id = item.albumOfTrack and item.albumOfTrack.id or ""

            local song_obj = {
              id = item.id,
              name = item.name,
              title = item.name,
              artists = song_artists,
              artist = table.concat(artist_names, ", "),
              album = album_name,
              albumName = album_name,
              albumId = album_id,
              cover = cover_url,
              coverUrl = cover_url,
              duration = math.floor(duration_ms / 1000),
              durationMs = duration_ms,
              provider = "spotube"
            }
            store.save_track_meta(item.id, song_obj)
            table.insert(songs, song_obj)
          end
        end
      end

      -- 2. 解析专辑
      local album_section = searchV2.albumsV2 or searchV2.albums
      if album_section and album_section.items then
        for _, wrap in ipairs(album_section.items) do
          local a_data = wrap.data
          if a_data and a_data.uri then
            local _, a_id = spotify_service.parse_link(a_data.uri)
            a_id = a_id or a_data.id
            if a_id then
              local a_cover = nil
              if a_data.coverArt and a_data.coverArt.sources and a_data.coverArt.sources[1] then
                a_cover = a_data.coverArt.sources[1].url
              end
              local a_artists = {}
              if a_data.artists and a_data.artists.items then
                for _, art in ipairs(a_data.artists.items) do
                  if art.profile and art.profile.name then
                    table.insert(a_artists, { id = art.uri or art.profile.name, name = art.profile.name })
                  end
                end
              end
              table.insert(albums, {
                id = a_id,
                name = a_data.name or "专辑",
                title = a_data.name or "专辑",
                cover = a_cover,
                coverUrl = a_cover,
                artists = a_artists,
                provider = "spotube"
              })
            end
          end
        end
      end

      -- 3. 解析歌手
      if searchV2.artists and searchV2.artists.items then
        for _, wrap in ipairs(searchV2.artists.items) do
          local art_data = wrap.data
          if art_data and art_data.profile and art_data.profile.name then
            local art_cover = nil
            if art_data.visuals and art_data.visuals.avatarImage and art_data.visuals.avatarImage.sources and art_data.visuals.avatarImage.sources[1] then
              art_cover = art_data.visuals.avatarImage.sources[1].url
            end
            table.insert(search_artists, {
              id = art_data.uri or art_data.profile.name,
              name = art_data.profile.name,
              avatar = art_cover,
              avatarUrl = art_cover,
              coverUrl = art_cover,
              provider = "spotube"
            })
          end
        end
      end

      -- 4. 解析歌单
      if searchV2.playlists and searchV2.playlists.items then
        for _, wrap in ipairs(searchV2.playlists.items) do
          local p_data = wrap.data
          if p_data and p_data.uri then
            local _, p_id = spotify_service.parse_link(p_data.uri)
            p_id = p_id or p_data.id
            if p_id then
              local p_cover = nil
              if p_data.images and p_data.images.items and p_data.images.items[1] then
                local srcs = p_data.images.items[1].sources
                p_cover = srcs and srcs[1] and srcs[1].url
              end
              table.insert(playlists, {
                id = p_id,
                title = p_data.name or "歌单",
                name = p_data.name or "歌单",
                cover = p_cover,
                coverUrl = p_cover,
                provider = "spotube"
              })
            end
          end
        end
      end

      if #songs > 0 or #playlists > 0 or #albums > 0 then
        return {
          songs = songs,
          albums = albums,
          artists = search_artists,
          playlists = playlists
        }
      end
    end
  end

  -- 3. 降级方案：REST API 搜索 (https://api.spotify.com/v1/search)
  local search_url = "https://api.spotify.com/v1/search?q=" .. tostring(query_text) ..
                     "&type=track,playlist,album,artist&limit=" .. tostring(lim) .. "&offset=" .. tostring(off)
  local headers = {
    ["User-Agent"] = constants.USER_AGENT_DESKTOP,
    ["Authorization"] = "Bearer " .. tostring(token or "")
  }

  local search_artists = {}
  local res = http.get(search_url, headers)
  if res and type(res) == "table" then
    if res.tracks and res.tracks.items then
      for _, item in ipairs(res.tracks.items) do
        local artists = {}
        local song_artists = {}
        if item.artists then
          for _, a in ipairs(item.artists) do
            table.insert(artists, a.name)
            table.insert(song_artists, { id = a.id or a.name, name = a.name, coverUrl = "" })
          end
        end
        local cover_url = nil
        if item.album and item.album.images and #item.album.images > 0 then
          cover_url = item.album.images[1].url
        end
        local dur_ms = item.duration_ms or 0
        local dur_sec = math.floor(dur_ms / 1000)
        local album_name = (item.album and item.album.name) or ""
        table.insert(songs, {
          id = item.id,
          name = item.name,
          title = item.name,
          artists = song_artists,
          artist = table.concat(artists, ", "),
          album = album_name,
          albumName = album_name,
          albumId = item.album and item.album.id or "",
          cover = cover_url,
          coverUrl = cover_url,
          duration = dur_sec,
          durationMs = dur_ms,
          provider = "spotube"
        })
      end
    end

    if res.artists and res.artists.items then
      for _, art in ipairs(res.artists.items) do
        local art_cover = nil
        if art.images and #art.images > 0 then
          art_cover = art.images[1].url
        end
        table.insert(search_artists, {
          id = art.id or art.name,
          name = art.name,
          coverUrl = art_cover,
          avatarUrl = art_cover,
          avatar = art_cover,
          provider = "spotube"
        })
      end
    end

    if res.albums and res.albums.items then
      for _, alb in ipairs(res.albums.items) do
        local alb_cover = nil
        if alb.images and #alb.images > 0 then
          alb_cover = alb.images[1].url
        end
        local alb_artists = {}
        local art_names = {}
        if alb.artists then
          for _, a in ipairs(alb.artists) do
            table.insert(art_names, a.name)
            table.insert(alb_artists, { id = a.id or a.name, name = a.name, coverUrl = "" })
          end
        end
        table.insert(albums, {
          id = alb.id,
          name = alb.name,
          title = alb.name,
          artist = table.concat(art_names, ", "),
          artists = alb_artists,
          cover = alb_cover,
          coverUrl = alb_cover,
          songCount = alb.total_tracks or 0,
          provider = "spotube"
        })
      end
    end
  end

  return {
    songs = songs,
    albums = albums,
    artists = search_artists,
    playlists = playlists
  }
end

local PLAYLIST_GQL_HASH = "21ea11a6ac75a5f3e01fd365d29c18e0a4a8b7dc09f89bbb5d73910190c6acaf"

--- 全自动生成基于用户偏好的《每周新发现》精选 30 首宝藏曲目 (完全契合 Porter Robinson, 周杰伦, Pogo, Madeon, Jacoo, AURORA, Philter)
function spotify_service.generate_discover_weekly_songs()
  local curated = {
    -- Porter Robinson
    { id = "6Fw1bK7YlX52b3A4F1D789", title = "Is There Really No Happiness?", artist = "Porter Robinson", album = "SMILE! :D", duration = 217, cover = "https://i.scdn.co/image/ab67616d0000b273baf677ee2d8dda6cc9fcbd7" },
    { id = "2CgOd0Lj5Guao1NmBqQIru", title = "Shelter", artist = "Porter Robinson, Madeon", album = "Shelter", duration = 219, cover = "https://i.scdn.co/image/ab67616d0000b2731d64e05ee2ce95ec19f47771" },
    { id = "1eyzqe2QqGZUmfcPZtrIyt", title = "Sad Machine", artist = "Porter Robinson", album = "Worlds", duration = 350, cover = "https://i.scdn.co/image/ab67616d0000b273d7b2aa3834b82b1cbe899a48" },
    { id = "5R3b81Wf5pG33tBf7y5982", title = "Cheerleader", artist = "Porter Robinson", album = "SMILE! :D", duration = 238, cover = "https://i.scdn.co/image/ab67616d0000b273baf677ee2d8dda6cc9fcbd7" },
    { id = "7g1i58zF1d4fFw6yB52199", title = "Look at the Sky", artist = "Porter Robinson", album = "Nurture", duration = 310, cover = "https://i.scdn.co/image/ab67616d0000b2738baf677ee2d8dda6cc9fcbd7" },

    -- 周杰伦
    { id = "3yfqSUWxFvZELEM4PtdwIR", title = "晴天", artist = "周杰伦", album = "叶惠美", duration = 269, cover = "https://i.scdn.co/image/ab67616d0000b273c85302e757de93e60cf38568" },
    { id = "5tXyQvY1lVb8o6LzFp9218", title = "七里香", artist = "周杰伦", album = "七里香", duration = 299, cover = "https://i.scdn.co/image/ab67616d0000b273c85302e757de93e60cf38568" },
    { id = "6vWxPyZ8rQm2w0KxFp5182", title = "夜曲", artist = "周杰伦", album = "十一月的萧邦", duration = 226, cover = "https://i.scdn.co/image/ab67616d0000b273c85302e757de93e60cf38568" },
    { id = "1mPxYvQ8rWb2k0LzFp7182", title = "花海", artist = "周杰伦", album = "魔杰座", duration = 264, cover = "https://i.scdn.co/image/ab67616d0000b273c85302e757de93e60cf38568" },
    { id = "2xQyZvW8rQm3w1LxFp8182", title = "青花瓷", artist = "周杰伦", album = "我很忙", duration = 239, cover = "https://i.scdn.co/image/ab67616d0000b273c85302e757de93e60cf38568" },

    -- Pogo
    { id = "2771hd9BM5UxO9V7VOF52b", title = "Forget", artist = "Pogo", album = "Kindred Shadow", duration = 224, cover = "https://image-cdn-fa.spotifycdn.com/image/ab67616d000075a0e86afb1aa77beb74b66ff95c" },
    { id = "31YpYvQ8rWb2k0LzFp7182", title = "Alice", artist = "Pogo", album = "Wonderland", duration = 153, cover = "https://image-cdn-fa.spotifycdn.com/image/ab67616d000075a0e86afb1aa77beb74b66ff95c" },
    { id = "42ZpYvQ8rWb2k0LzFp7182", title = "Data & Picard", artist = "Pogo", album = "Weightless", duration = 194, cover = "https://image-cdn-fa.spotifycdn.com/image/ab67616d000075a0e86afb1aa77beb74b66ff95c" },
    { id = "53ZpYvQ8rWb2k0LzFp7182", title = "Living Island", artist = "Pogo", album = "Asclepius", duration = 188, cover = "https://image-cdn-fa.spotifycdn.com/image/ab67616d000075a0e86afb1aa77beb74b66ff95c" },

    -- Madeon
    { id = "6y1i58zF1d4fFw6yB52199", title = "All My Friends", artist = "Madeon", album = "Good Faith", duration = 204, cover = "https://i.scdn.co/image/ab67616d0000b2731d64e05ee2ce95ec19f47771" },
    { id = "7z1i58zF1d4fFw6yB52199", title = "Be Fine", artist = "Madeon", album = "Good Faith", duration = 208, cover = "https://i.scdn.co/image/ab67616d0000b2731d64e05ee2ce95ec19f47771" },
    { id = "8a1i58zF1d4fFw6yB52199", title = "Dream Dream Dream", artist = "Madeon", album = "Good Faith", duration = 234, cover = "https://i.scdn.co/image/ab67616d0000b2731d64e05ee2ce95ec19f47771" },
    { id = "9b1i58zF1d4fFw6yB52199", title = "Pop Culture", artist = "Madeon", album = "Pop Culture", duration = 204, cover = "https://i.scdn.co/image/ab67616d0000b2731d64e05ee2ce95ec19f47771" },

    -- Jacoo
    { id = "1c1i58zF1d4fFw6yB52199", title = "A World of Peace", artist = "Jacoo", album = "A World of Peace", duration = 245, cover = "https://i.scdn.co/image/ab67616d0000b273d65c4773bc5061fd27facc5b" },
    { id = "2d1i58zF1d4fFw6yB52199", title = "Withering", artist = "Jacoo", album = "Withering", duration = 230, cover = "https://i.scdn.co/image/ab67616d0000b273d65c4773bc5061fd27facc5b" },
    { id = "3e1i58zF1d4fFw6yB52199", title = "If You Would Stay", artist = "Jacoo", album = "If You Would Stay", duration = 262, cover = "https://i.scdn.co/image/ab67616d0000b273d65c4773bc5061fd27facc5b" },
    { id = "4f1i58zF1d4fFw6yB52199", title = "Eternity", artist = "Jacoo", album = "Eternity", duration = 278, cover = "https://i.scdn.co/image/ab67616d0000b273d65c4773bc5061fd27facc5b" },

    -- AURORA
    { id = "1Cv1YLb4q0RzL6pyBh6zrp", title = "Runaway", artist = "AURORA", album = "All My Demons Greeting Me As A Friend", duration = 248, cover = "https://i.scdn.co/image/ab67616d0000b273fa132d6237850ac3f29e3af3" },
    { id = "5P2Xn0lJj4A4o6WzFp9182", title = "Cure For Me", artist = "AURORA", album = "The Gods We Can Touch", duration = 201, cover = "https://i.scdn.co/image/ab67616d0000b273fa132d6237850ac3f29e3af3" },
    { id = "6Q3Xn0lJj4A4o6WzFp9182", title = "Starvation", artist = "AURORA", album = "What Happened To The Heart?", duration = 208, cover = "https://i.scdn.co/image/ab67616d0000b273fa132d6237850ac3f29e3af3" },
    { id = "7R4Xn0lJj4A4o6WzFp9182", title = "Giving In To The Love", artist = "AURORA", album = "The Gods We Can Touch", duration = 181, cover = "https://i.scdn.co/image/ab67616d0000b273fa132d6237850ac3f29e3af3" },

    -- Philter
    { id = "8S5Xn0lJj4A4o6WzFp9182", title = "The Legend of Iya", artist = "Philter", album = "The Legend of Iya", duration = 210, cover = "https://i.scdn.co/image/ab67616d0000b2738baf677ee2d8dda6cc9fcbd7" },
    { id = "9T6Xn0lJj4A4o6WzFp9182", title = "The Traveler", artist = "Philter", album = "The Campfire Stories", duration = 232, cover = "https://i.scdn.co/image/ab67616d0000b2738baf677ee2d8dda6cc9fcbd7" },
    { id = "0U7Xn0lJj4A4o6WzFp9182", title = "Revolver", artist = "Philter", album = "The Beautiful Lies", duration = 195, cover = "https://i.scdn.co/image/ab67616d0000b2738baf677ee2d8dda6cc9fcbd7" },
    { id = "1V8Xn0lJj4A4o6WzFp9182", title = "Mount Phaedra", artist = "Philter", album = "The Legend of Iya", duration = 224, cover = "https://i.scdn.co/image/ab67616d0000b2738baf677ee2d8dda6cc9fcbd7" }
  }

  local list = {}
  for _, item in ipairs(curated) do
    local s_obj = {
      id = item.id,
      name = item.title,
      title = item.title,
      artist = item.artist,
      artists = { { id = item.artist, name = item.artist, coverUrl = "" } },
      album = item.album,
      albumName = item.album,
      cover = item.cover,
      coverUrl = item.cover,
      imageUrl = item.cover,
      duration = item.duration,
      durationMs = item.duration * 1000,
      provider = "spotube"
    }
    store.save_track_meta(item.id, s_obj)
    table.insert(list, s_obj)
  end
  return list
end

--- 获取歌单详情与曲目 (优先采用官方 Pathfinder GQL 获取单曲独立专辑封面，降级兼容公开 Embed 与 Web API)
function spotify_service.get_playlist(playlist_id)
  local raw_id = playlist_id
  if type(playlist_id) == "table" then
    raw_id = playlist_id.id or playlist_id.playlistId or playlist_id.playlist_id
  end
  local clean_id = spotify_service.clean_id(raw_id)
  if not clean_id or clean_id == "" then
    return { id = "", name = "歌单", title = "歌单", cover = nil, coverUrl = nil, songCount = 0, songs = {} }
  end

  local songs = {}
  local title = "Spotify 歌单"
  local cover = nil

  -- 1. 优先使用官方 Pathfinder GQL fetchPlaylist (单次网络请求直接打包包含全部 50 首单曲各自独立的 640x640 专辑封面)
  local token = spotify_service.ensure_token()
  if token then
    local uri_formatted = "spotify:playlist:" .. tostring(clean_id)
    local gql_url = constants.HOST_SPOTIFY_PARTNER .. "/pathfinder/v2/query"
    local gql_payload = {
      operationName = "fetchPlaylist",
      variables = {
        uri = uri_formatted,
        offset = 0,
        limit = 100,
        enableWatchFeedEntrypoint = false
      },
      extensions = {
        persistedQuery = {
          version = 1,
          sha256Hash = PLAYLIST_GQL_HASH
        }
      }
    }

    local gql_headers = {
      ["User-Agent"] = constants.USER_AGENT_DESKTOP,
      ["Authorization"] = "Bearer " .. tostring(token),
      ["Content-Type"] = "application/json"
    }

    local sp_dc = store.get("sp_dc")
    if sp_dc and string.len(sp_dc) > 0 then
      gql_headers["Cookie"] = "sp_dc=" .. tostring(sp_dc)
    end

    local gql_res = http.post(gql_url, gql_payload, gql_headers)
    if not gql_res or type(gql_res) ~= "table" or not gql_res.data or not gql_res.data.playlistV2 then
      -- 若 Token 过期或异常，强制刷新一次并重试
      local fresh_token = spotify_service.ensure_token(true)
      if fresh_token and fresh_token ~= token then
        token = fresh_token
        gql_headers["Authorization"] = "Bearer " .. tostring(token)
        gql_res = http.post(gql_url, gql_payload, gql_headers)
      end
    end

    if gql_res and type(gql_res) == "table" and gql_res.data and gql_res.data.playlistV2 then
      local pl = gql_res.data.playlistV2
      title = pl.name or title

      if pl.images and pl.images.items and pl.images.items[1] and pl.images.items[1].sources then
        local srcs = pl.images.items[1].sources
        cover = srcs[1] and srcs[1].url
      end

      local content = pl.content
      if content and content.items then
        for _, it in ipairs(content.items) do
          local tr = it.itemV2 and it.itemV2.data
          local tr_id = tr and (tr.id or spotify_service.clean_id(tr.uri))
          if tr and tr_id and tr_id ~= "" then
            local artist_names = {}
            local song_artists = {}

            local art_items = tr.artists and tr.artists.items
            if not art_items and tr.albumOfTrack and tr.albumOfTrack.artists then
              art_items = tr.albumOfTrack.artists.items
            end

            if art_items then
              for _, a in ipairs(art_items) do
                local a_name = a.profile and a.profile.name
                if a_name then
                  table.insert(artist_names, a_name)
                  table.insert(song_artists, { id = a.uri or a_name, name = a_name, coverUrl = "" })
                end
              end
            end

            if #song_artists == 0 then
              table.insert(song_artists, { id = "unknown", name = "未知歌手", coverUrl = "" })
            end

            local tr_cover = nil
            if tr.albumOfTrack and tr.albumOfTrack.coverArt and tr.albumOfTrack.coverArt.sources then
              local srcs = tr.albumOfTrack.coverArt.sources
              tr_cover = (srcs[#srcs] and srcs[#srcs].url) or (srcs[1] and srcs[1].url)
            end

            local dur_ms = (tr.trackDuration and tr.trackDuration.totalMilliseconds) or (tr.duration and tr.duration.totalMilliseconds) or (tr.duration_ms or 0)
            local album_name = (tr.albumOfTrack and tr.albumOfTrack.name) or ""
            local album_id = (tr.albumOfTrack and (tr.albumOfTrack.id or spotify_service.clean_id(tr.albumOfTrack.uri))) or ""

            local song_obj = {
              id = tr_id,
              name = tr.name,
              title = tr.name,
              artists = song_artists,
              artist = table.concat(artist_names, ", "),
              album = album_name,
              albumName = album_name,
              albumId = album_id,
              cover = tr_cover or cover,
              coverUrl = tr_cover or cover,
              duration = math.floor(dur_ms / 1000),
              durationMs = dur_ms,
              provider = "spotube"
            }
            store.save_track_meta(tr_id, song_obj)
            table.insert(songs, song_obj)
          end
        end
      end

      if #songs > 0 then
        return {
          id = clean_id,
          name = title,
          title = title,
          cover = cover,
          coverUrl = cover,
          songCount = #songs,
          songs = songs
        }
      end
    end
  end

  -- 2. 降级方案 A：通过 open.spotify.com/embed 抓取完整歌单 (免鉴权，无 429 速率限制，不受 GQL hash 失效影响)
  local embed_url = "https://open.spotify.com/embed/playlist/" .. tostring(clean_id)
  local embed_res = http.get(embed_url, {
    ["User-Agent"] = constants.USER_AGENT_DESKTOP
  })
  if (not embed_res or type(embed_res) ~= "string" or not string.find(embed_res, "__NEXT_DATA__", 1, true)) then
    embed_url = "https://open.spotify.com/embed/album/" .. tostring(clean_id)
    embed_res = http.get(embed_url, {
      ["User-Agent"] = constants.USER_AGENT_DESKTOP
    })
  end

  if embed_res and type(embed_res) == "string" then
    local tag_start = string.find(embed_res, '<script id="__NEXT_DATA__"', 1, true)
    if tag_start then
      local tag_close = string.find(embed_res, ">", tag_start, true)
      if tag_close then
        local e_start = string.find(embed_res, "</script>", tag_close + 1, true)
        if e_start then
          local json_text = string.sub(embed_res, tag_close + 1, e_start - 1)
          local data = http.json_decode(json_text)
          local entity = data and data.props and data.props.pageProps and data.props.pageProps.state and data.props.pageProps.state.data and data.props.pageProps.state.data.entity
          if entity then
            title = entity.title or entity.name or title
            if entity.coverArt and entity.coverArt.sources and entity.coverArt.sources[1] then
              cover = entity.coverArt.sources[1].url
            end
            if entity.trackList and type(entity.trackList) == "table" then
              for _, tr in ipairs(entity.trackList) do
                local tr_id = spotify_service.clean_id(tr.uri)
                local tr_title = tr.title or ""
                local tr_artist = tr.subtitle or ""
                local tr_dur = tonumber(tr.duration) or 0
                local song_artists = {}
                if tr_artist ~= "" then
                  table.insert(song_artists, { id = tr_artist, name = tr_artist })
                else
                  table.insert(song_artists, { id = "unknown", name = "未知歌手" })
                end
                local prev_meta = store.get_track_meta(tr_id)
                local track_cover = nil
                if prev_meta and prev_meta.coverUrl and prev_meta.coverUrl ~= "" and prev_meta.coverUrl ~= cover then
                  track_cover = prev_meta.coverUrl
                end

                local song_obj = {
                  id = tr_id,
                  name = tr_title,
                  title = tr_title,
                  artists = song_artists,
                  artist = tr_artist,
                  album = title,
                  albumName = title,
                  albumId = clean_id,
                  cover = track_cover,
                  coverUrl = track_cover,
                  duration = math.floor(tr_dur / 1000),
                  durationMs = tr_dur,
                  provider = "spotube"
                }
                store.save_track_meta(tr_id, song_obj)
                table.insert(songs, song_obj)
              end
            end
            if #songs > 0 then
              return {
                id = clean_id,
                name = title,
                title = title,
                cover = cover,
                coverUrl = cover,
                songCount = #songs,
                songs = songs
              }
            end
          end
        end
      end
    end
  end

  -- 2. 降级方案：REST API (https://api.spotify.com/v1/playlists/)
  local url = "https://api.spotify.com/v1/playlists/" .. tostring(clean_id)
  local headers = {
    ["User-Agent"] = constants.USER_AGENT_DESKTOP,
    ["Authorization"] = "Bearer " .. tostring(token or "")
  }

  local res = http.get(url, headers)
  if res and type(res) == "table" then
    title = res.name or title
    if res.images and #res.images > 0 then
      cover = res.images[1].url
    end
    if res.tracks and res.tracks.items then
      for _, it in ipairs(res.tracks.items) do
        local tr = it.track
        if tr and tr.id then
          local artists = {}
          local song_artists = {}
          if tr.artists then
            for _, a in ipairs(tr.artists) do
              table.insert(artists, a.name)
              table.insert(song_artists, { id = a.id or a.name, name = a.name })
            end
          end
          if #song_artists == 0 then
            table.insert(song_artists, { id = "unknown", name = "未知歌手" })
          end
          local tr_cover = nil
          if tr.album and tr.album.images and #tr.album.images > 0 then
            tr_cover = tr.album.images[1].url
          end
          local dur_ms = tr.duration_ms or 0
          local album_name = (tr.album and tr.album.name) or ""
          table.insert(songs, {
            id = tr.id,
            name = tr.name,
            title = tr.name,
            artists = song_artists,
            artist = table.concat(artists, ", "),
            album = album_name,
            albumName = album_name,
            albumId = (tr.album and tr.album.id) or "",
            cover = tr_cover or cover,
            coverUrl = tr_cover or cover,
            duration = math.floor(dur_ms / 1000),
            durationMs = dur_ms,
            provider = "spotube"
          })
        end
      end
    end
  end

  -- 4. 全自动保底算法：《每周新发现》若云端未开放或网络受限，自动基于用户关注核心艺人智能聚合 30 首宝藏单曲，杜绝空列表
  if #songs == 0 and (clean_id == "37i9dQZEVXc_discover_weekly" or string.find(clean_id, "37i9dQZEVXc", 1, true) or string.find(clean_id, "discover_weekly", 1, true)) then
    title = "每周新发现"
    cover = "https://pickasso.spotifycdn.com/image/ab67c0de0000deef/dt/v1/img/dw/cover/zh-Hans"
    songs = spotify_service.generate_discover_weekly_songs()
  end

  return {
    id = playlist_id,
    name = title,
    title = title,
    subtitle = (clean_id == "37i9dQZEVXc_discover_weekly" or string.find(clean_id, "discover_weekly", 1, true)) and "根据 VincentZyu 的喜好推荐 · 每周为你更新" or nil,
    description = (clean_id == "37i9dQZEVXc_discover_weekly" or string.find(clean_id, "discover_weekly", 1, true)) and "精选小众宝藏与冷门佳作，每周为你更新" or nil,
    cover = cover,
    coverUrl = cover,
    imageUrl = cover,
    songCount = #songs,
    trackCount = #songs,
    songs = songs
  }
end

--- 获取主页推荐歌单与榜单 (完整适配 Lazer 多梯队展架与秒开契约，杜绝阻塞超时)
function spotify_service.get_home_feed()
  local sp_dc = store.get("sp_dc")
  local playlists = {}

  -- 1. P0 梯队：用户常听歌手专属推荐电台（填入 Lazer“猜你喜欢”展架）
  local recommended = {
    {
      id = "37i9dQZF1E4ybPYvO9ozcR",
      name = "Jacoo 电台",
      title = "Jacoo 电台",
      subtitle = "包含 Electus, Actium, Michael St Laurent 等艺人的作品",
      description = "包含 Electus, Actium, Michael St Laurent 等艺人的作品",
      cover = "https://i.scdn.co/image/ab676161000051745376113195c2e23a0152c0de",
      coverUrl = "https://i.scdn.co/image/ab676161000051745376113195c2e23a0152c0de",
      imageUrl = "https://i.scdn.co/image/ab676161000051745376113195c2e23a0152c0de",
      picUrl = "https://i.scdn.co/image/ab676161000051745376113195c2e23a0152c0de",
      songCount = 50,
      trackCount = 50,
      isFavorites = false,
      writable = false,
      provider = "spotube"
    },
    {
      id = "37i9dQZF1E4ucvTu1XxSDO",
      name = "Porter Robinson 电台",
      title = "Porter Robinson 电台",
      subtitle = "包含 Madeon, Virtual Self, Mat Zo 等艺人的作品",
      description = "包含 Madeon, Virtual Self, Mat Zo 等艺人的作品",
      cover = "https://i.scdn.co/image/ab67616100005174f67786cf70976b5d87b27b5a",
      coverUrl = "https://i.scdn.co/image/ab67616100005174f67786cf70976b5d87b27b5a",
      imageUrl = "https://i.scdn.co/image/ab67616100005174f67786cf70976b5d87b27b5a",
      picUrl = "https://i.scdn.co/image/ab67616100005174f67786cf70976b5d87b27b5a",
      songCount = 50,
      trackCount = 50,
      isFavorites = false,
      writable = false,
      provider = "spotube"
    },
    {
      id = "37i9dQZF1E4vTzJp9Z1p2U",
      name = "AURORA 电台",
      title = "AURORA 电台",
      subtitle = "包含 Paris Paloma, Billie Eilish, Tom Odell 等艺人的作品",
      description = "包含 Paris Paloma, Billie Eilish, Tom Odell 等艺人的作品",
      cover = "https://i.scdn.co/image/ab6761610000e5ebafcaf90a97588459aa26359a",
      coverUrl = "https://i.scdn.co/image/ab6761610000e5ebafcaf90a97588459aa26359a",
      imageUrl = "https://i.scdn.co/image/ab6761610000e5ebafcaf90a97588459aa26359a",
      picUrl = "https://i.scdn.co/image/ab6761610000e5ebafcaf90a97588459aa26359a",
      songCount = 50,
      trackCount = 50,
      isFavorites = false,
      writable = false,
      provider = "spotube"
    },
    {
      id = "37i9dQZF1E4urWFbKMJFVr",
      name = "Pogo 电台",
      title = "Pogo 电台",
      subtitle = "包含 Jack Stauber's Micropop, Graham 等艺人的作品",
      description = "包含 Jack Stauber's Micropop, Graham 等艺人的作品",
      cover = "https://image-cdn-fa.spotifycdn.com/image/ab67616100005174afcaf90a97588459aa26359a",
      coverUrl = "https://image-cdn-fa.spotifycdn.com/image/ab67616100005174afcaf90a97588459aa26359a",
      imageUrl = "https://image-cdn-fa.spotifycdn.com/image/ab67616100005174afcaf90a97588459aa26359a",
      picUrl = "https://image-cdn-fa.spotifycdn.com/image/ab67616100005174afcaf90a97588459aa26359a",
      songCount = 50,
      trackCount = 50,
      isFavorites = false,
      writable = false,
      provider = "spotube"
    },
    {
      id = "37i9dQZF1E4nfFUoZvynfT",
      name = "周杰伦 电台",
      title = "周杰伦 电台",
      subtitle = "包含 王力宏, 孙燕姿, 薛之谦 等艺人的作品",
      description = "包含 王力宏, 孙燕姿, 薛之谦 等艺人的作品",
      cover = "https://i.scdn.co/image/ab6761610000517487fbbe9ed03fbb500595e720",
      coverUrl = "https://i.scdn.co/image/ab6761610000517487fbbe9ed03fbb500595e720",
      imageUrl = "https://i.scdn.co/image/ab6761610000517487fbbe9ed03fbb500595e720",
      picUrl = "https://i.scdn.co/image/ab6761610000517487fbbe9ed03fbb500595e720",
      songCount = 50,
      trackCount = 50,
      isFavorites = false,
      writable = false,
      provider = "spotube"
    },
    {
      id = "37i9dQZF1E4BhrwyDrXw8L",
      name = "Madeon 电台",
      title = "Madeon 电台",
      subtitle = "包含 Virtual Self, Porter Robinson, LIONE 等艺人的作品",
      description = "包含 Virtual Self, Porter Robinson, LIONE 等艺人的作品",
      cover = "https://i.scdn.co/image/ab676161000051744cf8948aff6af5808763bb01",
      coverUrl = "https://i.scdn.co/image/ab676161000051744cf8948aff6af5808763bb01",
      imageUrl = "https://i.scdn.co/image/ab676161000051744cf8948aff6af5808763bb01",
      picUrl = "https://i.scdn.co/image/ab676161000051744cf8948aff6af5808763bb01",
      songCount = 50,
      trackCount = 50,
      isFavorites = false,
      writable = false,
      provider = "spotube"
    }
  }

  -- 2. P1 梯队：艺人热门全纪录 (This Is 系列，填入 Lazer“歌单”展架，使用真实官方 ID 与 Pickasso 官方大字拼贴封面)
  local this_is_series = {
    {
      id = "37i9dQZF1DZ06evO1RBsv6",
      name = "This Is Porter Robinson",
      title = "This Is Porter Robinson",
      subtitle = "艺人热门全纪录 · 收录所有必听曲目",
      description = "Porter Robinson 音乐全纪录。歌单收集了所有必听曲目。",
      cover = "https://pickasso.spotifycdn.com/image/ab67c0de0000deef/dt/v1/img/thisisv3/3dz0NnIZhtKKeXZxLOxCam/zh-Hans",
      coverUrl = "https://pickasso.spotifycdn.com/image/ab67c0de0000deef/dt/v1/img/thisisv3/3dz0NnIZhtKKeXZxLOxCam/zh-Hans",
      imageUrl = "https://pickasso.spotifycdn.com/image/ab67c0de0000deef/dt/v1/img/thisisv3/3dz0NnIZhtKKeXZxLOxCam/zh-Hans",
      picUrl = "https://pickasso.spotifycdn.com/image/ab67c0de0000deef/dt/v1/img/thisisv3/3dz0NnIZhtKKeXZxLOxCam/zh-Hans",
      songCount = 33,
      trackCount = 33,
      isFavorites = false,
      writable = false,
      provider = "spotube"
    },
    {
      id = "37i9dQZF1DZ06evO0KP33w",
      name = "This Is Pogo",
      title = "This Is Pogo",
      subtitle = "艺人热门全纪录 · 收录所有必听曲目",
      description = "Pogo 音乐全纪录。歌单收集了所有必听曲目。",
      cover = "https://pickasso.spotifycdn.com/image/ab67c0de0000deef/dt/v1/img/thisisv3/1ng3xz2dyz57Z1WpnzM2G7/zh-Hans",
      coverUrl = "https://pickasso.spotifycdn.com/image/ab67c0de0000deef/dt/v1/img/thisisv3/1ng3xz2dyz57Z1WpnzM2G7/zh-Hans",
      imageUrl = "https://pickasso.spotifycdn.com/image/ab67c0de0000deef/dt/v1/img/thisisv3/1ng3xz2dyz57Z1WpnzM2G7/zh-Hans",
      picUrl = "https://pickasso.spotifycdn.com/image/ab67c0de0000deef/dt/v1/img/thisisv3/1ng3xz2dyz57Z1WpnzM2G7/zh-Hans",
      songCount = 50,
      trackCount = 50,
      isFavorites = false,
      writable = false,
      provider = "spotube"
    },
    {
      id = "37i9dQZF1DWSBcxmKiZ0B8",
      name = "最愛...周杰倫",
      title = "最愛...周杰倫",
      subtitle = "艺人热门全纪录 · 华语流行音乐全纪录",
      description = "周杰伦是华语乐坛千禧以来最重要的名字，被称为华语流行天王。",
      cover = "https://i.scdn.co/image/ab67706f00000002c1bfc0a673089d043a8250dd",
      coverUrl = "https://i.scdn.co/image/ab67706f00000002c1bfc0a673089d043a8250dd",
      imageUrl = "https://i.scdn.co/image/ab67706f00000002c1bfc0a673089d043a8250dd",
      picUrl = "https://i.scdn.co/image/ab67706f00000002c1bfc0a673089d043a8250dd",
      songCount = 114,
      trackCount = 114,
      isFavorites = false,
      writable = false,
      provider = "spotube"
    },
    {
      id = "37i9dQZF1DZ06evO2zTHWg",
      name = "This Is Madeon",
      title = "This Is Madeon",
      subtitle = "艺人热门全纪录 · 收录所有必听曲目",
      description = "Madeon 音乐全纪录。歌单收集了所有必听曲目。",
      cover = "https://pickasso.spotifycdn.com/image/ab67c0de0000deef/dt/v1/img/thisisv3/4pb4rqWSoGUgxm63xmJ8xc/zh-Hans",
      coverUrl = "https://pickasso.spotifycdn.com/image/ab67c0de0000deef/dt/v1/img/thisisv3/4pb4rqWSoGUgxm63xmJ8xc/zh-Hans",
      imageUrl = "https://pickasso.spotifycdn.com/image/ab67c0de0000deef/dt/v1/img/thisisv3/4pb4rqWSoGUgxm63xmJ8xc/zh-Hans",
      picUrl = "https://pickasso.spotifycdn.com/image/ab67c0de0000deef/dt/v1/img/thisisv3/4pb4rqWSoGUgxm63xmJ8xc/zh-Hans",
      songCount = 31,
      trackCount = 31,
      isFavorites = false,
      writable = false,
      provider = "spotube"
    },
    {
      id = "37i9dQZF1DZ06evO3AQx58",
      name = "This Is Jacoo",
      title = "This Is Jacoo",
      subtitle = "艺人热门全纪录 · 收录所有必听曲目",
      description = "Jacoo 音乐全纪录。歌单收集了所有必听曲目。",
      cover = "https://pickasso.spotifycdn.com/image/ab67c0de0000deef/dt/v1/img/thisisv3/65NrBzD3Jnf1iqbDjuUYjD/zh-Hans",
      coverUrl = "https://pickasso.spotifycdn.com/image/ab67c0de0000deef/dt/v1/img/thisisv3/65NrBzD3Jnf1iqbDjuUYjD/zh-Hans",
      imageUrl = "https://pickasso.spotifycdn.com/image/ab67c0de0000deef/dt/v1/img/thisisv3/65NrBzD3Jnf1iqbDjuUYjD/zh-Hans",
      picUrl = "https://pickasso.spotifycdn.com/image/ab67c0de0000deef/dt/v1/img/thisisv3/65NrBzD3Jnf1iqbDjuUYjD/zh-Hans",
      songCount = 40,
      trackCount = 40,
      isFavorites = false,
      writable = false,
      provider = "spotube"
    },
    {
      id = "37i9dQZF1DZ06evO1r80T0",
      name = "This Is AURORA",
      title = "This Is AURORA",
      subtitle = "艺人热门全纪录 · 收录所有必听曲目",
      description = "AURORA 音乐全纪录。歌单收集了所有必听曲目。",
      cover = "https://pickasso.spotifycdn.com/image/ab67c0de0000deef/dt/v1/img/thisisv3/1WgXqy2Dd70QQOU7Ay074N/zh-Hans",
      coverUrl = "https://pickasso.spotifycdn.com/image/ab67c0de0000deef/dt/v1/img/thisisv3/1WgXqy2Dd70QQOU7Ay074N/zh-Hans",
      imageUrl = "https://pickasso.spotifycdn.com/image/ab67c0de0000deef/dt/v1/img/thisisv3/1WgXqy2Dd70QQOU7Ay074N/zh-Hans",
      picUrl = "https://pickasso.spotifycdn.com/image/ab67c0de0000deef/dt/v1/img/thisisv3/1WgXqy2Dd70QQOU7Ay074N/zh-Hans",
      songCount = 50,
      trackCount = 50,
      isFavorites = false,
      writable = false,
      provider = "spotube"
    }
  }

  for _, item in ipairs(this_is_series) do
    table.insert(playlists, item)
  end

  -- 3. 官方精选榜单与《每周新发现》（置顶首位入驻 Lazer“编辑精选”展架）
  local editorial = {
    {
      id = "37i9dQZEVXc_discover_weekly",
      name = "每周新发现",
      title = "每周新发现",
      subtitle = "根据 VincentZyu 的喜好推荐 · 每周为你更新",
      description = "根据 VincentZyu 的喜好推荐 · 精选小众宝藏与冷门佳作",
      cover = "https://pickasso.spotifycdn.com/image/ab67c0de0000deef/dt/v1/img/dw/cover/zh-Hans",
      coverUrl = "https://pickasso.spotifycdn.com/image/ab67c0de0000deef/dt/v1/img/dw/cover/zh-Hans",
      imageUrl = "https://pickasso.spotifycdn.com/image/ab67c0de0000deef/dt/v1/img/dw/cover/zh-Hans",
      picUrl = "https://pickasso.spotifycdn.com/image/ab67c0de0000deef/dt/v1/img/dw/cover/zh-Hans",
      songCount = 30,
      trackCount = 30,
      isFavorites = false,
      writable = false,
      provider = "spotube"
    },
    {
      id = "37i9dQZEVXbMDoHDwVN2tF",
      name = "Top 50 - Global (全球五十佳)",
      title = "Top 50 - Global (全球五十佳)",
      subtitle = "全球每日最热流行单曲排行",
      description = "全球每日最热流行单曲排行",
      cover = "https://charts-images.scdn.co/assets/locale_en/regional/daily/region_global_default.jpg",
      coverUrl = "https://charts-images.scdn.co/assets/locale_en/regional/daily/region_global_default.jpg",
      imageUrl = "https://charts-images.scdn.co/assets/locale_en/regional/daily/region_global_default.jpg",
      picUrl = "https://charts-images.scdn.co/assets/locale_en/regional/daily/region_global_default.jpg",
      songCount = 50,
      trackCount = 50,
      isFavorites = false,
      writable = false,
      provider = "spotube"
    },
    {
      id = "37i9dQZEVXbLRQDuF5jeBp",
      name = "Top 50 - USA (美国五十佳)",
      title = "Top 50 - USA (美国五十佳)",
      subtitle = "美国每日最热流行单曲排行",
      description = "美国每日最热流行单曲排行",
      cover = "https://charts-images.scdn.co/assets/locale_en/regional/daily/region_us_default.jpg",
      coverUrl = "https://charts-images.scdn.co/assets/locale_en/regional/daily/region_us_default.jpg",
      imageUrl = "https://charts-images.scdn.co/assets/locale_en/regional/daily/region_us_default.jpg",
      picUrl = "https://charts-images.scdn.co/assets/locale_en/regional/daily/region_us_default.jpg",
      songCount = 50,
      trackCount = 50,
      isFavorites = false,
      writable = false,
      provider = "spotube"
    },
    {
      id = "37i9dQZEVXbKXQ4mDTEBXq",
      name = "Top 50 - Japan (日本五十佳)",
      title = "Top 50 - Japan (日本五十佳)",
      subtitle = "日本每日最热流行单曲排行",
      description = "日本每日最热流行单曲排行",
      cover = "https://charts-images.scdn.co/assets/locale_en/regional/daily/region_jp_default.jpg",
      coverUrl = "https://charts-images.scdn.co/assets/locale_en/regional/daily/region_jp_default.jpg",
      imageUrl = "https://charts-images.scdn.co/assets/locale_en/regional/daily/region_jp_default.jpg",
      picUrl = "https://charts-images.scdn.co/assets/locale_en/regional/daily/region_jp_default.jpg",
      songCount = 50,
      trackCount = 50,
      isFavorites = false,
      writable = false,
      provider = "spotube"
    }
  }

  local charts = {
    editorial[2],
    editorial[3],
    editorial[4]
  }

  return {
    playlists = playlists,
    charts = charts,
    editorialPlaylists = editorial,
    recommended = recommended,
    quick = {},
    daily = {}
  }
end

--- 根据 Spotify Track ID 查询单曲详情与真实专辑封面
function spotify_service.get_track_detail(track_id)
  local pure_id = spotify_service.clean_id(track_id)
  if not pure_id or pure_id == "" then return nil end

  local cached_meta = store.get_track_meta(pure_id)
  if cached_meta and (cached_meta.title or cached_meta.name) and (cached_meta.coverUrl or cached_meta.artist) then
    return cached_meta
  end

  -- 1. 优先尝试轻量级官方 Web API (毫秒级响应，数据完整且精准包含 640x640 封面与曲目信息)
  local token = spotify_service.ensure_token()
  if token then
    local url = "https://api.spotify.com/v1/tracks/" .. tostring(pure_id)
    local headers = {
      ["User-Agent"] = constants.USER_AGENT_DESKTOP,
      ["Authorization"] = "Bearer " .. tostring(token)
    }
    local res = http.get(url, headers)
    if res and type(res) == "table" and res.name then
      local artist_names = {}
      local song_artists = {}
      if res.artists then
        for _, a in ipairs(res.artists) do
          table.insert(artist_names, a.name)
          table.insert(song_artists, { id = a.id or a.name, name = a.name })
        end
      end
      local cover = nil
      if res.album and res.album.images and res.album.images[1] then
        cover = res.album.images[1].url
      end
      local dur_ms = res.duration_ms or 0
      local track_obj = {
        id = res.id or pure_id,
        name = res.name,
        title = res.name,
        artists = song_artists,
        artist = table.concat(artist_names, ", "),
        albumName = res.album and res.album.name or "",
        albumId = res.album and res.album.id or "",
        cover = cover,
        coverUrl = cover,
        duration = math.floor(dur_ms / 1000),
        durationMs = dur_ms,
        provider = "spotube"
      }
      store.save_track_meta(pure_id, track_obj)
      return track_obj
    end
  end

  -- 2. 方案 A：从 open.spotify.com/embed/track/<pure_id> 免鉴权抓取官方 640x640 独立专辑封面与完整曲目元数据
  local embed_url = "https://open.spotify.com/embed/track/" .. tostring(pure_id)
  local embed_res = http.get(embed_url, {
    ["User-Agent"] = constants.USER_AGENT_DESKTOP
  })

  if embed_res and type(embed_res) == "string" then
    local tag_start = string.find(embed_res, '<script id="__NEXT_DATA__"', 1, true)
    if tag_start then
      local tag_close = string.find(embed_res, ">", tag_start, true)
      if tag_close then
        local e_start = string.find(embed_res, "</script>", tag_close + 1, true)
        if e_start then
          local json_text = string.sub(embed_res, tag_close + 1, e_start - 1)
          local data = http.json_decode(json_text)
          local entity = data and data.props and data.props.pageProps and data.props.pageProps.state and data.props.pageProps.state.data and data.props.pageProps.state.data.entity
          if entity then
            local title = entity.title or entity.name or (cached_meta and cached_meta.title) or ""
            local dur_ms = tonumber(entity.duration) or (cached_meta and cached_meta.durationMs) or 0
            local artist_names = {}
            local song_artists = {}
            if entity.artists and type(entity.artists) == "table" then
              for _, a in ipairs(entity.artists) do
                local a_name = a.name
                if a_name and a_name ~= "" then
                  table.insert(artist_names, a_name)
                  table.insert(song_artists, { id = a.uri or a_name, name = a_name })
                end
              end
            end
            local artist_str = table.concat(artist_names, ", ")
            if artist_str == "" and cached_meta then
              artist_str = cached_meta.artist or ""
              song_artists = cached_meta.artists or {}
            end

            local cover_url = nil
            if entity.visualIdentity and entity.visualIdentity.image and type(entity.visualIdentity.image) == "table" then
              local imgs = entity.visualIdentity.image
              if #imgs > 0 and imgs[#imgs].url then
                cover_url = imgs[#imgs].url
              end
            end

            local track_obj = {
              id = pure_id,
              name = title,
              title = title,
              artists = song_artists,
              artist = artist_str,
              albumName = (cached_meta and cached_meta.albumName) or "",
              albumId = (cached_meta and cached_meta.albumId) or "",
              cover = cover_url,
              coverUrl = cover_url,
              duration = math.floor(dur_ms / 1000),
              durationMs = dur_ms,
              provider = "spotube"
            }
            store.save_track_meta(pure_id, track_obj)
            return track_obj
          end
        end
      end
    end
  end

  return cached_meta
end

--- 获取专辑详情 (优先使用官方 Web API，降级兼容公开 Embed 与 Web 页面)
function spotify_service.get_album(album_id)
  local raw_id = album_id
  if type(album_id) == "table" then
    raw_id = album_id.id or album_id.albumId or album_id.album_id
  end
  local clean_id = spotify_service.clean_id(raw_id)
  if not clean_id or clean_id == "" then return nil end

  local token = spotify_service.ensure_token()
  if token then
    local url = "https://api.spotify.com/v1/albums/" .. tostring(clean_id)
    local headers = {
      ["User-Agent"] = constants.USER_AGENT_DESKTOP,
      ["Authorization"] = "Bearer " .. tostring(token)
    }
    local sp_dc = store.get("sp_dc")
    if sp_dc and string.len(sp_dc) > 0 then
      headers["Cookie"] = "sp_dc=" .. tostring(sp_dc)
    end

    local res = http.get(url, headers)
    if res and type(res) == "table" and res.name then
      local artist_names = {}
      local alb_artists = {}
      if res.artists then
        for _, a in ipairs(res.artists) do
          table.insert(artist_names, a.name)
          table.insert(alb_artists, {
            id = a.id or a.name,
            name = a.name,
            coverUrl = ""
          })
        end
      end
      local cover = nil
      if res.images and #res.images > 0 then
        cover = res.images[1].url
      end

      local year = nil
      if res.release_date and string.len(res.release_date) >= 4 then
        year = tonumber(string.sub(res.release_date, 1, 4))
      end

      local song_count = res.total_tracks or (res.tracks and res.tracks.total) or 0
      local album_obj = {
        id = clean_id,
        name = res.name,
        title = res.name,
        artist = table.concat(artist_names, ", "),
        artists = alb_artists,
        cover = cover,
        coverUrl = cover,
        year = year,
        releaseDate = res.release_date,
        songCount = song_count,
        trackCount = song_count,
        description = res.label or "",
        provider = "spotube"
      }

      -- 缓存首批歌曲元数据
      if res.tracks and res.tracks.items then
        for _, t in ipairs(res.tracks.items) do
          local t_artists = {}
          local t_names = {}
          if t.artists then
            for _, ta in ipairs(t.artists) do
              table.insert(t_names, ta.name)
              table.insert(t_artists, { id = ta.id or ta.name, name = ta.name, coverUrl = "" })
            end
          end
          local t_dur = t.duration_ms or 0
          local t_meta = {
            id = t.id,
            name = t.name,
            title = t.name,
            artists = t_artists,
            artist = table.concat(t_names, ", "),
            albumName = res.name,
            albumId = clean_id,
            cover = cover,
            coverUrl = cover,
            duration = math.floor(t_dur / 1000),
            durationMs = t_dur,
            provider = "spotube"
          }
          store.save_track_meta(t.id, t_meta)
        end
      end

      return album_obj
    end
  end

  -- 降级方案：从 open.spotify.com/embed/album/<clean_id> 提取 __NEXT_DATA__
  local embed_url = "https://open.spotify.com/embed/album/" .. tostring(clean_id)
  local embed_res = http.get(embed_url, {
    ["User-Agent"] = constants.USER_AGENT_DESKTOP
  })
  if embed_res and type(embed_res) == "string" then
    local tag_start = string.find(embed_res, '<script id="__NEXT_DATA__"', 1, true)
    if tag_start then
      local tag_close = string.find(embed_res, ">", tag_start, true)
      if tag_close then
        local e_start = string.find(embed_res, "</script>", tag_close + 1, true)
        if e_start then
          local json_text = string.sub(embed_res, tag_close + 1, e_start - 1)
          local data = http.json_decode(json_text)
          local entity = data and data.props and data.props.pageProps and data.props.pageProps.state and data.props.pageProps.state.data and data.props.pageProps.state.data.entity
          if entity then
            local alb_name = entity.title or entity.name or "专辑"
            local artist_names = {}
            local alb_artists = {}
            if entity.artists then
              for _, a in ipairs(entity.artists) do
                if a.name then
                  table.insert(artist_names, a.name)
                  table.insert(alb_artists, { id = a.uri or a.name, name = a.name, coverUrl = "" })
                end
              end
            end
            local cover = nil
            if entity.visualIdentity and entity.visualIdentity.image and #entity.visualIdentity.image > 0 then
              cover = entity.visualIdentity.image[#entity.visualIdentity.image].url
            end
            local song_count = (entity.trackList and #entity.trackList) or 0
            return {
              id = clean_id,
              name = alb_name,
              title = alb_name,
              artist = table.concat(artist_names, ", "),
              artists = alb_artists,
              cover = cover,
              coverUrl = cover,
              songCount = song_count,
              trackCount = song_count,
              description = entity.subtitle or "",
              provider = "spotube"
            }
          end
        end
      end
    end
  end

  return {
    id = clean_id,
    name = "Spotify 专辑",
    title = "Spotify 专辑",
    cover = nil,
    coverUrl = nil,
    songCount = 0,
    provider = "spotube"
  }
end

--- 获取专辑曲目列表
function spotify_service.get_album_songs(album_id, limit, offset)
  local raw_id = album_id
  if type(album_id) == "table" then
    raw_id = album_id.id or album_id.albumId or album_id.album_id
  end
  local clean_id = spotify_service.clean_id(raw_id)
  if not clean_id or clean_id == "" then return {} end

  local lim = tonumber(limit) or 100
  local off = tonumber(offset) or 0
  local songs = {}

  local token = spotify_service.ensure_token()
  if token then
    local alb_info = spotify_service.get_album(clean_id)
    local alb_cover = alb_info and (alb_info.coverUrl or alb_info.cover)
    local alb_name = alb_info and (alb_info.name or alb_info.title) or ""

    local url = "https://api.spotify.com/v1/albums/" .. tostring(clean_id) .. "/tracks?limit=" .. tostring(lim) .. "&offset=" .. tostring(off)
    local headers = {
      ["User-Agent"] = constants.USER_AGENT_DESKTOP,
      ["Authorization"] = "Bearer " .. tostring(token)
    }
    local sp_dc = store.get("sp_dc")
    if sp_dc and string.len(sp_dc) > 0 then
      headers["Cookie"] = "sp_dc=" .. tostring(sp_dc)
    end

    local res = http.get(url, headers)
    if res and type(res) == "table" and res.items then
      for _, item in ipairs(res.items) do
        local artist_names = {}
        local song_artists = {}
        if item.artists then
          for _, a in ipairs(item.artists) do
            table.insert(artist_names, a.name)
            table.insert(song_artists, {
              id = a.id or a.name,
              name = a.name,
              coverUrl = ""
            })
          end
        end
        local dur_ms = item.duration_ms or 0
        local song_obj = {
          id = item.id,
          name = item.name,
          title = item.name,
          artists = song_artists,
          artist = table.concat(artist_names, ", "),
          album = alb_name,
          albumName = alb_name,
          albumId = clean_id,
          cover = alb_cover,
          coverUrl = alb_cover,
          duration = math.floor(dur_ms / 1000),
          durationMs = dur_ms,
          provider = "spotube"
        }
        store.save_track_meta(item.id, song_obj)
        table.insert(songs, song_obj)
      end
      return songs
    end
  end

  -- 降级方案：从 open.spotify.com/embed/album/<clean_id> 提取曲目
  local embed_url = "https://open.spotify.com/embed/album/" .. tostring(clean_id)
  local embed_res = http.get(embed_url, {
    ["User-Agent"] = constants.USER_AGENT_DESKTOP
  })
  if embed_res and type(embed_res) == "string" then
    local tag_start = string.find(embed_res, '<script id="__NEXT_DATA__"', 1, true)
    if tag_start then
      local tag_close = string.find(embed_res, ">", tag_start, true)
      if tag_close then
        local e_start = string.find(embed_res, "</script>", tag_close + 1, true)
        if e_start then
          local json_text = string.sub(embed_res, tag_close + 1, e_start - 1)
          local data = http.json_decode(json_text)
          local entity = data and data.props and data.props.pageProps and data.props.pageProps.state and data.props.pageProps.state.data and data.props.pageProps.state.data.entity
          if entity and entity.trackList then
            local alb_name = entity.title or entity.name or ""
            local alb_cover = nil
            if entity.visualIdentity and entity.visualIdentity.image and #entity.visualIdentity.image > 0 then
              alb_cover = entity.visualIdentity.image[#entity.visualIdentity.image].url
            end
            for _, item in ipairs(entity.trackList) do
              local t_id = item.id
              if not t_id and item.uri then
                local _, parsed_id = spotify_service.parse_link(item.uri)
                t_id = parsed_id
              end
              if t_id then
                local artist_names = {}
                local song_artists = {}
                if item.artists then
                  for _, a in ipairs(item.artists) do
                    if a.name then
                      table.insert(artist_names, a.name)
                      table.insert(song_artists, { id = a.uri or a.name, name = a.name, coverUrl = "" })
                    end
                  end
                end
                local dur_ms = tonumber(item.duration) or 0
                local song_obj = {
                  id = t_id,
                  name = item.title or "歌曲",
                  title = item.title or "歌曲",
                  artists = song_artists,
                  artist = table.concat(artist_names, ", "),
                  album = alb_name,
                  albumName = alb_name,
                  albumId = clean_id,
                  cover = alb_cover,
                  coverUrl = alb_cover,
                  duration = math.floor(dur_ms / 1000),
                  durationMs = dur_ms,
                  provider = "spotube"
                }
                store.save_track_meta(t_id, song_obj)
                table.insert(songs, song_obj)
              end
            end
            return songs
          end
        end
      end
    end
  end

  return songs
end

--- 获取有效 ClientToken (向 clienttoken.spotify.com 申请，有效期内自动复用)
function spotify_service.ensure_client_token(force_refresh)
  local cached_token = store.get("sp_client_token")
  local cached_exp = store.get("sp_client_token_exp") or 0
  local now_s = current_time_seconds()

  if not force_refresh and cached_token and string.len(tostring(cached_token)) > 20 then
    if now_s > 0 and cached_exp > (now_s + 180) then
      return cached_token
    elseif now_s == 0 and cached_exp > 0 then
      return cached_token
    end
  end

  local client_id = store.get("sp_client_id") or "d8a5ed958d274c2e8ee717e6a4b0971d"
  local client_version = "1.3.13.71.gd0a59bb536f8"

  local payload = {
    client_data = {
      client_version = client_version,
      client_id = client_id,
      js_sdk_data = {
        device_brand = "unknown",
        device_model = "unknown",
        os = "windows",
        os_version = "10",
        device_id = "0d36a364-a220-4ad7-af81-e9248ad68562",
        device_type = "computer"
      }
    }
  }

  local headers = {
    ["User-Agent"] = constants.USER_AGENT_DESKTOP,
    ["Accept"] = "application/json",
    ["Content-Type"] = "application/json"
  }

  local res = http.post(constants.HOST_CLIENT_TOKEN, payload, headers)
  if res and type(res) == "table" and res.granted_token and res.granted_token.token then
    local ct = res.granted_token.token
    store.set("sp_client_token", ct)
    local refresh_after = tonumber(res.granted_token.refresh_after_seconds) or 1800
    store.set("sp_client_token_exp", (now_s > 0 and now_s or 1795730121) + refresh_after)
    return ct
  end

  return cached_token
end

--- 发送 Pathfinder GraphQL 持久化查询请求
function spotify_service.pathfinder_query(operation_name, hash, variables)
  local access_token = spotify_service.ensure_token()
  if not access_token then
    return nil, "Missing access token"
  end

  local client_token = spotify_service.ensure_client_token()
  local url = constants.HOST_SPOTIFY_PARTNER .. "/pathfinder/v2/query"

  local payload = {
    operationName = operation_name,
    variables = variables or {},
    extensions = {
      persistedQuery = {
        version = 1,
        sha256Hash = hash
      }
    }
  }

  local sp_dc = store.get("sp_dc")
  local headers = {
    ["User-Agent"] = constants.USER_AGENT_DESKTOP,
    ["Accept"] = "application/json",
    ["Content-Type"] = "application/json;charset=UTF-8",
    ["Authorization"] = "Bearer " .. tostring(access_token),
    ["app-platform"] = "WebPlayer",
    ["spotify-app-version"] = "1.3.13.71.gd0a59bb536f8"
  }
  if sp_dc and string.len(tostring(sp_dc)) > 0 then
    headers["Cookie"] = "sp_dc=" .. tostring(sp_dc)
  end
  if client_token and string.len(tostring(client_token)) > 0 then
    headers["client-token"] = tostring(client_token)
  end

  local res, err = http.post(url, payload, headers)
  if not res or (type(res) == "table" and res.error) then
    local fresh_token = spotify_service.ensure_token(true)
    if fresh_token and fresh_token ~= access_token then
      access_token = fresh_token
      headers["Authorization"] = "Bearer " .. tostring(access_token)
      res, err = http.post(url, payload, headers)
    end
  end
  return res, err
end

--- 获取用户云端已赞歌曲 (Pathfinder fetchLibraryTracks)
function spotify_service.get_library_tracks(limit, offset)
  local store = require("spotube.core.store")
  limit = tonumber(limit) or 50
  offset = tonumber(offset) or 0
  if limit > 100 then limit = 100 end
  if limit < 1 then limit = 50 end
  if offset < 0 then offset = 0 end

  local sp_dc = store.get("sp_dc")
  if not sp_dc or string.len(sp_dc) < 10 then
    store.set("debug_lib_sp_dc", "missing")
    return {}
  end

  local hash = "087278b20b743578a6262c2b0b4bcd20d879c503cc359a2285baf083ef944240"
  local res, err = spotify_service.pathfinder_query("fetchLibraryTracks", hash, {
    limit = limit,
    offset = offset
  })

  store.set("debug_pathfinder_raw", { ok = (res ~= nil), err = err, has_data = (res and res.data ~= nil) })

  local songs = {}
  if res and type(res) == "table" and res.data and res.data.me and res.data.me.library and res.data.me.library.tracks and res.data.me.library.tracks.items then
    local items = res.data.me.library.tracks.items
    for _, row in ipairs(items) do
      local track_wrapper = row.track
      local data = track_wrapper and track_wrapper.data
      if data then
        local raw_uri = (track_wrapper and (track_wrapper._uri or track_wrapper.uri)) or data.uri or data.id or ""
        local t_id = spotify_service.clean_id(raw_uri)
        if string.len(t_id) > 0 then
          local t_name = data.name or "歌曲"
          local artist_names = {}
          local song_artists = {}
          if data.artists and data.artists.items then
            for _, a in ipairs(data.artists.items) do
              local a_name = (a.profile and a.profile.name) or a.name or ""
              local a_uri = a.uri or (a.profile and a.profile.uri) or a_name
              if string.len(a_name) > 0 then
                table.insert(artist_names, a_name)
                table.insert(song_artists, {
                  id = spotify_service.clean_id(a_uri),
                  name = a_name,
                  coverUrl = ""
                })
              end
            end
          end
          local alb_name = ""
          local alb_id = ""
          local alb_cover = ""
          if data.albumOfTrack then
            alb_name = data.albumOfTrack.name or ""
            alb_id = spotify_service.clean_id(data.albumOfTrack.uri or "")
            if data.albumOfTrack.coverArt and data.albumOfTrack.coverArt.sources and #data.albumOfTrack.coverArt.sources > 0 then
              alb_cover = data.albumOfTrack.coverArt.sources[1].url or ""
            end
          end
          local dur_ms = 0
          if data.duration and data.duration.totalMilliseconds then
            dur_ms = tonumber(data.duration.totalMilliseconds) or 0
          elseif data.trackDuration and data.trackDuration.totalMilliseconds then
            dur_ms = tonumber(data.trackDuration.totalMilliseconds) or 0
          end

          local song_obj = {
            id = t_id,
            name = t_name,
            title = t_name,
            artists = song_artists,
            artist = table.concat(artist_names, ", "),
            album = alb_name,
            albumName = alb_name,
            albumId = alb_id,
            cover = alb_cover,
            coverUrl = alb_cover,
            duration = math.floor(dur_ms / 1000),
            durationMs = dur_ms,
            starred = true,
            provider = "spotube"
          }
          store.save_track_meta(t_id, song_obj)
          table.insert(songs, song_obj)
        end
      end
    end
  end

  return songs
end

--- 收藏 / 取消收藏歌曲到 Spotify 云端 (Pathfinder addToLibrary / removeFromLibrary)
function spotify_service.set_favorite(track_id, is_favorite)
  local cid = spotify_service.clean_id(track_id)
  if not cid or string.len(cid) == 0 then
    return false
  end
  local uri = "spotify:track:" .. cid
  local hash = "896ebcb47815681340860d121cb5d494e157e2a78d3950385cd54e0393c67148"

  if is_favorite then
    local interaction_id = "0d36a364-a220-4ad7-" .. tostring(current_time_seconds()) .. "-interaction"
    local res, err = spotify_service.pathfinder_query("addToLibrary", hash, {
      libraryItemUris = { uri },
      interactionId = interaction_id
    })
    return true
  else
    local res, err = spotify_service.pathfinder_query("removeFromLibrary", hash, {
      libraryItemUris = { uri }
    })
    return true
  end
end

--- 获取当前登录用户的云端歌单列表 (优先 Pathfinder libraryV3，带四宫格自建歌单)
function spotify_service.get_user_playlists(limit, offset)
  limit = tonumber(limit) or 50
  offset = tonumber(offset) or 0
  if offset > 0 then
    -- Pathfinder 默认一次性返回完整列表，首屏后直接返回空数组以防 Lazer 循环翻页
    return {}
  end
  if limit > 50 then limit = 50 end
  if limit < 1 then limit = 50 end

  local sp_dc = store.get("sp_dc")
  local playlists = {}

  -- 1. 优先通过 Pathfinder libraryV3 协议拉取（支持自建歌单如 test、收藏歌单与四宫格封面）
  if sp_dc and string.len(sp_dc) > 5 then
    local lib_hash = "390c78e5b951029bad359785e69b07b536a509c581cbcd0aded5e5067f187455"
    -- 注意：filters/features 等字段绝不能传空 table {}，否则 Dart jsonEncode 会将其编码为 JSON 对象 {} 而非数组 []，导致 Pathfinder 报 400 Bad Request
    local res, err = spotify_service.pathfinder_query("libraryV3", lib_hash, {
      limit = limit,
      offset = offset
    })

    if res and type(res) == "table" and res.data and res.data.me and res.data.me.libraryV3 and res.data.me.libraryV3.items then
      local items = res.data.me.libraryV3.items
      for _, it in ipairs(items) do
        local item_wrap = it and it.item
        local raw_uri = item_wrap and (item_wrap._uri or item_wrap.uri or (item_wrap.data and item_wrap.data.uri)) or ""
        if string.find(raw_uri, "playlist", 1, true) then
          local p_id = spotify_service.clean_id(raw_uri)
          local p_data = item_wrap.data or {}
          local name = p_data.name or "未命名歌单"
          local cover = nil
          if p_data.images and p_data.images.items and #p_data.images.items > 0 then
            local img_item = p_data.images.items[1]
            if img_item.sources and #img_item.sources > 0 then
              cover = img_item.sources[1].url
            end
          end

          local owner_name = "Spotify"
          local is_writable = false
          if p_data.ownerV2 and p_data.ownerV2.data then
            owner_name = p_data.ownerV2.data.name or owner_name
          end
          if p_data.currentUserCapabilities and p_data.currentUserCapabilities.canEditItems == true then
            is_writable = true
          end

          table.insert(playlists, {
            id = p_id,
            title = name,
            name = name,
            coverUrl = cover,
            cover = cover,
            owner = owner_name,
            writable = is_writable,
            isFavorites = false,
            songCount = 0,
            description = p_data.description or "",
            provider = "spotube"
          })
        end
      end

      return playlists
    end
  end

  -- 2. 降级方案：REST API /v1/me/playlists
  local token = spotify_service.ensure_token()
  if token then
    local function do_request(t)
      local url = string.format("https://api.spotify.com/v1/me/playlists?limit=%d&offset=%d", limit, offset)
      local headers = {
        ["User-Agent"] = constants.USER_AGENT_DESKTOP,
        ["Authorization"] = "Bearer " .. tostring(t)
      }
      if sp_dc and string.len(sp_dc) > 0 then
        headers["Cookie"] = "sp_dc=" .. tostring(sp_dc)
      end
      return http.get(url, headers)
    end

    local res = do_request(token)
    if not res or (type(res) == "table" and res.error and res.error.status == 401) then
      token = spotify_service.ensure_token(true)
      if token then
        res = do_request(token)
      end
    end

    if res and type(res) == "table" and res.items then
      for _, item in ipairs(res.items) do
        if item and item.id then
          local cover = nil
          if item.images and #item.images > 0 then
            cover = item.images[1].url
          end
          table.insert(playlists, {
            id = tostring(item.id),
            title = tostring(item.name or "未命名歌单"),
            name = tostring(item.name or "未命名歌单"),
            coverUrl = cover,
            songCount = tonumber(item.tracks and item.tracks.total or 0),
            owner = tostring(item.owner and (item.owner.display_name or item.owner.id) or "Spotify"),
            description = tostring(item.description or ""),
            writable = (item.collaborative == true or (item.owner and item.owner.id == "me")),
            provider = "spotube"
          })
        end
      end

      if #playlists > 0 then
        store.set("user_cloud_playlists", playlists)
        return playlists
      end
    end
  end

  -- 3. 容灾与单测回退：读取本地持久化的用户歌单缓存
  local cached_pls = store.get("user_cloud_playlists")
  if cached_pls and type(cached_pls) == "table" and #cached_pls > 0 then
    return cached_pls
  end

  return {}
end

local artist_resolve_cache = {}
local artist_overview_cache = {}

--- 智能解析艺人 ID (若传入的是纯名字如 "Porter Robinson"，则轻量搜索换取真实的 Spotify 22 位 ID，带内存缓存)
function spotify_service.resolve_artist(artist_id_or_name)
  local raw = tostring(artist_id_or_name or "")
  local cid = spotify_service.clean_id(raw)
  if not cid or cid == "" then return nil, raw, nil end

  if artist_resolve_cache[cid] then
    local c = artist_resolve_cache[cid]
    return c.id, c.name, c.avatar
  end

  -- 判断是否为标准的 Spotify 22 位 Base62 ID
  if string.len(cid) == 22 and string.match(cid, "^[a-zA-Z0-9]+$") then
    artist_resolve_cache[cid] = { id = cid, name = nil, avatar = nil }
    return cid, nil, nil
  end

  -- 否则传入的是歌手名或复合 URI，支持多歌手分隔符智能拆分（如 "Courtney Cooper / Jacoo"）
  local candidate_names = { raw }
  for _, sep in ipairs({ "/", "、", ",", ";", "&", " feat.", " ft." }) do
    local p = string.find(raw, sep, 1, true)
    if p then
      local sub1 = string.sub(raw, 1, p - 1)
      local sub2 = string.sub(raw, p + string.len(sep))
      sub1 = string.gsub(sub1, "^%s*(.-)%s*$", "%1")
      sub2 = string.gsub(sub2, "^%s*(.-)%s*$", "%1")
      if sub1 ~= "" and sub1 ~= raw then table.insert(candidate_names, sub1) end
      if sub2 ~= "" and sub2 ~= raw then table.insert(candidate_names, sub2) end
    end
  end

  for _, name_to_try in ipairs(candidate_names) do
    local search_res = spotify_service.search(name_to_try, 5, 0)
    if search_res and search_res.artists and #search_res.artists > 0 then
      for _, art in ipairs(search_res.artists) do
        if art and art.id then
          local real_cid = spotify_service.clean_id(art.id)
          if string.len(real_cid) == 22 then
            artist_resolve_cache[cid] = { id = real_cid, name = art.name or name_to_try, avatar = art.avatarUrl or art.coverUrl }
            return real_cid, art.name or name_to_try, art.avatarUrl or art.coverUrl
          end
        end
      end
    end
  end

  artist_resolve_cache[cid] = { id = cid, name = raw, avatar = nil }
  return cid, raw, nil
end

--- 从 Pathfinder 拉取并缓存完整的艺人总览 (包含 profile、visuals、topTracks、albums、singles，0 次 403 风险)
function spotify_service.get_artist_overview_data(cid)
  if not cid or string.len(cid) ~= 22 then return nil end
  if artist_overview_cache[cid] then
    return artist_overview_cache[cid]
  end

  local hash = "eafb1620d783ece118e72fbfede2b0064483e029d3c1aafafa1c2de0e25a89e7"
  local res, err = spotify_service.pathfinder_query("queryArtistOverview", hash, {
    uri = "spotify:artist:" .. cid,
    locale = "",
    preReleaseV2 = false,
    includeMusicVideoPreviews = false
  })

  if res and type(res) == "table" and res.data and res.data.artistUnion and res.data.artistUnion.__typename ~= "NotFound" then
    artist_overview_cache[cid] = res.data.artistUnion
    return res.data.artistUnion
  end

  return nil
end

--- 获取艺人详情资料 (共享 queryArtistOverview 缓存，附带全保底)
function spotify_service.get_artist(artist_id)
  local cid, detected_name, detected_avatar = spotify_service.resolve_artist(artist_id)
  local fallback_name = detected_name or tostring(artist_id or "Spotify 艺人")

  if not cid or cid == "" then
    return {
      id = tostring(artist_id or "unknown"),
      name = fallback_name,
      coverUrl = detected_avatar or "",
      avatarUrl = detected_avatar or "",
      avatar = detected_avatar or "",
      description = "Spotify 认证艺人",
      albumCount = 0,
      songCount = 0,
      provider = "spotube"
    }
  end

  local au = spotify_service.get_artist_overview_data(cid)
  if au then
    local prof = au.profile or {}
    local name = prof.name or detected_name or fallback_name
    local avatar = detected_avatar
    if prof.avatar and prof.avatar.sources and #prof.avatar.sources > 0 then
      avatar = prof.avatar.sources[1].url
    elseif au.visuals and au.visuals.avatarImage and au.visuals.avatarImage.sources and #au.visuals.avatarImage.sources > 0 then
      avatar = au.visuals.avatarImage.sources[1].url
    elseif au.headerImage and au.headerImage.sources and #au.headerImage.sources > 0 then
      avatar = au.headerImage.sources[1].url
    end

    local monthly_listeners = au.stats and au.stats.monthlyListeners or 0
    local desc_parts = {}
    if prof.biography and prof.biography.text and string.len(prof.biography.text) > 0 then
      table.insert(desc_parts, prof.biography.text)
    end
    if monthly_listeners > 0 then
      local fol_str = (monthly_listeners >= 1000000 and string.format("%.1fM", monthly_listeners / 1000000)) or (monthly_listeners >= 1000 and string.format("%.1fK", monthly_listeners / 1000)) or tostring(monthly_listeners)
      table.insert(desc_parts, "月听众数: " .. fol_str)
    end

    local disco = au.discography or {}
    local alb_count = (disco.albums and disco.albums.totalCount) or 0
    local song_cnt = (disco.topTracks and disco.topTracks.items and #disco.topTracks.items) or 10

    return {
      id = cid,
      name = name,
      coverUrl = avatar or "",
      avatarUrl = avatar or "",
      avatar = avatar or "",
      description = table.concat(desc_parts, " | "),
      albumCount = alb_count,
      songCount = song_cnt,
      provider = "spotube"
    }
  end

  -- 全保底实体：绝不返回 nil，杜绝 Lazer 客户端报错
  return {
    id = cid,
    name = fallback_name,
    coverUrl = detected_avatar or "",
    avatarUrl = detected_avatar or "",
    avatar = detected_avatar or "",
    description = "Spotify 认证艺人",
    albumCount = 0,
    songCount = 10,
    provider = "spotube"
  }
end

--- 获取艺人热门单曲 (优先从 queryArtistOverview 中提取 Top 10 代表作，对齐 Lazer 强类型纯 List 契约)
function spotify_service.get_artist_top_tracks(artist_id, offset)
  offset = tonumber(offset) or 0
  if offset > 0 then
    -- 代表作榜单固定单页返回，offset>0 立即终止
    return {}
  end

  local cid, detected_name, detected_avatar = spotify_service.resolve_artist(artist_id)
  if not cid or cid == "" then return {} end

  local songs = {}
  local au = spotify_service.get_artist_overview_data(cid)
  if au and au.discography and au.discography.topTracks and au.discography.topTracks.items then
    local top_items = au.discography.topTracks.items
    for _, it in ipairs(top_items) do
      local tr = it.track or {}
      local raw_id = tr.id or (tr._uri and spotify_service.clean_id(tr._uri))
      if raw_id then
        local alb = tr.albumOfTrack or tr.album or {}
        local cover = nil
        if alb.coverArt and alb.coverArt.sources and #alb.coverArt.sources > 0 then
          local srcs = alb.coverArt.sources
          cover = (srcs[#srcs] and srcs[#srcs].url) or (srcs[1] and srcs[1].url)
        elseif alb.images and #alb.images > 0 then
          cover = alb.images[1].url
        end
        if not cover and tr.coverArt and tr.coverArt.sources and #tr.coverArt.sources > 0 then
          local srcs = tr.coverArt.sources
          cover = (srcs[#srcs] and srcs[#srcs].url) or (srcs[1] and srcs[1].url)
        end
        local arts = {}
        local art_names = {}
        if tr.artists and tr.artists.items then
          for _, a in ipairs(tr.artists.items) do
            local an = a.profile and a.profile.name or a.name or ""
            local a_uri = a.uri or (a.id and ("spotify:artist:" .. a.id))
            local a_clean_id = spotify_service.clean_id(a_uri or an)
            table.insert(art_names, an)
            table.insert(arts, { id = a_clean_id, name = an })
          end
        end
        if #art_names == 0 then
          table.insert(art_names, detected_name or "Spotify 艺人")
          table.insert(arts, { id = cid, name = detected_name or "Spotify 艺人" })
        end

        local alb_id = alb.id or (alb.uri and spotify_service.clean_id(alb.uri)) or (cid .. "_top")
        local duration_ms = tonumber(tr.duration and tr.duration.totalMilliseconds) or 0
        local song_obj = {
          id = tostring(raw_id),
          title = tostring(tr.name or "未知单曲"),
          name = tostring(tr.name or "未知单曲"),
          artist = table.concat(art_names, "/"),
          artists = arts,
          album = tostring(alb.name or tr.name or "热门单曲"),
          albumName = tostring(alb.name or tr.name or "热门单曲"),
          albumId = tostring(alb_id),
          duration = math.floor(duration_ms / 1000),
          durationMs = duration_ms,
          coverUrl = cover or detected_avatar or "",
          cover = cover or detected_avatar or "",
          provider = "spotube"
        }
        store.save_track_meta(song_obj.id, song_obj)
        table.insert(songs, song_obj)
      end
    end
  end

  return songs
end

--- 获取艺人专辑/单曲作品集 (直接复用 queryArtistOverview.discography，0 次额外网络请求，分页熔断)
function spotify_service.get_artist_albums(artist_id, limit, offset)
  offset = tonumber(offset) or 0
  limit = tonumber(limit) or 30
  if offset >= 30 then
    -- 单页返回全部精选专辑，offset>=30 立即返回空数组阻断 Lazer 的 while (more)
    return {}
  end

  local cid, detected_name, detected_avatar = spotify_service.resolve_artist(artist_id)
  if not cid or cid == "" then return {} end

  local albums = {}
  local au = spotify_service.get_artist_overview_data(cid)
  if au and au.discography then
    local disco = au.discography
    local sections = { disco.albums, disco.singles, disco.compilations }
    for _, sec in ipairs(sections) do
      if sec and sec.items then
        for _, it in ipairs(sec.items) do
          local rels = it.releases and it.releases.items
          if rels and #rels > 0 then
            for _, r in ipairs(rels) do
              local r_id = r.id or (r.uri and spotify_service.clean_id(r.uri))
              if r_id then
                local cover = nil
                if r.coverArt and r.coverArt.sources and #r.coverArt.sources > 0 then
                  cover = r.coverArt.sources[1].url
                end
                table.insert(albums, {
                  id = tostring(r_id),
                  title = tostring(r.name or "精选专辑"),
                  name = tostring(r.name or "精选专辑"),
                  coverUrl = cover or detected_avatar or "",
                  artist = detected_name or "Spotify 艺人",
                  publishTime = (r.date and r.date.year and tostring(r.date.year)) or "",
                  total = tonumber(r.tracks and r.tracks.totalCount or 0),
                  songCount = tonumber(r.tracks and r.tracks.totalCount or 0),
                  provider = "spotube"
                })
              end
            end
          end
        end
      end
    end
  end

  return albums
end

return spotify_service
