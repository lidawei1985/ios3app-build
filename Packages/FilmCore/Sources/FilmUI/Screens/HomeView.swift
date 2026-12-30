import SwiftUI
import FilmCore

/// 首页是否在**当前显示的 tab** 上（10-01 卡顿根修）。
///
/// 主视觉轮播的 5 秒定时器一旦开着，即使人已经切到「分类/搜索/我的」，
/// 首页这棵视图树仍活着：每 5 秒换一帧 → 触发一次取色广播 + 0.9 秒的整页渐变动画，
/// 动画期间 SwiftUI 每帧都要重算整页（含海报墙）→ 用户在别的页面点东西时被这段动画拖住。
/// 由 `MainTabView` 按当前 tab 写入，轮播据此停走。
private struct HomeTabActiveKey: EnvironmentKey { static let defaultValue: Bool = true }

extension EnvironmentValues {
    var homeTabActive: Bool {
        get { self[HomeTabActiveKey.self] }
        set { self[HomeTabActiveKey.self] = newValue }
    }
}

/// App 主框架：首页 / 分类 / 搜索 / 直播（可选）/ 我的。
/// 触控适配：大 Tab 图标 + 安全区域；直播 Tab 按产品档案显隐（心屋无直播）。
public struct MainTabView: View {
    let profile: ProductProfile
    @EnvironmentObject private var store: CatalogStore
    @EnvironmentObject private var library: UserLibrary
    @StateObject private var detailRouter = DetailRouter()
    @ObservedObject private var updater = UpdateChecker.shared
    @Environment(\.filmTheme) private var theme
    @State private var selection = 0
    /// 外观档位（跟随系统 / 深色 / 浅色）—— 2026-09-22 起不再锁死深色
    @AppStorage(AppearanceMode.storageKey) private var appearanceRaw = AppearanceMode.system.rawValue

    public init(profile: ProductProfile) {
        self.profile = profile
    }

    public var body: some View {
        let _ = MainThreadMark.set("主框架 body tab=\(selection)")
        TabView(selection: $selection) {
            NavigationStack {
                HomeView(profile: profile)
            }
            .tabItem { Label("首页", systemImage: "house.fill") }
            .tag(0)
            // 轮播只在首页可见时走（见 `homeTabActive` 注释）：切走即停，不再后台空转重绘
            .environment(\.homeTabActive, selection == 0)

            NavigationStack {
                CategoryBrowseView()
            }
            .tabItem { Label("分类", systemImage: "square.grid.2x2.fill") }
            .tag(1)

            NavigationStack {
                SearchView()
            }
            .tabItem { Label("搜索", systemImage: "magnifyingglass") }
            .tag(2)

            if let livePath = profile.liveM3UPath {
                NavigationStack {
                    LiveView(profile: profile, livePath: livePath)
                        .environment(\.colorScheme, .dark)   // 直播=视频层，恒定深色（不污染全局外观）
                }
                .tabItem { Label("直播", systemImage: "dot.radiowaves.left.and.right") }
                .tag(3)
            }

            NavigationStack {
                LibraryView()
            }
            .tabItem { Label("我的", systemImage: "person.crop.circle.fill") }
            .tag(4)
        }
        .tint(theme.accent)
        // 2026-12-29 主人钦定「起码能知道在更新」+「更新了什么版本详情这些该有的」：
        // 顶部更新进度条（版本/更新详情/大小/阶段/预计剩余），不弹窗、不跳网址。
        .overlay(alignment: .top) { UpdateProgressBanner() }
        .sheet(item: $detailRouter.item) { item in
            detailCardContent(item: item, router: detailRouter)
        }
        .environmentObject(detailRouter)
        .preferredColorScheme(AppearanceMode(rawValue: appearanceRaw)?.colorScheme)
        // 直播页点「返回」= 真退出：停播 + 跳回首页（防后台出声）
        .onReceive(NotificationCenter.default.publisher(for: .liveExitToHome)) { _ in
            selection = 0
        }
        // 直播页「去添加直播源」= 切到「我的」tab（LibraryView 收到后推设置页）
        .onReceive(NotificationCenter.default.publisher(for: .openAppSettings)) { _ in
            selection = 4
        }
        // v60：首页搜索入口 = 切到搜索 tab（搜索页已撤系统导航栏，不再 push）
        .onReceive(NotificationCenter.default.publisher(for: .openSearchTab)) { _ in
            selection = 2
        }
        // 设置页「加完直播源」= 直接切到直播 tab 看效果（心屋无直播 tab，忽略）
        // 用户报「直播添加以后也不知道怎么看」→ 加完必须直接带过去看，不让用户自己找
        .onReceive(NotificationCenter.default.publisher(for: .openLiveTab)) { _ in
            if profile.liveM3UPath != nil { selection = 3 }
        }
        // 57包（用户：「继续播放这个小横条有点烦人」）：底部迷你播放悬浮条整块移除。
        // 续播入口保留在首页「继续观看」货架（海报+进度条），不丢功能只去浮条。
    }

    // 57包：底部迷你播放悬浮条整块移除（用户：「继续播放这个小横条有点烦人」）。
    // 续播入口保留在首页「继续观看」货架（海报+进度条）。
}

/// 直播退出通知（LiveView → MainTabView 切回首页）。
extension Notification.Name {
    public static let liveExitToHome = Notification.Name("live.exitToHome")
    /// 打开设置（直播页空态/换源引导 → 我的 tab 内推设置页）。
    public static let openAppSettings = Notification.Name("app.openSettings")
    /// 跳到直播 tab（设置页添加直播源成功后 → 直接带用户去看）。
    public static let openLiveTab = Notification.Name("app.openLiveTab")
    /// v60：跳到搜索 tab（首页搜索入口改为切 tab，见 `HomeView.searchEntry`）。
    public static let openSearchTab = Notification.Name("app.openSearchTab")
}

/// 首页：hero 大图 → 继续观看 → 热门推荐 → 新片速递 → 分类快捷入口 → 片库统计。
public struct HomeView: View {
    let profile: ProductProfile
    @EnvironmentObject private var store: CatalogStore
    @EnvironmentObject private var library: UserLibrary
    @EnvironmentObject private var router: DetailRouter
    @Environment(\.filmTheme) private var theme

    public init(profile: ProductProfile) { self.profile = profile }

    /// 主视觉取色（整页背景跟着当前海报变色）。算法见 `HeroTint.swift`（自原型一比一移植）。
    @State private var heroPalette: HeroPalette = .fallback
    /// 屏宽（用于主视觉高度按比例算，避免 iPad/小屏比例走形）。
    @State private var screenWidth: CGFloat = 390

    /// 主视觉高度：原型 470pt @ 394pt 宽 → 屏宽 ×1.19，钳 400–560。
    private var heroHeight: CGFloat { max(400, min(560, screenWidth * 1.19)) }

