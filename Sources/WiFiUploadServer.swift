import Foundation
import Combine
import Network
import Darwin

final class WiFiUploadServer: ObservableObject {
    @Published var isRunning = false
    @Published var serverURLString: String?
    @Published var receivedCount = 0
    @Published var lastUploadedName = ""
    @Published var errorMessage: String?

    private let queue = DispatchQueue(label: "com.local.livephotoimporter.wifi-http")
    private var listener: NWListener?
    private var activeConnections: [ObjectIdentifier: HTTPConnectionHandler] = [:]

    func start() {
        queue.async { [weak self] in
            self?.startOnQueue(ports: [8080, 8088, 18080])
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.stopOnQueue()
        }
    }

    deinit {
        listener?.cancel()
        activeConnections.values.forEach { $0.cancel() }
    }

    private func startOnQueue(ports: [UInt16]) {
        stopOnQueue()
        guard let ip = Self.wifiIPv4Address() else {
            DispatchQueue.main.async {
                self.isRunning = false
                self.serverURLString = nil
                self.errorMessage = "未检测到 Wi-Fi IP 地址。请确认 iPhone 已连接到与电脑相同的 Wi-Fi。"
            }
            return
        }

        tryStartListener(ip: ip, ports: ports, index: 0)
    }

    private func tryStartListener(ip: String, ports: [UInt16], index: Int) {
        guard index < ports.count, let port = NWEndpoint.Port(rawValue: ports[index]) else {
            DispatchQueue.main.async {
                self.isRunning = false
                self.serverURLString = nil
                self.errorMessage = "本地端口启动失败，请关闭其他占用端口的应用后重试。"
            }
            return
        }

        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let newListener = try NWListener(using: params, on: port)

            newListener.stateUpdateHandler = { [weak self] state in
                guard let self = self else { return }
                switch state {
                case .ready:
                    let urlText = "http://\(ip):\(ports[index])"
                    DispatchQueue.main.async {
                        self.isRunning = true
                        self.serverURLString = urlText
                        self.errorMessage = nil
                    }
                case .failed(let err):
                    newListener.cancel()
                    if index + 1 < ports.count {
                        self.tryStartListener(ip: ip, ports: ports, index: index + 1)
                    } else {
                        DispatchQueue.main.async {
                            self.isRunning = false
                            self.serverURLString = nil
                            self.errorMessage = "Wi-Fi 服务启动失败：\(err.localizedDescription)"
                        }
                    }
                default:
                    break
                }
            }

            newListener.newConnectionHandler = { [weak self] conn in
                self?.handleNewConnection(conn)
            }

            self.listener = newListener
            newListener.start(queue: queue)
        } catch {
            tryStartListener(ip: ip, ports: ports, index: index + 1)
        }
    }

    private func stopOnQueue() {
        listener?.cancel()
        listener = nil
        for handler in activeConnections.values {
            handler.cancel()
        }
        activeConnections.removeAll()
        DispatchQueue.main.async {
            self.isRunning = false
            self.serverURLString = nil
        }
    }

    private func handleNewConnection(_ connection: NWConnection) {
        let handler = HTTPConnectionHandler(
            connection: connection,
            queue: queue,
            inboxDirectory: LivePhotoEngine.wifiInboxDirectory,
            onFileSaved: { [weak self] displayName in
                DispatchQueue.main.async {
                    self?.receivedCount += 1
                    self?.lastUploadedName = displayName
                }
            },
            onFinished: { [weak self] finishedHandler in
                let key = ObjectIdentifier(finishedHandler)
                self?.activeConnections.removeValue(forKey: key)
            }
        )
        activeConnections[ObjectIdentifier(handler)] = handler
        handler.start()
    }

    private static func wifiIPv4Address() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else {
            return nil
        }
        defer { freeifaddrs(ifaddr) }

        var fallbackIP: String?
        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            let info = current.pointee
            let flags = Int32(info.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0

            if isUp && !isLoopback,
               let addrPtr = info.ifa_addr,
               addrPtr.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: info.ifa_name)
                var sin = addrPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                if inet_ntop(AF_INET, &sin.sin_addr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil {
                    let ip = String(cString: buffer)
                    if name == "en0" {
                        return ip
                    }
                    if name.hasPrefix("en") || name.hasPrefix("bridge") {
                        fallbackIP = ip
                    }
                }
            }
            ptr = info.ifa_next
        }
        return fallbackIP
    }
}

private final class HTTPConnectionHandler {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let inboxDirectory: URL
    private let onFileSaved: (String) -> Void
    private let onFinished: (HTTPConnectionHandler) -> Void

