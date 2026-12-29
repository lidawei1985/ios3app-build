# -*- coding: utf-8 -*-
"""iOS v1/feed 云端发布器（2026-10-30 立项：E 盘坏 → 本机发布链死 → 片库冻结 19 天）。

数据源 = lidawei1985/filmcollector-pages（云端 ci_auto 每日自动更新，schema 2.1，
  normal 38,210 条 / child，含 originalCategoryName —— 隔离字段齐）。
产出 = iOS 端契约（docs/DATA_CONTRACT.md）：
  v1/feed/{normal|child}/manifest.json + home.json + pN.json(500条/片)
  全部 FCVB1 加密（FCVB1 + 1B 保留 + 12B nonce + AES-256-GCM）。
目标仓 = filmcollector-pages-xingmu(normal) / filmcollector-pages-xinwu(child)。

用法（CI 内）: python scripts/ios_feed/build_ios_feed.py
环境变量: FC_VAULT_KEY(必填,32B 原始密钥的 base64) / GH_TOKEN(推仓用)
只写 v1/feed/<mode>/ 与 FEED_INFO.json —— 直播表/hero 等一律不碰（单写者纪律）。
"""
import base64
import json
import os
import sys
import time
import re
import urllib.parse
import difflib
import urllib.request

sys.stdout.reconfigure(encoding="utf-8", errors="replace")

SRC = "https://raw.githubusercontent.com/lidawei1985/filmcollector-pages/main/feed.{mode}.json"
TARGETS = {"normal": "filmcollector-pages-xingmu", "child": "filmcollector-pages-xinwu"}
PART_SIZE = 500
MAGIC = b"FCVB1"
TMDB_KEY = os.environ.get("TMDB_API_KEY", "")
# 星幕兜底成人词（老仓 scope=NORMAL 已过闸，这里是双保险；命中即弃）
ADULT_WORDS = ("伦理", "三级", "情色", "有码", "无码", "里番", "两性", "写真热舞")
# 儿童端专用加强词表(2026-10-30 污染实测提取):色情/软色情一律不得进心屋
PORNO_WORDS = ("巨乳", "骚", "内射", "操", "穴", "奸", "淫", "做爱", "口交", "肛", "萝莉控",
               "人妻", "熟女", "援助", "情色", "三级", "伦理", "有码", "无码", "里番", "18禁",
               "制服诱惑", "肉欲", "欲女", "春药", "偷情", "换妻", "群交", "自慰", "勃起")


def log(m):
    print(f"[{time.strftime('%H:%M:%S')}] {m}", flush=True)


def fetch(url):
    for i in range(3):
        try:
            req = urllib.request.Request(url, headers={"User-Agent": "fc-ios-feed/1.0"})
            with urllib.request.urlopen(req, timeout=300) as r:
                return r.read()
        except Exception as e:
            log(f"fetch retry {i+1}: {e}")
            time.sleep(10)
    raise SystemExit(f"下载失败: {url}")


def enc(key, plain: bytes) -> bytes:
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM
    nonce = os.urandom(12)
    return MAGIC + b"\x00" + nonce + AESGCM(key).encrypt(nonce, plain, None)


def convert(raw_item, mode):
    """老仓 schema2.1 条目 → iOS FeedItem 契约（docs/DATA_CONTRACT.md）。"""
    title = raw_item.get("name") or ""
    # 2026-10-30 P0：心屋 child 池实锤被采集源污染(头部片名含"极品巨乳/内射"等色情内容)。
    # 儿童端零容忍:child 模式用加强色情词表逐条剔除,normal 沿用原成人词兜底。
    blob = (raw_item.get("originalCategoryName") or "") + title + (raw_item.get("summary") or "")[:120]
    if mode == "normal" and any(w in blob for w in ADULT_WORDS):
        return None
    if mode == "child" and any(w in blob for w in PORNO_WORDS):
        return None
    poster = raw_item.get("poster") or raw_item.get("cover") or ""
    play_url = raw_item.get("playUrl") or ""
    cats = raw_item.get("canonicalCategories") or ([raw_item.get("canonicalCategory")] if raw_item.get("canonicalCategory") else [])
    return {
        "dedup_id": raw_item.get("dedupId") or raw_item.get("canonical_movie_id") or "",
        "title": title,
        "year": raw_item.get("year") or "",
        "directors": raw_item.get("directors") or [],
        "actors": raw_item.get("actors") or [],
        "summary": raw_item.get("summary") or "",
        "content_type": raw_item.get("contentType") or "movie",
        "is_adult": False,
        "playable": bool(raw_item.get("playable", bool(play_url))),
        "categories": {
            "normal": [raw_item.get("originalCategoryName")] if raw_item.get("originalCategoryName") else [],
            "canonical": [c for c in cats if c],
            "tags": raw_item.get("tags") or [],
        },
        "aggregate_category_id": raw_item.get("aggregateCategoryId") or "",
        "aggregate_category_name": raw_item.get("aggregateCategoryName") or "",
        "poster": {"url": poster, "thumb": raw_item.get("cover") or poster},
        "backdrop": {"url": poster, "thumb": poster},
        "quality_score": raw_item.get("quality_score") or 0,
        "origin": {
            "source_id": raw_item.get("sourceId") or "",
            "source_name": raw_item.get("sourceName") or "",
            "category": raw_item.get("originalCategoryName") or "",
        },
        "play": {
            "lines": ([{"name": raw_item.get("sourceName") or "主线", "url": play_url, "quality": "HD"}] if play_url else []),
            "default_line": 0,
            "default_url": play_url,
        },
    }


