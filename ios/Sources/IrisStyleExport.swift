import UIKit
import ImageIO
import UniformTypeIdentifiers

/// Iris 导出成品 → 苹果摄影风格 HEIC 的可选注入链路。
///
/// 网页导出的是已经重渲染的位图，原 HEIC 的 HDR/分块结构与新像素不再匹配，因此走
/// `RasterImport.convertedForPort` 重建标准 iPhone 形态 HEIC（受 donor 模板网格约束，
/// 约 12MP），再以 converted/SDR 实验路径调用 `StylePorter` 写入摄影风格数据。
/// 任何一步不适用或失败都返回 nil / 抛错，由调用方回退到原始导出文件，绝不丢图。
enum IrisStyleExport {
    /// 持久化开关：开启后每次导出照片自动尝试注入；关闭时完全保持原有全分辨率保存。
    static let defaultsKey = "iris.export.injectPhotographicStyle"
    /// 原生导出菜单里的开关 token（不回传网页，由壳自行处理）。
    static let menuToken = "__iris_toggle_heic_inject__"

    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: defaultsKey)
    }

    static func setEnabled(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: defaultsKey)
    }

    /// 仅对 JPEG / HEIC / HEIF 照片尝试注入；PNG（截图、透明合成）、WebP 等返回 nil，
    /// 由调用方按原格式保存。必须在后台线程调用（编码与风格移植较重）。
    static func injectIfPossible(source url: URL) -> Result<URL?, Error> {
        do {
            let data = try Data(contentsOf: url)
            guard let uti = imageUTI(data), isPhotographicUTI(uti) else {
                NSLog("[iris] inject skip: not a photographic JPEG/HEIC (%@)",
                      imageUTI(data) ?? "unknown")
                return .success(nil)
            }

            // convertedForPort 会把任意位图重建成 donor 匹配的 iPhone 形态 HEIC；
            // 若原图本身已是可移植 HEIC，它可能返回 nil，此时直接尝试原始数据。
            let portData: Data
            let converted: Bool
            if let rebuilt = try RasterImport.convertedForPort(
                data, captureDate: nil, allowSDR: true
            ) {
                portData = rebuilt
                converted = true
            } else if UTType(uti)?.conforms(to: .heic) == true
                        || UTType(uti)?.conforms(to: .heif) == true {
                portData = data
                converted = false
            } else {
                return .success(nil)
            }

            // 与 Palettify Share 扩展的“任意图”生产路径一致：converted/SDR，
            // analyzePhoto 与 texture 保持默认开启，端侧人脸检测关闭（Iris 不带该模型）。
            let options = StylePortOptions(
                sdr: converted,
                converted: converted,
                detectPeople: false
            )
            let result = try StylePorter().patch(portData, options: options)

            let out = SaveSession.dir().appendingPathComponent(
                "Iris_Style_\(Int(Date().timeIntervalSince1970)).HEIC"
            )
            try result.data.write(to: out, options: .atomic)
            NSLog("[iris] HEIC style injected, texture=%@",
                  result.report.addedTexture ? "yes" : "no")
            return .success(out)
        } catch {
            NSLog("[iris] HEIC inject failed, fallback to original: %@",
                  error.localizedDescription)
            return .failure(error)
        }
    }

    private static func imageUTI(_ data: Data) -> String? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) else { return nil }
        return type as String
    }

    private static func isPhotographicUTI(_ uti: String) -> Bool {
        guard let type = UTType(uti) else { return false }
        return type.conforms(to: .jpeg)
            || type.conforms(to: .heic)
            || type.conforms(to: .heif)
    }
}

/// 注入需要数秒，用一个轻量系统 HUD 告诉用户仍在处理，避免误以为导出卡死。
final class IrisExportHUD {
    private var alert: UIAlertController?

    @discardableResult
    static func show(on viewController: UIViewController, text: String) -> IrisExportHUD? {
        guard viewController.presentedViewController == nil else { return nil }
        let hud = IrisExportHUD()
        let ac = UIAlertController(title: nil,
                                  message: "\n\n\(text)",
                                  preferredStyle: .alert)
        let spinner = UIActivityIndicatorView(style: .large)
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.startAnimating()
        ac.view.addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: ac.view.centerXAnchor),
            spinner.topAnchor.constraint(equalTo: ac.view.topAnchor, constant: 18)
        ])
        hud.alert = ac
        viewController.present(ac, animated: true)
        return hud
    }

    func hide(completion: @escaping () -> Void) {
        guard let ac = alert else {
            completion()
            return
        }
        alert = nil
        ac.dismiss(animated: true, completion: completion)
    }
}
