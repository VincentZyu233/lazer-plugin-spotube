"""Test and probe Spotify Home View / Radio endpoints using SpotAPI library."""

import asyncio
import json
import os
import sys

from spotapi import AsyncClient, Account, Catalogue

COOKIE_PATH = "D:/aaaStuffsaaa/from_git/github/lazer-plugin-spotube/tools/cookie_backup.json"

async def test_home_feed_and_radio():
    print(">>> 1. 读取本地测试 Cookie")
    if not os.path.exists(COOKIE_PATH):
        print("未找到 cookie_backup.json")
        return
    
    with open(COOKIE_PATH, "r", encoding="utf-8") as f:
        cookie_val = json.load(f)["sp_dc"]
    
    print(">>> 2. 初始化 SpotAPI 登录客户端")
    client = await AsyncClient.from_cookies([{"name": "sp_dc", "value": cookie_val}])
    account = Account(client)
    profile = await account.get_profile()
    print(f"  ✓ 成功识别登录用户: {profile.username} (国家/地区: {profile.country})")
    
    print("\n>>> 3. 请求 inspiredby-mix 专属艺人电台 (以 Porter Robinson 为例)")
    try:
        token = await client.session.get_token()
        print("  ✓ 获取到 Access Token:", str(token)[:30] + "...")
        resp = await client.request(
            "GET",
            "https://spclient.wg.spotify.com/inspiredby-mix/v2/seed_to_playlist/spotify:artist:225ffGv4ehLeR67gyqy0jA",
            query={"response-format": "json"}
        )
        radio_data = resp.json
        print("  ✓ inspiredby-mix 响应成功!")
        print("  ✓ 返回总数:", radio_data.get("total"))
        items = radio_data.get("mediaItems", [])
        if items:
            radio_uri = items[0].get("uri")
            print("  ✓ 获取到电台歌单 URI:", radio_uri)
            # 通过 client 请求该歌单详情
            clean_pid = radio_uri.replace("spotify:playlist:", "")
            pl_resp = await client.request(
                "GET",
                f"https://api.spotify.com/v1/playlists/{clean_pid}"
            )
            pl_json = pl_resp.json
            print(f"  ✓ 电台标题: {pl_json.get('name')}")
            print(f"  ✓ 描述: {pl_json.get('description')}")
            images = pl_json.get("images", [])
            if images:
                print(f"  ✓ 服务端生成拼贴封面 URL: {images[0].get('url')}")
    except Exception as e:
        print("  ✗ 艺人电台请求失败:", e)

    print("\n>>> 4. 探索用户 Top 50 亲和力内容 (User Top Artists & Content)")
    try:
        from spotapi.stats import ListeningStats
        stats = ListeningStats(client)
        top_content = await stats.get(time_range="short_term", limit=10)
        print(f"  ✓ 成功获取当前用户短期最爱艺人列表 (共 {len(top_content.artists)} 位):")
        for i, art in enumerate(top_content.artists[:5], 1):
            print(f"    [{i}] {art.name} (URI: {art.uri})")
    except Exception as e:
        print("  ✗ Top Content 获取失败:", e)

    print("\n>>> 所有 SpotAPI 关键链路探测完成！")

if __name__ == "__main__":
    asyncio.run(test_home_feed_and_radio())