    /// 整页背景（2026-09-23 四改·用户「下面完全没变化」根治）：
    /// ① **全页底色 = 落地色 deep×0.66** —— 不是只有上半截有颜色，整页（货架区也一样）都跟着海报取色；
    /// ② 顶部叠原型同款椭圆光晕 `radial-gradient(150% 72% at 50% -10%)`（SwiftUI RadialGradient 是正圆 →
    ///    圆 + Y 轴缩放得同款椭圆），62% 处就落到底色并保持不变 →
    ///    hero 落地雾带（同为 deep×0.66）无论滚到哪里都落在同色上，横线在结构上不可能出现。
    private var heroBackground: some View {
        let p = heroPalette
        let ground = p.deep.scaled(0.66).color
        return ZStack {
            ground
            GeometryReader { g in
                let rx = g.size.width * 1.5
                let ry = g.size.height * 0.72
                Circle()
                    .fill(RadialGradient(stops: [
                        .init(color: p.glow.alpha(0.70), location: 0.00),
                        .init(color: p.mid.alpha(0.86), location: 0.30),
                        .init(color: ground, location: 0.58),
                        .init(color: ground, location: 1.00)
                    ], center: .center, startRadius: 0, endRadius: rx))
                    .frame(width: rx * 2, height: rx * 2)
                    .scaleEffect(x: 1, y: ry / rx, anchor: .center)
                    .position(x: g.size.width / 2, y: -g.size.height * 0.10)
            }
        }
        .ignoresSafeArea()
        .animation(.easeInOut(duration: 0.9), value: heroPalette)
    }

