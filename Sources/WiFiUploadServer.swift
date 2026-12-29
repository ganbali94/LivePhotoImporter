import Foundation
import Combine
import Network
import Darwin

final class WiFiUploadServer: ObservableObject {
    @Published var isRunning = false
    @Published var serverURLString: String?
    @Published var receivedCount = 0
    @Published var lastUploadedName = ""
    @Published var lastDownloadEvent = ""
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
            self?.stopOnQueue(gracefulSSE: true)
        }
    }

    deinit {
        listener?.cancel()
        activeConnections.values.forEach { $0.cancel() }
    }

    private func startOnQueue(ports: [UInt16]) {
        stopOnQueue(gracefulSSE: false)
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

    private func stopOnQueue(gracefulSSE: Bool) {
        listener?.cancel()
        listener = nil

        let handlers = Array(activeConnections.values)
        for handler in handlers {
            if gracefulSSE && handler.isSSE {
                handler.notifyShutdownAndClose()
            } else {
                handler.cancel()
            }
        }
        if !gracefulSSE {
            activeConnections.removeAll()
        }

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
            outboxDirectory: LivePhotoEngine.wifiOutboxDirectory,
            onFileSaved: { [weak self] displayName in
                DispatchQueue.main.async {
                    self?.receivedCount += 1
                    self?.lastUploadedName = displayName
                }
            },
            onDownloadActivity: { [weak self] message in
                DispatchQueue.main.async {
                    self?.lastDownloadEvent = message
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
    private let outboxDirectory: URL
    private let onFileSaved: (String) -> Void
    private let onDownloadActivity: (String) -> Void
    private let onFinished: (HTTPConnectionHandler) -> Void

    private(set) var isSSE = false
    private var shutdownSent = false

    private var headerBuffer = Data()
    private var headerParsed = false
    private var isUploading = false
    private var remainingBytes: Int64 = 0
    private var tempFileURL: URL?
    private var destFileURL: URL?
    private var fileHandle: FileHandle?
    private var readHandle: FileHandle?
    private var displayName = ""
    private var closed = false

    private static let maxHeaderBytes = 65536
    private static let streamChunkSize = 65536

    init(
        connection: NWConnection,
        queue: DispatchQueue,
        inboxDirectory: URL,
        outboxDirectory: URL,
        onFileSaved: @escaping (String) -> Void,
        onDownloadActivity: @escaping (String) -> Void,
        onFinished: @escaping (HTTPConnectionHandler) -> Void
    ) {
        self.connection = connection
        self.queue = queue
        self.inboxDirectory = inboxDirectory
        self.outboxDirectory = outboxDirectory
        self.onFileSaved = onFileSaved
        self.onDownloadActivity = onDownloadActivity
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

    func notifyShutdownAndClose() {
        guard !closed, !shutdownSent else { return }
        shutdownSent = true
        let payload = Data("event: shutdown\ndata: closed\n\n".utf8)
        connection.send(content: payload, completion: .contentProcessed { [weak self] _ in
            self?.cleanupAndFinish(deleteTemp: false)
        })
        queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.cleanupAndFinish(deleteTemp: false)
        }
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

        if method == "GET" && path == "/api/events" {
            handleSSEConnect()
            return
        }

        if method == "GET" && path == "/api/outbox" {
            handleOutboxList()
            return
        }

        if method == "GET" && path == "/download" {
            let relPath = components?.queryItems?.first(where: { $0.name == "path" })?.value ?? ""
            handleSingleFileDownload(relativePath: relPath)
            return
        }

        if method == "GET" && path == "/download-all.zip" {
            handleZipDownloadAll()
            return
        }

        if method == "POST" && path == "/upload" {
            let queryItems = components?.queryItems ?? []
            let rawName = queryItems.first(where: { $0.name == "name" })?.value ?? ""
            let rawFolder = queryItems.first(where: { $0.name == "folder" })?.value ?? ""
            let fileName = Self.sanitizeFileName(rawName)

            guard !fileName.isEmpty else {
                sendJSON(status: "400 Bad Request", json: "{\"ok\":false,\"error\":\"缺少有效文件名\"}")
                return
            }

            let contentLength = Int64(headers["content-length"] ?? "") ?? -1
            guard contentLength >= 0 else {
                sendJSON(status: "400 Bad Request", json: "{\"ok\":false,\"error\":\"缺少 Content-Length\"}")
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
                sendJSON(status: "500 Internal Server Error", json: "{\"ok\":false,\"error\":\"磁盘写入失败\"}")
                return
            }

            if contentLength == 0 {
                finalizeUpload()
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

    // MARK: - SSE 极轻量单向断开通知通道（无定时轮询）

    private func handleSSEConnect() {
        isSSE = true
        var response = "HTTP/1.1 200 OK\r\n"
        response += "Content-Type: text/event-stream; charset=utf-8\r\n"
        response += "Cache-Control: no-cache, no-store\r\n"
        response += "Connection: keep-alive\r\n"
        response += "\r\n"
        response += "event: connected\ndata: ok\n\n"

        connection.send(content: Data(response.utf8), completion: .contentProcessed { [weak self] error in
            guard let self = self, !self.closed else { return }
            if error != nil {
                self.cleanupAndFinish(deleteTemp: false)
                return
            }
            self.monitorSSEDisconnect()
        })
    }

    private func monitorSSEDisconnect() {
        guard !closed else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] _, _, isComplete, error in
            guard let self = self, !self.closed else { return }
            if isComplete || error != nil {
                self.cleanupAndFinish(deleteTemp: false)
            } else {
                self.monitorSSEDisconnect()
            }
        }
    }

    // MARK: - 导出下载接口

    private func handleOutboxList() {
        let summary = LivePhotoEngine.listOutboxSummary()
        let fileDicts: [[String: Any]] = summary.files.map { item in
            [
                "path": item.relativePath,
                "name": item.fileName,
                "size": item.sizeBytes
            ]
        }
        let payload: [String: Any] = [
            "files": fileDicts,
            "totalBytes": summary.totalBytes,
            "livePairs": summary.livePhotoPairsCount
        ]
        if let jsonData = try? JSONSerialization.data(withJSONObject: payload, options: []) {
            sendResponse(status: "200 OK", contentType: "application/json; charset=utf-8", body: jsonData)
        } else {
            sendJSON(status: "500 Internal Server Error", json: "{\"error\":\"json error\"}")
        }
    }

    private func handleSingleFileDownload(relativePath: String) {
        guard let targetURL = Self.resolveSafeFileURL(base: outboxDirectory, relativePath: relativePath) else {
            sendResponse(status: "400 Bad Request", contentType: "text/plain; charset=utf-8", body: Data("Invalid path".utf8))
            return
        }

        let fm = FileManager.default
        guard fm.fileExists(atPath: targetURL.path),
              let attrs = try? fm.attributesOfItem(atPath: targetURL.path),
              let sizeNum = (attrs[.size] as? NSNumber)?.uint64Value,
              let handle = try? FileHandle(forReadingFrom: targetURL) else {
            sendResponse(status: "404 Not Found", contentType: "text/plain; charset=utf-8", body: Data("File not found".utf8))
            return
        }

        self.readHandle = handle
        let fileName = targetURL.lastPathComponent
        onDownloadActivity("电脑正在下载：\(fileName)")

        let disposition = Self.contentDispositionAttachment(filename: fileName)
        var header = "HTTP/1.1 200 OK\r\n"
        header += "Content-Type: application/octet-stream\r\n"
        header += "Content-Length: \(sizeNum)\r\n"
        header += "Content-Disposition: \(disposition)\r\n"
        header += "Connection: close\r\n"
        header += "Cache-Control: no-store\r\n"
        header += "\r\n"

        connection.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] error in
            guard let self = self, !self.closed else { return }
            if error != nil {
                self.cleanupAndFinish(deleteTemp: true)
                return
            }
            self.streamSingleFileNextChunk(fileName: fileName)
        })
    }

    private func streamSingleFileNextChunk(fileName: String) {
        guard !closed, let handle = readHandle else {
            cleanupAndFinish(deleteTemp: true)
            return
        }

        do {
            if let chunk = try handle.read(upToCount: Self.streamChunkSize), !chunk.isEmpty {
                connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
                    guard let self = self, !self.closed else { return }
                    if error != nil {
                        self.cleanupAndFinish(deleteTemp: true)
                    } else {
                        self.streamSingleFileNextChunk(fileName: fileName)
                    }
                })
            } else {
                onDownloadActivity("电脑已下载完成：\(fileName)")
                cleanupAndFinish(deleteTemp: false)
            }
        } catch {
            cleanupAndFinish(deleteTemp: true)
        }
    }

    private func handleZipDownloadAll() {
        let summary = LivePhotoEngine.listOutboxSummary()
        guard !summary.files.isEmpty else {
            sendResponse(status: "404 Not Found", contentType: "text/plain; charset=utf-8", body: Data("待导出列表为空".utf8))
            return
        }

        let filesInput = summary.files.map { (relativePath: $0.relativePath, fileURL: $0.fileURL) }
        onDownloadActivity("正在准备无压缩 ZIP（\(filesInput.count) 个文件）…")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let plan = try PureZipArchivePlan.build(files: filesInput)
                self?.queue.async {
                    guard let self = self, !self.closed else { return }
                    self.startStreamingZip(plan: plan)
                }
            } catch {
                self?.queue.async {
                    guard let self = self, !self.closed else { return }
                    self.sendResponse(
                        status: "500 Internal Server Error",
                        contentType: "text/plain; charset=utf-8",
                        body: Data("ZIP 构建失败：\(error.localizedDescription)".utf8)
                    )
                }
            }
        }
    }

    private func startStreamingZip(plan: PureZipArchivePlan) {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let zipFilename = "iPhoneExport_\(formatter.string(from: Date())).zip"

        onDownloadActivity("电脑正在下载压缩包：\(zipFilename)")

        var header = "HTTP/1.1 200 OK\r\n"
        header += "Content-Type: application/zip\r\n"
        header += "Content-Length: \(plan.totalByteLength)\r\n"
        header += "Content-Disposition: attachment; filename=\"\(zipFilename)\"\r\n"
        header += "Connection: close\r\n"
        header += "Cache-Control: no-store\r\n"
        header += "\r\n"

        connection.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] error in
            guard let self = self, !self.closed else { return }
            if error != nil {
                self.cleanupAndFinish(deleteTemp: true)
                return
            }
            self.streamZipEntry(plan: plan, index: 0, zipFilename: zipFilename)
        })
    }

    private func streamZipEntry(plan: PureZipArchivePlan, index: Int, zipFilename: String) {
        guard !closed else { return }
        if index >= plan.entries.count {
            connection.send(content: plan.trailerData, completion: .contentProcessed { [weak self] error in
                guard let self = self, !self.closed else { return }
                if error == nil {
                    self.onDownloadActivity("压缩包下载完成：\(zipFilename)")
                }
                self.cleanupAndFinish(deleteTemp: false)
            })
            return
        }

        let entry = plan.entries[index]
        connection.send(content: entry.localHeaderData, completion: .contentProcessed { [weak self] error in
            guard let self = self, !self.closed else { return }
            if error != nil {
                self.cleanupAndFinish(deleteTemp: true)
                return
            }

            if entry.fileSize == 0 {
                self.streamZipEntry(plan: plan, index: index + 1, zipFilename: zipFilename)
                return
            }

            do {
                let handle = try FileHandle(forReadingFrom: entry.fileURL)
                self.readHandle = handle
                self.streamZipEntryFileData(
                    plan: plan,
                    index: index,
                    remaining: entry.fileSize,
                    zipFilename: zipFilename
                )
            } catch {
                self.cleanupAndFinish(deleteTemp: true)
            }
        })
    }

    private func streamZipEntryFileData(plan: PureZipArchivePlan, index: Int, remaining: UInt64, zipFilename: String) {
        guard !closed, let handle = readHandle else {
            cleanupAndFinish(deleteTemp: true)
            return
        }

        if remaining == 0 {
            try? handle.close()
            readHandle = nil
            streamZipEntry(plan: plan, index: index + 1, zipFilename: zipFilename)
            return
        }

        let toRead = Int(min(UInt64(Self.streamChunkSize), remaining))
        do {
            if let chunk = try handle.read(upToCount: toRead), !chunk.isEmpty {
                let nextRemaining = remaining - UInt64(chunk.count)
                connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
                    guard let self = self, !self.closed else { return }
                    if error != nil {
                        self.cleanupAndFinish(deleteTemp: true)
                    } else {
                        self.streamZipEntryFileData(
                            plan: plan,
                            index: index,
                            remaining: nextRemaining,
                            zipFilename: zipFilename
                        )
                    }
                })
            } else {
                try? handle.close()
                readHandle = nil
                if remaining > 0 {
                    cleanupAndFinish(deleteTemp: true)
                } else {
                    streamZipEntry(plan: plan, index: index + 1, zipFilename: zipFilename)
                }
            }
        } catch {
            cleanupAndFinish(deleteTemp: true)
        }
    }

    // MARK: - 上传写入逻辑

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
        try? readHandle?.close()
        readHandle = nil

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

    private static func resolveSafeFileURL(base: URL, relativePath: String) -> URL? {
        let parts = relativePath
            .replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/")
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0 != "." && $0 != ".." }

        guard !parts.isEmpty else { return nil }
        var candidate = base
        for part in parts {
            candidate = candidate.appendingPathComponent(part)
        }
        let baseStd = base.standardizedFileURL.path
        let candStd = candidate.standardizedFileURL.path
        let requiredPrefix = baseStd.hasSuffix("/") ? baseStd : baseStd + "/"
        guard candStd.hasPrefix(requiredPrefix) else { return nil }
        return candidate
    }

    private static func contentDispositionAttachment(filename: String) -> String {
        let asciiFallback = filename.unicodeScalars.map { scalar -> String in
            if scalar.isASCII && scalar.value >= 32 && scalar.value < 127 && scalar.value != 34 && scalar.value != 92 {
                return String(scalar)
            }
            return "_"
        }.joined()
        let safeFallback = asciiFallback.isEmpty ? "download.bin" : asciiFallback

        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let encoded = filename.addingPercentEncoding(withAllowedCharacters: allowed) ?? safeFallback
        return "attachment; filename=\"\(safeFallback)\"; filename*=UTF-8''\(encoded)"
    }

    private static let uploadPageHTML = #"""
