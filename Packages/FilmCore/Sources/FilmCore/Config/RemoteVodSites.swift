import Foundation

/// 远端点播源表（2026-11-17 建）——**根治「源表写死在包里，源站一死 App 就废」**。
///
/// 为什么要有这东西（伟哥原话：「补充好这些源量，不能因为死了就直接掉了源的数量，
/// 还要保障质量，起码要大部分都是秒播，找到解决关键性的问题和方法彻底解决」）：
///  - 旧做法：31 条点播源硬编码在 DefaultSites.swift 里。源站换域名/关站 → App 变成
///    「不出海报 / 点了放不了」的死应用；要修就得改代码 → 云构建 → 重新签名 → 重装，
///    一轮 40 分钟 + 一次验证码，而且 7 天后证书一过期又得再来一遍。
///  - 新做法：**源表放云端**（阿里云 `/ota/ios_vod_sources.json`），App 启动时静默拉一次，
///    落盘缓存；**每次冷启动强制回源拉取**（TTL 归零），改完云端 JSON 重启即刻生效。
///    包里那份硬编码清单退化为**兜底**（拉不到远端时照旧能用）。
///
/// 三个区（与 App 现有三套池子一一对应）：
///  - `mixed` → `DefaultSites.builtinMixedVodSources`（星幕/通用影视池，成人分类由 NavPolicy 浏览层拦）
///  - `child` → `DefaultSites.builtinChildVodSources`（心屋儿童池，分类正名单 + 禁全库流）
///  - `drama` → `DefaultSites.tvDramaSources`（电视剧独立通道，串行容灾切换）
///
/// 线程安全：NSLock；读取是**纯内存**（首帧装配时同步读缓存，绝不发网络请求阻塞 UI）。
public final class RemoteVodSites: @unchecked Sendable {

    public static let shared = RemoteVodSites()

    /// 源表地址：阿里云主源（国内实测 0.2~0.9s，与 UpdateChecker/直播源表同机同通道）。
    static let urls: [String] = [
        "http://120.26.233.93/ota/ios_vod_sources.json",
    ]

    static let bodyKey = "fc.remote.vodSites.v2"
    static let stampKey = "fc.remote.vodSites.v2.at"
    static let versionKey = "fc.remote.vodSites.v2.ver"

    /// 刷新间隔：0——每次冷启动都静默回源（后台、不阻塞首屏、失败沿用缓存）。
    /// 伟哥要求：改完云端 JSON 后「重启就能用」，不再等 6 小时 TTL 过期。
    static let ttl: TimeInterval = 0

    private struct Payload: Codable {
        struct Item: Codable {
            let key: String
            let name: String
            let api: String
            let type: Int?
            /// 云端实测档位（2026-12-13 新增）：`S` = 实测能搜到且分片能跑（活源），
            /// 其余（`A/B/X`…）= 死源或慢源，服务器已按实测速度沉到表尾。旧表没有该字段 → nil。
            let tier: String?
            /// 云端实测分片速度 KB/s（可空，仅用于诊断与排序）。
            let speedKB: Double?

            enum CodingKeys: String, CodingKey {
                case key, name, api, type, tier
                case speedKB = "speed_kbs"
            }
        }
        let version: String?
        let zones: [String: [Item]]
    }

    private let lock = NSLock()
    private var zones: [String: [TVBoxSite]] = [:]
    private var version: String = ""
    private var refreshing = false

    private init() {
        loadCache()
    }

    // MARK: - 读取（同步、纯内存）

    /// 某个区的远端源表；远端还没拉到过 → 返回 nil（调用方回落到包里硬编码清单）。
    public func sites(_ zone: String) -> [TVBoxSite]? {
        lock.lock(); defer { lock.unlock() }
        guard let arr = zones[zone], !arr.isEmpty else { return nil }
        return arr
    }

    /// 当前生效的源表版本（设置页/日志可显示，便于确认「远端到底生效了没」）。
    public var currentVersion: String {
        lock.lock(); defer { lock.unlock() }
        return version
    }

    /// 源表是否已从远端生效（false = 还在用包里兜底清单）。
    public var isRemoteActive: Bool {
        lock.lock(); defer { lock.unlock() }
        return !zones.isEmpty
    }

