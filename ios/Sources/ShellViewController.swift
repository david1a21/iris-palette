import UIKit
import WebKit
import Photos
import AVFoundation

/// 只做一件事：把页面装进一个像样的容器。
/// 页面本身一份不改（Resources/index.html 与用户给的 HTML 逐字节一致），
/// 系统侧缺的东西在外壳补：保存到相册 / 分享 / 安全区 / 系统选择器放宽。
final class ShellViewController: UIViewController, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {

    private let ink = UIColor(red: 8.0 / 255.0, green: 8.0 / 255.0, blue: 10.0 / 255.0, alpha: 1.0)
    private var web: WKWebView!
    private var session: SaveSession?
    private weak var edgePan: UIScreenEdgePanGestureRecognizer?
    private var liveBridge: LivePhotoBridge?
    private let liveExporter = LiveExportCoordinator()
    private let pageServer = LocalPageServer()   /* 页面走 http://127.0.0.1，相机才被认作安全上下文 */
    private var loadedPageSHA: String?          /* 当前正在显示的页面哈希，用于判断热更新是否真的换了内容 */
    private var lastHotCheckNetworkError = false
    private var glassBar: NativeGlassBar?
    private var glassTop: NSLayoutConstraint?
    private var glassLeading: NSLayoutConstraint?
    private var glassTrailing: NSLayoutConstraint?
    private var glassHeight: NSLayoutConstraint?

    private var tabBar: NativeTabBar?
    private var tabTop: NSLayoutConstraint?
    private var tabLeading: NSLayoutConstraint?
    private var tabTrailing: NSLayoutConstraint?
    private var tabHeight: NSLayoutConstraint?