def build_mode(mode, key):
    log(f"== {mode} ==")
    data = json.loads(fetch(SRC.format(mode=mode)))
    items_raw = data.get("items", [])
    log(f"源条数 {len(items_raw)} (version {data.get('generated_at')})")
    items, dropped = [], 0
    for r in items_raw:
        c = convert(r, mode)
        if c is None:
            dropped += 1
        else:
            items.append(c)
    # 2026-12-02 修复「主视觉一个月不换」：上游采集链停摆使 generated_at 冻结在 11-01，
    # App 端 CatalogStore.syncAll 见 version 不变就 SKIP 全量同步 → 每日轮换的 40 张海报永远上不了屏。
    # version 追加构建日期：同日多次构建不变（不反复全量同步），跨日必变（每天拉一批新海报）。
    _src_ver = data.get("generated_at") or time.strftime("%Y-%m-%dT%H:%M:%S+00:00")
    version = _src_ver + "@" + time.strftime("%Y%m%d")
    total = len(items)
    log(f"转换后 {total} 条（隔离兜底剔除 {dropped}）")

    # manifest
    parts = [f"p{i}.json" for i in range(1, (total + PART_SIZE - 1) // PART_SIZE + 1)]
    manifest = {"ok": True, "mode": mode, "version": version, "count": total,
                "part_size": PART_SIZE, "parts": parts}
    out = {"v1/feed/%s/manifest.json" % mode: enc(key, json.dumps(manifest, ensure_ascii=False).encode())}

    # home.json（首屏轻量包）
    cat_count = {}
    for it in items:
        name = it["aggregate_category_name"] or "其他"
        cat_count[name] = cat_count.get(name, 0) + 1
    cats = sorted([{"id": "agg_" + n, "name": n, "count": c} for n, c in cat_count.items()],
                  key=lambda x: -x["count"])
    # 2026-10-30 主视觉硬标准（用户钦定）：高清横版大图 + 2026/近三年全网热门。
    # 根治路径：CMS 图床全是 270-400px 竖版小图，永远过不了 App 端 hero 高清红线
    # （PosterLoader.isKnownHDNetwork 只认 TMDB original / w780+，未知图床不冒充高清）。
    # → 近三年片逐条 TMDB 匹配，命中带横版 backdrop 的：poster/backdrop 换成 TMDB 原图
    #   （官方 1920px+ 横图，天然高清不模糊不竖屏），votes/rating 回填（真热门判据）。
    # → 同时修 posters 类型 bug：iOS 契约 FeedHome.posters=[FeedItem]，此前发 URL 字符串数组，
    #   home.json 在端上解析失败，主视觉只能吃陈旧兜底 —— 这就是"一直是最早那些"的根因。
    from concurrent.futures import ThreadPoolExecutor

    with_poster = [it for it in items if it["poster"]["url"]]
    head = sorted(with_poster, key=lambda x: -(x.get("quality_score") or 0))[:1000]

    def _norm(x):
        x = (x or "").lower()
        return re.sub(r"[\s:：\u00b7\-\u2014_()\uff08\uff09\u3001,\uff0c.\u3002!\uff01?\uff1f'\"\u201c\u201d\u2018\u2019\[\]\u3010\u3011*]+", "", x)

    def _year_ok(h2, year, is_tv):
        """TMDB 年份与源年份相差 <=1 才认（源年份缺失/为 0 时不校验）"""
        if not (year and str(year).isdigit() and int(year) >= 1950):
            return True
        d = h2.get("first_air_date") or "" if is_tv else h2.get("release_date") or ""
        if not d or not d[:4].isdigit():
            return False
        return abs(int(d[:4]) - int(year)) <= 1

    def _title_ok(nt, h2, thresh):
        """标题实质一致才算命中：防『决战』配到『勇敢者游戏：决战丛林』这类张冠李戴"""
        pool = [h2.get("title"), h2.get("original_title"),
                h2.get("name"), h2.get("original_name")]
        for c in pool:
            if c and _norm(c) == nt:
                return True
        for c in pool:
            c2 = _norm(c)
            if c2 and difflib.SequenceMatcher(None, nt, c2).ratio() >= thresh:
                return True
        return False

    def _tmdb_hit(title, year, is_tv, thresh=0.80):
        kind = "tv" if is_tv else "movie"
        q = urllib.parse.quote(title or "")
        if not q:
            return None
        url = (f"https://api.themoviedb.org/3/search/{kind}?api_key={TMDB_KEY}"
               f"&query={q}&language=zh-CN&include_adult=false")
        if year and str(year).isdigit() and int(year) >= 1950:
            url += ("&first_air_date_year=" + year) if is_tv else ("&year=" + year)
        nt = _norm(title)
        for _ in range(2):
            try:
                req = urllib.request.Request(url, headers={"User-Agent": "fc-ios-feed/1.0"})
                with urllib.request.urlopen(req, timeout=15) as r:
                    res = json.loads(r.read())
                for h2 in (res.get("results") or []):
                    if not h2.get("backdrop_path"):
                        continue
                    if not _title_ok(nt, h2, thresh):
                        continue
                    if not _year_ok(h2, year, is_tv):
                        continue
                    return h2
                return None
            except Exception as e:
                log(f"tmdb retry: {e}")
                time.sleep(3)
        return None

    hero_items = []
    if TMDB_KEY:
        if mode == "normal":
            cands = [it for it in items
                     if (it.get("year") or "") in ("2026", "2025", "2024")
                     and it.get("playable") and it.get("content_type") in ("movie", "tv")]
        else:
            # 儿童库年份缺失严重(大量 "0")、且以动漫为主——不卡年份不排动漫,
            # 全库逐条 TMDB 匹配(动漫按 TV 搜),保证心屋主视觉同样高清横版
            cands = [it for it in items
                     if it.get("playable") and it.get("content_type") in ("movie", "tv", "anime")]
        cands.sort(key=lambda x: -(x.get("quality_score") or 0))
        log(f"TMDB 匹配候选(近三年可播) {len(cands)}")

        def _run(thresh):
            out = []
            def _match(it):
                is_tv = it.get("content_type") in ("tv", "anime")
                hit = _tmdb_hit(it["title"], it.get("year"), is_tv, thresh)
                return None if hit is None else (it, hit)
            with ThreadPoolExecutor(8) as ex:
                for pair in ex.map(_match, cands[:400]):
                    if not pair:
                        continue
                    it, hit = pair
                    # 2026-12-29：image.tmdb.org 国内不可达（演员头像已全量改走此反代），
                    # 主视觉横版原图同样必须走阿里云纯透传 /tmdb，否则端上永远加载失败。
                    hd = ("http://120.26.233.93/tmdb?u="
                          "https://image.tmdb.org/t/p/original" + hit["backdrop_path"])
                    it["poster"] = {"url": hd, "thumb": hd}
                    it["backdrop"] = {"url": hd, "thumb": hd}
                    it["votes"] = hit.get("vote_count") or 0
                    it["rating"] = round(hit.get("vote_average") or 0, 1)
                    out.append(it)
            return out

        # 第一轮严格阈值 0.80（宁缺毋滥，图绝不能配错片）
        hero_items = _run(0.80)
        log(f"TMDB 严格命中(标题+年份校验): {len(hero_items)}")
        # 儿童库片名冷门/年份缺失，严格轮可能过少 -> 放宽到 0.62 补一轮
        if len(hero_items) < 12:
            more = _run(0.62)
            seen = {id(x) for x in hero_items}
            hero_items += [x for x in more if id(x) not in seen]
            log(f"TMDB 放宽后命中: {len(hero_items)}")

        # 2026-12-29 主人钦定主视觉口径：「不需要每日，起码要乱换一些，比如搜索最多的、
        # 排行最好的、当月播放量最高的这个意思」+「总是最新的 2026 新电影」+「门面必须高清」。
        # 旧口径全池按 votes 降序取前 40 → F1 那批老热片永久霸屏，首页一批海报用一辈子。
        # 新口径：**先在热榜池（TMDB votes + 站内 hits 真热度）里划出头部**，
        # 再按随机种子乱抽 60 张（当年新片保底 36 席，近两年热片补 24 席）——
        # 既保证「都是排行最好/播放搜索最高」的头部片，又每次构建换一批面孔，
        # 且 2026 新片始终占大头。App 端再从这 60 张里按会话随机抽 15 张轮播。
        def _heat(x):
            return (x.get("votes") or 0) + (x.get("hits") or 0) * 0.02
        hero_items.sort(key=lambda x: -_heat(x))
        import random
        cur_year = time.strftime("%Y")
        cur_hot = [x for x in hero_items if str(x.get("year") or "") == cur_year][:120]
        old_hot = [x for x in hero_items if str(x.get("year") or "") != cur_year][:120]
        rng = random.Random()
        n_cur = min(36, len(cur_hot))
        picked = rng.sample(cur_hot, n_cur)
        picked_ids = {id(x) for x in picked}
        rest = old_hot + [x for x in cur_hot if id(x) not in picked_ids]
        picked += rng.sample(rest, min(60 - len(picked), len(rest)))
        hero_items = picked
    else:
        log("!! 无 TMDB_API_KEY，主视觉退化为 head 前 40")

    home = {"ok": True, "mode": mode, "version": version, "total": total,
            "categories": cats[:40],
            "posters": hero_items if hero_items else head[:40],
            "pool": head[:500]}
    out["v1/feed/%s/home.json" % mode] = enc(key, json.dumps(home, ensure_ascii=False).encode())

    # 分片
    for idx, name in enumerate(parts):
        chunk = items[idx * PART_SIZE:(idx + 1) * PART_SIZE]
        part = {"ok": True, "mode": mode, "offset": idx * PART_SIZE, "total": total,
                "version": version, "items": chunk}
        out["v1/feed/%s/%s" % (mode, name)] = enc(key, json.dumps(part, ensure_ascii=False).encode())
    out["FEED_INFO.json"] = json.dumps(
        {"mode": mode, "version": version, "count": total,
         "built_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
         "builder": "ios3app-build/ios-feed.yml"}, ensure_ascii=False, indent=1).encode()
    log(f"{mode}: {len(parts)} 片, manifest/home + FEED_INFO")
    return out


def push(repo, files):
    """git clone --depth 1 → 覆盖 v1/feed/<mode>/ 与 FEED_INFO.json → commit push。"""
    import subprocess
    tok = os.environ["GH_TOKEN"]
    url = f"https://x-access-token:{tok}@github.com/lidawei1985/{repo}.git"
    tmp = f"/tmp/{repo}"
    subprocess.run(["rm", "-rf", tmp], check=True)
    subprocess.run(["git", "clone", "--depth", "1", url, tmp], cwd="/tmp", check=True)
    for cfg in [["git", "config", "user.email", "fc-ios-feed@ci"],
                ["git", "config", "user.name", "fc-ios-feed"]]:
        subprocess.run(cfg, cwd=tmp, check=True)
    changed = 0
    for rel, blob in files.items():
        p = os.path.join(tmp, rel)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        old = open(p, "rb").read() if os.path.exists(p) else None
        if old != blob:
            open(p, "wb").write(blob)
            changed += 1
    if changed == 0:
        log(f"{repo}: 无变化，跳过")
        return False
    subprocess.run(["git", "add", "-A"], cwd=tmp, check=True)
    subprocess.run(["git", "commit", "-m", f"ios-feed: v1/feed 云端发布 {time.strftime('%Y-%m-%d %H:%M')}"],
                   cwd=tmp, check=True)
    for attempt in range(3):
        r = subprocess.run(["git", "push", "origin", "HEAD:main"], cwd=tmp, capture_output=True, text=True)
        if r.returncode == 0:
            log(f"{repo}: 推送 OK（{changed} 文件变更）")
            return True
        log(f"push retry {attempt+1}: {r.stderr[-200:]}")
        subprocess.run(["git", "pull", "--rebase", "origin", "main"], cwd=tmp)
    raise SystemExit(f"{repo}: push 3 连败")


def main():
    key_b64 = os.environ.get("FC_VAULT_KEY", "")
    assert key_b64 and not key_b64.startswith("__"), "FC_VAULT_KEY 未注入"
    key = base64.b64decode(key_b64)
    assert len(key) == 32, f"密钥长度 {len(key)} != 32"
    only = sys.argv[1:] or list(TARGETS)
    for mode in only:
        files = build_mode(mode, key)
        push(TARGETS[mode], files)


if __name__ == "__main__":
    main()
