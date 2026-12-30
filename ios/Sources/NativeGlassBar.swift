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

    /// 回放 Web 按钮：参数为 DOM id（btnMenu / btnSimpleAll / btnSave）。
    var onWebAction: ((String) -> Void)?
    /// 「换照片」：直接拉起原生选图（含实况配对）。
    var onPickPhotos: (() -> Void)?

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
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        switch sender.tag {
        case 1: onWebAction?("btnMenu")
        case 2: onWebAction?("btnSimpleAll")
        case 3: onPickPhotos?()
        case 4: onWebAction?("btnSave")
        default: break
        }
    }
}
