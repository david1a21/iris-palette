import UIKit

/// v2.3.3 缩放簇原生玻璃镜像：`− / 百分比 / + / 适应填满 / 按住对比`。
///
/// 与底部工具条同一思路：网页保留布局盒并把可见底色 / 文字透明化，
/// 本视图按网页上报的绝对矩形放玻璃背景与原生控件。区别是缩放簇可能拆成
/// `.zoomctl` 与独立的 `#cmp` 两个胶囊，且对比键需要“按住看原图”，
/// 因此用固定 key 的子视图 + 按下 / 抬起回调，而不是整组 UIStackView。
///
/// 容器自身空白区域不接收触摸（hitTest 返回 nil），画布缩放 / 拖动手势不被遮挡；
/// 只有真实控件矩形可点。业务手势仍由网页 `__irisNativeZoomTap/Hold` 回放。
final class NativeZoomBar: UIView {

    struct Background {
        let key: String
        let x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat
        let radius: CGFloat
    }

    struct Item {
        let key: String
        let kind: String          // "button" | "label" | "hold"
        let x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat
        let text: String
        let active: Bool
    }

    var onTap: ((String) -> Void)?
    /// phase: "down" | "up" | "cancel"，目前只有对比键使用。
    var onHold: ((String, String) -> Void)?

    private var bgViews: [String: UIVisualEffectView] = [:]
    private var buttons: [String: UIButton] = [:]
    private var labels: [String: UILabel] = [:]

    private var fg = UIColor(white: 1, alpha: 0.58)
    private var accent = UIColor(red: 0.36, green: 0.62, blue: 1.0, alpha: 1)

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = true
        accessibilityIdentifier = "irisNativeZoomBar"
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 空白处穿透给下层 WKWebView，只有按钮 / 标签自身命中。
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }

    // MARK: - 子视图懒加载

    private func glassBackground(for key: String) -> UIVisualEffectView {
        if let v = bgViews[key] { return v }
        let effect: UIVisualEffect
        if #available(iOS 26.0, *) {
            let glass = UIGlassEffect()
            glass.isInteractive = true
            effect = glass
        } else {
            effect = UIBlurEffect(style: .systemChromeMaterialDark)
        }
        let v = UIVisualEffectView(effect: effect)
        v.clipsToBounds = true
        v.layer.cornerCurve = .continuous
        v.isHidden = true
        v.alpha = 0
        insertSubview(v, at: 0)
        bgViews[key] = v
        return v
    }

    private func button(for key: String) -> UIButton {
        if let b = buttons[key] { return b }
        let b = UIButton(type: .system)
        b.accessibilityIdentifier = key
        b.accessibilityLabel = key
        b.addTarget(self, action: #selector(handleTap(_:)), for: .touchUpInside)
        b.addTarget(self, action: #selector(handleDown(_:)), for: .touchDown)
        b.addTarget(self, action: #selector(handleUp(_:)),
                    for: [.touchUpInside, .touchUpOutside, .touchCancel])
        addSubview(b)
        buttons[key] = b
        return b
    }

    private func label(for key: String) -> UILabel {
        if let l = labels[key] { return l }
        let l = UILabel()
        l.accessibilityIdentifier = key
        l.textAlignment = .center
        l.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        addSubview(l)
        labels[key] = l
        return l
    }

    // MARK: - 数据刷新

    func update(backgrounds: [Background],
                items: [Item],
                foreground: UIColor?,
                accent: UIColor?) {
        if let foreground { self.fg = foreground }
        if let accent { self.accent = accent }

        let activeBgKeys = Set(backgrounds.map(\.key))
        for (key, v) in bgViews where !activeBgKeys.contains(key) {
            v.isHidden = true
        }
        for bg in backgrounds {
            let v = glassBackground(for: bg.key)
            v.frame = CGRect(x: bg.x, y: bg.y, width: bg.w, height: bg.h)
            v.layer.cornerRadius = bg.radius
            if v.isHidden {
                v.isHidden = false
                UIView.animate(withDuration: 0.18) { v.alpha = 1 }
            }
        }

        let activeItemKeys = Set(items.map(\.key))
        for (key, b) in buttons where !activeItemKeys.contains(key) { b.isHidden = true }
        for (key, l) in labels where !activeItemKeys.contains(key) { l.isHidden = true }

        for item in items {
            let frame = CGRect(x: item.x, y: item.y, width: item.w, height: item.h)
            if item.kind == "label" {
                let l = label(for: item.key)
                l.frame = frame
                l.text = item.text
                l.textColor = fg
                l.isHidden = false
            } else {
                let b = button(for: item.key)
                b.frame = frame
                applyStyle(to: b, item: item)
                b.isHidden = false
            }
        }
    }

    private func applyStyle(to b: UIButton, item: Item) {
        var cfg = UIButton.Configuration.plain()
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 2, leading: 4, bottom: 2, trailing: 4)

        let isCompare = item.key == "cmp"
        if isCompare {
            cfg.image = UIImage(systemName: "circle.lefthalf.filled")
            // 窄屏（被塞进缩放胶囊）时只放得下图标。
            if item.w >= 52 && !item.text.isEmpty { cfg.title = item.text }
            cfg.imagePlacement = .leading
            cfg.imagePadding = 3
            cfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                var out = incoming
                out.font = .systemFont(ofSize: 11.5, weight: .semibold)
                return out
            }
            if item.active {
                cfg.background.backgroundColor = accent
                cfg.background.cornerRadius = 11
                cfg.baseForegroundColor = .white
            } else {
                cfg.background.backgroundColor = .clear
                cfg.baseForegroundColor = fg
            }
        } else if let symbol = Self.symbolName(for: item.key) {
            cfg.image = UIImage(systemName: symbol)
            cfg.baseForegroundColor = item.active ? accent : fg
        } else {
            cfg.title = item.text
            cfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                var out = incoming
                out.font = .systemFont(ofSize: 11.5,
                                       weight: item.active ? .bold : .medium)
                return out
            }
            cfg.baseForegroundColor = item.active ? accent : fg
        }
        b.configuration = cfg
        b.tintColor = (isCompare && item.active) ? .white : (item.active ? accent : fg)
    }

    // MARK: - 事件

    private func key(of view: UIView) -> String {
        view.accessibilityIdentifier ?? ""
    }

    @objc private func handleDown(_ sender: UIButton) {
        let k = key(of: sender)
        guard k == "cmp" else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        onHold?(k, "down")
    }

    @objc private func handleUp(_ sender: UIButton) {
        let k = key(of: sender)
        guard k == "cmp" else { return }
        onHold?(k, "up")
    }

    @objc private func handleTap(_ sender: UIButton) {
        let k = key(of: sender)
        // 对比键的轻点 / 长按完全由 down/up 回灌的指针事件判定，避免双触发。
        guard k != "cmp" else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        onTap?(k)
    }

    private static func symbolName(for key: String) -> String? {
        switch key {
        case "zOut": return "minus"
        case "zIn": return "plus"
        case "zFit": return "arrow.up.left.and.arrow.down.right"
        default: return nil
        }
    }
}
