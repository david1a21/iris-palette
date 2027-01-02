import Foundation
import AVFoundation

/// Iris 实况照片的摄影风格注入编排，对齐 Palettify `PortQueue.port` + `LivePhotoStyler`。
///
/// 一致性原则（2.3.9 修正）：相册编辑要求「静帧风格 schema / MakerNote」与「配对视频风格轨」
/// 成套存在。因此只有当静帧 graft 与视频风格部件都成功、且输出可被 AVFoundation 读取时，
/// 才返回 `injected = true`；任何一步不完整都返回失败，由调用方整条回退到未注入的普通实况，
/// 绝不再保存“带实况风格标记的封面 + 缺风格轨视频”这种会导致相册“无法加载此照片”的半成品。
///
/// 必须在后台线程调用（静帧编码与视频封装都较重）。
enum IrisLivePhotoStyle {
    struct Pair {
        /// 成功时为注入静帧；失败时调用方不应使用，直接回退原始静帧。
        var photoURL: URL
        /// 成功时为补齐风格轨的视频；失败时调用方应回退原始配对视频。
        var videoURL: URL
        var injected: Bool
        var texture: Bool
        var note: String?
    }

    static func enhance(photo: URL, video: URL, identifier: String) -> Pair {
        let fallback = Pair(photoURL: photo, videoURL: video,
                            injected: false, texture: false, note: nil)

        // MARK: - 静帧风格移植

        let styledPhotoURL: URL
        let addedTexture: Bool
        do {
            let source = try Data(contentsOf: photo)

            // preparePhoto 产出的是系统编码的普通 SDR HEIC（无风格 graph / delta map），
            // convertedForPort 会重建成 porter 可 graft 的 iPhone 形态网格 HEIC；
            // carryExif 原样搬运 MakerApple 17（实况 content identifier）。
            let portData: Data
            let converted: Bool
            if let rebuilt = try RasterImport.convertedForPort(
                source, captureDate: nil, allowSDR: true
            ) {
                portData = rebuilt
                converted = true
            } else {
                portData = source
                converted = false
            }

            let options = StylePortOptions(
                analyzePhoto: true,
                texture: true,
                livePhoto: true,
                sdr: true,
                converted: converted,
                detectPeople: false
            )
            let result = try StylePorter().patch(portData, options: options)

            // graft 后若能读到实况标识却与配对视频不一致，相册会拆对，直接判失败回退。
            if let kept = AppleExif.contentIdentifier(ofHEIC: result.data),
               !kept.isEmpty, kept != identifier {
                var f = fallback
                f.note = "风格结果实况标识不一致"
                return f
            }

            let out = try makeOutputURL(prefix: "Iris_Live_Style", ext: "HEIC")
            try result.data.write(to: out, options: .atomic)
            styledPhotoURL = out
            addedTexture = result.report.addedTexture
        } catch {
            var f = fallback
            f.note = "静帧注入失败：\(error.localizedDescription)"
            return f
        }

        // MARK: - 配对视频风格部件（smartstyle / 线性缩略图 / 哑光 / texture 轨）

        let semaphore = DispatchSemaphore(value: 0)
        var styledVideoURL: URL?
        var videoError: Error?
        Task {
            do {
                let out = try makeOutputURL(prefix: "Iris_Live_StyleVideo", ext: "mov")
                try await LivePhotoStyler.style(video, to: out, texture: addedTexture)

                // 写入后做最基本的容器/轨道校验，避免把损坏 MOV 当成功结果交出去。
                let asset = AVURLAsset(url: out)
                guard !asset.tracks(withMediaType: .video).isEmpty,
                      CMTimeGetSeconds(asset.duration) > 0 else {
                    throw NSError(domain: "IrisLivePhotoStyle", code: 2,
                                 userInfo: [NSLocalizedDescriptionKey: "风格视频缺少有效视频轨道或时长"])
                }
                styledVideoURL = out
            } catch {
                videoError = error
            }
            semaphore.signal()
        }
        semaphore.wait()

        guard let finalVideo = styledVideoURL else {
            var f = fallback
            f.note = "视频风格轨未完成，已整条回退普通实况：\(videoError?.localizedDescription ?? "未知错误")"
            return f
        }

        return Pair(photoURL: styledPhotoURL, videoURL: finalVideo,
                    injected: true, texture: addedTexture, note: "实况风格已成套写入")
    }

    private static func makeOutputURL(prefix: String, ext: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("iris-live-export", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir.appendingPathComponent("\(prefix)_\(Int(Date().timeIntervalSince1970)).\(ext)")
    }
}
