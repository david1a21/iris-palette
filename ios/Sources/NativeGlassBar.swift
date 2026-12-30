import UIKit

/// iOS 26 原生液态玻璃顶栏（第一版只覆盖手机默认形态的主界面顶栏）。
///
/// 设计要点：
/// - 材质是系统 `UIGlassEffect`，不是 Web 端 backdrop-filter 模拟；
///   iOS 26 以下回退到系统深色毛玻璃，保证可用。
/// - 按钮放在玻璃的 `contentView` 上，文字/图标清晰，不会被材质糊住。
/// - 普通按钮通过 `onWebAction` 回放成 Web 原 DOM 点击（菜单 / 全部功能 / 导出），
///   「换照片」直接走原生 PHPicker，避免 JS 合成点击被手势时间闸拦住。
/// - 栏的高度、副标题、显隐全部由 Web 侧按真实布局上报，外壳不猜尺寸。
final class NativeGlassBar: UIView {

    /// 回放 Web 按钮：参数为 DOM id（btnSimpleAll）。
    /// 菜单 / 导出（tag 1 / 4）在 2.3.1 起改由系统 UIMenu 承载，见 installMenu。
    var onWebAction: ((String) -> Void)?
    /// 「换照片」：直接拉起原生选图（含实况配对）。
    var onPickPhotos: (() -> Void)?
    /// 选中原生菜单中的某一项：参数是网页 build 时分配的临时 token。
    var onMenuAction: ((String) -> Void)?

    private let subLabel = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = true
        accessibilityIdentifier = "irisNativeGlassBar"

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

        let content = effectView.contentView

        let menu = makeIconButton("line.3.horizontal", tag: 1, accessibility: "菜单")
        let all = makeIconButton("square.grid.2x2", tag: 2, accessibility: "全部功能")
        let photo = makeIconButton("photo.badge.plus", tag: 3, accessibility: "换照片")

