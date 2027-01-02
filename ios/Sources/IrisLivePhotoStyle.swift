import Foundation

/// Iris 实况照片的摄影风格注入编排，对齐 Palettify `PortQueue.port` + `LivePhotoStyler`：
///
/// 1. 静帧（已由 `LivePhotoExport.preparePhoto` 转成带实况 identifier 的 HEIC）走
///    converted/SDR 的 `StylePorter` graft，并打开 `livePhoto` styles schema；
/// 2. 配对视频用 `LivePhotoStyler` 补齐相册编辑器需要的风格 / 线性缩略图 / texture 轨；
/// 3. 任一步失败都回退到对应原始资源，调用方仍按普通实况配对入库，绝不丢实况。
///
/// 必须在后台线程调用（静帧编码与视频封装都较重）。
enum IrisLivePhotoStyle {
    struct Pair {
        var photoURL: URL
        var videoURL: URL
        /// 静帧是否成功写入风格数据。
        var injected: Bool
        /// 静帧是否包含 Texture/Grain（决定视频要不要补 texture 轨）。
        var texture: Bool
        /// 供诊断页 / 日志展示的非致命说明。
        var note: String?
    }

    static func enhance(photo: URL, video: URL, identifier: String) -> Pair {
        var pair = Pair(photoURL: photo, videoURL: video, injected: false, texture: false, note: nil)

        // MARK: - 静帧风格移植

        let patchedData: Data
        let addedTexture: Bool
        do {
            let source = try Data(contentsOf: photo)

            // preparePhoto 产出的是系统编码的普通 SDR HEIC（无风格 graph / delta map），
            // convertedForPort 会将其重建成 porter 可 graft 的 iPhone 形态网格 HEIC；
            // 其 Exif 由 carryExif 原样搬运，MakerApple 17（实况 identifier）随之保留。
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

            // Iris 实况封面是网页重渲染的 SDR 位图：固定 sdr + converted，并声明这是实况静帧。
            let options = StylePortOptions(
                analyzePhoto: true,
                texture: true,
                livePhoto: true,
                sdr: true,
                converted: converted,
                detectPeople: false
            )
            let result = try StylePorter().patch(portData, options: options)
            patchedData = result.data
            addedTexture = result.report.addedTexture

            // 若 graft 后能读到实况标识却与配对视频不一致，相册会拆对——宁可回退原静帧。
            if let kept = AppleExif.contentIdentifier(ofHEIC: patchedData),
               !kept.isEmpty, kept != identifier {
                pair.note = "风格结果实况标识不一致，已沿用未注入静帧"
                return pair
            }

            let out = try makeOutputURL(prefix: "Iris_Live_Style", ext: "HEIC")
            try patchedData.write(to: out, options: .atomic)
            pair.photoURL = out
            pair.injected = true
            pair.texture = addedTexture
        } catch {
            // 静帧注入失败：整条保持普通实况，不再改视频（避免视频带风格轨而静帧没有）。
            pair.note = "实况静帧注入失败，已回退普通实况：\(error.localizedDescription)"
            return pair
        }

        // MARK: - 配对视频风格部件

        let semaphore = DispatchSemaphore(value: 0)
        var styledVideo: URL?
        var videoError: Error?
        Task {
            do {
                let out = try makeOutputURL(prefix: "Iris_Live_StyleVideo", ext: "mov")
                try await LivePhotoStyler.style(video, to: out, texture: addedTexture)
                styledVideo = out
            } catch {
                videoError = error
            }
            semaphore.signal()
        }
        semaphore.wait()

        if let styledVideo {
            pair.videoURL = styledVideo
        } else if let videoError {
            // 视频缺风格轨时相册编辑器可能中止调节，但不影响实况本身播放与保存；沿用原视频。
            pair.note = "视频风格轨补齐失败，已沿用原视频：\(videoError.localizedDescription)"
        }
        return pair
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