    /// 大牌式搜索栏（2026-09-23 用户指令）：
    /// 一进首页就是一条通栏搜索胶囊（放大镜 + 提示词 + 「热搜」角标），点它进搜索页。
    /// v60（审计 C1 配套）：由 push `SearchView` 改为**切到搜索 tab** ——
    /// 搜索页撤掉系统导航栏后（横屏标题压输入框根治），push 进来会丢返回键；
    /// 且 tab 本身就是同一个搜索页，还省掉一份重复的页面状态/热搜计算。
    private var searchEntry: some View {
        Button {
            NotificationCenter.default.post(name: .openSearchTab, object: nil)
        } label: {
            HStack(spacing: 9) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(theme.textSecondary)
                Text("搜索片名 · 演员 · 导演")
                    .font(.system(size: 13))
                    .foregroundStyle(theme.textSecondary)
                Spacer(minLength: 0)
                Text("热搜")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(theme.textPrimary)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(theme.textPrimary.opacity(0.14), in: Capsule())
            }
            .padding(.horizontal, 14)
            .frame(height: 38)
            // 2026-09-23 用户两次点名：「货架背景颜色能不能透明化」「搜索框也跟可视化不一样是黑色条」
            // → v60（审计 B6 同口径）：白 0.10 平底换 `.clear` 玻璃档（底透+发丝边）。
            .filmGlass(cornerRadius: 999, tint: 0.07, strokeOpacity: 0.12, weight: .clear)
            .padding(.horizontal, 16)
        }
        .buttonStyle(.plain)
    }

    public var body: some View {
        let _ = MainThreadMark.set("首页 body")
        Group {
            switch store.phase {
            case .idle, .bootingFromHome:
                HomeSkeletonView()      // 大牌做法：骨架屏替代转圈（2026-09-22）
            case .failed(let msg):
                ErrorStateView(message: msg) { Task { await store.boot() } }
            case .ready, .syncing:
                content
            }
        }
        .background(heroBackground)
        .background(
            // 量一次屏宽（主视觉高度按比例；全铺时宽度=屏宽）
            GeometryReader { g in
                Color.clear
                    .onAppear { screenWidth = g.size.width }
                    .onChange(of: g.size.width) { _, w in if w > 0 { screenWidth = w } }
            }
        )
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // 顶部 LOGO 字标（奈飞式：加粗圆体 + 字距 + 主题色）
            ToolbarItem(placement: .principal) {
                Text(profile.logoName)
                    .font(.system(size: 21, weight: .heavy, design: .rounded))
                    .kerning(2.5)
                    .foregroundStyle(theme.accent)
                    .textCase(.uppercase)
            }
            // 右上角：观看历史 + 今天日期（X月X日·周X）+ 设置齿轮（大牌式右上功能区）
            // 60包（用户：「没有继续播放是不是少个历史按钮？」）：57包删掉迷你播放条后首页没有
            // 直达历史的入口 → 右上角补一个「历史」时钟按钮，一键进完整历史页（续播/删除/清空）。
            ToolbarItem(placement: .topBarTrailing) {
                HStack(spacing: 12) {
                    NavigationLink { HistoryView() } label: {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.body).foregroundStyle(theme.textPrimary)
                    }
                    Text(todayLabel).font(.caption).foregroundStyle(theme.textSecondary)
                    NavigationLink { SettingsView() } label: {
                        Image(systemName: "gearshape").font(.body).foregroundStyle(theme.textPrimary)
                    }
                }
            }
        }
    }

    private var todayLabel: String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日 EEE"
        return f.string(from: Date())
    }

    private var content: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 22) {
                // 2026-09-23 用户：「片库同步那个加载能不能隐藏 因为那个地方现在放搜索栏了」
                // → 顶部「片库同步中」进度条撤掉（首屏仍有骨架屏兜底，不丢反馈）。
                searchEntry                      // 大牌式搜索栏（2026-09-23 用户指令）
                channelNav                       // 顶部频道导航（大牌式：推荐 + 聚合分类横滑）
                if !shelvesCache.hero.isEmpty {
                    // 主视觉：全铺 + 整页背景跟着海报取色 + 左右键 + 衬线标题
                    // （2026-09-23 用户钦定搬真机：原型 `home_proto.html` 用户看过并点头）
                    HeroCarousel(items: shelvesCache.hero,
                                 logoName: profile.logoName,
                                 height: heroHeight,
                                 palette: $heroPalette)
                }
                // 「继续观看」必须等主视觉就位再出现（2026-09-23 用户：「打开APP继续观看直接三个
                // 明晃晃的出现在搜索栏下方 主页加载出来才消失」）：货架计算是后台异步的，主视觉
                // 未就位时若先画本行，会顶在搜索栏下方闪一下又跳走 → 以 hero 就位为本行的出现条件。
                if !shelvesCache.hero.isEmpty && !library.history.isEmpty { continueWatchingRail }
                // 货架计划由 HomePolicy 统一给出（名称 = 内容口径），逐排渲染。
                // 2026-09-23 用户：「我不管几个货架都行但是你要按照货架名称给出对应的片啊！」
                ForEach(Array(shelvesCache.rails.enumerated()), id: \.offset) { _, rail in
                    PosterRail(title: rail.title, items: rail.items)
                }
            }
            .padding(.vertical, 8)
        }
        .refreshable { await store.syncAll(force: true) }   // 用户下拉=明确要最新，强制全量
        // 货架缓存重建：catalog 赋值（boot/sync/快照兜底，低频）才触发；主线程零全量计算（34包）
        .onReceive(store.$catalog) { _ in
            rebuildNavGroups()
            Task { await rebuildShelves() }
        }
        // 2026-12-30：主视觉候选池（home.json.posters）异步到达后要重算货架 —— 旧实现只监听 $catalog，
        // heroFromHome 晚到（boot 里独立拉取）时首页不会重建 → 永远显示包内固定 25 张老门面。
        .onReceive(store.$heroFromHome) { _ in
            Task { await rebuildShelves() }
        }
        .onAppear {
            rebuildNavGroups()
            // v77：先把**上次的磁盘缓存**读出来上屏（纯读盘 + 解码，几十毫秒；不碰全量计算）。
            //   这是「打开 APP 立刻滑就卡」的正解：先有内容可滑，把 1.5s 的重活推到用户不抢主线程之后。
            if shelvesCache.hero.isEmpty,
               let c = loadShelvesCache(mode: TVBoxConfigStore.currentProductMode()) {
                shelvesCache = c
                LiveDiag.write("首页·货架缓存命中(上屏) hero=\(c.hero.count) rails=\(c.rails.count)")
            }
            if shelvesCache.hero.isEmpty, !store.catalog.items.isEmpty {
                Task { await rebuildShelves() }
            }
        }
    }

    // MARK: - 区块

    /// 顶部频道导航：**榜单 → 推荐 →（星幕专属「电视剧」）→ 聚合分类横滑 → 全部分类**。
    ///
    /// 2026-09-23 用户指令：「我还有分类这个顺序我觉得也不对啊 第一个不应该是榜单吗？第二个是推荐啊」
    /// → 榜单从第四格提到首格（大牌惯例也是榜单打头），推荐紧随其后。
    /// 2026-09-24 用户指令：分类后面的数字难看，去掉。
    private var channelNav: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 8) {
                // ① 榜单（大牌标配：热播/高分/新片三榜）—— 用户钦定排第一。
                NavigationLink { TopListView() } label: {
                    chipLabel("榜单", isActive: false)
                }
                .buttonStyle(.plain)
                // ② 推荐（首页本页 = 当前选中态，故 isActive: true）。
                channelChip("推荐", isActive: true, destination: nil)
                // ③ 电视剧（星幕专属独立通道，自家片库优先）。
                if profile.mode == "normal" {
                    NavigationLink { TVSeriesView() } label: {
                        chipLabel("电视剧", isActive: false)
                    }
                    .buttonStyle(.plain)
                }
                // ④ 聚合分类（归并后大类，按条目数降序全量展示，不截断）。
                ForEach(navGroups) { g in
                    channelChip(g.title, isActive: false,
                                destination: CategoryBrowseView(initialGroup: g.id))
                }
                if store.catalog.categories.count > 0 {
                    NavigationLink { CategoryIndexView() } label: {
                        chipLabel("全部分类", isActive: false)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
        }
    }

    /// 导航大类缓存（10-01 卡顿根修）：原为计算属性，body 每次求值都要
    /// `NavCatalog.groups(...)` + filter + sort，并顺带读一次产品档位；改缓存后只在目录变化时算。
    @State private var navGroupsCache: [NavCatalog.Group] = []

    /// 导航用大类：归并后按条目数降序（热门在前），全量不截断。
    private var navGroups: [NavCatalog.Group] { navGroupsCache }

    private func rebuildNavGroups() {
        let g = NavCatalog.groups(categories: store.catalog.categories,
                                  mode: TVBoxConfigStore.currentProductMode())
            .filter { $0.count > 0 }
        // 2026-09-23 用户：「分类里居然弄出两个电视剧！」——星幕顶部已有「电视剧」独立通道
        // （TVSeriesView，自家片库优先），归并大类里若再列一次就是同屏两个同名入口 → normal 端剔除。
        // 其他端（心屋/成人端）没有独立通道，保持原样。
        let deduped = profile.mode == "normal" ? g.filter { $0.title != "电视剧" } : g
        navGroupsCache = deduped.sorted { $0.count > $1.count }
    }

    @ViewBuilder
    private func channelChip(_ name: String, isActive: Bool,
                             destination: CategoryBrowseView?) -> some View {
        Group {
            if let destination {
                NavigationLink { destination } label: { chipLabel(name, isActive: isActive) }
                    .buttonStyle(.plain)
            } else {
                chipLabel(name, isActive: isActive)
            }
        }
    }

    private func chipLabel(_ name: String, isActive: Bool) -> some View {
        Text(name).font(.subheadline.weight(isActive ? .bold : .medium)).lineLimit(1)
            .padding(.horizontal, 14).padding(.vertical, 8)
            // 2026-09-23 用户钦定：分类胶囊玻璃化，**选中态也是玻璃**（white .22 + 亮边，不要白底）
            .background {
                if isActive {
                    Capsule().fill(.white.opacity(0.22))
                        .overlay(Capsule().stroke(.white.opacity(0.36), lineWidth: 1))
                } else {
                    Capsule().fill(.white.opacity(0.09))
                }
            }
            .foregroundStyle(isActive ? Color.white : theme.textPrimary)
    }

    // MARK: - 货架统一计算（口径全部下沉到 HomePolicy，本处只做「取片 + 去重 + 截断」）

    /// 首页全部货架一次性计算（2026-09-23 重写）：
    /// 1) 选片口径（热门=真热度、高分=真评分、电影/电视剧=内容类型）统一在 `HomePolicy`，
    ///    与 `scripts/check_home_shelves.py` 机检脚本逐字对齐；
    /// 2) 跨货架去重按**系列键**（同剧不同季、同片不同语言/画质版本只出一部）；
    /// 3) 主视觉 15 部，仅电影/电视剧，排除动漫与黑名单。
    private struct HomeShelves {
        var hero: [FeedItem] = []
        var rails: [(title: String, items: [FeedItem])] = []
        /// 产出本结果时的**目录条目数**（v77）：冷启动目录会「先小后大」（内置包 → 磁盘快照
        /// → 全量同步），用它挡住「小目录结果覆盖大目录结果」造成的首屏闪劣化。
        var n: Int = 0
        /// 产出本结果时的**产品模式**（v77）：换模式后旧内容一律作废（不同模式的目录规模本来就不同）。
        var mode: String = ""
        /// 产出本结果时的**目录数据版本**（2026-10-11）：护栏从「比条目数」升级为
        /// 「比换代」——治理合法缩容（89,817→73,969）曾被旧护栏误判成「中间态」永久丢弃，
        /// 已下架条目（音乐夏令营占位图）因此永远钉在首页货架（真机 livediag 四次实锤）。
        var feedVer: String = ""
    }

    /// 货架缓存（34包）：原 shelves 是计算属性——每次 body 求值都对 13 万条全量 filter+sort，
    /// 且 syncing 进度每次刷新都重算 → 启动后持续卡。改为 catalog 变化时后台算一次缓存。
    @State private var shelvesCache = HomeShelves()

    // MARK: - v77 货架持久化缓存（首屏秒上屏，不等全量计算）

    /// 磁盘上的货架结果（只存结果，不存算法）。
    ///
    /// **为什么必须做**：iOS 端目录是全量 8.9 万条，`computeShelves` 是纯 CPU +
    /// 百万级堆分配，会**把主线程一起拖住 ~1.5s**（黑匣子实测 `主线程·卡 1500ms
    /// 并发重活=货架计算`）—— 主人两轮反馈「打开 APP 立刻滑就卡」正是撞上这段冻结。
    /// 而货架结果只有 ~200 条（hero 15 + 8 排 × ~20），落盘只有几百 KB：
    /// **冷启动直接读缓存上屏**（纯读盘 + 解码，几十毫秒；**不是** 0ms），
    /// 重算推迟到用户不再抢主线程之后，算完静默替换。
    ///
    /// 编码用**原生 JSONEncoder/Decoder**（**不带** FilmJSON 的 snake_case 转换）——
    /// 两侧都不做键名转换，读写的键就是同一个 `CodingKeys.stringValue`，**天然互逆**，
    /// 不会有 v76.2 那种「编码/解码不互逆」的坑。
    private struct ShelvesCacheFile: Codable {
        var v: Int = 1
        var mode: String = ""
        var savedAt: Date = Date()
        var n: Int = 0
        /// 产出本结果时的目录数据版本（2026-10-11 护栏换代判据；旧文件无此键 → 解码得 ""，
        /// 恰好触发「换代放行」完成一次自愈重建）。
        var feedVer: String = ""
        var hero: [FeedItem] = []
        var rails: [Rail] = []
        struct Rail: Codable {
            var title: String
            var items: [FeedItem]
        }
    }

    private static var shelvesCacheURL: URL {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return d.appendingPathComponent("shelves_cache.json")
    }

    /// 读缓存：版本/模式不符或内容为空一律当「没有」，绝不拿错数据上屏。
    private func loadShelvesCache(mode: String) -> HomeShelves? {
        guard let data = try? Data(contentsOf: Self.shelvesCacheURL),
              let c = try? JSONDecoder().decode(ShelvesCacheFile.self, from: data),
              c.v == 1, c.mode == mode, !c.hero.isEmpty else { return nil }
        var s = HomeShelves()
        s.hero = c.hero
        s.rails = c.rails.map { (title: $0.title, items: $0.items) }
        s.n = c.n
        s.mode = c.mode
        s.feedVer = c.feedVer
        return s
    }

    /// 写缓存：由**主线程在护栏之后**甩到后台执行（不碰主线程）。
    /// 模式/目录规模直接取 `s` 自带的两项，避免「文件里写的」和「结果里记的」两处不一致。
    private static func writeShelvesCache(_ s: HomeShelves) {
        let c = ShelvesCacheFile(mode: s.mode, n: s.n, feedVer: s.feedVer, hero: s.hero,
                                 rails: s.rails.map { ShelvesCacheFile.Rail(title: $0.title, items: $0.items) })
        guard let data = try? JSONEncoder().encode(c) else { return }
        try? data.write(to: shelvesCacheURL, options: .atomic)
        LiveDiag.write("首页·货架缓存已写 \(data.count)B hero=\(s.hero.count) rails=\(s.rails.count) n=\(s.n)")
    }
    /// 货架计算任务（10-01 卡顿根修）。
    ///
    /// 旧实现的**三个叠加错误**（用户报「主页出现慢 + 点东西半天没反应」的头号根因）：
    ///  ① `store.$catalog` 在启动期要变 4 次（主件上屏 / 续件合并 / 磁盘快照升级 / 全量同步完成），
    ///     每次都**新起一个**计算任务，旧任务**不取消** → 4 个数秒级的 13 万条扫描**并发**跑；
    ///  ② 优先级用 `.userInitiated`（高）→ 直接跟主线程抢核，主线程被饿死，点击排队几百毫秒到几秒；
    ///  ③ 无去抖：中间态目录（只有几千条）也算一遍，白烧 CPU。
    /// 新实现：**取消旧的 + 0.35s 去抖（只认最后一次目录）+ 降到 .utility（不抢交互的核）**。
    @State private var shelfTask: Task<HomeShelves, Never>?

    private func rebuildShelves() async {
        let items = store.catalog.items
        let cats = store.catalog.categories
        let liveHero = store.heroFromHome
        let mode = TVBoxConfigStore.currentProductMode()
        // 2026-10-11 护栏换代判据的三个输入（主线程取快照，传值进后台任务）：
        // 目录数据版本 + 台账源数（判断「这是不是全量级目录」，home.json 首屏池只有 500 条）
        let feedVer = store.ledger.version ?? ""
        let srcCount = store.ledger.sourceCount
        shelfTask?.cancel()
        let t0 = Date()
        // v77：首屏**已经有内容可滑**吗（缓存命中 / 上次算完的结果，且是同一模式的）。
        //   有 → 这次重算再往后放（1.6s），让「打开 APP 立刻滑」的窗口里一点重活都没有；
        //   没有（首次安装 / 刚换模式）→ 仍然 350ms 就去算，不能让首屏一直空着。
        let hadContent = !shelvesCache.hero.isEmpty && shelvesCache.mode == mode
        MainThreadMark.set("货架计算 n=\(items.count)")
        let task = Task.detached(priority: .utility) { () -> HomeShelves in
            // 去抖：启动/同步期目录会连续变好几次，只认最后一次
            try? await Task.sleep(nanoseconds: hadContent ? 1_600_000_000 : 350_000_000)
            guard !Task.isCancelled else { return HomeShelves() }
            // v76.3：告诉看门狗「此刻后台在跑重活」。9 万条全量货架计算是纯 CPU + 百万级
            // 堆分配，会把主线程一起拖住（v76.2 实测主线程卡 9029ms ≈ 本段 9494ms）——
            // 有了这个标记，黑匣子里那条「卡 Nms」能直接对上责任重活，不必再靠推测。
            HeavyWork.begin("货架计算")
            defer { HeavyWork.end() }
            var (s, perf) = Self.computeShelves(items: items, categories: cats, mode: mode,
                                                liveHero: liveHero)
            s.feedVer = feedVer
            // v76：货架计算耗时进黑匣子（items 规模 × 计算时长，判断是否需要再瘦身）
            // v76.3：追加**排名 + 头一部片名** —— 性能优化后要能一眼核对「片子有没有变」，
            //   不必再靠截图比对（本行就是「零语义变更」的现场证据）。
            // v76.4：追加**分段耗时**（可用池 / 主视觉 / 每排）—— 2.1s 里还剩谁，一眼定位。
            let sig = s.rails.map { "\($0.title):\($0.items.first?.title ?? "-")" }.joined(separator: "|")
            let heroSig = s.hero.prefix(3).map { $0.title }.joined(separator: "|")
            LiveDiag.write("首页·货架计算 \(Int(-t0.timeIntervalSinceNow * 1000))ms items=\(items.count) rails=\(s.rails.count) hero=\(s.hero.count) hero头=\(heroSig) 排=[\(sig)]")
            LiveDiag.write("首页·货架分段 \(perf)")
            return s
        }
        shelfTask = task
        let s = await task.value
        guard !Task.isCancelled, !s.hero.isEmpty || !s.rails.isEmpty else { return }
        // ★ v77 护栏：**不许用「更小的目录」算出的结果去覆盖已有的更好内容**。
        //   冷启动目录是先小后大的（内置包几百条 → 磁盘快照 → 全量同步 8.9 万），
        //   若中途先算出「小目录版本」就替换，首屏会从「缓存的好货架」闪成「小目录的差货架」。
        //   ★ 2026-10-11 根修（真机 livediag 四次实锤）：只比条目数会把「治理合法缩容」
        //   （89,817→73,969，每次全量同步完成后的真全量目录）误判成中间态永久丢弃 ——
        //   新货架每次都算对了又被丢，已下架条目（音乐夏令营占位图）永远钉在首页。
        //   判据升级为「换代放行」：
        //     · 放行 = 本次结果来自「全量级目录」（条数 ≥ 台账源数 90%，挡掉 home.json
        //       首屏 500 条池 / 内嵌 2 万条档）且其数据版本 == 最近一次成功全量同步的版本
        //       （挡掉内嵌档）且与缓存**不同代**（缓存还是旧版本算的，含旧库已下架条目）；
        //     · 同代里更小（合并中间态）或非全量级 → 照旧丢弃，闪劣化防护原样保留。
        //   旧缓存文件无 feedVer（解码得 ""）→ 首次重算必然「换代」→ 自愈重建一次。
        if !shelvesCache.hero.isEmpty, s.mode == shelvesCache.mode, s.n < shelvesCache.n {
            let lastVer = CatalogStore.lastFullSyncVersion
            let fullOK = !s.feedVer.isEmpty
                && s.feedVer == (lastVer ?? "\0")
                && (srcCount <= 0 || s.n >= srcCount * 9 / 10)
            let sameGeneration = shelvesCache.feedVer == s.feedVer
            if !fullOK || sameGeneration {
                LiveDiag.write("首页·货架丢弃(目录更小 \(s.n) < \(shelvesCache.n) ver=\(s.feedVer)) 保留屏上内容")
                return
            }
            LiveDiag.write("首页·货架换代放行(缩容 \(s.n) < \(shelvesCache.n) ver=\(s.feedVer))")
        }
        MainThreadMark.set("货架上屏 rails=\(s.rails.count) hero=\(s.hero.count)")
        shelvesCache = s
        MainThreadMark.set("缓存已换(渲染交给 SwiftUI)")
        LiveDiag.write("首页·货架上屏 rails=\(s.rails.count) hero=\(s.hero.count)")
        // ★ v77 落盘（下次冷启动直接读它上屏，不必等全量计算）：必须在**护栏之后**——
        //   否则被丢弃的「小目录结果」已经把缓存文件覆盖了，下次冷启动读到的就是劣化版本。
        //   编码 JSON 有几十毫秒开销，甩给后台线程做，主线程一点不占（本处已不持有 self）。
        Task.detached(priority: .background) { HomeView.writeShelvesCache(s) }
        // 首屏海报预热：主视觉 15 张先进缓存，滑到即显（34包）
        PosterLoader.shared.prefetch(s.hero.compactMap { $0.bestPosterURL?.absoluteString })
        MainThreadMark.set("海报预热完成(15张)")
    }

    /// v76.4：返回值多带一份**分段耗时签名**（进黑匣子用，判断剩余卡顿到底花在哪段）。
    private static func computeShelves(items allItems: [FeedItem],
                                       categories allCats: [FeedCategoryStat],
                                       mode: String,
                                       liveHero: [FeedItem] = []) -> (HomeShelves, String) {
        var out = HomeShelves()
        out.n = allItems.count          // v77：把「产出本结果的目录规模」一起带出去（用于护栏）
        out.mode = mode
        var used = Set<String>()
        let perfT0 = Date()
        // 消费式取片：同一系列键在首页只出现一次（同剧不同季/不同版本不重复占位）
        func take(_ items: [FeedItem], _ n: Int) -> [FeedItem] {
            var arr: [FeedItem] = []
            for it in items where arr.count < n {
                if used.insert(HomePolicy.seriesKey(it)).inserted { arr.append(it) }
            }
            return arr
        }

        // 主视觉轮播：仅电影/电视剧，排除动漫/黑名单；**只收高清**（铁律见下），层内
        // 按近 3 年真热门优先、年份新→旧兜次序（否则纯按年份会让冷门新剧霸屏）。
        //
        // 2026-10-03 主人钦定门面四条：「保持高清 / 最新 / **能播放** / 不使用低质量」；
        // 2026-10-04 升级为铁律：「不是高清禁止上主视觉 这个亘古不变」——15 张轮换让位于高清。
        // 「最新 + 真热度」原本就有（近 3 年 + votes≥500），本条补齐另外两条的硬约束：
        //   · **能播放**：`isPlayable` —— 点了播不了的片不配站在门面上（原实现没查这条）；
        //   · **不使用低质量**：海报必须「包内高清素材」或「已知高清网络图源」
        //     （见 `PosterLoader.isHighRes`）。光有 URL 不代表高清 —— feed 里大量 CMS 图床
        //     实测仅 270px（台账原文：「img.bfzypic.com 仅 270px，用户红线 hero≥1280 高清」）。
        //
        // ★★ 铁律（主人钦定 2026-10-04）：「不是高清禁止上主视觉 这个亘古不变」——
        //   高清是主视觉的**硬闸门**，不是优先项：任何非高清图（CMS 图床 270px 等）
        //   **永久没有资格**上门面。高清不足 15 张就少放几张，绝不用「有图/保底」层凑数。
        //   （旧写法「热门打头 + 有图/保底兜底」正是非高清混上门面的根源，已废。）
        //   层内排序仍按 v64 口径：真热门优先（HeatIndex 回填后包内 25 张高清
        //   恰好覆盖真热门 top15，沙丘2/死侍与金刚狼/长安的荔枝会自然浮头），
        //   其余按年份新→旧；同片异译由 `take` 按剧名去重。
        // ★ v76.3（2026-10-05）：全量目录「可用池」**只过滤一次**。
        //
        // 旧写法：`heroBase` 扫一遍全量 + 下面每个货架 `HomePolicy.rank(pool: allItems)`
        // 又各自 `filter { allowsOnHome }` 一遍 ⇒ 9 万条 × (1 + 8 排) = 近 80 万次
        // 重复判定，每次都含逐条 `isAnime`（原实现还要分配数组）与 `URL(string:)` 解析。
        // 真机实测这一项就是「全量货架计算 9494ms」里的主要部分（详见 HomePolicy 注释）。
        // 结果是**逐条等价**的：`allowsOnHome` 是纯函数，过滤一次与过滤 N 次同值。
        let cur = HomePolicy.currentYear()
        let usable = allItems.filter { HomePolicy.allowsOnHome($0, mode: mode) }
        let perfT1 = Date()
        guard !Task.isCancelled else { return (out, "可用池=\(Int(perfT1.timeIntervalSince(perfT0) * 1000))ms(中途取消)") }
        // ★★ v76.5（2026-10-05）：**装饰只做一次，各排复用**。
        //   v76.3 只把 `allowsOnHome` 从「每排一次」降为「全量一次」，但 `decorate`
        //   （把每条的有效年份/热度/评分**现算**一遍存进 `Ranked`）仍然每排各来一遍
        //   ⇒ 8 排 × 8.7 万条 = 约 70 万次 `effectiveYear`（内含 `year.prefix(4)` 字符串
        //   切片 + `Int()` 解析）+ 70 万次结构体构造/数组分配。这就是 v76.4 真机分段里
        //   「各排合计 831ms」的主成本项。装饰是纯函数，算一次共用 ⇒ 结果逐条等价。
        let decorated = HomePolicy.decorate(usable, cur: cur)
        let perfT1b = Date()
        let heroBase = usable.filter { $0.contentType == "movie" || $0.contentType == "tv" }
        // 纯静态判据：只读包内高清清单 + URL 形态，可在后台线程直接调（本函数跑在 detached 里）
        let heroHD = heroBase.filter { $0.isPlayable && PosterLoader.isHighRes($0.bestPosterURL) }
        /// 层内排序：近 3 年真热门优先，其余按年份新→旧补齐（两段相加，由 `take` 按剧集去重）。
        func heroRank(_ pool: [FeedItem]) -> [FeedItem] {
            var ranked = pool.filter {
                HomePolicy.effectiveYear($0, cur: cur) >= cur - 2 && HomePolicy.votes($0) >= 500
            }.sorted { HomePolicy.votes($0) > HomePolicy.votes($1) }
            ranked += pool.sorted { HomePolicy.effectiveYear($0, cur: cur) > HomePolicy.effectiveYear($1, cur: cur) }
            return ranked
        }
        // 2026-12-29 主人钦定主视觉口径：「一直没变换过，不需要每日，起码要乱换一些，
        // 比如搜索最多的、排行最好的、当月播放量最高的这个意思」+「总是最新的新电影」+
        // 「主视觉门面必须高清，不是高清禁止上主视觉」。
        // 旧实现只从包内 25 张固定高清清单按 votes 取前 15 → F1 那批永久霸屏。
        // 新实现：以云端 `home.json.posters`（每日热榜乱序池，当年新片占大头、TMDB 实测
        // 1920px+ 横版原图）为候选，同样过「能播 + 高清」硬闸门；按真热度
        // （votes 评分人数 + hits 站内点击 + rating）取热榜头部 40，再**按会话随机打乱**
        // 抽 15 张 → 「排行最好/搜索最多里乱换」，每次冷启都换一批，且绝不放低质量图。
        func heroHeat(_ it: FeedItem) -> Double {
            Double(it.votes ?? 0) + Double(it.hits ?? 0) * 0.02 + Double(it.rating ?? 0) * 500
        }
        func pickHero() -> [FeedItem] {
            let liveHD = liveHero.filter { $0.isPlayable && PosterLoader.isHighRes($0.bestPosterURL) }
            let byHeat = liveHD.sorted { heroHeat($0) > heroHeat($1) }
            let year = HomePolicy.currentYear()
            let newHot = byHeat.filter { HomePolicy.effectiveYear($0, cur: year) >= year }
            let prevHot = byHeat.filter { HomePolicy.effectiveYear($0, cur: year) < year }
            // 始终有新片：当年高热度新片保底 10 席（热榜头部里随机换脸，不钉死同一批）；
            // 其余 5 席由近两年热榜补齐。
            // ★ 2026-12-30（主人真机复测「第一主视觉海报还是没变」）：12-29 版把「当年最热第一名」
            //   **钉死在第 0 位**（newHot.first 每次强制 insert 回首位）→ 无论怎么随机，第一帧永远同一部。
            //   现改为：门面第一帧也从「当年热榜头部 8 张」里随机抽（每次冷启都可能换），
            //   不再有永久门面脸；整排 15 张仍全部来自热榜 + 高清可播硬闸门。
            var newPicked = Array(newHot.prefix(30))
            newPicked.shuffle()
            var picked = Array(newPicked.prefix(10))
            var prevPicked = Array(prevHot.prefix(24))
            prevPicked.shuffle()
            picked += prevPicked
            // 动态池不足 15 张才回退包内固定高清池（同样只收高清可播，绝不用糊图凑数）
            if picked.count < 15 { picked += heroRank(heroHD) }
            let headPool = Array(newHot.prefix(8))
            if let head = headPool.randomElement() {
                picked.removeAll { $0.dedupId == head.dedupId }
                picked.insert(head, at: 0)
            }
            return picked
        }
        // 只有高清有资格上门面；不足 15 张宁少不凑
        out.hero = take(pickHero(), 15)
        let perfT2 = Date()

        // 主题货架：名字与口径由 HomePolicy 定义；不足最小条数不成排（避免空排）
        var railMs: [String] = []
        for spec in HomePolicy.shelves(forMode: mode) {
            // 每个货架之间留一个取消检查点：13 万条排序一轮就是几百毫秒，
            // 目录已被更新的话没必要继续烧 CPU（用户点东西要等这些活让出核）
            if Task.isCancelled {
                return (out, "可用池=\(Int(perfT1.timeIntervalSince(perfT0) * 1000))ms hero=\(Int(perfT2.timeIntervalSince(perfT1) * 1000))ms(中途取消)")
            }
            let tb = Date()
            let ranked = HomePolicy.rank(spec.rule, decorated: decorated, mode: mode, cur: cur)
            let picked = take(ranked, HomePolicy.shelfSize)
            railMs.append("\(spec.title)=\(Int(-tb.timeIntervalSinceNow * 1000))ms")
            if picked.count >= HomePolicy.minShelfItems {
                out.rails.append((title: spec.title, items: picked))
            }
        }
        let perfT3 = Date()
        let perf = "可用池=\(Int(perfT1.timeIntervalSince(perfT0) * 1000))ms" +
            " 装饰=\(Int(perfT1b.timeIntervalSince(perfT1) * 1000))ms" +
            " hero=\(Int(perfT2.timeIntervalSince(perfT1b) * 1000))ms" +
            " 各排=[\(railMs.joined(separator: " "))]" +
            " 取片合计=\(Int(perfT3.timeIntervalSince(perfT2) * 1000))ms n=\(usable.count)"
        return (out, perf)
    }

    /// 继续观看：海报 + 底部观看进度条（大牌式续播识别）。
    private var continueWatchingRail: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("继续观看").font(.headline).foregroundStyle(theme.textPrimary)
                .padding(.horizontal, 16)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 10) {
                    ForEach(Array(library.history.prefix(20).enumerated()), id: \.element.id) { i, entry in
                        // ★ 2026-10-04（主人「只要是继续观看里的海报点一下就直接播放了」）：
                        //   撤销 10-02 的直接续播：点海报 = 只弹详情卡（与全站海报口径一致），
                        //   播不播、用哪个源，主人在详情卡里自己定。
                        Button { router.open(entry.item, from: "continue#\(i)") } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                PosterImage(urlString: entry.item.bestPosterURL?.absoluteString)
                                    .frame(width: 108, height: 160)
                                    .cornerRadius(10)
                                    .overlay(alignment: .bottom) {
                                        GeometryReader { geo in
                                            ZStack(alignment: .leading) {
                                                Rectangle().fill(.white.opacity(0.25))
                                                Rectangle().fill(theme.accent)
                                                    .frame(width: geo.size.width * min(1, entry.progressSeconds / max(entry.durationSeconds, 1)))
                                            }
                                        }
                                        .frame(height: 3)
                                        .clipShape(Capsule())
                                        .padding(.horizontal, 6).padding(.bottom, 6)
                                    }
                                Text(entry.item.title).font(.caption2)
                                    .foregroundStyle(theme.textSecondary).lineLimit(1)
                            }
                            .frame(width: 108)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
        // ★ 模糊嵌入咬合（2026-09-23 用户点头原型）：整块上浮 54pt，
        //   让「继续观看」从主视觉底部那片化雾里长出来（外层 VStack spacing 22 → 22 - 76 = -54）。
        .padding(.top, -76)
    }

}

