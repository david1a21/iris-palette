import UIKit
import ImageIO

/// Iris 导出成品 → 苹果摄影风格 HEIC 的可选注入链路。
///
/// 网页导出的是已经重渲染的位图（默认 PNG），原 HEIC 的 HDR/分块结构与新像素不再匹配，
/// 因此走 `RasterImport.convertedForPort` 重建 iPhone 形态 HEIC，再以 converted/SDR
/// 实验路径调用 `StylePorter` 写入摄影风格数据。主图分块预算已按独立 App 放宽到
/// 8192 长边（见 `RasterImport.maxTiles`），风格 delta 网格本身仍是独立低分辨率网格。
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

    /// 对任意 ImageIO 可解码的导出图（含 Iris 默认 PNG、JPEG、WebP）尝试注入；
    /// 无法解码或移植失败时由调用方按原文件保存。必须在后台线程调用（高分辨率编码较重）。
    static func injectIfPossible(source url: URL) -> Result<URL?, Error> {
        do {
            let data = try Data(contentsOf: url)
            // Iris 网页默认导出 PNG（也可能是 JPEG/WebP）。不再按格式跳过：只要 ImageIO
            // 能解码，就交给 RasterImport 重建成可移植 HEIC；它内部对已是可移植的原生
            // HEIC 会返回 nil。解码/移植失败由外层 catch 回退原文件。
            guard imageUTI(data) != nil else {
                NSLog("[iris] inject skip: not a decodable image")
                return .success(nil)
            }

            let portData: Data
            let converted: Bool
            if let rebuilt = try RasterImport.convertedForPort(
                data, captureDate: nil, allowSDR: true
            ) {
                portData = rebuilt
                converted = true
            } else {
                // 仅当原图本身就是可直接移植的 HEIC 时 convertedForPort 才返回 nil。
                portData = data
                converted = false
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