    private var zoomBar: NativeZoomBar?

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }
    override var prefersHomeIndicatorAutoHidden: Bool { false }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = ink

        // 首次启动就让系统把相机授权框弹出来（Info.plist 里已声明用途）。
        // 必须在建 WKWebView 之前问，WebKit 只有在原生侧已获授权时才放行 getUserMedia。
        prepareCameraAccess()

        let conf = WKWebViewConfiguration()
        conf.websiteDataStore = .default()                       // localStorage / 设置要能留住
        conf.allowsInlineMediaPlayback = true
        conf.mediaTypesRequiringUserActionForPlayback = []
        conf.defaultWebpagePreferences.allowsContentJavaScript = true
        conf.allowsAirPlayForMediaPlayback = false

        let ucc = WKUserContentController()
        ucc.add(self, name: "iris")
        if let shim = Self.resourceText("iris-ios-shim", "js") {
            ucc.addUserScript(WKUserScript(source: shim,
                                           injectionTime: .atDocumentStart,
                                           forMainFrameOnly: true))
        }
        conf.userContentController = ucc

        web = WKWebView(frame: .zero, configuration: conf)
        web.translatesAutoresizingMaskIntoConstraints = false
        web.isOpaque = false
        web.backgroundColor = ink
        web.scrollView.backgroundColor = ink
        web.scrollView.bounces = false
        web.scrollView.contentInsetAdjustmentBehavior = .never  // 安全区由外壳让位，页面 CSS 不再二次留白
        web.allowsLinkPreview = false
        web.navigationDelegate = self
        web.uiDelegate = self
        view.addSubview(web)

        // 顶边绑到安全区下沿，交给 Auto Layout 跟随状态栏/灵动岛高度自动更新。
        // 之前用手动 frame，首次布局时 safeAreaInsets 还是 0，之后没有再次纠正，
        // 于是每次装新包顶栏都会被状态栏压住。约束没有这个问题。
        // 底边仍然通栏，下沿交给页面自己处理。
        NSLayoutConstraint.activate([
            web.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            web.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            web.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            web.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        installEdgeSwipe()
        setupGlassBar()
        setupTabBar()
        setupZoomBar()
        liveBridge = LivePhotoBridge()
        liveExporter.webView = web
        liveExporter.onAlert = { [weak self] title, body in self?.alert(title, body) }

        // 有校验通过的热更新页面就先用它，没有就回落到包内出厂版本。
        let launchPage = HotUpdate.pageForLaunch()
            ?? Bundle.main.url(forResource: "index", withExtension: "html")
        if let page = launchPage {
            loadedPageSHA = HotUpdate.sha256(of: page)
            loadPage(page)
        }
        // 上次没确认的 pending：这次启动再问一次
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.offerHotUpdate()
        }
        // 后台发现新版页面时同样只询问，不偷偷换页
        HotUpdate.checkInBackground { [weak self] _ in
            self?.offerHotUpdate()
        }
    }

    /// 安全区变化（旋转、状态栏出现/消失、灵动岛机型切换）时，约束会自己重算；
    /// 这里只补一次布局，确保页面在第一帧就拿到正确的高度。
    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        view.setNeedsLayout()
    }

    // MARK: - 侧滑返回

    /// 这个外壳只有一个 WebView，页面自己是「一层主界面 + 若干全屏二级页」的结构，
    /// 所以系统默认的左缘返回手势在这里根本不存在。做法是自己挂一个屏幕边缘手势，
    /// 从左边往右划时先问页面：有二级页就先关它；没有就走 WebView 自己的历史。
    private func installEdgeSwipe() {
        let g = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(handleEdgePan(_:)))
        g.edges = .left
        g.maximumNumberOfTouches = 1
        g.delaysTouchesBegan = false
        g.cancelsTouchesInView = false
        // 挂到根视图而不是 web：原生玻璃栏盖在 web 之上，左缘返回在栏区域也要能识别。
        view.addGestureRecognizer(g)
        edgePan = g
    }

    @objc private func handleEdgePan(_ g: UIScreenEdgePanGestureRecognizer) {
        guard g.state == .ended else { return }
        let moved = g.translation(in: view)
        let speed = g.velocity(in: view)
        // 往右划一段、并且确实是往右甩，才认作返回，避免误触
        guard moved.x > 55, moved.y < 120, speed.x > 220 else { return }
        popOneLevel()
    }

    private func popOneLevel() {
        // 页面里的二级页（说明书 / 快捷键 / 导出 / 关于…）优先关掉
        web.evaluateJavaScript(
            "(function(){try{return !!(window.__irisNativeBack && window.__irisNativeBack());}catch(e){return false;}})()"
        ) { [weak self] result, _ in
            guard let self = self else { return }
            if let handled = result as? Bool, handled { return }
            if self.web.canGoBack {
                self.web.goBack()
            } else {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
        }
    }

    // MARK: - 页面加载（回环 HTTP，保证安全上下文）

    /// 优先走本机回环服务：http://127.0.0.1 属于可信来源，
    /// file:// 则不是，getUserMedia 会被 WebKit 直接拒掉。
    /// 服务起不来时退回原来的文件加载，至少页面还能用。
    private func loadPage(_ page: URL) {
        pageServer.pageURL = page
        if pageServer.start(), let entry = pageServer.entryURL {
            web.load(URLRequest(url: entry))
        } else {
            web.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
        }
    }

    // MARK: - 相机权限

    /// 没问过就弹系统框；已经拒绝过则给出一个能直达设置的提示。
    private func prepareCameraAccess() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                if !granted { NSLog("[iris] camera access denied by user") }
            }
        case .denied, .restricted:
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.offerCameraSettings()
            }
        default:
            break
        }
    }

    private func offerCameraSettings() {
        guard presentedViewController == nil else { return }
        let ac = UIAlertController(
            title: "相机权限没有打开",
            message: "实时相机模式需要相机权限。\n到「设置 → Iris 调色盘 → 相机」打开即可，下次进相机模式会直接可用。",
            preferredStyle: .alert)
        ac.addAction(UIAlertAction(title: "去设置", style: .default) { _ in
            if let url = URL(string: UIApplication.openSettingsURLString) {
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
            }
        })
        ac.addAction(UIAlertAction(title: "暂不", style: .cancel))
        present(ac, animated: true)
    }

    /// 页面调 getUserMedia 时 WebKit 会来问这一句。我们已经在 Info.plist 里声明了用途，
    /// 用户也在系统层授过权，这里直接放行；用户的拒绝仍由系统开关控制。
    func webView(_ webView: WKWebView,
                 requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo,
                 type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(.grant)
    }

    private static func resourceText(_ name: String, _ ext: String) -> String? {
        guard let url = Bundle.main.url(forResource: name, withExtension: ext) else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    // MARK: - 页面 → 原生

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard message.name == "iris",
              let body = message.body as? [String: Any],
              let op = body["op"] as? String else { return }

        switch op {
        case "begin":
            let name = (body["name"] as? String) ?? "Iris_\(Int(Date().timeIntervalSince1970))"
            let mime = (body["mime"] as? String) ?? "application/octet-stream"
            session = SaveSession(name: name, mime: mime)
        case "chunk":
            if let b64 = body["b64"] as? String { session?.append(base64: b64) }
        case "end":
            finish()
        case "pickPhotos":
            liveBridge?.present(from: self, webView: web)
        case "exportLive":
            liveExporter.start()
        case "liveBegin":
            liveExporter.begin(body)
        case "liveChunk":
            liveExporter.append(body)
        case "liveEnd":
            liveExporter.end(body)
        case "liveFramesBegin":
            liveExporter.beginFrames(body)
        case "liveFrame":
            liveExporter.appendFrame(body)
        case "liveFramesCancel":
            liveExporter.cancelFrames()
        case "liveFail":
            alert("实况导出失败", (body["msg"] as? String) ?? "未知错误")
        case "cloud":
            CloudSync.shared.handle(body, web: web)
        case "liveNote":
            alert("导出提示", (body["msg"] as? String) ?? "")
        case "hotUpdateCheck":
            lastHotCheckNetworkError = false
            HotUpdate.checkInBackground { [weak self] status in
                DispatchQueue.main.async {
                    if status == "__error__" { self?.lastHotCheckNetworkError = true }
                    self?.offerHotUpdate()
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 14) { [weak self] in
                guard let self = self else { return }
                if HotUpdate.pendingPage() == nil && self.presentedViewController == nil {
                    if self.lastHotCheckNetworkError {
                        self.alert("暂时连不上更新服务器", "当前网络访问更新源超时，可稍后再点一次检查更新；不影响现在修图。")
                    } else {
                        self.alert("已是最新版本", "当前页面已经是线上最新版本，无需再下载。")
                    }
                }
            }
        case "segmentPerson":
            let mid = (body["id"] as? String) ?? "0"
            guard let b64 = body["b64"] as? String else {
                // 没拿到图也要回一句，否则页面的 busy 会一直挂着
                web.evaluateJavaScript("window.__irisMaskResult && window.__irisMaskResult('\(mid)',0,'',0,0)",
                                       completionHandler: nil)
                return
            }
            PersonMask.generate(jpegBase64: b64) { [weak self] png, w, h, note in
                guard let self = self else { return }
                if let png = png {
                    self.web.evaluateJavaScript(
                        "window.__irisMaskResult && window.__irisMaskResult('\(mid)',1,'\(png)',\(w),\(h))",
                        completionHandler: nil)
                } else {
                    self.web.evaluateJavaScript(
                        "window.__irisMaskResult && window.__irisMaskResult('\(mid)',0,'',0,0)",
                        completionHandler: nil)
                    NSLog("[iris] person mask failed: %@", note)
                }
            }
        case "nativeBarHello":
            web.evaluateJavaScript(
                "window.__irisNativeBarV=3;window.__irisNativeTabV=1;window.__irisNativeZoomV=1;" +
                "window.__irisNativeBarReady && window.__irisNativeBarReady();",
                completionHandler: nil)
        case "nativeBarLayout":
            handleNativeBarLayout(body)
        case "nativeTabLayout":
            handleNativeTabLayout(body)
        case "nativeZoomLayout":
            handleNativeZoomLayout(body)
        default:
            break
        }
    }

    // MARK: - 原生玻璃顶栏

    private func setupGlassBar() {
        let bar = NativeGlassBar()
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.isHidden = true
        bar.alpha = 0
        bar.onWebAction = { [weak self] domId in
            self?.tapWebControl(domId)
        }
        bar.onPickPhotos = { [weak self] in
            guard let self = self else { return }
            self.liveBridge?.present(from: self, webView: self.web)
        }
        bar.onMenuAction = { [weak self] token in
            self?.runNativeMenuAction(token)
        }
        // tag 1 = 功能菜单，tag 4 = 导出；展开时才向网页取最新状态。
        bar.installMenu(tag: 1) { [weak self] done in
            self?.loadNativeMenu(kind: "main", completion: done)
        }
        bar.installMenu(tag: 4) { [weak self] done in
            self?.loadNativeMenu(kind: "export", completion: done)
        }
        bar.clipsToBounds = true
        view.addSubview(bar)

        // 位置/边距/高度全部跟随 Web 上报的真实顶栏矩形（默认是带 8px 边距的浮动胶囊）。
        let top = bar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor)
        let leading = bar.leadingAnchor.constraint(equalTo: view.leadingAnchor)
        let trailing = bar.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        let height = bar.heightAnchor.constraint(equalToConstant: 52)
        NSLayoutConstraint.activate([top, leading, trailing, height])
        glassBar = bar
        glassTop = top
        glassLeading = leading
        glassTrailing = trailing
        glassHeight = height
    }

    private func tapWebControl(_ domId: String) {
        // 只回放顶栏固定按钮；id 来自原生侧常量，不拼接页面传入的任意字符串。
        let allowed: Set<String> = ["btnMenu", "btnSimpleAll", "btnSave"]
        guard allowed.contains(domId) else { return }
        web.evaluateJavaScript(
            "window.__irisNativeTap && window.__irisNativeTap('\(domId)');",
            completionHandler: nil)
    }

    // MARK: - 原生玻璃菜单（功能 / 导出）

    /// 展开系统菜单前向网页索取序列化结果；旧页面没有桥时回退到网页菜单。
    private func loadNativeMenu(kind: String,
                                completion: @escaping ([NativeGlassBar.MenuGroup]) -> Void) {
        let js = "window.__irisNativeMenuBuild ? window.__irisNativeMenuBuild('\(kind)') : ''"
        web.evaluateJavaScript(js) { [weak self] result, error in
            guard let self = self else {
                completion([])
                return
            }
            if let json = result as? String,
               let data = json.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                var groups = Self.parseMenuGroups(obj)
                if kind == "export" {
                    groups.append(Self.heicInjectMenuGroup())
                }
                if !groups.isEmpty {
                    completion(groups)
                    return
                }
            }
            NSLog("[iris] native menu unavailable (%@): %@",
                  kind, String(describing: error))
            completion([])
            // 兜底：回放原顶栏按钮，让网页自己的菜单弹出，功能不丢。
            self.tapWebControl(kind == "main" ? "btnMenu" : "btnSave")
        }
    }

    private static func parseMenuGroups(_ obj: [String: Any]) -> [NativeGlassBar.MenuGroup] {
        let rawGroups = obj["groups"] as? [[String: Any]] ?? []
        return rawGroups.map { group in
            let title = group["title"] as? String
            let items = (group["items"] as? [[String: Any]] ?? []).compactMap {
                item -> NativeGlassBar.MenuItem? in
                guard let title = item["title"] as? String, !title.isEmpty else { return nil }
                let subtitle = item["sub"] as? String
                return NativeGlassBar.MenuItem(
                    token: (item["token"] as? String) ?? "",
                    title: title,
                    subtitle: (subtitle?.isEmpty == false) ? subtitle : nil,
                    icon: item["icon"] as? String,
                    disabled: (item["disabled"] as? Bool) ?? false,
                    checked: (item["checked"] as? Bool) ?? false)
            }
            return NativeGlassBar.MenuGroup(title: title, items: items)
        }
        .filter { !$0.items.isEmpty }
    }

    /// 导出菜单末尾的原生开关：控制保存时是否尝试 HEIC 摄影风格注入。
    private static func heicInjectMenuGroup() -> NativeGlassBar.MenuGroup {
        let on = IrisStyleExport.isEnabled
        return NativeGlassBar.MenuGroup(title: "摄影风格", items: [
            NativeGlassBar.MenuItem(
                token: IrisStyleExport.menuToken,
                title: "HEIC 风格注入（实验）",
                subtitle: on
                    ? "已开启：照片与实况导出时自动写入风格数据"
                    : "已关闭：按原格式与全分辨率保存",
                icon: nil,
                disabled: false,
                checked: on)
        ])
    }

    /// token 由网页生成（m1、m2…）；原生只允许安全字符，再交给网页按引用回放。
    private func runNativeMenuAction(_ token: String) {
        let range = token.range(of: "^[A-Za-z0-9_-]{1,40}$", options: .regularExpression)
        guard range != nil else { return }

        // 原生自己的导出开关，不回传网页。
        if token == IrisStyleExport.menuToken {
            let enabled = !IrisStyleExport.isEnabled
            IrisStyleExport.setEnabled(enabled)
            UINotificationFeedbackGenerator()
                .notificationOccurred(enabled ? .success : .warning)
            return
        }

        web.evaluateJavaScript(
            "window.__irisNativeMenuAction && window.__irisNativeMenuAction('\(token)');",
            completionHandler: nil)
    }

    private func handleNativeBarLayout(_ body: [String: Any]) {
        let enabled = (body["enabled"] as? Bool) ?? false
        let reportedH = (body["h"] as? NSNumber)?.doubleValue ?? 52
        let reportedX = (body["x"] as? NSNumber)?.doubleValue ?? 0
        let reportedY = (body["y"] as? NSNumber)?.doubleValue ?? 0
        let reportedW = (body["w"] as? NSNumber)?.doubleValue ?? 0
        let reportedRadius = (body["radius"] as? NSNumber)?.doubleValue ?? 0
        let vw = (body["vw"] as? NSNumber)?.doubleValue ?? 0
        // WKWebView 宽度与 CSS 视口理论上 1:1；保留比例换算以兼容缩放/横屏。
        let scale = vw > 0 ? max(web.bounds.width / CGFloat(vw), 0.01) : 1
        let height = max(44, CGFloat(reportedH) * scale)
        let x = CGFloat(reportedX) * scale
        let y = CGFloat(reportedY) * scale
        let w = CGFloat(reportedW) * scale
        let rightInset = max(0, web.bounds.width - x - w)
        let corner = CGFloat(reportedRadius) * scale
        let subtitle = body["sub"] as? String

        DispatchQueue.main.async { [weak self] in
            guard let self = self, let bar = self.glassBar else { return }
            self.glassTop?.constant = y
            self.glassLeading?.constant = x
            self.glassTrailing?.constant = -rightInset
            self.glassHeight?.constant = height
            bar.layer.cornerRadius = corner
            bar.layer.cornerCurve = .continuous
            bar.update(subtitle: subtitle)
            if enabled {
                bar.isHidden = false
                UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut]) {
                    bar.alpha = 1
                    self.view.layoutIfNeeded()
                }
            } else {
                UIView.animate(withDuration: 0.18, animations: {
                    bar.alpha = 0
                }, completion: { _ in
                    if self.glassBar?.alpha == 0 { bar.isHidden = true }
                })
            }
        }
    }

    // MARK: - 原生玻璃底部工具条

    private func setupTabBar() {
        let bar = NativeTabBar()
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.isHidden = true
        bar.alpha = 0
        bar.clipsToBounds = true
        bar.onTap = { [weak self] toolId in
            self?.runTabTap(toolId)
        }
        bar.moreLoader = { [weak self] done in
            self?.loadMoreMenu(completion: done)
        }
        bar.onMoreAction = { [weak self] token in
            self?.runMoreAction(token)
        }
        view.addSubview(bar)

        // 位置 / 边距 / 高度全部跟随 Web 上报的 #tools 真实矩形。
        let top = bar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor)
        let leading = bar.leadingAnchor.constraint(equalTo: view.leadingAnchor)
        let trailing = bar.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        let height = bar.heightAnchor.constraint(equalToConstant: 64)
        NSLayoutConstraint.activate([top, leading, trailing, height])
        tabBar = bar
        tabTop = top
        tabLeading = leading
        tabTrailing = trailing
        tabHeight = height
    }

    private func handleNativeTabLayout(_ body: [String: Any]) {
        let enabled = (body["enabled"] as? Bool) ?? false
        let reportedH = (body["h"] as? NSNumber)?.doubleValue ?? 64
        let reportedX = (body["x"] as? NSNumber)?.doubleValue ?? 0
        let reportedY = (body["y"] as? NSNumber)?.doubleValue ?? 0
        let reportedW = (body["w"] as? NSNumber)?.doubleValue ?? 0
        let reportedRadius = (body["radius"] as? NSNumber)?.doubleValue ?? 0
        let vw = (body["vw"] as? NSNumber)?.doubleValue ?? 0
        let scale = vw > 0 ? max(web.bounds.width / CGFloat(vw), 0.01) : 1

        let height = max(48, CGFloat(reportedH) * scale)
        let x = CGFloat(reportedX) * scale
        let y = CGFloat(reportedY) * scale
        let w = CGFloat(reportedW) * scale
        let rightInset = max(0, web.bounds.width - x - w)
        let corner = CGFloat(reportedRadius) * scale

        let rawItems = body["items"] as? [[String: Any]] ?? []
        let items: [NativeTabBar.Item] = rawItems.compactMap { raw in
            guard let id = raw["id"] as? String, !id.isEmpty,
                  let title = raw["label"] as? String, !title.isEmpty else { return nil }
            return NativeTabBar.Item(
                id: id,
                title: title,
                icon: (raw["icon"] as? String) ?? "",
                active: (raw["active"] as? Bool) ?? false)
        }

        DispatchQueue.main.async { [weak self] in
            guard let self = self, let bar = self.tabBar else { return }
            self.tabTop?.constant = y
            self.tabLeading?.constant = x
            self.tabTrailing?.constant = -rightInset
            self.tabHeight?.constant = height
            bar.layer.cornerRadius = corner
            bar.layer.cornerCurve = .continuous
            if !items.isEmpty { bar.update(items) }

            let show = enabled && !items.isEmpty
            if show {
                bar.isHidden = false
                UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut]) {
                    bar.alpha = 1
                    self.view.layoutIfNeeded()
                }
            } else {
                UIView.animate(withDuration: 0.18, animations: {
                    bar.alpha = 0
                }, completion: { _ in
                    if self.tabBar?.alpha == 0 { bar.isHidden = true }
                })
            }
        }
    }

    private func runTabTap(_ toolId: String) {
        let range = toolId.range(of: "^[a-z0-9]{1,16}$", options: .regularExpression)
        guard range != nil else { return }
        web.evaluateJavaScript(
            "window.__irisNativeTabTap && window.__irisNativeTabTap('\(toolId)');",
            completionHandler: nil)
    }

    // MARK: - 原生玻璃缩放簇

    private func setupZoomBar() {
        let bar = NativeZoomBar()
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.isHidden = true
        bar.alpha = 0
        bar.onTap = { [weak self] key in self?.runZoomTap(key) }
        bar.onHold = { [weak self] key, phase in self?.runZoomHold(key, phase: phase) }
        view.addSubview(bar)
        // 子视图按网页绝对坐标摆放，容器本身铺满安全区；空白处由 hitTest 穿透。
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            bar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor)
        ])
        zoomBar = bar
    }

    private func handleNativeZoomLayout(_ body: [String: Any]) {
        let enabled = (body["enabled"] as? Bool) ?? false
        let vw = (body["vw"] as? NSNumber)?.doubleValue ?? 0
        let scale = vw > 0 ? max(web.bounds.width / CGFloat(vw), 0.01) : 1

        func scaled(_ value: Any?) -> CGFloat {
            CGFloat((value as? NSNumber)?.doubleValue ?? 0) * scale
        }
        func color(_ value: Any?) -> UIColor? {
            guard let arr = value as? [NSNumber], arr.count >= 3 else { return nil }
            let alpha = arr.count >= 4 ? CGFloat(arr[3].doubleValue) : 1
            return UIColor(red: CGFloat(arr[0].doubleValue) / 255.0,
                           green: CGFloat(arr[1].doubleValue) / 255.0,
                           blue: CGFloat(arr[2].doubleValue) / 255.0,
                           alpha: alpha)
        }

        let backgrounds: [NativeZoomBar.Background] =
            (body["backgrounds"] as? [[String: Any]] ?? []).map { d in
                NativeZoomBar.Background(
                    key: (d["key"] as? String) ?? "",
                    x: scaled(d["x"]), y: scaled(d["y"]),
                    w: scaled(d["w"]), h: scaled(d["h"]),
                    radius: scaled(d["radius"]))
            }
        let items: [NativeZoomBar.Item] =
            (body["items"] as? [[String: Any]] ?? []).map { d in
                NativeZoomBar.Item(
                    key: (d["key"] as? String) ?? "",
                    kind: (d["kind"] as? String) ?? "button",
                    x: scaled(d["x"]), y: scaled(d["y"]),
                    w: scaled(d["w"]), h: scaled(d["h"]),
                    text: (d["text"] as? String) ?? "",
                    active: (d["active"] as? Bool) ?? false)
            }
        let foreground = color(body["fg"])
        let accent = color(body["accent"])

        DispatchQueue.main.async { [weak self] in
            guard let self = self, let bar = self.zoomBar else { return }
            if enabled && !backgrounds.isEmpty && !items.isEmpty {
                bar.update(backgrounds: backgrounds, items: items,
                           foreground: foreground, accent: accent)
                bar.isHidden = false
                UIView.animate(withDuration: 0.18) { bar.alpha = 1 }
            } else {
                UIView.animate(withDuration: 0.15, animations: {
                    bar.alpha = 0
                }, completion: { _ in
                    if self.zoomBar?.alpha == 0 { bar.isHidden = true }
                })
            }
        }
    }

    private func runZoomTap(_ key: String) {
        guard key.range(of: "^[a-zA-Z]{1,12}$", options: .regularExpression) != nil else { return }
        web.evaluateJavaScript(
            "window.__irisNativeZoomTap && window.__irisNativeZoomTap('\(key)');",
            completionHandler: nil)
    }

    private func runZoomHold(_ key: String, phase: String) {
        guard key.range(of: "^[a-zA-Z]{1,12}$", options: .regularExpression) != nil,
              ["down", "up", "cancel"].contains(phase) else { return }
        web.evaluateJavaScript(
            "window.__irisNativeZoomHold && window.__irisNativeZoomHold('\(key)','\(phase)');",
            completionHandler: nil)
    }

    // MARK: - 「更多」原生菜单

    private func loadMoreMenu(completion: @escaping ([NativeTabBar.MoreGroup]) -> Void) {
        web.evaluateJavaScript(
            "window.__irisNativeMoreBuild ? window.__irisNativeMoreBuild() : ''"
        ) { [weak self] result, _ in
            guard let self = self else { completion([]); return }
            if let json = result as? String,
               let data = json.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let groups: [NativeTabBar.MoreGroup] =
                    (obj["groups"] as? [[String: Any]] ?? []).map { g in
                        let items: [NativeTabBar.MoreItem] =
                            (g["items"] as? [[String: Any]] ?? []).compactMap { it in
                                guard let token = it["token"] as? String,
                                      let title = it["title"] as? String,
                                      !title.isEmpty else { return nil }
                                return NativeTabBar.MoreItem(
                                    token: token, title: title,
                                    icon: (it["icon"] as? String) ?? "",
                                    active: (it["active"] as? Bool) ?? false)
                            }
                        return NativeTabBar.MoreGroup(
                            title: g["title"] as? String, items: items)
                    }
                    .filter { !$0.items.isEmpty }
                if !groups.isEmpty {
                    completion(groups)
                    return
                }
            }
            // 取不到分组时也不要回放网页 more 点击：那会重新弹出旧的 #moreMenu 网格，
            // 与原生菜单互相打架。网页桥保证至少有「搜索 / 设置」一组；真为空时菜单留空，
            // 下次展开会通过 UIDeferredMenuElement 重新拉取。
            NSLog("[iris] native more menu empty: %@", result as? String ?? "nil")
            completion([])
        }
    }

    private func runMoreAction(_ token: String) {
        guard token.range(of: "^[a-z0-9-]{1,32}$", options: .regularExpression) != nil else { return }
        web.evaluateJavaScript(
            "window.__irisNativeMoreAction && window.__irisNativeMoreAction('\(token)');",
            completionHandler: nil)
    }

    /// 每次整页加载（含热更切换）后重新声明原生能力并请求一次布局。
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        webView.evaluateJavaScript(
            "window.__irisNativeBarV=3;window.__irisNativeTabV=1;window.__irisNativeZoomV=1;" +
            "window.__irisNativeBarReady&&window.__irisNativeBarReady();",
            completionHandler: nil)
    }

    private func finish() {
        guard let s = session else { return }
        session = nil
        s.close()
        let url = s.fileURL

        // 页面导出的「实况配对素材」是 ZIP：封面 + 视频，直接写成原生 Live Photo。
        // 不靠 mime 判断——页面造包时可能不带类型，按文件头 PK\x03\x04 才稳。
        if isZipFile(url) {
            let hud = IrisExportHUD.show(
                on: self,
                text: IrisStyleExport.isEnabled ? "正在写入实况摄影风格…" : "正在保存实况…")
            let handled = LivePhotoExport.saveIfPair(zipURL: url) { [weak self] ok in
                DispatchQueue.main.async {
                    let showError = {
                        if !ok {
                            self?.alert("实况保存失败", "相册可能拒绝了这条写入，试试重新导出一次。")
                        }
                    }
                    if let hud {
                        hud.hide(completion: showError)
                    } else {
                        showError()
                    }
                }
            }
            if handled {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                return
            }
            hud?.hide {}
        }

        let isImage = s.mime.hasPrefix("image/")
        let isVideo = s.mime.hasPrefix("video/")
        if isImage && IrisStyleExport.isEnabled {
            exportImageWithOptionalInjection(url)
            return
        }
        if isImage || isVideo { saveToPhotos(url, isVideo: isVideo) }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        share(url)
    }

    /// 开启「HEIC 风格注入」后，图片先在后台做风格容器移植；不支持或失败都回退原文件，
    /// 保证网页导出的成品一定能存相册 / 分享。
    private func exportImageWithOptionalInjection(_ url: URL) {
        let hud = IrisExportHUD.show(on: self, text: "正在写入摄影风格…")
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()

        DispatchQueue.global(qos: .userInitiated).async {
            let result = IrisStyleExport.injectIfPossible(source: url)
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                hud?.hide {
                    switch result {
                    case .success(let injectedURL?):
                        self.saveToPhotos(injectedURL, isVideo: false)
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                        self.share(injectedURL)
                    case .success(nil):
                        // PNG / WebP 等不做风格注入的类型，按原文件保存分享。
                        self.saveToPhotos(url, isVideo: false)
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        self.share(url)
                    case .failure:
                        self.saveToPhotos(url, isVideo: false)
                        UINotificationFeedbackGenerator().notificationOccurred(.warning)
                        self.share(url)
                    }
                }
            }
        }
    }

    private func isZipFile(_ url: URL) -> Bool {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? fh.close() }
        return (fh.readData(ofLength: 4) == Data([0x50, 0x4b, 0x03, 0x04]))
    }

    /// 热更新确认：只有 pending 与当前已加载页确实不同才问。
    /// 选“稍后提醒”什么都不做——旧页面继续用，下次启动还会再问一次。
    private func offerHotUpdate() {
        guard let pending = HotUpdate.pendingPage(),
              HotUpdate.sha256(of: pending) != loadedPageSHA,
              presentedViewController == nil else { return }
        let version = HotUpdate.version(of: pending)
        let sheet = UIAlertController(
            title: "发现新版本页面",
            message: "已下载 \(version.isEmpty ? "新页面" : version)，是否立即加载？\n现在加载会重开当前页面；选“稍后提醒”则保持现状，下次启动再问你。",
            preferredStyle: .alert)
        sheet.addAction(UIAlertAction(title: "立即加载", style: .default) { [weak self] _ in
            guard let self = self, let page = HotUpdate.promotePending() else { return }
            self.loadedPageSHA = HotUpdate.sha256(of: page)
            self.loadPage(page)
        })
        sheet.addAction(UIAlertAction(title: "稍后提醒", style: .cancel))
        present(sheet, animated: true)
    }

    private func alert(_ title: String, _ body: String) {
        let ac = UIAlertController(title: title, message: body, preferredStyle: .alert)
        ac.addAction(UIAlertAction(title: "好", style: .default))
        present(ac, animated: true)
    }

    private func saveToPhotos(_ url: URL, isVideo: Bool) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else { return }
            PHPhotoLibrary.shared().performChanges {
                if isVideo {
                    _ = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
                } else {
                    _ = PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: url)
                }
            } completionHandler: { _, _ in }
        }
    }

    private func share(_ url: URL) {
        if presentedViewController != nil { return }   // 连导多张时不叠弹面板
        let ac = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if let pop = ac.popoverPresentationController {
            pop.sourceView = view
            pop.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
            pop.permittedArrowDirections = []
        }
        present(ac, animated: true)
    }

    // MARK: - 链接

    /// 回环服务万一被系统拦下（ATS 或端口异常），别留一屏白：
    /// 退回原来的文件加载，页面至少能用，只是这一轮没有相机。
    func webView(_ webView: WKWebView,
                 didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        guard let page = pageServer.pageURL,
              let scheme = webView.url?.scheme, scheme == "http" else { return }
        NSLog("[iris] loopback load failed: %@", error.localizedDescription)
        web.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
    }

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let url = navigationAction.request.url,
           navigationAction.navigationType == .linkActivated,
           let scheme = url.scheme, scheme == "http" || scheme == "https" {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }
}