/// 主视觉单帧（2026-09-23 按用户点名通过的**可点原型** `home_v2.html` 一比一搬真机）：
/// ① 海报**全铺**（cover 大图，不再缩成小卡）；② 底部**化成雾** —— 同一张海报高斯模糊 + 渐隐蒙版，
/// 末端精确落到**与页面背景同色**（原型里那条"横线"就是这么消掉的，根因是底部落色≠页面底色）；
/// ③ **衬线标题**（用户钦定：eyebrow + 片名 + 细金线 + 年份/地区/评分 + 圆点）。
struct HeroSlide: View {
    let item: FeedItem
    let logoName: String
    let height: CGFloat
    let palette: HeroPalette
    let pageIndex: Int
    let pageCount: Int
    @Environment(\.filmTheme) private var theme

    var body: some View {
        let _ = MainThreadMark.set("主视觉渲染 id=\(pageIndex)/\(pageCount)")
        ZStack(alignment: .bottomLeading) {
            Color.clear         // ① 不铺实底（2026-09-23 二改）：
                                //   原 `theme.background` 会让 hero 矩形内是主题底色，与页面取色背景不同色
                                //   → hero 底边/顶边各出现一条边界线。改透明 = 透明处直接透出页面取色背景。
            fadeLayer          // ② 底图（底部渐隐到全透明，无硬边）
            groundLayer        // ③ 落地雾带（两端都是透明的取色雾，不再有实色落点）
            topScrim           // ④ 顶部压暗（取色系，与页面背景同源）
            titleBlock         // ⑤ 衬线标题
        }
        .frame(height: height)
        .clipped()
        // 2026-12-29 主人钦定「始终有新片在主视觉，一打开就知道哪个是新片新剧」：
        // 当年新片/新剧加醒目角标，一眼分辨新旧，不必靠记年份。
        .overlay(alignment: .topLeading) {
            if isNewRelease {
                Text(newBadgeText)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .background(theme.accent)
                    .clipShape(Capsule())
                    .padding(.leading, 16).padding(.top, 12)
                    .shadow(color: .black.opacity(0.3), radius: 4, y: 2)
            }
        }
    }