    private var headerBuffer = Data()
    private var headerParsed = false
    private var isUploading = false
    private var remainingBytes: Int64 = 0
    private var tempFileURL: URL?
    private var destFileURL: URL?
    private var fileHandle: FileHandle?
    private var displayName = ""
    private var closed = false

    private static let maxHeaderBytes = 65536

    init(
        connection: NWConnection,
        queue: DispatchQueue,
        inboxDirectory: URL,
        onFileSaved: @escaping (String) -> Void,
        onFinished: @escaping (HTTPConnectionHandler) -> Void
    ) {
        self.connection = connection
        self.queue = queue
        self.inboxDirectory = inboxDirectory
        self.onFileSaved = onFileSaved
        self.onFinished = onFinished
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.cleanupAndFinish(deleteTemp: true)
            default:
                break
            }
        }
        connection.start(queue: queue)
        receiveNextChunk()
    }

    func cancel() {
        cleanupAndFinish(deleteTemp: true)
    }

    private func receiveNextChunk() {
        guard !closed else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self, !self.closed else { return }

            if let data = data, !data.isEmpty {
                if !self.headerParsed {
                    self.headerBuffer.append(data)
                    if self.headerBuffer.count > Self.maxHeaderBytes {
                        self.sendResponse(status: "431 Request Header Fields Too Large", contentType: "text/plain; charset=utf-8", body: Data("Header too large".utf8))
                        return
                    }
                    if let range = self.headerBuffer.range(of: Data("\r\n\r\n".utf8)) {
                        let headerData = self.headerBuffer.subdata(in: self.headerBuffer.startIndex..<range.lowerBound)
                        let bodyPrefix = self.headerBuffer.subdata(in: range.upperBound..<self.headerBuffer.endIndex)
                        self.headerBuffer.removeAll(keepingCapacity: false)
                        self.headerParsed = true
                        self.handleRequestHeader(headerData: headerData, bodyPrefix: bodyPrefix)
                        return
                    }
                } else if self.isUploading {
                    self.writeBodyChunk(data)
                    return
                }
            }

            if error != nil || isComplete {
                if self.isUploading && self.remainingBytes > 0 {
                    self.cleanupAndFinish(deleteTemp: true)
                } else {
                    self.cleanupAndFinish(deleteTemp: false)
                }
                return
            }

            self.receiveNextChunk()
        }
    }

    private func handleRequestHeader(headerData: Data, bodyPrefix: Data) {
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            sendResponse(status: "400 Bad Request", contentType: "text/plain; charset=utf-8", body: Data("Invalid header".utf8))
            return
        }

        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            sendResponse(status: "400 Bad Request", contentType: "text/plain; charset=utf-8", body: Data("Empty request".utf8))
            return
        }

        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            sendResponse(status: "400 Bad Request", contentType: "text/plain; charset=utf-8", body: Data("Malformed request".utf8))
            return
        }

        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }
        }

        let components = URLComponents(string: "http://localhost" + rawTarget)
        let path = components?.path ?? rawTarget

        if method == "OPTIONS" {
            sendResponse(status: "204 No Content", contentType: "text/plain", body: Data())
            return
        }

        if method == "GET" && (path == "/" || path == "/index.html") {
            sendResponse(status: "200 OK", contentType: "text/html; charset=utf-8", body: Data(Self.uploadPageHTML.utf8))
            return
        }

        if method == "POST" && path == "/upload" {
            let queryItems = components?.queryItems ?? []
            let rawName = queryItems.first(where: { $0.name == "name" })?.value ?? ""
            let rawFolder = queryItems.first(where: { $0.name == "folder" })?.value ?? ""
            let fileName = Self.sanitizeFileName(rawName)

            guard !fileName.isEmpty else {
                sendJSON(status: "400 Bad Request", json: "{\"ok\":false,\"error\":\"missing filename\"}")
                return
            }

            let contentLength = Int64(headers["content-length"] ?? "") ?? -1
            guard contentLength > 0 else {
                sendJSON(status: "400 Bad Request", json: "{\"ok\":false,\"error\":\"empty or missing content-length\"}")
                return
            }

            let folderURL = Self.buildSafeFolderURL(base: inboxDirectory, rawFolder: rawFolder)
            let fm = FileManager.default
            do {
                try fm.createDirectory(at: folderURL, withIntermediateDirectories: true)
                let finalURL = folderURL.appendingPathComponent(fileName)
                let tempURL = folderURL.appendingPathComponent(".\(UUID().uuidString).uploading")
                fm.createFile(atPath: tempURL.path, contents: nil)
                let handle = try FileHandle(forWritingTo: tempURL)

                self.isUploading = true
                self.remainingBytes = contentLength
                self.tempFileURL = tempURL
                self.destFileURL = finalURL
                self.fileHandle = handle
                self.displayName = rawFolder.isEmpty ? fileName : "\(rawFolder)/\(fileName)"
            } catch {
                sendJSON(status: "500 Internal Server Error", json: "{\"ok\":false,\"error\":\"disk error\"}")
                return
            }

            if headers["expect"]?.lowercased() == "100-continue" {
                connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .contentProcessed { [weak self] _ in
                    guard let self = self, !self.closed else { return }
                    if !bodyPrefix.isEmpty {
                        self.writeBodyChunk(bodyPrefix)
                    } else {
                        self.receiveNextChunk()
                    }
                })
                return
            }

            if !bodyPrefix.isEmpty {
                writeBodyChunk(bodyPrefix)
            } else {
                receiveNextChunk()
            }
            return
        }

        sendResponse(status: "404 Not Found", contentType: "text/plain; charset=utf-8", body: Data("Not Found".utf8))
    }

    private func writeBodyChunk(_ chunk: Data) {
        guard let handle = fileHandle else {
            sendJSON(status: "500 Internal Server Error", json: "{\"ok\":false,\"error\":\"file handle missing\"}")
            return
        }

        let countToWrite = Int(min(Int64(chunk.count), remainingBytes))
        let slice = countToWrite == chunk.count ? chunk : chunk.prefix(countToWrite)

        do {
            try handle.write(contentsOf: slice)
            remainingBytes -= Int64(countToWrite)
        } catch {
            sendJSON(status: "500 Internal Server Error", json: "{\"ok\":false,\"error\":\"write failed\"}")
            return
        }

        if remainingBytes <= 0 {
            finalizeUpload()
        } else {
            receiveNextChunk()
        }
    }

    private func finalizeUpload() {
        try? fileHandle?.close()
        fileHandle = nil

        guard let tempURL = tempFileURL, let destURL = destFileURL else {
            sendJSON(status: "500 Internal Server Error", json: "{\"ok\":false,\"error\":\"missing temp path\"}")
            return
        }

        let fm = FileManager.default
        do {
            if fm.fileExists(atPath: destURL.path) {
                try fm.removeItem(at: destURL)
            }
            try fm.moveItem(at: tempURL, to: destURL)
            tempFileURL = nil
            isUploading = false
            onFileSaved(displayName)
            sendJSON(status: "200 OK", json: "{\"ok\":true}")
        } catch {
            sendJSON(status: "500 Internal Server Error", json: "{\"ok\":false,\"error\":\"move failed\"}")
        }
    }

    private func sendJSON(status: String, json: String) {
        sendResponse(status: status, contentType: "application/json; charset=utf-8", body: Data(json.utf8))
    }

    private func sendResponse(status: String, contentType: String, body: Data) {
        guard !closed else { return }
        var header = "HTTP/1.1 \(status)\r\n"
        header += "Content-Type: \(contentType)\r\n"
        header += "Content-Length: \(body.count)\r\n"
        header += "Connection: close\r\n"
        header += "Cache-Control: no-store\r\n"
        header += "\r\n"

        var packet = Data(header.utf8)
        packet.append(body)

        connection.send(content: packet, completion: .contentProcessed { [weak self] _ in
            self?.cleanupAndFinish(deleteTemp: true)
        })
    }

    private func cleanupAndFinish(deleteTemp: Bool) {
        guard !closed else { return }
        closed = true

        try? fileHandle?.close()
        fileHandle = nil

        if deleteTemp, let tempURL = tempFileURL {
            try? FileManager.default.removeItem(at: tempURL)
        }
        tempFileURL = nil
        connection.cancel()
        onFinished(self)
    }

    private static func sanitizeFileName(_ raw: String) -> String {
        let normalized = raw.replacingOccurrences(of: "\\", with: "/")
        let last = (normalized as NSString).lastPathComponent
        let cleaned = last.replacingOccurrences(of: "\0", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned == "." || cleaned == ".." {
            return ""
        }
        return cleaned
    }

    private static func buildSafeFolderURL(base: URL, rawFolder: String) -> URL {
        let parts = rawFolder
            .replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/")
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0 != "." && $0 != ".." }

        var url = base
        for part in parts {
            url = url.appendingPathComponent(part, isDirectory: true)
        }
        return url
    }

    private static let uploadPageHTML = #"""
