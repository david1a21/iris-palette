import Foundation
import Darwin

/// 把包内页面（或热更新页面）用 http://127.0.0.1:<端口> 提供给 WKWebView。
///
/// 为什么要这么绕：`getUserMedia` 只在安全上下文里可用，而 `file://` 在 WKWebView 里
/// 不算安全上下文，相机请求会被直接拒绝，连系统权限框都不会出现。
/// 换成本机回环地址后，页面来源变成 http://127.0.0.1，camera 才能走通。
///
/// 端口固定（默认 18471）而不是随机：origin 一旦每次启动都变，
/// 页面的 localStorage 就等于每次都被清空，用户的设置会反复丢。
/// 固定端口被占用时才退回随机，宁可这一轮丢设置也要保证页面能开。
/// 只服务 index.html 一个文件，端口仅监听回环地址，外部访问不到。
final class LocalPageServer {

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "iris.page.server", attributes: .concurrent)
    private var _page: URL?
    private var listener: Int32 = -1
    private(set) var port: Int32 = 0

    /// 当前要对外提供的页面文件；切换热更新页时直接改这个值即可。
    var pageURL: URL? {
        get { lock.lock(); defer { lock.unlock() }; return _page }
        set { lock.lock(); _page = newValue; lock.unlock() }
    }

    /// WebView 应该加载的入口地址。
    var entryURL: URL? {
        guard port > 0 else { return nil }
        return URL(string: "http://127.0.0.1:\(port)/index.html")
    }

    @discardableResult
    func start(preferredPort: UInt16 = 18471) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard listener < 0 else { return true }

        if let made = makeListener(preferredPort) {
            listener = made.0
            port = made.1
        } else if let made = makeListener(0) {
            listener = made.0
            port = made.1
        } else {
            return false
        }

        let lfd = listener
        queue.async { [weak self] in self?.acceptLoop(lfd) }
        return true
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        if listener >= 0 { close(listener); listener = -1 }
    }

    /// 建一个监听 127.0.0.1 的 socket，返回 (句柄, 实际端口)。
    private func makeListener(_ wanted: UInt16) -> (Int32, Int32)? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }

        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(wanted).bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { close(fd); return nil }

        var got = sockaddr_in()
        var glen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &got) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &glen)
            }
        }
        guard listen(fd, 32) == 0 else { close(fd); return nil }

        return (fd, Int32(UInt16(bigEndian: got.sin_port)))
    }

    private func acceptLoop(_ fd: Int32) {
        while true {
            var caddr = sockaddr()
            var clen = socklen_t(MemoryLayout<sockaddr>.size)
            let client = accept(fd, &caddr, &clen)
            if client < 0 {
                if errno == EINTR { continue }
                break
            }
            var tv = timeval(tv_sec: 15, tv_usec: 0)
            _ = setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            _ = setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            queue.async { [weak self] in self?.serve(client) }
        }
    }

    /// 持久缓存目录：模型 migan.onnx、ort 运行时都存这里，与热更新页面目录解耦。
    /// 页面通过 POST /__iris_cache/<rel> 写入，GET /<rel> 时优先命中这里。
    private func cacheDir() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let dir = base.appendingPathComponent("IrisModels", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func serve(_ client: Int32) {
        defer { close(client) }

        var buf = [UInt8](repeating: 0, count: 16384)
        var data = Data()
        var headerEnd = -1
        let marker = Data("\r\n\r\n".utf8)
        while headerEnd < 0 && data.count < 65536 {
            let n = buf.withUnsafeMutableBytes { raw -> Int in
                Darwin.read(client, raw.baseAddress, raw.count)
            }
            if n <= 0 { break }
            if n < buf.count { data.append(contentsOf: buf[0..<n]) } else { data.append(contentsOf: buf) }
            if let r = data.range(of: marker) { headerEnd = r.upperBound }
        }
        guard headerEnd >= 0 else { return }

        let headData = data.subdata(in: 0..<(headerEnd - 4))
        let head = String(decoding: headData, as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ")
        let method = parts.count > 0 ? String(parts[0]) : "GET"
        let path = parts.count > 1 ? String(parts[1]) : "/"
        var contentLength = 0
        for line in lines.dropFirst() {
            let kv = line.split(separator: ":", maxSplits: 1)
            if kv.count == 2 && kv[0].lowercased() == "content-length" {
                contentLength = Int(kv[1].trimmingCharacters(in: .whitespaces)) ?? 0
            }
        }
        var body = Data(data.subdata(in: headerEnd..<data.count))
        // 大文件（模型 27MB）分块读满 Content-Length
        while body.count < contentLength {
            let want = min(buf.count, contentLength - body.count)
            let n = buf.withUnsafeMutableBytes { raw -> Int in
                Darwin.read(client, raw.baseAddress, want)
            }
            if n <= 0 { break }
            if n < buf.count { body.append(contentsOf: buf[0..<n]) } else { body.append(contentsOf: buf) }
        }

        if method == "OPTIONS" {
            respond(client, status: "204 No Content", type: "text/plain; charset=utf-8", body: Data(), cors: true)
            return
        }

        let rawPath = path.split(separator: "?").first.map(String.init) ?? path
        let rel = rawPath == "/" ? "index.html" : String(rawPath.dropFirst())

        // 写入持久缓存（模型 / ort）
        if method == "POST" && rel.hasPrefix("__iris_cache/") {
            let targetRel = String(rel.dropFirst("__iris_cache/".count))
            let clean = targetRel.replacingOccurrences(of: "..", with: "")
            let dir = cacheDir()
            let fileURL = dir.appendingPathComponent(clean)
            let parent = fileURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            do {
                try body.write(to: fileURL, options: .atomic)
                NSLog("[iris-cache] saved %@ (%d bytes)", clean, body.count)
                respond(client, status: "200 OK", type: "text/plain; charset=utf-8", body: Data("ok".utf8), cors: true)
            } catch {
                respond(client, status: "500 Error", type: "text/plain; charset=utf-8", body: Data("save failed".utf8), cors: true)
            }
            return
        }
        guard method == "GET" || method == "HEAD" else {
            respond(client, status: "405 Method Not Allowed", type: "text/plain; charset=utf-8", body: Data(), cors: true)
            return
        }

        guard let page = pageURL else {
            respond(client, status: "404 Not Found", type: "text/plain; charset=utf-8",
                    body: Data("not found".utf8))
            return
        }
        let baseDir = page.deletingLastPathComponent().standardizedFileURL
        // 资源优先读持久缓存（模型 / ort），页面本身永远用当前生效的 index.html
        var candidates: [URL] = []
        if rel != "index.html" && rel != "hot-update.json" {
            candidates.append(cacheDir().appendingPathComponent(rel).standardizedFileURL)
        }
        candidates.append(baseDir.appendingPathComponent(rel).standardizedFileURL)
        // 2.2.22 · 包内资源（ml/ 端侧人像模型等）：热更新页面目录里没有这些文件，
        // 但打完包它们就在 .app 根目录，补一条候选让热更新后的页面照样能读到。
        var bundleRoot: String? = nil
        if let res = Bundle.main.resourceURL {
            let b = res.standardizedFileURL
            bundleRoot = b.path
            candidates.append(b.appendingPathComponent(rel).standardizedFileURL)
        }
        let cacheRoot = cacheDir().standardizedFileURL.path
        for fileURL in candidates {
            let okScope = fileURL.path.hasPrefix(cacheRoot + "/")
                || fileURL.path.hasPrefix(baseDir.path + "/")
                || (bundleRoot != nil && fileURL.path.hasPrefix(bundleRoot! + "/"))
            guard okScope else { continue }
            // HEAD 只发响应头，不读文件正文；大文件流式分块发送，不再一次性读进内存再整份复制一份
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
                  let sizeNum = attrs[.size] as? NSNumber else { continue }
            let fileSize = sizeNum.int64Value
            let cacheControl = Self.isStaticAsset(rel)
                ? "private, max-age=86400, immutable" : "no-store"
            sendHeaders(client, status: "200 OK", type: Self.mimeType(for: rel),
                        length: fileSize, cacheControl: cacheControl, cors: true)
            if method == "HEAD" { return }
            guard let fh = try? FileHandle(forReadingFrom: fileURL) else { return }
            defer { try? fh.close() }
            while true {
                let chunk = fh.readData(ofLength: 262144)
                if chunk.isEmpty { break }
                if !Self.writeAll(client, chunk) { break }
            }
            return
        }
        respond(client, status: "404 Not Found", type: "text/plain; charset=utf-8",
                body: Data("not found".utf8))
    }

    /// ml/、models/、ort/ 下的模型与运行时二进制属于版本化静态资源：
    /// 允许 WebKit 磁盘缓存 24h，二次加载不再每次经本机 socket 重传 5MB+ 的 wasm / tflite。
    private static func isStaticAsset(_ rel: String) -> Bool {
        rel.hasPrefix("ml/") || rel.hasPrefix("models/") || rel.hasPrefix("ort/")
    }

    private static func writeAll(_ client: Int32, _ data: Data) -> Bool {
        return data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(client, base.advanced(by: offset), raw.count - offset)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                offset += n
            }
            return true
        }
    }

    private func sendHeaders(_ client: Int32, status: String, type: String,
                             length: Int64, cacheControl: String, cors: Bool) {
        var header = "HTTP/1.1 \(status)\r\n"
        header += "Content-Type: \(type)\r\n"
        header += "Content-Length: \(length)\r\n"
        header += "Cache-Control: \(cacheControl)\r\n"
        if cors {
            header += "Access-Control-Allow-Origin: *\r\n"
            header += "Access-Control-Allow-Methods: GET, POST, HEAD, OPTIONS\r\n"
            header += "Access-Control-Allow-Headers: Content-Type\r\n"
        }
        header += "Connection: close\r\n\r\n"
        _ = Self.writeAll(client, Data(header.utf8))
    }

    private func respond(_ client: Int32, status: String, type: String, body: Data, cors: Bool = false) {
        sendHeaders(client, status: status, type: type, length: Int64(body.count),
                    cacheControl: "no-store", cors: cors)
        _ = Self.writeAll(client, body)
    }

    /// 按扩展名给 Content-Type：wasm / mjs / onnx 这三个浏览器和 WebAssembly 都很挑，
    /// 返回 text/plain 会让 WebAssembly.instantiateStreaming 和动态 import 直接失败。
    static func mimeType(for path: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs":   return "application/javascript; charset=utf-8"
        case "wasm":        return "application/wasm"
        case "onnx", "tflite", "binarypb": return "application/octet-stream"
        case "json":        return "application/json; charset=utf-8"
        case "css":         return "text/css; charset=utf-8"
        case "png":         return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "svg":         return "image/svg+xml"
        case "woff2":       return "font/woff2"
        case "webp":        return "image/webp"
        default:            return "application/octet-stream"
        }
    }
}