    private var isNewRelease: Bool {
        let year = HomePolicy.currentYear()
        return HomePolicy.effectiveYear(item, cur: year) >= year
    }

    private var newBadgeText: String {
        let year = HomePolicy.currentYear()
        return "\(year) \(item.contentType == "tv" ? "新剧" : "新片")"
    }

    // MARK: 图层

    /// 海报层（2026-09-25 七改）：高斯化雾层已整体删除（它就是横线本体，见 fadeLayer 注释），
    /// blur 参数随之消亡。海报顶部对齐不裁头（2026-09-24 23:22 用户指令），
    /// frame 仍高 1.30h：多出的 0.30h 给底部渐隐留出素材纵深（渐隐发生在容器内最后 60%）。
    private func poster() -> some View {
        GeometryReader { geo in
            // 10-01 P0：主视觉=门面，走**原图档**（maxSide: 0 不降采样），此前被统一压到 600px 变糊。
            PosterImage(urlString: item.bestPosterURL?.absoluteString, cornerRadius: 0,
                        contentMode: .fill, maxSide: PosterLoader.heroMaxSide)
                .frame(width: geo.size.width, height: geo.size.height * 1.30, alignment: .top)
                .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
                .clipped()
        }
    }

    /// 底图渐隐（2026-09-25 七改·**删雾化，长程融合**——用户钦定「不雾化就是一体的融入背景」）。
    /// 横线真根因（六改后仍复发，本次挖到机制层）：hazeLayer 高斯雾带在 0.86~0.985 显形，
    /// 却要在最后 0.015（≈7px）内从全显跳到全透明——这条「突然归零」的边界本身就是一条
    /// 高对比横线；雾带收得越窄（v4 23:23 指令），边界越生硬，用户看到的线越明显。
    /// **无效做法（禁止再试）**：任何「贴底边窄雾带」方案都自带这条归零边。
    /// 正解：不雾化——海报用**长程平滑渐隐**直接融进页面取色背景：
    /// 不透明段保持到 0.42，随后 55% 的跨度内缓慢衰减，**在 0.96 处完全归零**，
    /// 底边前后 4% 全是纯背景 → 任何裁切/舍入误差都落在纯透明区，物理上无线可现。
    private var fadeLayer: some View {
        poster()
            .mask(LinearGradient(stops: [
                .init(color: .black, location: 0.00),
                .init(color: .black, location: 0.42),
                .init(color: .black.opacity(0.82), location: 0.58),
                .init(color: .black.opacity(0.55), location: 0.72),
                .init(color: .black.opacity(0.24), location: 0.84),
                .init(color: .black.opacity(0.08), location: 0.91),
                .init(color: .clear, location: 0.96),
                .init(color: .clear, location: 1.00)
            ], startPoint: .top, endPoint: .bottom))
    }