    // MARK: - 缓存

    private func loadCache() {
        let d = UserDefaults.standard
        guard let data = d.data(forKey: Self.bodyKey) else { return }
        apply(data, saveToDisk: false)
    }

    private func apply(_ data: Data, saveToDisk: Bool) {
        guard let p = try? JSONDecoder().decode(Payload.self, from: data) else { return }
        var built: [String: [TVBoxSite]] = [:]
        for (zone, items) in p.zones {
            var alive: [TVBoxSite] = []
            var resting: [TVBoxSite] = []
            for it in items {
                let key = it.key.trimmingCharacters(in: .whitespacesAndNewlines)
                let api = it.api.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !key.isEmpty, api.lowercased().hasPrefix("http") else { continue }
                let site = TVBoxSite(key: key, name: it.name, api: api, type: it.type ?? 1)
                // ★ 2026-12-13 死源不进候选池（主人：「源质量很差」「以前秒播现在很卡」「详情页一直加载」）。
                //   服务器实测 169 条底表里 63% 是死的（搜索超时 / 命中 0 / 分片拉不动），
                //   而详情页聚合与「换源」会把池子里每一条都试一遍 —— 一条死源 = 8~12s 干等，
                //   直接表现就是「详情页转圈、播放按钮出不来」。
                //   云端已把实测档位写进表里（S=活源，X=死源），这里只收 S；
                //   旧表没有 tier 字段 → 视为可用（兼容，不会因为缺字段把整区清空）。
                let tier = (it.tier ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                if tier.isEmpty || tier == "S" { alive.append(site) } else { resting.append(site) }
            }
            // 兜底：活源极少（云端刚测完一批全挂）时补回沉底源，绝不把整区清空成无源。
            var list = alive
            if list.count < 3 { list += resting }
            if !list.isEmpty { built[zone] = list }
        }
        guard !built.isEmpty else { return }
        lock.lock()
        zones = built
        version = p.version ?? ""
        lock.unlock()
        if saveToDisk {
            UserDefaults.standard.set(data, forKey: Self.bodyKey)
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.stampKey)
            UserDefaults.standard.set(version, forKey: Self.versionKey)
            // 让已装配的界面立刻换上新源表（远端通常比首帧晚 0.5~1s 到）
            NotificationCenter.default.post(name: .remoteVodSitesDidUpdate, object: nil)
        }
    }

    // MARK: - 刷新（后台、静默、失败沿用缓存）

    /// App 启动时调一次：不阻塞、不弹窗、失败静默（有缓存就用缓存）。
    public func bootstrap() {
        Task.detached(priority: .utility) { [weak self] in
            await self?.refreshIfStale()
        }
    }

    public func refreshIfStale() async {
        let last = UserDefaults.standard.double(forKey: Self.stampKey)
        if last > 0, Date().timeIntervalSince1970 - last < Self.ttl { return }   // 未过期
        await refresh()
    }

    /// 强制刷新（设置页「立即更新源表」可用）。
    public func refresh() async {
        lock.lock()
        if refreshing { lock.unlock(); return }
        refreshing = true
        lock.unlock()
        defer { lock.lock(); refreshing = false; lock.unlock() }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 8        // 源表是**启动期**请求：宁可用缓存，不许拖慢首屏
        cfg.timeoutIntervalForResource = 12
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }

        for u in Self.urls {
            guard let url = URL(string: u) else { continue }
            var req = URLRequest(url: url)
            req.setValue("xingmu-ios", forHTTPHeaderField: "X-Client")
            do {
                let (data, resp) = try await session.data(for: req)
                guard let http = resp as? HTTPURLResponse, http.statusCode == 200, !data.isEmpty else { continue }
                apply(data, saveToDisk: true)
                return
            } catch {
                continue          // 换下一个地址；全失败就继续用缓存
            }
        }
    }
}

public extension Notification.Name {
    /// 远端源表更新完成（TVBoxConfigStore 监听后刷新界面；改名/复用前先确认没人拿它做别的）。
    static let remoteVodSitesDidUpdate = Notification.Name("RemoteVodSitesDidUpdate")
}