<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>实况导入助手 · Wi-Fi 上传</title>
<style>
  body{font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,"Microsoft YaHei",sans-serif;background:#f4f6f9;margin:0;padding:28px 16px;color:#1f2937}
  .card{max-width:600px;margin:0 auto;background:#fff;border-radius:16px;padding:24px;box-shadow:0 8px 28px rgba(0,0,0,.06)}
  h1{font-size:21px;margin:0 0 8px}
  p{font-size:14px;line-height:1.6;color:#4b5563;margin:0 0 18px}
  .btns{display:flex;gap:12px;flex-wrap:wrap;margin-bottom:18px}
  button{background:#0a84ff;color:#fff;border:0;border-radius:10px;padding:11px 16px;font-size:14px;font-weight:600;cursor:pointer}
  button.secondary{background:#e5e7eb;color:#111827}
  button:disabled{opacity:.5;cursor:not-allowed}
  .status{background:#f9fafb;border:1px solid #e5e7eb;border-radius:10px;padding:14px;font-size:13px;line-height:1.7;min-height:48px}
  progress{width:100%;height:10px;margin-top:12px;display:none}
  .log{margin-top:12px;font-size:12px;color:#6b7280;max-height:220px;overflow-y:auto;white-space:pre-line}
  .ok{color:#059669;font-weight:600}
  .err{color:#dc2626}
</style>
</head>
<body>
<div class="card">
  <h1>实况导入助手 · Wi-Fi 上传</h1>
  <p>把 Windows 里备份好的实况照片（同名的 <b>.HEIC / .JPG</b> 和 <b>.MOV</b>）直接传到 iPhone，保持手机屏幕常亮并停留在 App 页面即可。</p>
  <div class="btns">
    <button id="btnFolder">选择整个文件夹</button>
    <button id="btnFiles" class="secondary">选择多个文件</button>
  </div>
  <input id="inputFolder" type="file" webkitdirectory multiple hidden>
  <input id="inputFiles" type="file" multiple accept=".heic,.heif,.jpg,.jpeg,.png,.mov,image/*,video/quicktime" hidden>
  <div class="status" id="status">等待选择文件…</div>
  <progress id="bar" value="0" max="100"></progress>
  <div class="log" id="log"></div>
</div>
<script>
const allowed = new Set(['heic','heif','jpg','jpeg','png','mov']);
const btnFolder = document.getElementById('btnFolder');
const btnFiles = document.getElementById('btnFiles');
const inputFolder = document.getElementById('inputFolder');
const inputFiles = document.getElementById('inputFiles');
const statusEl = document.getElementById('status');
const bar = document.getElementById('bar');
const logEl = document.getElementById('log');

btnFolder.onclick = () => { inputFolder.value = ''; inputFolder.click(); };
btnFiles.onclick = () => { inputFiles.value = ''; inputFiles.click(); };
inputFolder.onchange = () => uploadList(Array.from(inputFolder.files || []));
inputFiles.onchange = () => uploadList(Array.from(inputFiles.files || []));

function getExt(name) {
  const i = name.lastIndexOf('.');
  return i >= 0 ? name.slice(i + 1).toLowerCase() : '';
}

function getFolder(file) {
  const rel = file.webkitRelativePath || '';
  if (!rel) return '';
  const idx = rel.lastIndexOf('/');
  return idx > 0 ? rel.slice(0, idx) : '';
}

async function uploadList(allFiles) {
  const files = allFiles.filter(f => f.size > 0 && allowed.has(getExt(f.name)));
  const skipped = allFiles.length - files.length;
  if (!files.length) {
    statusEl.textContent = '所选内容里没有可用的 HEIC/JPG/MOV 文件。';
    return;
  }

  btnFolder.disabled = true;
  btnFiles.disabled = true;
  bar.style.display = 'block';
  bar.max = files.length;
  bar.value = 0;
  logEl.textContent = '';

  let ok = 0, fail = 0;
  for (let i = 0; i < files.length; i++) {
    const f = files[i];
    const folder = getFolder(f);
    statusEl.textContent = `正在上传 (${i + 1}/${files.length})：${folder ? folder + '/' : ''}${f.name}`;
    try {
      const url = `/upload?folder=${encodeURIComponent(folder)}&name=${encodeURIComponent(f.name)}`;
      const res = await fetch(url, { method: 'POST', body: f });
      if (!res.ok) throw new Error('HTTP ' + res.status);
      ok++;
      logEl.textContent += `✓ ${folder ? folder + '/' : ''}${f.name}\n`;
    } catch (e) {
      fail++;
      logEl.textContent += `✗ ${folder ? folder + '/' : ''}${f.name}（${e.message}）\n`;
    }
    bar.value = i + 1;
    logEl.scrollTop = logEl.scrollHeight;
  }

  const extra = skipped > 0 ? `（已跳过 ${skipped} 个非图片/视频文件）` : '';
  statusEl.innerHTML = `<span class="${fail ? 'err' : 'ok'}">上传结束：成功 ${ok} 个，失败 ${fail} 个</span>${extra}<br>请回到 iPhone 的“实况导入助手”点击扫描并导入相册。`;
  btnFolder.disabled = false;
  btnFiles.disabled = false;
}
</script>
</body>
</html>
"""#
}