    /// 底部落地雾带（2026-09-23 二改）：**两端都是透明**，不再落实色。
    ///
    /// 上一版落"实色 deep×0.74"去凑页面底色 —— 但真机页面底色来自 `heroBackground` 的径向渐变，
    /// 半径随屏宽变化，落色永远对不齐 → 用户实测真机仍看得见一条横线。
    /// 现改为：hero 内部**不出现任何实色边界**，一律渐隐到 clear 直接透出页面取色背景，
    /// 结构上保证接缝零色差（判据脚本 `scripts/check_hero_seam.py`）。
    /// 底部落地雾带（2026-09-23 三改·**回到原型 fadeBot**）：底边 deep×0.74 不透明 → 38% 高度处 mid α.52 → 顶端透明。
    /// 二改把它改成"全透明"是矫枉过正——这条取色雾带就是用户点名的「背景颜色跟随」的主体，删掉=删功能
    /// （原型 `linear-gradient(to top, deep×.74 0%, mid .52 38%, transparent 100%)` 一比一）。
    /// 横线的真正杜绝方式：页面径向渐变外圈停色同步改成 deep×0.74（见 `heroBackground`），两侧同色无接缝。
    /// 底部落地雾带（2026-09-23 四改·**落地色与整页底色同值**）：底边 deep×0.66 → 38% 高度处 mid α.52 → 顶端透明。
    /// 横线根因 = 落地色 ≠ 页面同位置颜色：现在整页底色就是 deep×0.66（见 `heroBackground`），
    /// 落地带末端与页面同色，任何滚动位置都无色差（机检 `scripts/check_hero_seam.py` INV-3 同色判据）。
    /// 底部雾带（2026-09-24 六改·**两端透明，去实色落地**）。
    ///
    /// 横线真根因（2026-09-24 22:50 真机像素取证）：落地实色 deep×0.66 压在 hero 底部，
    /// 而整页背景是径向渐变——**轮播换页时**新海报取色雾带与页面背景渐变存在一段不同步
    /// 色差（实测 y≈860 处 RGB(22,13,8) 暖棕 vs RGB(22,27,18) 绿灰，50px 内硬过渡），
    /// 相邻页把实色雾带带出页面中央区，色差暴露成用户点名的「海报底边横线」。
    /// 原型没这问题是因为原型没有轮播；真机 TabView 相邻页必须有结构性无缝。
    ///
    /// 改法：雾带两端 clear（中段 mid 取色雾保留「化雾」视觉），hero 底部完全透明 →
    /// 透出的只有整页背景（唯一色源），静态/滑动/换页任何时刻都零色差。
    /// 「背景跟随海报变色」由整页 heroBackground 承担（全页 ground + 顶部光晕，不删功能）。
    private var groundLayer: some View {
        LinearGradient(stops: [
            .init(color: .clear, location: 0.00),
            .init(color: .clear, location: 0.50),
            .init(color: palette.mid.alpha(0.42), location: 0.74),
            .init(color: palette.mid.alpha(0.16), location: 0.92),
            .init(color: .clear, location: 1.00)
        ], startPoint: .top, endPoint: .bottom)
    }

