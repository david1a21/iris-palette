import Foundation
import CryptoKit

/// 页面热更新：包内的 index.html 只当“出厂版本”。
/// current/ = 用户点头过的页面，启动就加载它；pending/ = 下载好但没确认的页面，只询问，绝不擅自替换。
enum HotUpdate {

    // 国内网络优先走 Cloudflare Pages 与 jsDelivr，raw.githubusercontent.com 仅在最后兜底
    static let manifestURLs: [URL] = [
        URL(string: "https://irisplus.pages.dev/hot-update.json")!,
        URL(string: "https://fastly.jsdelivr.net/gh/david1a21/iris-palette@main/web/hot-update.json")!,
        URL(string: "https://gcore.jsdelivr.net/gh/david1a21/iris-palette@main/web/hot-update.json")!,
        URL(string: "https://raw.githubusercontent.com/david1a21/iris-palette/main/web/hot-update.json")!
    ]
    static let fallbackPageURLs: [URL] = [
        URL(string: "https://irisplus.pages.dev/")!,
        URL(string: "https://fastly.jsdelivr.net/gh/david1a21/iris-palette@main/web/index.html")!,
        URL(string: "https://gcore.jsdelivr.net/gh/david1a21/iris-palette@main/web/index.html")!,
        URL(string: "https://raw.githubusercontent.com/david1a21/iris-palette/main/web/index.html")!
    ]

    /// 给请求加时间戳参数，避免 CDN 边缘节点把旧 index.html 缓存几分钟到几天，
    /// 导致下载回来 sha256 对不上而白白丢掉。raw.githubusercontent 不加以免特殊参数兼容问题。
    private static func cacheBusted(_ url: URL) -> URL {
        guard let host = url.host, !host.contains("raw.githubusercontent.com"),
              var comp = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        var items = comp.queryItems ?? []
        items.append(URLQueryItem(name: "_t", value: String(Int(Date().timeIntervalSince1970))))
        comp.queryItems = items
        return comp.url ?? url
    }

