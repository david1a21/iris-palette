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

    /// 同步拉取（仅在工作线程调用），单个源最多等 12 秒
    private static func fetchSync(_ url: URL, timeout: TimeInterval = 12) -> Data? {
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = timeout
        let sem = DispatchSemaphore(value: 0)
        var out: Data?
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            if let http = resp as? HTTPURLResponse, http.statusCode != 200 { out = nil }
            else { out = data }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + timeout + 2)
        return out
    }

    private static func fetchManifest() -> [String: Any]? {
        for u in manifestURLs {
            if let data = fetchSync(u),
               let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               dict["sha256"] is String {
                NSLog("[hot-update] 清单来自 %@", u.host ?? "")
                return dict
            }
        }
        return nil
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
                  let expected = dict["sha256"] as? String else { return }
            let version = dict["version"] as? String ?? ""

            // 只升不降：远端清单不高于包内版本时，清掉 pending 直接返回
            let localVersion = bundleShortVersion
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
            for u in candidates {
                if let d = fetchSync(u, timeout: 25), sha256(d) == expected {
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