    /// 顶部压暗（2026-09-24 六改）：mid 取色实色顶与页面光晕在换页时有同样的色相差 →
    /// 改**黑色低α**只做压暗（放状态栏/LOGO），不引入第三种色相，任何背景上都无边界感。
    private var topScrim: some View {
        LinearGradient(colors: [.black.opacity(0.30), .clear],
                       startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.15))  // 原型 fadeTop 高 15%
    }

    // MARK: 衬线标题

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("\(logoName) · \(item.displayYear ?? "")")
                .font(.system(size: 9, weight: .semibold))
                .kerning(4.4)
                .textCase(.uppercase)
                .foregroundStyle(.white.opacity(0.55))
            Text(item.title)
                .font(.custom("Songti SC", size: 27))       // 宋式衬线（用户钦定「标题就要衬线」）
                .kerning(3)
                .lineLimit(2)
                .foregroundStyle(.white)
                .padding(.top, 7)
            LinearGradient(colors: [.white.opacity(0.9), .white.opacity(0)],
                           startPoint: .leading, endPoint: .trailing)
                .frame(width: 44, height: 1)
                .padding(.top, 10)
                .padding(.bottom, 9)
            Text(metaText)
                .font(.system(size: 10.5))
                .kerning(1.8)
                .foregroundStyle(.white.opacity(0.62))
            dots
                .padding(.top, 13)
        }
        .padding(.horizontal, 22)
        .padding(.bottom, 116)         // 抬高标题，给下方「继续观看」留咬合位（原型 bottom:116pt；96 时标题与货架贴太近）
        .shadow(color: .black.opacity(0.5), radius: 12)
        .allowsHitTesting(false)       // 标题不吃点击，整帧照旧可点进详情
    }

    private var dots: some View {
        HStack(spacing: 5) {
            ForEach(0..<pageCount, id: \.self) { i in
                Capsule()
                    .fill(i == pageIndex ? Color.white : Color.white.opacity(0.28))
                    .frame(width: i == pageIndex ? 22 : 5, height: 5)
                    .animation(.easeInOut(duration: 0.25), value: pageIndex)
            }
        }
    }

    private var metaText: String {
        var parts: [String] = []
        if let y = item.displayYear, !y.isEmpty { parts.append(y) }
        if let a = item.area, !a.isEmpty { parts.append(a) }
        if let c = item.aggregateCategoryName, !c.isEmpty { parts.append(c) }
        let score = HomePolicy.rating(item)      // 有真评分才显示（源站假分一律不显示）
        if score > 0 { parts.append(String(format: "豆瓣 %.1f", score)) }
        return parts.joined(separator: "　·　")
    }
}