<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>文件传输助手 · Wi-Fi 双向传输</title>
<style>
  *{box-sizing:border-box}
  body{font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,"Microsoft YaHei",sans-serif;background:#f3f5f8;margin:0;padding:24px 16px;color:#1f2937}
  .wrap{max-width:740px;margin:0 auto}
  .header{margin-bottom:16px}
  h1{font-size:22px;margin:0 0 6px}
  .sub{font-size:13px;color:#6b7280;margin:0}
  .banner{display:none;align-items:center;justify-content:space-between;gap:12px;flex-wrap:wrap;background:#fef2f2;border:1px solid #fecaca;color:#991b1b;border-radius:12px;padding:12px 16px;margin-bottom:16px;font-size:13px;line-height:1.5}
  .banner.show{display:flex}
  .banner-msg{flex:1;min-width:200px;font-weight:500}
  .banner-btn{background:#dc2626;color:#fff;border:0;border-radius:8px;padding:7px 14px;font-size:13px;font-weight:600;cursor:pointer;white-space:nowrap}
  .banner-btn:disabled{opacity:.55;cursor:not-allowed}
  .tabs{display:flex;gap:8px;margin-bottom:16px;background:#e5e7eb;padding:4px;border-radius:12px}
  .tab{flex:1;border:0;background:transparent;padding:10px 12px;border-radius:9px;font-size:14px;font-weight:600;color:#4b5563;cursor:pointer;transition:.15s}
  .tab.active{background:#fff;color:#0a84ff;box-shadow:0 2px 6px rgba(0,0,0,.08)}
  .card{background:#fff;border-radius:16px;padding:22px;box-shadow:0 8px 26px rgba(0,0,0,.06)}
  .card.disconnected .dl-link{opacity:.45;pointer-events:none}
  .panel{display:none}
  .panel.active{display:block}
  p.desc{font-size:14px;line-height:1.6;color:#4b5563;margin:0 0 16px}
  .btns{display:flex;gap:10px;flex-wrap:wrap;margin-bottom:14px}
  button.btn,a.btn{display:inline-flex;align-items:center;justify-content:center;gap:6px;background:#0a84ff;color:#fff;border:0;border-radius:10px;padding:10px 16px;font-size:14px;font-weight:600;cursor:pointer;text-decoration:none}
  button.btn.secondary,a.btn.secondary{background:#e5e7eb;color:#111827}
  button.btn.danger,a.btn.danger{background:#fee2e2;color:#b91c1c}
  button.btn.small{padding:6px 12px;font-size:12px;border-radius:8px}
  button.btn:disabled,a.btn.disabled{opacity:.45;pointer-events:none;cursor:not-allowed}
  .status{background:#f9fafb;border:1px solid #e5e7eb;border-radius:10px;padding:13px 14px;font-size:13px;line-height:1.65;min-height:46px}
  progress{width:100%;height:10px;margin-top:12px;display:none}
  .log{margin-top:12px;font-size:12px;color:#6b7280;max-height:220px;overflow-y:auto;white-space:pre-line}
  .ok{color:#059669;font-weight:600}
  .err{color:#dc2626}
  .warn-box{display:none;margin:0 0 14px;background:#fffbeb;border:1px solid #fde68a;border-radius:12px;padding:14px 16px;font-size:13px;line-height:1.65;color:#78350f}
  .warn-box.show{display:block}
  .warn-title{font-weight:700;margin:0 0 6px;color:#92400e;display:flex;align-items:center;justify-content:space-between;gap:8px}
  .warn-close{background:transparent;border:0;color:#92400e;font-size:16px;line-height:1;cursor:pointer;padding:2px 6px}
  .warn-actions{display:flex;gap:8px;flex-wrap:wrap;margin:10px 0 8px}
  .code-row{display:flex;align-items:center;gap:8px;flex-wrap:wrap;margin:6px 0}
  code.inline{background:#fef3c7;border:1px solid #fcd34d;color:#78350f;padding:2px 7px;border-radius:6px;font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;font-size:12px;word-break:break-all}
  .note{font-size:12px;color:#92400e;margin:6px 0 0}
  .outbox-list{margin-top:14px;border:1px solid #e5e7eb;border-radius:10px;overflow:hidden;max-height:420px;overflow-y:auto}
  .row{display:flex;align-items:center;justify-content:space-between;gap:12px;padding:10px 14px;border-bottom:1px solid #f0f2f5;font-size:13px}
  .row:last-child{border-bottom:0}
  .row-name{overflow:hidden;text-overflow:ellipsis;white-space:nowrap;flex:1;font-weight:500}
  .row-size{color:#6b7280;font-size:12px;white-space:nowrap}
  .dl-link{background:#eef6ff;color:#0a84ff;padding:5px 11px;border-radius:7px;font-size:12px;font-weight:600;text-decoration:none;white-space:nowrap}
  .dl-link:hover{background:#dbeafe}
  .empty{padding:26px 16px;text-align:center;color:#6b7280;font-size:13px}
</style>
</head>
<body>
<div class="wrap">
  <div class="header">
    <h1>文件传输助手 · Wi-Fi 双向传输</h1>
    <p class="sub">同一 Wi-Fi 局域网纯本地直传，传输期间请保持 iPhone 屏幕常亮并停留在 App 页面。</p>
  </div>

  <div class="banner" id="disconnectBanner">
    <span class="banner-msg" id="disconnectMsg">手机端已关闭 Wi-Fi 无线服务，连接已断开。</span>
    <button class="banner-btn" id="btnReconnect">重新连接</button>
  </div>

  <div class="tabs">
    <button class="tab active" id="tabUpload">上传到手机（电脑 → 手机）</button>
    <button class="tab" id="tabDownload">导出到电脑（手机 → 电脑）<span id="badgeCount"></span></button>
  </div>

  <div class="card" id="mainCard">
    <div class="panel active" id="panelUpload">
      <p class="desc">支持上传<b>任意格式文件</b>（文档、音频、压缩包、图片、视频等），传完后可在 iPhone 系统「文件」→ 我的 iPhone → 文件传输助手 → WiFiInbox 中查看；若上传了配对原图与 MOV，可在手机端打开「实况照片合成模式」自动配对并合成实况。</p>
      <div class="btns">
        <button class="btn secondary" id="btnFolder">选择整个文件夹</button>
        <button class="btn" id="btnFiles">选择多个文件</button>
      </div>
      <input id="inputFolder" type="file" webkitdirectory multiple hidden>
      <input id="inputFiles" type="file" multiple hidden>
      <div class="status" id="status">等待选择文件…</div>
      <progress id="bar" value="0" max="100"></progress>
      <div class="log" id="log"></div>
    </div>

    <div class="panel" id="panelDownload">
      <p class="desc">先在 iPhone 端的「手机 → 电脑」区域选好文件或照片，然后在这里<b>一键下载到目录</b>（免解压缩）、<b>打包下载 .zip</b>，或点击单个文件下载。</p>
      <div class="btns">
        <button class="btn" id="btnDownloadDir" disabled>一键下载到目录</button>
        <a class="btn secondary disabled" id="btnZipAll" href="/download-all.zip">打包下载全部 (.zip)</a>
        <button class="btn secondary" id="btnRefreshOutbox">刷新待导出列表</button>
        <button class="btn danger" id="btnCancelDownload" style="display:none">取消下载</button>
      </div>

      <div class="warn-box" id="dirTipBox">
        <div class="warn-title">
          <span>浏览器安全限制：当前局域网 http:// 默认不支持弹出「选保存目录」窗口</span>
          <button class="warn-close" id="btnCloseTip" title="收起提示">×</button>
        </div>
        <div>Chrome / Edge 仅在安全上下文（或手动添加信任地址）下开放选择本地目录接口。你可以二选一免解压下载：</div>
        <div class="warn-actions">
          <button class="btn small" id="btnDirectBatch">直接逐个下载到默认「下载」目录（零设置）</button>
        </div>
        <div style="margin-top:8px"><b>或者一次性解锁「弹出窗口选任意目录」</b>（仅需设置一次）：</div>
        <div class="code-row">
          <span>1. 打开：</span>
          <code class="inline">edge://flags/#unsafely-treat-insecure-origin-as-secure</code>
          <button class="btn secondary small" id="btnCopyEdgeFlag">复制 Edge 地址</button>
          <button class="btn secondary small" id="btnCopyChromeFlag">复制 Chrome 地址</button>
        </div>
        <div class="code-row">
          <span>2. 改为 Enabled，填入当前网址：</span>
          <code class="inline" id="originCode"></code>
          <button class="btn secondary small" id="btnCopyOrigin">复制当前网址</button>
        </div>
        <div class="note">3. 点击浏览器右下角 Relaunch 重启后再点「一键下载到目录」即可选任意文件夹。（若以后路由器重新分配了手机 IP，需同步更新该地址；请仅添加信任的家庭局域网地址。）</div>
      </div>

      <div class="status" id="outboxSummary">正在读取手机待导出列表…</div>
      <progress id="outboxBar" value="0" max="100"></progress>
      <div class="log" id="outboxLog"></div>
      <div class="outbox-list" id="outboxList">
        <div class="empty">暂无待导出文件。请在 iPhone 端添加文件或照片后点击「刷新待导出列表」。</div>
      </div>
    </div>
  </div>
</div>

<script>
const mainCard = document.getElementById('mainCard');
const disconnectBanner = document.getElementById('disconnectBanner');
const disconnectMsg = document.getElementById('disconnectMsg');
const btnReconnect = document.getElementById('btnReconnect');

const tabUpload = document.getElementById('tabUpload');
const tabDownload = document.getElementById('tabDownload');
const panelUpload = document.getElementById('panelUpload');
const panelDownload = document.getElementById('panelDownload');
const badgeCount = document.getElementById('badgeCount');

const btnFolder = document.getElementById('btnFolder');
const btnFiles = document.getElementById('btnFiles');
const inputFolder = document.getElementById('inputFolder');
const inputFiles = document.getElementById('inputFiles');
const statusEl = document.getElementById('status');
const bar = document.getElementById('bar');
const logEl = document.getElementById('log');

const btnDownloadDir = document.getElementById('btnDownloadDir');
const btnZipAll = document.getElementById('btnZipAll');
const btnRefreshOutbox = document.getElementById('btnRefreshOutbox');
const btnCancelDownload = document.getElementById('btnCancelDownload');
const dirTipBox = document.getElementById('dirTipBox');
const btnCloseTip = document.getElementById('btnCloseTip');
const btnDirectBatch = document.getElementById('btnDirectBatch');
const originCode = document.getElementById('originCode');
const btnCopyEdgeFlag = document.getElementById('btnCopyEdgeFlag');
const btnCopyChromeFlag = document.getElementById('btnCopyChromeFlag');
const btnCopyOrigin = document.getElementById('btnCopyOrigin');
const outboxSummary = document.getElementById('outboxSummary');
const outboxBar = document.getElementById('outboxBar');
const outboxLog = document.getElementById('outboxLog');
const outboxList = document.getElementById('outboxList');

originCode.textContent = location.origin;

let isDisconnected = false;
let isUploading = false;
let isBatchDownloading = false;
let cancelBatchFlag = false;
let currentDownloadController = null;
let outboxFilesData = [];
let sse = null;
let pageUnloading = false;

window.addEventListener('beforeunload', () => {
  pageUnloading = true;
  if (sse) {
    sse.close();
    sse = null;
  }
});

// 兼容局域网 http:// 非安全上下文的复制工具
async function copyText(text, btn) {
  const original = btn.textContent;
  let ok = false;
  if (navigator.clipboard && window.isSecureContext) {
    try {
      await navigator.clipboard.writeText(text);
      ok = true;
    } catch (_) {}
  }
  if (!ok) {
    try {
      const ta = document.createElement('textarea');
      ta.value = text;
      ta.setAttribute('readonly', '');
      ta.style.position = 'fixed';
      ta.style.left = '-9999px';
      document.body.appendChild(ta);
      ta.select();
      ok = document.execCommand('copy');
      document.body.removeChild(ta);
    } catch (_) {}
  }
  btn.textContent = ok ? '已复制' : '请手动复制';
  setTimeout(() => { btn.textContent = original; }, 1600);
}

btnCopyEdgeFlag.onclick = () => copyText('edge://flags/#unsafely-treat-insecure-origin-as-secure', btnCopyEdgeFlag);
btnCopyChromeFlag.onclick = () => copyText('chrome://flags/#unsafely-treat-insecure-origin-as-secure', btnCopyChromeFlag);
btnCopyOrigin.onclick = () => copyText(location.origin, btnCopyOrigin);
btnCloseTip.onclick = () => dirTipBox.classList.remove('show');

function syncDownloadButtons() {
  const hasFiles = outboxFilesData.length > 0;
  const blocked = isDisconnected || isBatchDownloading || !hasFiles;
  btnDownloadDir.disabled = blocked;
  btnDirectBatch.disabled = blocked;
  btnRefreshOutbox.disabled = isDisconnected || isBatchDownloading;
  if (blocked) {
    btnZipAll.classList.add('disabled');
  } else {
    btnZipAll.classList.remove('disabled');
  }
  btnCancelDownload.style.display = isBatchDownloading ? 'inline-flex' : 'none';
}

function setDisconnectedState(disconnected, message) {
  isDisconnected = disconnected;
  if (disconnected) {
    disconnectMsg.textContent = message || '手机端已关闭 Wi-Fi 无线服务，连接已断开。';
    disconnectBanner.classList.add('show');
    mainCard.classList.add('disconnected');
    btnFolder.disabled = true;
    btnFiles.disabled = true;
    dirTipBox.classList.remove('show');
  } else {
    disconnectBanner.classList.remove('show');
    mainCard.classList.remove('disconnected');
    if (!isUploading) {
      btnFolder.disabled = false;
      btnFiles.disabled = false;
    }
  }
  syncDownloadButtons();
}

function connectSSE() {
  if (typeof EventSource === 'undefined') return;
  if (sse) {
    sse.close();
    sse = null;
  }
  const source = new EventSource('/api/events');
  sse = source;

  source.addEventListener('connected', () => {
    setDisconnectedState(false);
  });

  source.addEventListener('shutdown', () => {
    source.close();
    if (sse === source) sse = null;
    setDisconnectedState(
      true,
      '手机端已关闭 Wi-Fi 无线服务，连接已断开。如需继续传输，请在 iPhone 重新开启开关后点击「重新连接」。'
    );
  });

  source.onerror = () => {
    if (pageUnloading) return;
    source.close();
    if (sse === source) sse = null;
    if (!isDisconnected) {
      setDisconnectedState(
        true,
        '与手机端的连接已断开（可能已关闭服务、锁屏或切到后台）。请确认 iPhone 处于服务开启状态后点击「重新连接」。'
      );
    }
  };
}

btnReconnect.onclick = async () => {
  btnReconnect.disabled = true;
  btnReconnect.textContent = '正在重连…';
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 2500);
  try {
    const res = await fetch('/api/outbox', { cache: 'no-store', signal: controller.signal });
    clearTimeout(timer);
    if (!res.ok) throw new Error('HTTP ' + res.status);
    const data = await res.json();
    setDisconnectedState(false);
    renderOutboxData(data, false);
    connectSSE();
  } catch (_) {
    clearTimeout(timer);
    setDisconnectedState(
      true,
      '手机端 Wi-Fi 无线服务仍未开启，请先在 iPhone 打开「开启 Wi-Fi 无线服务」开关后再点击「重新连接」。'
    );
  } finally {
    btnReconnect.disabled = false;
    btnReconnect.textContent = '重新连接';
  }
};

function switchTab(which) {
  const isUp = which === 'upload';
  tabUpload.classList.toggle('active', isUp);
  tabDownload.classList.toggle('active', !isUp);
  panelUpload.classList.toggle('active', isUp);
  panelDownload.classList.toggle('active', !isUp);
  if (!isUp && !isDisconnected && !isBatchDownloading) refreshOutbox(false);
}
tabUpload.onclick = () => switchTab('upload');
tabDownload.onclick = () => switchTab('download');

// --- 上传逻辑（电脑 -> 手机，支持任意格式）---
btnFolder.onclick = () => {
  if (isDisconnected) return;
  inputFolder.value = '';
  inputFolder.click();
};
btnFiles.onclick = () => {
  if (isDisconnected) return;
  inputFiles.value = '';
  inputFiles.click();
};
inputFolder.onchange = () => uploadList(Array.from(inputFolder.files || []));
inputFiles.onchange = () => uploadList(Array.from(inputFiles.files || []));

function getFolder(file) {
  const rel = file.webkitRelativePath || '';
  if (!rel) return '';
  const idx = rel.lastIndexOf('/');
  return idx > 0 ? rel.slice(0, idx) : '';
}

async function uploadList(allFiles) {
  const files = allFiles.filter(f => !f.name.startsWith('.'));
  const skipped = allFiles.length - files.length;

  if (!files.length) {
    statusEl.textContent = '没有选到可上传的文件。';
    return;
  }

  isUploading = true;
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
      if (!res.ok) {
        let msg = 'HTTP ' + res.status;
        try {
          const j = await res.json();
          if (j && j.error) msg = j.error;
        } catch (_) {}
        throw new Error(msg);
      }
      ok++;
      logEl.textContent += `✓ ${folder ? folder + '/' : ''}${f.name}\n`;
    } catch (e) {
      fail++;
      logEl.textContent += `✗ ${folder ? folder + '/' : ''}${f.name}（${e.message}）\n`;
    }
    bar.value = i + 1;
    logEl.scrollTop = logEl.scrollHeight;
  }

  isUploading = false;
  const extra = skipped > 0 ? `（已跳过 ${skipped} 个隐藏文件）` : '';
  statusEl.innerHTML = `<span class="${fail ? 'err' : 'ok'}">上传结束：成功 ${ok} 个，失败 ${fail} 个</span>${extra}<br>文件已存入 iPhone 本机接收箱（可在手机端点击「查看已接收文件」跳转「文件」查看，或打开「实况照片合成模式」合成实况）。`;
  if (!isDisconnected) {
    btnFolder.disabled = false;
    btnFiles.disabled = false;
  }
}

// --- 导出下载逻辑（手机 -> 电脑）---
btnRefreshOutbox.onclick = () => refreshOutbox(false);

function formatSize(bytes) {
  if (bytes < 1024) return bytes + ' B';
  if (bytes < 1024 * 1024) return (bytes / 1024).toFixed(1) + ' KB';
  if (bytes < 1024 * 1024 * 1024) return (bytes / (1024 * 1024)).toFixed(2) + ' MB';
  return (bytes / (1024 * 1024 * 1024)).toFixed(2) + ' GB';
}

function escapeHTML(str) {
  return String(str)
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');
}

function splitNameAndExt(fileName) {
  const idx = fileName.lastIndexOf('.');
  if (idx <= 0) return { stem: fileName, ext: '' };
  return { stem: fileName.slice(0, idx), ext: fileName.slice(idx) };
}

function sanitizeSegment(seg) {
  return String(seg || '').replace(/[<>:"/\\|?*\x00-\x1f]/g, '_').trim() || '_';
}

async function fileExistsInDir(dirHandle, name) {
  try {
    await dirHandle.getFileHandle(name, { create: false });
    return true;
  } catch (e) {
    return false;
  }
}

async function ensureSubDir(rootHandle, parts) {
  let curr = rootHandle;
  for (const part of parts) {
    curr = await curr.getDirectoryHandle(sanitizeSegment(part), { create: true });
  }
  return curr;
}

btnCancelDownload.onclick = () => {
  cancelBatchFlag = true;
  if (currentDownloadController) {
    try { currentDownloadController.abort(); } catch (_) {}
  }
};

// 一键下载到指定目录（使用 File System Access API；若当前 http:// 网页被浏览器限制则显示说明与免解压逐个下载按钮）
btnDownloadDir.onclick = async () => {
  if (isDisconnected || isBatchDownloading || outboxFilesData.length === 0) return;

  if (typeof window.showDirectoryPicker !== 'function') {
    dirTipBox.classList.add('show');
    return;
  }

  let rootDir;
  try {
    rootDir = await window.showDirectoryPicker({ mode: 'readwrite' });
  } catch (e) {
    if (e && e.name === 'AbortError') return;
    dirTipBox.classList.add('show');
    return;
  }

  dirTipBox.classList.remove('show');
  isBatchDownloading = true;
  cancelBatchFlag = false;
  syncDownloadButtons();

  const items = outboxFilesData.slice();
  outboxBar.style.display = 'block';
  outboxBar.max = items.length;
  outboxBar.value = 0;
  outboxLog.textContent = '';

  // 预先记录同名实况双文件（同目录下相同主文件名）避免重命名时拆散配对
  const groupCache = new Map();
  const stemExtMap = new Map();
  for (const item of items) {
    const segs = item.path.split('/').filter(Boolean);
    const dirKey = segs.slice(0, -1).join('/');
    const fileName = sanitizeSegment(segs[segs.length - 1] || item.name);
    const { stem, ext } = splitNameAndExt(fileName);
    const groupKey = `${dirKey}||${stem.toLowerCase()}`;
    if (!stemExtMap.has(groupKey)) stemExtMap.set(groupKey, []);
    stemExtMap.get(groupKey).push(ext);
  }

  let ok = 0, fail = 0;
  for (let i = 0; i < items.length; i++) {
    if (cancelBatchFlag) {
      outboxLog.textContent += '— 已手动取消剩余下载 —\n';
      break;
    }

    const item = items[i];
    const segs = item.path.split('/').filter(Boolean);
    const dirParts = segs.slice(0, -1);
    const dirKey = dirParts.join('/');
    const rawFileName = sanitizeSegment(segs[segs.length - 1] || item.name);
    const { stem, ext } = splitNameAndExt(rawFileName);
    const groupKey = `${dirKey}||${stem.toLowerCase()}`;

    outboxSummary.textContent = `正在下载 (${i + 1}/${items.length})：${item.path}`;
    let writable = null;
    try {
      const targetDir = await ensureSubDir(rootDir, dirParts);

      // 计算目标文件名（若目录中已存在同名文件，则按组统一追加 _2/_3 防止覆盖，并保持实况双文件同名）
      let finalStem = stem;
      if (groupCache.has(groupKey)) {
        finalStem = groupCache.get(groupKey);
      } else {
        const groupExts = stemExtMap.get(groupKey) || [ext];
        let counter = 1;
        while (true) {
          const candidateStem = counter === 1 ? stem : `${stem}_${counter}`;
          let conflict = false;
          for (const gExt of groupExts) {
            if (await fileExistsInDir(targetDir, candidateStem + gExt)) {
              conflict = true;
              break;
            }
          }
          if (!conflict) {
            finalStem = candidateStem;
            break;
          }
          counter++;
        }
        groupCache.set(groupKey, finalStem);
      }
      const targetFileName = finalStem + ext;
      const renamedNote = targetFileName !== rawFileName ? `（重命名为 ${targetFileName} 防覆盖）` : '';

      const controller = new AbortController();
      currentDownloadController = controller;
      const res = await fetch(`/download?path=${encodeURIComponent(item.path)}`, {
        cache: 'no-store',
        signal: controller.signal
      });
      if (!res.ok) throw new Error('HTTP ' + res.status);

      const fileHandle = await targetDir.getFileHandle(targetFileName, { create: true });
      writable = await fileHandle.createWritable();

      if (res.body && typeof res.body.getReader === 'function') {
        const reader = res.body.getReader();
        while (true) {
          const { done, value } = await reader.read();
          if (done) break;
          await writable.write(value);
        }
      } else {
        const blob = await res.blob();
        await writable.write(blob);
      }
      await writable.close();
      writable = null;
      currentDownloadController = null;

      ok++;
      outboxLog.textContent += `✓ ${item.path}${renamedNote}\n`;
    } catch (e) {
      currentDownloadController = null;
      if (writable) {
        try { await writable.abort(); } catch (_) {}
      }
      if (cancelBatchFlag && e && e.name === 'AbortError') {
        outboxLog.textContent += `— 已取消：${item.path}\n`;
        break;
      }
      fail++;
      outboxLog.textContent += `✗ ${item.path}（${e && e.message ? e.message : '写入失败'}）\n`;
    }

    outboxBar.value = i + 1;
    outboxLog.scrollTop = outboxLog.scrollHeight;
  }

  isBatchDownloading = false;
  currentDownloadController = null;
  const folderLabel = rootDir.name ? `「${escapeHTML(rootDir.name)}」` : '所选目录';
  const cancelNote = cancelBatchFlag ? '（已中途取消）' : '';
  outboxSummary.innerHTML = `<span class="${fail ? 'err' : 'ok'}">下载结束${cancelNote}：成功 ${ok} 个，失败 ${fail} 个</span>，已直接保存至 ${folderLabel}（无需解压缩）。`;
  syncDownloadButtons();
};

// 零设置兜底：免解压逐个直接下载到浏览器默认「下载」目录
btnDirectBatch.onclick = async () => {
  if (isDisconnected || isBatchDownloading || outboxFilesData.length === 0) return;

  isBatchDownloading = true;
  cancelBatchFlag = false;
  syncDownloadButtons();

  const items = outboxFilesData.slice();
  outboxBar.style.display = 'block';
  outboxBar.max = items.length;
  outboxBar.value = 0;
  outboxLog.textContent = '';

  let triggered = 0;
  for (let i = 0; i < items.length; i++) {
    if (cancelBatchFlag) {
      outboxLog.textContent += '— 已停止触发后续下载 —\n';
      break;
    }
    const item = items[i];
    outboxSummary.textContent = `正在触发浏览器下载 (${i + 1}/${items.length})：${item.path}`;

    const a = document.createElement('a');
    a.href = `/download?path=${encodeURIComponent(item.path)}`;
    a.download = item.name || item.path.split('/').pop();
    a.style.display = 'none';
    document.body.appendChild(a);
    a.click();
    document.body.removeChild(a);

    triggered++;
    outboxLog.textContent += `↓ 已开始下载：${item.path}\n`;
    outboxBar.value = i + 1;
    outboxLog.scrollTop = outboxLog.scrollHeight;

    if (i < items.length - 1) {
      await new Promise(r => setTimeout(r, 450));
    }
  }

  isBatchDownloading = false;
  outboxSummary.innerHTML = `<span class="ok">已向浏览器发送 ${triggered} 个文件的下载请求</span>（请留意地址栏如提示「允许下载多个文件」，点击「允许」即可直接存入默认「下载」目录，无需解压）。`;
  syncDownloadButtons();
};

function renderOutboxData(data, autoFocusIfReady) {
  const files = data.files || [];
  const totalBytes = data.totalBytes || 0;
  const livePairs = data.livePairs || 0;

  outboxFilesData = files;
  badgeCount.textContent = files.length > 0 ? ` (${files.length})` : '';

  if (files.length === 0) {
    outboxSummary.textContent = '当前待导出区为空。请先在 iPhone 端选择文件或照片，再点「刷新待导出列表」。';
    outboxList.innerHTML = '<div class="empty">暂无待导出文件。</div>';
    syncDownloadButtons();
    return;
  }

  const pairHint = livePairs > 0 ? `，其中包含 <b>${livePairs} 组</b>同名实况原片双文件` : '';
  outboxSummary.innerHTML = `<span class="ok">已就绪：共 ${files.length} 个文件（约 ${formatSize(totalBytes)}）</span>${pairHint}。`;

  outboxList.innerHTML = files.map(item => {
    const dlUrl = `/download?path=${encodeURIComponent(item.path)}`;
    return `<div class="row">
      <span class="row-name" title="${escapeHTML(item.path)}">${escapeHTML(item.path)}</span>
      <span class="row-size">${formatSize(item.size)}</span>
      <a class="dl-link" href="${dlUrl}">下载</a>
    </div>`;
  }).join('');

  syncDownloadButtons();

  if (autoFocusIfReady) {
    switchTab('download');
  }
}

async function refreshOutbox(autoFocusIfReady) {
  outboxSummary.textContent = '正在读取手机待导出列表…';
  try {
    const res = await fetch('/api/outbox', { cache: 'no-store' });
    if (!res.ok) throw new Error('HTTP ' + res.status);
    const data = await res.json();
    renderOutboxData(data, autoFocusIfReady);
  } catch (e) {
    outboxSummary.innerHTML = `<span class="err">读取待导出列表失败（${escapeHTML(e.message)}），请确认 iPhone 保持亮屏且处于同一 Wi-Fi。</span>`;
  }
}

connectSSE();
refreshOutbox(true);
</script>
</body>
</html>
"""#
}
