import UIKit

/// iOS 26 原生液态玻璃底部工具条（调色盘 / 滤镜 / 调整 / 元素 / 更多）。
///
/// 与 `NativeGlassBar` 同一套思路：材质是系统 `UIGlassEffect`（旧系统回退深色毛玻璃），
/// 按钮是原生 `UIButton`，位置 / 尺寸 / 选中项全部由网页按真实 `#tools` 矩形上报，
/// 点选后回放对应网页按钮的 click。网页只保留布局盒，不在这里重写任何工具逻辑。
final class NativeTabBar: UIView {

    struct Item: Equatable {
        let id: String
        let title: String
        let icon: String
        let active: Bool
    }

    /// 点选某个工具，参数为网页 `data-tool-id`（plate/filters/adjust/elements/more…）。
    var onTap: ((String) -> Void)?

    // MARK: 「更多」原生分组菜单（v2.3.3）

    struct MoreItem {
        let token: String
        let title: String
        let icon: String
        let active: Bool
    }

    struct MoreGroup {
        let title: String?
        let items: [MoreItem]
    }

    /// 每次展开时异步向网页索取最新分组；为 nil 时「更多」仍走普通点击回退。
    var moreLoader: ((@escaping ([MoreGroup]) -> Void) -> Void)?
    var onMoreAction: ((String) -> Void)?

    private let stack = UIStackView()
    private var items: [Item] = []

    /// 与网页 `--accent` 选中态一致的蓝色胶囊。
    private let activeTint = UIColor(red: 74.0 / 255.0, green: 150.0 / 255.0,
                                     blue: 1.0, alpha: 1.0)
    private let idleForeground = UIColor(white: 1, alpha: 0.58)

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = true
        accessibilityIdentifier = "irisNativeTabBar"

        let effect: UIVisualEffect
        if #available(iOS 26.0, *) {
            let glass = UIGlassEffect()
            glass.isInteractive = true
            effect = glass
        } else {
            effect = UIBlurEffect(style: .systemChromeMaterialDark)
        }

        let effectView = UIVisualEffectView(effect: effect)
        effectView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(effectView)
        NSLayoutConstraint.activate([
            effectView.topAnchor.constraint(equalTo: topAnchor),
            effectView.leadingAnchor.constraint(equalTo: leadingAnchor),
            effectView.trailingAnchor.constraint(equalTo: trailingAnchor),
            effectView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        stack.axis = .horizontal
        stack.distribution = .fillEqually
        stack.alignment = .fill
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        effectView.contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: effectView.contentView.topAnchor, constant: 5),
            stack.bottomAnchor.constraint(equalTo: effectView.contentView.bottomAnchor, constant: -6),
            stack.leadingAnchor.constraint(equalTo: effectView.contentView.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: effectView.contentView.trailingAnchor, constant: -8)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 同步网页工具项；id 序列不变时只刷新选中态，避免切换时重建按钮打断按压动画。
    func update(_ newItems: [Item]) {
        let sameIds = newItems.map(\.id) == items.map(\.id)
        items = newItems
        if !sameIds || stack.arrangedSubviews.count != newItems.count {
            rebuild()
        } else {
            for (index, view) in stack.arrangedSubviews.enumerated() {
                guard let button = view as? UIButton, index < items.count else { continue }
                applyStyle(to: button, item: items[index])
            }
        }
    }

    // MARK: - Private

    private func rebuild() {
        stack.arrangedSubviews.forEach {
            stack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        for (index, item) in items.enumerated() {
            let button = UIButton(type: .system)
            button.tag = index
            button.accessibilityLabel = item.title
            applyStyle(to: button, item: item)
            if item.id == "more", let loader = moreLoader {
                // 「更多」只由系统 UIMenu 承载：不再挂 touchUpInside 回放，
                // 否则点击会同时触发网页 .click()，闪出旧的 #moreMenu 网格。
                let deferred = UIDeferredMenuElement.uncached { [weak self] completion in
                    loader { groups in
                        guard let self = self else { completion([]); return }
                        completion(self.makeMoreElements(groups))
                    }
                }
                button.menu = UIMenu(title: "", children: [deferred])
                button.showsMenuAsPrimaryAction = true
            } else {
                button.addTarget(self, action: #selector(handleTap(_:)), for: .touchUpInside)
            }
            stack.addArrangedSubview(button)
        }
    }

    private func applyStyle(to button: UIButton, item: Item) {
        var cfg = UIButton.Configuration.plain()
        cfg.title = item.title
        cfg.image = UIImage(systemName: Self.symbolName(for: item.icon))
        cfg.imagePlacement = .top
        cfg.imagePadding = 4
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 2, bottom: 6, trailing: 2)
        cfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = .systemFont(ofSize: 10.5, weight: .semibold)
            return out
        }
        if item.active {
            cfg.baseForegroundColor = .white
            cfg.background.backgroundColor = activeTint
            cfg.background.cornerRadius = 13
        } else {
            cfg.baseForegroundColor = idleForeground
            cfg.background.backgroundColor = .clear
            cfg.background.cornerRadius = 13
        }
        button.configuration = cfg
        button.tintColor = item.active ? .white : idleForeground
    }

    @objc private func handleTap(_ sender: UIButton) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        let index = sender.tag
        guard index >= 0, index < items.count else { return }
        onTap?(items[index].id)
    }

    /// 网页图标键（TOOLS[].icon / data-tool-id）→ SF Symbols。
    private static func symbolName(for key: String?) -> String {
        switch key ?? "" {
        case "plate": return "scope"
        case "filters": return "square.grid.2x2"
        case "adjust": return "slider.horizontal.3"
        case "elements": return "square.stack.3d.up"
        case "more": return "ellipsis"
        case "local": return "paintbrush.pointed"
        case "grade": return "circle.lefthalf.filled"
        case "light": return "sun.max"
        case "hsl": return "dial.medium"
        case "curve": return "waveform.path"
        case "crop": return "crop"
        case "blur": return "circle.dashed"
        case "presets": return "square.stack"
        case "book": return "book"
        default: return "circle"
        }
    }

    // MARK: - 「更多」菜单

    private func makeMoreElements(_ groups: [MoreGroup]) -> [UIMenuElement] {
        var elements: [UIMenuElement] = []
        for group in groups {
            let actions: [UIAction] = group.items.map { item in
                let action = UIAction(
                    title: item.title,
                    image: UIImage(systemName: Self.moreSymbol(for: item.icon)),
                    state: item.active ? .on : .off) { [weak self] _ in
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        self?.onMoreAction?(item.token)
                    }
                return action
            }
            let title = group.title ?? ""
            if title.isEmpty && groups.count == 1 {
                elements.append(contentsOf: actions)
            } else {
                elements.append(UIMenu(title: title,
                                       options: .displayInline,
                                       children: actions))
            }
        }
        return elements
    }

    /// 「更多」面板里的工具 / 入口图标 → SF Symbols。
    private static func moreSymbol(for key: String) -> String {
        switch key {
        case "local": return "circle.lefthalf.filled"
        case "grade": return "circle.grid.3x3"
        case "light": return "sun.max"
        case "hsl": return "dial.medium"
        case "curve": return "waveform.path"
        case "bokeh": return "camera.aperture"
        case "crop": return "crop"
        case "presets": return "star"
        case "search": return "magnifyingglass"
        case "settings": return "gearshape"
        case "simple": return "square.grid.2x2"
        default: return "circle"
        }
    }
}