/// 主视觉轮播（2026-09-23 改版，用户看过原型点头）：
/// 整屏全铺 + 整页背景跟着海报取色 + 左右键 + 5 秒自动翻页 + 顶部可点进详情。
struct HeroCarousel: View {
    let items: [FeedItem]
    let logoName: String
    let height: CGFloat
    @Binding var palette: HeroPalette
    @State private var index = 0
    @EnvironmentObject private var router: DetailRouter
    @Environment(\.filmTheme) private var theme
    /// 切到别的 tab 就停轮播（见 `homeTabActive` 声明处注释）。
    @Environment(\.homeTabActive) private var tabActive

    /// 交互锁（2026-10-02 二次改）：用户刚点/刚滑过，8 秒内不自动翻页 ——
    /// 「手指刚要落下、页面自己翻走」是「点的和看到的不一样」的另一个来源。
    /// 有了它就不需要旧的 `tapArmed` 闸（那套是给分页 TabView 的命中错位兜底的，现已整段替换）。
    @State private var lastTouchAt = Date.distantPast
    private func touch() { lastTouchAt = Date() }

    /// 当前帧开详情 —— 页内所有点击的唯一入口。
    /// 落点恒等于**屏幕上正在显示的那一帧**（`items[index]`），不存在"点到邻页"的可能。
    private func open(from src: String, autoplay: Bool = false) {
        guard items.indices.contains(index) else { return }
        touch()
        router.open(items[index], from: src, autoplay: autoplay)
    }

    var body: some View {
        // 命中层演进（2026-10-02 两刀，全程真机取痕判定，不靠猜）：
        //   一刀：点击从 TabView **内部**提到外层 overlay —— 治「点的是 1 却错位点到 2」
        //        （分页 TabView 同时渲染相邻页，UIScrollView 接管命中判定，会落到邻页 Button）。
        //   二刀（本轮）：外层 overlay **也收不到触摸** —— 端上 `taptrace.log` 60 次点击里
        //        hero 入口 0 次，实证「主视觉点不进去」。根因是分页 TabView 的手势域把覆盖层吞了。
        //        → 干脆不用分页容器：自己画当前页 + 自己接点击（与能正常点开的货架同一套机制）。
        let _ = MainThreadMark.set("主视觉容器 idx=\(index)/\(items.count)")
        ZStack {
            // 画面：只画当前一页。**不再用分页 TabView** ——
            // 2026-10-02 端上实证（铁证）：`taptrace.log` 里 60 次点击、**hero 入口 0 次**，
            // 说明挂在分页 TabView 上的 overlay 点击层从未收到过触摸
            // （分页 TabView 的 UIScrollView 把覆盖层手势吞了）＝ 主人「主视觉点不进去」。
            // 现在命中判定交回 SwiftUI 自己（与能正常点开的货架同一套机制），换页走淡入淡出。
            HeroSlide(item: items[index], logoName: logoName, height: height,
                      palette: palette, pageIndex: index, pageCount: items.count)
                .id(index)
                .transition(.opacity)
                .allowsHitTesting(false)      // 画面不吃点击，点击由下面这层统一接管
        }
        .frame(height: height)
        .clipped()
        .animation(.easeInOut(duration: 0.45), value: index)
        .contentShape(Rectangle())
        // 2026-10-03（主人钦定，撤回上一版）：
        //   「点完主视觉海报直接就播放了，都不用进详情页点播放了！这不允许！」
        // ⇒ 点海报 **只进详情页**，绝不带 autoplay；起播必须由用户在详情页里自己点「播放」。
        // 上一版 `autoplay: true`（点海报=详情页+立刻起播）是错的，已撤。
        // 痕迹仍记 `hero`，端上 `taptrace` 可回读核验入口确实吃到点击。
        .onTapGesture { open(from: "hero") }
        // 横滑换页（原分页 TabView 的能力，自己实现）：simultaneous 不抢纵向滚动手势。
        .simultaneousGesture(
            DragGesture(minimumDistance: 20).onEnded { v in
                guard abs(v.translation.width) > abs(v.translation.height),
                      abs(v.translation.width) > 50 else { return }
                step(v.translation.width < 0 ? 1 : -1)
            }
        )
        .overlay(alignment: .leading) { arrow("chevron.left") { step(-1) } }
        .overlay(alignment: .trailing) { arrow("chevron.right") { step(1) } }
        .task { await loadPalette() }
        .onChange(of: index) { _, _ in Task { await loadPalette() } }
        .onReceive(Timer.publish(every: 5, on: .main, in: .common).autoconnect()) { _ in
            guard tabActive, items.count > 1 else { return }
            guard Date().timeIntervalSince(lastTouchAt) > 8 else { return }   // 刚动过手 → 本轮不抢屏
            withAnimation(.easeInOut(duration: 0.45)) {
                index = (index + 1) % items.count
            }
        }
        // 货架换内容后 index 可能越界 → TabView 选中不存在的 tag 会黑屏，钳回合法范围（35包）
        .onChange(of: items.count) { _, n in
            if n == 0 { index = 0 } else if index >= n { index = n - 1 }
        }
    }

    private func arrow(_ name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(.white)
                // v63：主人钦定「要透明或者没有那圈」→ 底座整个拆掉：不挂材质、不画圆。
                // 可读性靠双层深色描影（近层收紧 + 远层扩散），亮海报/暗海报都读得清。
                .shadow(color: .black.opacity(0.55), radius: 3, x: 0, y: 1)
                .shadow(color: .black.opacity(0.35), radius: 8, x: 0, y: 2)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 14)
        .offset(y: -height * 0.05)
        .opacity(items.count > 1 ? 1 : 0)
    }

    private func step(_ d: Int) {
        guard items.count > 1 else { return }
        withAnimation(.easeInOut(duration: 0.45)) {
            index = (index + d + items.count) % items.count
        }
    }

    /// 当前帧取色 → 交给首页整页背景（同一张海报只算一次，走 `HeroTintStore` 缓存）。
    @MainActor
    private func loadPalette() async {
        guard items.indices.contains(index) else { return }
        let p = await HeroTintStore.shared.palette(for: items[index].bestPosterURL?.absoluteString)
        HeroTintStore.shared.current = p          // 2026-09-23：广播给分类页/详情页做整页取色底
        withAnimation(.easeInOut(duration: 0.9)) { palette = p }
    }
}