    private static func fetchAsync(_ url: URL, timeout: TimeInterval = 12,
                                   completion: @escaping (Data?) -> Void) {
        var req = URLRequest(url: cacheBusted(url))
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = timeout
        req.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout + 4
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: cfg)
        let task = session.dataTask(with: req) { data, resp, _ in
            let ok: Bool
            if let http = resp as? HTTPURLResponse { ok = (http.statusCode == 200) } else { ok = false }
            completion(ok ? data : nil)
            session.finishTasksAndInvalidate()
        }
        task.resume()
    }

    /// 兼容原有的后台同步调用（内部并发拉取 + 超时保护，不再串行傻等）
    private static func fetchSync(_ url: URL, timeout: TimeInterval = 12) -> Data? {
        let sem = DispatchSemaphore(value: 0)
        var out: Data? = nil
        let lock = NSLock()
        fetchAsync(url, timeout: timeout) { d in
            lock.lock(); if out == nil { out = d }; lock.unlock()
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + timeout + 5)
        return out
    }

    /// 国内网络优化：Pages 与 jsDelivr 多源并发竞速，谁先返回合法清单用谁，
    /// 不再串行 4 个源各等 12 秒（极端情况白等 48 秒）。整体最多等约 8.5 秒。
    private static func fetchManifest() -> [String: Any]? {
        let lock = NSLock()
        var found: [String: Any]? = nil
        var foundHost = ""
        for u in manifestURLs {
            fetchAsync(u, timeout: 8) { data in
                guard let data = data,
                      let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      dict["sha256"] is String else { return }
                lock.lock()
                if found == nil { found = dict; foundHost = u.host ?? "" }
                lock.unlock()
            }
        }
        let deadline = Date().addingTimeInterval(8.5)
        while Date() < deadline {
            lock.lock()
            let got = found
            let host = foundHost
            lock.unlock()
            if let got = got {
                NSLog("[hot-update] 清单来自 %@", host)
                return got
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return nil
    }

    private static func maxVersion(_ a: String, _ b: String) -> String {
        return cmpVersion(a, b) >= 0 ? a : b
    }

    private static var rootDir: URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                                  in: .userDomainMask).first else { return nil }
        let dir = base.appendingPathComponent("IrisPage", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static var approvedDir: URL? { rootDir?.appendingPathComponent("current", isDirectory: true) }
    private static var pendingDir: URL? { rootDir?.appendingPathComponent("pending", isDirectory: true) }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func sha256(of url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return sha256(data)
    }

    private static func readSlot(_ dir: URL?) -> URL? {
        guard let dir = dir else { return nil }
        let page = dir.appendingPathComponent("index.html")
        let meta = dir.appendingPathComponent("meta.json")
        guard let data = try? Data(contentsOf: page),
              let metaData = try? Data(contentsOf: meta),
              let dict = try? JSONSerialization.jsonObject(with: metaData) as? [String: Any],
              let expected = dict["sha256"] as? String,
              expected == sha256(data) else { return nil }
        return page
    }

    static func version(of page: URL) -> String {
        let dir = page.deletingLastPathComponent()
        guard let metaData = try? Data(contentsOf: dir.appendingPathComponent("meta.json")),
              let dict = try? JSONSerialization.jsonObject(with: metaData) as? [String: Any],
              let v = dict["version"] as? String else { return "" }
        return v
    }

    /// 启动时加载：只认已接受的页面；没有就回落到包内。
    ///
    /// 但有一条前置规则：App 换过包，包内页面就是这次的新“出厂版”，
    /// 旧缓存必须作废——否则会出现「装的是 1.0.30、看到的还是上一版页面」。
    static func pageForLaunch() -> URL? {
        let stamp = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? ""
        let key = "IrisBundleBuild"
        if UserDefaults.standard.string(forKey: key) != stamp {
            UserDefaults.standard.set(stamp, forKey: key)
            if let root = rootDir {
                try? FileManager.default.removeItem(at: root.appendingPathComponent("index.html"))
                try? FileManager.default.removeItem(at: root.appendingPathComponent("meta.json"))
            }
            if let a = approvedDir { try? FileManager.default.removeItem(at: a) }
            if let p = pendingDir { try? FileManager.default.removeItem(at: p) }
            NSLog("[hot-update] App 升到 build %@，旧页面缓存已清空", stamp)
            return nil
        }
        if let page = readSlot(approvedDir) { return page }
        // 兼容旧版单槽缓存
        if let root = rootDir {
            let legacyPage = root.appendingPathComponent("index.html")
            let legacyMeta = root.appendingPathComponent("meta.json")
            if let data = try? Data(contentsOf: legacyPage),
               let metaData = try? Data(contentsOf: legacyMeta),
               let dict = try? JSONSerialization.jsonObject(with: metaData) as? [String: Any],
               let expected = dict["sha256"] as? String, expected == sha256(data) {
                return legacyPage
            }
        }
        return nil
    }

    /// 待确认的新页面（下载好了但用户还没点“立即加载”）
    static func pendingPage() -> URL? {
        readSlot(pendingDir)
    }

    /// 用户点了“立即加载”后，把 pending 转正
    @discardableResult
    static func promotePending() -> URL? {
        guard let pending = pendingPage(),
              let dir = approvedDir,
              let pdir = pendingDir,
              let data = try? Data(contentsOf: pending) else { return nil }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = dir.appendingPathComponent("index.html")
        let tmp = dir.appendingPathComponent("index.html.tmp")
        do {
            try data.write(to: tmp, options: .atomic)
            if FileManager.default.fileExists(atPath: target.path) {
                _ = try FileManager.default.replaceItemAt(target, withItemAt: tmp)
            } else {
                try FileManager.default.moveItem(at: tmp, to: target)
            }
            let meta = pdir.appendingPathComponent("meta.json")
            if let metaData = try? Data(contentsOf: meta) {
                try metaData.write(to: dir.appendingPathComponent("meta.json"), options: .atomic)
            }
            try? FileManager.default.removeItem(at: pdir)
            return target
        } catch {
            NSLog("[hot-update] 转正失败：%@", error.localizedDescription)
            return nil
        }
    }

    static func bundledSHA() -> String? {
        guard let url = Bundle.main.url(forResource: "index", withExtension: "html") else { return nil }
        return sha256(of: url)
    }

    /// 版本比较：远端页面版本必须高于包内版本才允许换页，避免旧清单把新包降级
    static func cmpVersion(_ a: String, _ b: String) -> Int {
        let pa = a.split(separator: ".").map { Int($0) ?? 0 }
        let pb = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<3 {
            let x = i < pa.count ? pa[i] : 0
            let y = i < pb.count ? pb[i] : 0
            if x != y { return x > y ? 1 : -1 }
        }
        return 0
    }

    static var bundleShortVersion: String {
        return (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? ""
    }

    /// 后台检查：只负责把新版下到 pending，换不换由用户决定；
    /// 下载成功后回调（主线程），交给外壳弹窗。
    static func checkInBackground(completion: ((String) -> Void)? = nil) {
        DispatchQueue.global(qos: .utility).async {
            guard let dict = fetchManifest(),
                  let expected = dict["sha256"] as? String else {
                DispatchQueue.main.async { completion?("__error__") }
                return
            }
            let version = dict["version"] as? String ?? ""

            // 只升不降：同时对比包内版本与当前已加载的热更新页版本，
            // 避免装了热更新 2.2.25 后又被 2.2.23 的远端清单「降级」。
            let activeVersion = pageForLaunch().map { HotUpdate.version(of: $0) } ?? ""
            let localVersion = maxVersion(bundleShortVersion, activeVersion)
            if !version.isEmpty, !localVersion.isEmpty, cmpVersion(version, localVersion) <= 0 {
                if let pdir = pendingDir { try? FileManager.default.removeItem(at: pdir) }
                return
            }

            let bundled = bundledSHA()
            let active = pageForLaunch().flatMap { sha256(of: $0) }
            if expected == bundled || expected == active {
                // 远端就是当前在用的版本，顺手清掉多余 pending
                if let pdir = pendingDir { try? FileManager.default.removeItem(at: pdir) }
                return
            }
            if let pending = pendingPage(), sha256(of: pending) == expected {
                DispatchQueue.main.async { completion?(version) }
                return
            }

            // 页面按 订单url → Pages → jsDelivr → raw 依次尝试，校验 sha256 通过才落盘
            var candidates: [URL] = []
            if let s = dict["url"] as? String, let u = URL(string: s) { candidates.append(u) }
            candidates.append(contentsOf: fallbackPageURLs)
            var pageData: Data?
            var isFirst = true
            for u in candidates {
                let t: TimeInterval = isFirst ? 14 : 10
                isFirst = false
                if let d = fetchSync(u, timeout: t), sha256(d) == expected {
                    pageData = d
                    NSLog("[hot-update] 页面来自 %@", u.host ?? "")
                    break
                }
            }
            guard let pageData = pageData, let dir = pendingDir else { return }
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try pageData.write(to: dir.appendingPathComponent("index.html"), options: .atomic)
                let meta: [String: Any] = ["version": version, "sha256": expected, "size": pageData.count]
                if let metaData = try? JSONSerialization.data(withJSONObject: meta) {
                    try metaData.write(to: dir.appendingPathComponent("meta.json"), options: .atomic)
                }
                NSLog("[hot-update] 已下载 %@，等待用户确认", version)
                DispatchQueue.main.async { completion?(version) }
            } catch {
                NSLog("[hot-update] 落盘失败：%@", error.localizedDescription)
            }
        }
    }
}