        let export = UIButton(type: .system)
        export.tag = 4
        export.accessibilityLabel = "导出"
        var cfg = UIButton.Configuration.filled()
        cfg.title = "导出"
        cfg.cornerStyle = .capsule
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 7, leading: 15, bottom: 7, trailing: 15)
        // 与 Web 主按钮同一支荧光黄绿强调色
        cfg.baseBackgroundColor = UIColor(red: 201.0 / 255.0, green: 249.0 / 255.0,
                                          blue: 75.0 / 255.0, alpha: 1.0)
        cfg.baseForegroundColor = UIColor(red: 12.0 / 255.0, green: 14.0 / 255.0,
                                          blue: 8.0 / 255.0, alpha: 1.0)
        cfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = .systemFont(ofSize: 13.5, weight: .semibold)
            return out
        }
        export.configuration = cfg
        export.addTarget(self, action: #selector(handleTap(_:)), for: .touchUpInside)

        let dot = UIView()
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.backgroundColor = UIColor(red: 201.0 / 255.0, green: 249.0 / 255.0,
                                      blue: 75.0 / 255.0, alpha: 1.0)
        dot.layer.cornerRadius = 4

        let titleLabel = UILabel()
        titleLabel.text = "Iris"
        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        titleLabel.textColor = .white

        subLabel.font = .systemFont(ofSize: 10, weight: .regular)
        subLabel.textColor = UIColor(white: 1, alpha: 0.55)
        subLabel.text = ""

        let textStack = UIStackView(arrangedSubviews: [titleLabel, subLabel])
        textStack.axis = .vertical
        textStack.spacing = 1

        let brand = UIStackView(arrangedSubviews: [dot, textStack])
        brand.axis = .horizontal
        brand.alignment = .center
        brand.spacing = 8
        brand.setContentHuggingPriority(.defaultLow, for: .horizontal)
        textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let right = UIStackView(arrangedSubviews: [all, photo, export])
        right.axis = .horizontal
        right.alignment = .center
        right.spacing = 4

        let row = UIStackView(arrangedSubviews: [menu, brand, right])
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(row)

        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
            row.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -10),
            row.topAnchor.constraint(equalTo: content.topAnchor),
            row.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            dot.widthAnchor.constraint(equalToConstant: 8),
            dot.heightAnchor.constraint(equalToConstant: 8)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 同步 Web 顶栏副标题（文件名 / 状态提示）；为空时收起。
    func update(subtitle: String?) {
        let text = (subtitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        subLabel.text = text
        subLabel.isHidden = text.isEmpty
    }

    // MARK: - Private

    private func makeIconButton(_ symbol: String, tag: Int, accessibility: String) -> UIButton {
        let button = UIButton(type: .system)
        button.tag = tag
        button.accessibilityLabel = accessibility
        let image = UIImage(systemName: symbol,
                            withConfiguration: UIImage.SymbolConfiguration(pointSize: 16.5,
                                                                            weight: .semibold))
        var cfg = UIButton.Configuration.plain()
        cfg.image = image
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8)
        button.configuration = cfg
        button.tintColor = .white
        button.addTarget(self, action: #selector(handleTap(_:)), for: .touchUpInside)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(equalToConstant: 36).isActive = true
        button.heightAnchor.constraint(equalToConstant: 36).isActive = true
        return button
    }

    @objc private func handleTap(_ sender: UIButton) {
        switch sender.tag {
        case 2:
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            onWebAction?("btnSimpleAll")
        case 3:
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            onPickPhotos?()
        default:
            // tag 1（功能菜单）/ 4（导出）由 UIMenu 主操作接管，不走点击回放。
            break
        }
    }

    // MARK: - 原生玻璃菜单（iOS 26 由 UIMenu 自动呈现 Liquid Glass）

    struct MenuItem {
        let token: String
        let title: String
        let subtitle: String?
        let icon: String?
        let disabled: Bool
        let checked: Bool
    }

    struct MenuGroup {
        let title: String?
        let items: [MenuItem]
    }

    /// 把指定 tag 的按钮（1=功能菜单，4=导出）变成系统菜单入口。
    /// loader 在菜单每次即将展开时异步返回最新分组，保证禁用态 / 副标题实时。
    func installMenu(tag: Int,
                     loader: @escaping (@escaping ([MenuGroup]) -> Void) -> Void) {
        guard let button = viewWithTag(tag) as? UIButton else { return }
        let deferred = UIDeferredMenuElement.uncached { [weak self] completion in
            loader { groups in
                guard let self = self else {
                    completion([])
                    return
                }
                completion(self.makeMenuElements(groups))
            }
        }
        button.menu = UIMenu(title: "", children: [deferred])
        button.showsMenuAsPrimaryAction = true
    }

    private func makeMenuElements(_ groups: [MenuGroup]) -> [UIMenuElement] {
        var elements: [UIMenuElement] = []
        for group in groups {
            let actions: [UIAction] = group.items.map { item in
                let image = UIImage(systemName: Self.symbolName(for: item.icon))
                var attributes: UIMenuElement.Attributes = []
                if item.disabled { attributes.insert(.disabled) }
                let state: UIMenuElement.State = item.checked ? .on : .off

                let action = UIAction(title: item.title,
                                      image: image,
                                      identifier: nil,
                                      attributes: attributes,
                                      state: state) { [weak self] _ in
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    self?.onMenuAction?(item.token)
                }
                if let subtitle = item.subtitle, !subtitle.isEmpty {
                    action.subtitle = subtitle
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

    /// 网页给出的语义图标键 → SF Symbols。未知键统一用圆点，不影响功能。
    private static func symbolName(for key: String?) -> String {
        switch key ?? "" {
        case "undo": return "arrow.uturn.backward"
        case "redo": return "arrow.uturn.forward"
        case "reset": return "arrow.counterclockwise"
        case "focus": return "viewfinder"
        case "tone": return "paintpalette"
        case "search": return "magnifyingglass"
        case "camera": return "camera"
        case "settings": return "gearshape"
        case "photo": return "photo"
        case "gif", "video": return "video"
        case "studio", "exportSettings": return "slider.horizontal.3"
        case "pair", "bundle": return "archivebox"
        default: return "circle"
        }
    }
}
