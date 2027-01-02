import Foundation
import Combine
import Network
import Darwin
import UIKit

final class WiFiUploadServer: ObservableObject {
    @Published var isRunning = false
    @Published var serverURLString: String?
    @Published var receivedCount = 0
    @Published var lastUploadedName = ""
    @Published var lastDownloadEvent = ""
    @Published var errorMessage: String?
    @Published var outboxRevision = 0

    private static let legacyDownloadedDefaultsKey = "WiFiOutboxDownloadedFingerprints_v1"

    // 控制队列仅负责监听、连接表、已下载指纹与目录监听（微秒级内存操作，永不被文件读写阻塞）
    private let controlQueue = DispatchQueue(label: "com.local.livephotoimporter.wifi-control", qos: .userInitiated)
    private var listener: NWListener?
    private var connectionSeq: UInt64 = 0
    private var activeConnections: [ObjectIdentifier: HTTPConnectionHandler] = [:]
    private var sseHandlers: [ObjectIdentifier: HTTPConnectionHandler] = [:]
    private var activeDownloadHandlers: [ObjectIdentifier: HTTPConnectionHandler] = [:]
    private var activeChunkHandlers: [String: HTTPConnectionHandler] = [:]
    private var activeChunkTempFiles: [String: URL] = [:]
    // 仅在当前会话内存中保留已下载标记，不再跨重启持久化，避免历史传输影响新会话
    private var downloadedFingerprints: Set<String> = []
    private var isAppInBackground = false
    private var idleResetWorkItem: DispatchWorkItem?
    private var stallCheckWorkItem: DispatchWorkItem?
    // 仅在主线程读写，管理 iOS 后台缓冲任务与冻结前主动断开逻辑
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var bgIdleEndWorkItem: DispatchWorkItem?
    private var outboxDirFD: Int32 = -1
    private var outboxWatcher: DispatchSourceFileSystemObject?
    private var outboxBroadcastWorkItem: DispatchWorkItem?

    init() {
        // 清理旧版本遗留在本地的已下载持久化记录
        UserDefaults.standard.removeObject(forKey: Self.legacyDownloadedDefaultsKey)
    }

    func start() {
        controlQueue.async { [weak self] in
            self?.startOnControlQueue(ports: [8080, 8088, 18080])
        }
    }

    func stop() {
        controlQueue.async { [weak self] in
            self?.stopOnControlQueue(gracefulSSE: true)
        }
    }

    /// 手机端清空待导出区时调用，立即清零本轮已下载记录并通知网页
    func clearDownloadedRecords() {
        resetDownloaded(matchingPath: nil)
    }

    /// 手机端单删某个待导出文件时调用，移除其已下载记录
    func removeDownloadedRecord(forPath relativePath: String) {
        resetDownloaded(matchingPath: relativePath)
    }

    /// 手机端切到后台或锁屏时：
    /// 1. 立即通过 SSE 向网页发送温和提醒；
    /// 2. 若有活跃下载/上传，向 iOS 申请完整后台缓冲时间（约 25-30 秒），短时间切出可无缝继续；
    /// 3. 若后台缓冲即将到期（系统准备冻结 App 前 1-3 秒），主动向电脑发送 TCP RST 断开下载连接，避免浏览器死等两分钟。
    func notifyAppDidEnterBackground() {
        endBackgroundTaskOnMain()

        let hasActiveTransfers: Bool = controlQueue.sync {
            self.isAppInBackground = true
            self.cancelIdleResetOnControlQueue()
            self.stallCheckWorkItem?.cancel()
            self.stallCheckWorkItem = nil
            for handler in self.sseHandlers.values {
                handler.sendSSEEvent(event: "app_background", data: "bg")
            }
            return !self.activeDownloadHandlers.isEmpty || !self.activeChunkHandlers.isEmpty
        }

        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "WiFiTransferGracePeriod") { [weak self] in
            self?.handleBackgroundTaskExpiringOnMain()
        }

        if !hasActiveTransfers {
            // 当前无活跃传输：仅保留 1.5 秒确保 SSE 提醒送达后即刻释放后台任务省电
            scheduleIdleEndBackgroundTaskOnMain(after: 1.5)
        }
    }

    /// 手机端回到前台时：释放后台任务、收起网页温和提醒、兜底清理残余临时文件，并检测/重置被冻结僵死的旧下载连接
    func notifyAppDidBecomeActive() {
        endBackgroundTaskOnMain()

        controlQueue.async { [weak self] in
            guard let self = self else { return }
            self.isAppInBackground = false
            self.stallCheckWorkItem?.cancel()
            self.stallCheckWorkItem = nil
            for handler in self.sseHandlers.values {
                handler.sendSSEEvent(event: "app_active", data: "active")
            }
            self.cleanupOrphanUploadingTempFilesOnControlQueue(protectActiveTemps: true)

            // 第二道保险：快照当前仍挂着的下载连接，2 秒后若 0 字节推进则判定已僵死，主动发 RST 唤醒浏览器续传
            let downloadSnapshot: [(ObjectIdentifier, HTTPConnectionHandler, UInt64)] = self.activeDownloadHandlers.map { key, handler in
                (key, handler, handler.currentBytesSent())
            }
            guard !downloadSnapshot.isEmpty else { return }

            let checkItem = DispatchWorkItem { [weak self] in
                guard let self = self, !self.isAppInBackground else { return }
                self.stallCheckWorkItem = nil
                var resetCount = 0
                for (key, handler, prevBytes) in downloadSnapshot {
                    if let current = self.activeDownloadHandlers[key],
                       current === handler,
                       current.currentBytesSent() == prevBytes {
                        self.activeDownloadHandlers.removeValue(forKey: key)
                        current.forceAbortForSuspension()
                        resetCount += 1
                    }
                }
                if resetCount > 0 {
                    DispatchQueue.main.async {
                        self.lastDownloadEvent = "已重置停滞的旧下载连接，点击浏览器「继续」即可断点续传"
                    }
                }
            }
            self.stallCheckWorkItem = checkItem
            self.controlQueue.asyncAfter(deadline: .now() + 2.0, execute: checkItem)
        }
    }

    private func scheduleIdleEndBackgroundTaskOnMain(after delay: TimeInterval) {
        bgIdleEndWorkItem?.cancel()
        guard backgroundTaskID != .invalid else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.endBackgroundTaskOnMain()
        }
        bgIdleEndWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func endBackgroundTaskOnMain() {
        bgIdleEndWorkItem?.cancel()
        bgIdleEndWorkItem = nil
        if backgroundTaskID != .invalid {
            let taskID = backgroundTaskID
            backgroundTaskID = .invalid
            UIApplication.shared.endBackgroundTask(taskID)
        }
    }

    private func handleBackgroundTaskExpiringOnMain() {
        bgIdleEndWorkItem?.cancel()
        bgIdleEndWorkItem = nil

        let (downloads, chunks): ([HTTPConnectionHandler], [HTTPConnectionHandler]) = controlQueue.sync {
            let dl = Array(self.activeDownloadHandlers.values)
            let ch = Array(self.activeChunkHandlers.values)
            self.activeDownloadHandlers.removeAll()
            self.activeChunkHandlers.removeAll()
            return (dl, ch)
        }

        let handlersToAbort = downloads + chunks
        for handler in handlersToAbort {
            handler.forceAbortForSuspension()
        }

        if !downloads.isEmpty {
            self.lastDownloadEvent = "后台即将暂停，已通知电脑断开连接（返回 App 后点浏览器「继续」即可断点续传）"
        }

        if !handlersToAbort.isEmpty {
            // 留出 120ms 给内核网卡将 TCP RST 包发出，再同步结束后台任务
            Thread.sleep(forTimeInterval: 0.12)
        }

        endBackgroundTaskOnMain()
    }

    private func cleanupOrphanUploadingTempFilesOnControlQueue(protectActiveTemps: Bool) {
        guard activeChunkHandlers.isEmpty else { return }
        let protectedPaths: Set<String> = protectActiveTemps
            ? Set(activeChunkTempFiles.values.map { $0.standardizedFileURL.path })
            : []
        let inboxDir = LivePhotoEngine.wifiInboxDirectory
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            guard let enumerator = fm.enumerator(
                at: inboxDir,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: []
            ) else {
                return
            }
            for case let fileURL as URL in enumerator {
                let name = fileURL.lastPathComponent
                guard name.hasPrefix(".") && name.hasSuffix(".uploading") else { continue }
                let stdPath = fileURL.standardizedFileURL.path
                if protectedPaths.contains(stdPath) { continue }
                try? fm.removeItem(at: fileURL)
            }
        }
    }

    deinit {
        idleResetWorkItem?.cancel()
        stallCheckWorkItem?.cancel()
        outboxBroadcastWorkItem?.cancel()
        outboxWatcher?.cancel()
        listener?.cancel()
        activeConnections.values.forEach { $0.cancel() }
        for tempURL in activeChunkTempFiles.values {
            try? FileManager.default.removeItem(at: tempURL)
        }
    }

    private func startOnControlQueue(ports: [UInt16]) {
        stopOnControlQueue(gracefulSSE: false)
        cleanupOrphanUploadingTempFilesOnControlQueue(protectActiveTemps: false)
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
            // 开启 TCP_NODELAY，避免小包（如 /api/outbox JSON）受 Nagle/延迟 ACK 拖慢
            let tcpOptions = NWProtocolTCP.Options()
            tcpOptions.noDelay = true
            let params = NWParameters(tls: nil, tcp: tcpOptions)
            params.allowLocalEndpointReuse = true
            let newListener = try NWListener(using: params, on: port)

            newListener.stateUpdateHandler = { [weak self] state in
                guard let self = self else { return }
                switch state {
                case .ready:
                    let urlText = "http://\(ip):\(ports[index])"
                    self.startOutboxWatcherOnControlQueue()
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
            newListener.start(queue: controlQueue)
        } catch {
            tryStartListener(ip: ip, ports: ports, index: index + 1)
        }
    }

    private func stopOnControlQueue(gracefulSSE: Bool) {
        stopOutboxWatcherOnControlQueue()
        listener?.cancel()
        listener = nil

        let handlers = Array(activeConnections.values)
        for handler in handlers {
            let isSSE = sseHandlers[ObjectIdentifier(handler)] != nil
            if gracefulSSE && isSSE {
                handler.notifyShutdownAndClose()
            } else {
                handler.cancel()
            }
        }
        if !gracefulSSE {
            activeConnections.removeAll()
            sseHandlers.removeAll()
        }
        activeDownloadHandlers.removeAll()
        activeChunkHandlers.removeAll()
        for tempURL in activeChunkTempFiles.values {
            try? FileManager.default.removeItem(at: tempURL)
        }
        activeChunkTempFiles.removeAll()
        idleResetWorkItem?.cancel()
        idleResetWorkItem = nil
        stallCheckWorkItem?.cancel()
        stallCheckWorkItem = nil
        downloadedFingerprints.removeAll()

        DispatchQueue.main.async {
            self.endBackgroundTaskOnMain()
            self.isRunning = false
            self.serverURLString = nil
        }
    }

    // MARK: - 待导出目录变化监听（零轮询，手机端新增/删除文件后自动通过 SSE 通知网页刷新）

    private func startOutboxWatcherOnControlQueue() {
        stopOutboxWatcherOnControlQueue()
        let dirURL = LivePhotoEngine.wifiOutboxDirectory
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        let fd = open(dirURL.path, O_EVTONLY)
        guard fd >= 0 else { return }
        outboxDirFD = fd

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .delete, .rename],
            queue: controlQueue
        )
        source.setEventHandler { [weak self] in
            guard let self = self else { return }
            let flags = source.data
            self.scheduleOutboxBroadcastOnControlQueue(reason: "fs")
            if flags.contains(.delete) || flags.contains(.rename) {
                self.controlQueue.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    guard let self = self, self.listener != nil else { return }
                    self.startOutboxWatcherOnControlQueue()
                }
            }
        }
        source.setCancelHandler {
            close(fd)
        }
        outboxWatcher = source
        source.resume()
    }

    private func stopOutboxWatcherOnControlQueue() {
        outboxBroadcastWorkItem?.cancel()
        outboxBroadcastWorkItem = nil
        if let watcher = outboxWatcher {
            outboxWatcher = nil
            outboxDirFD = -1
            watcher.cancel()
        } else if outboxDirFD >= 0 {
            close(outboxDirFD)
            outboxDirFD = -1
        }
    }

    private func scheduleOutboxBroadcastOnControlQueue(reason: String) {
        outboxBroadcastWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            for handler in self.sseHandlers.values {
                handler.sendSSEEvent(event: "outbox_changed", data: reason)
            }
        }
        outboxBroadcastWorkItem = item
        controlQueue.asyncAfter(deadline: .now() + 0.25, execute: item)
    }

    // MARK: - 已下载指纹管理（仅当前会话内存生效：新开网页、关闭全部网页、重启服务或清空待导出区均自动清零）

    private func cancelIdleResetOnControlQueue() {
        idleResetWorkItem?.cancel()
        idleResetWorkItem = nil
    }

    private func scheduleIdleResetIfNoSSEOnControlQueue() {
        guard !isAppInBackground, sseHandlers.isEmpty, !downloadedFingerprints.isEmpty else { return }
        idleResetWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.idleResetWorkItem = nil
            // 仅在前台且超过 15 秒无任何网页保持连接时，视为网页已关闭并清零本轮已下载记录
            if !self.isAppInBackground && self.sseHandlers.isEmpty {
                self.downloadedFingerprints.removeAll()
            }
        }
        idleResetWorkItem = item
        controlQueue.asyncAfter(deadline: .now() + 15.0, execute: item)
    }

    private func snapshotDownloadedFingerprints(pruningWith validFingerprints: Set<String>?, clearFirst: Bool = false) -> Set<String> {
        controlQueue.sync {
            if clearFirst {
                cancelIdleResetOnControlQueue()
                downloadedFingerprints.removeAll()
                return []
            }
            if let valid = validFingerprints {
                let pruned = downloadedFingerprints.intersection(valid)
                if pruned.count != downloadedFingerprints.count {
                    downloadedFingerprints = pruned
                }
            }
            return downloadedFingerprints
        }
    }

    private func markDownloaded(fingerprints: [String]) {
        guard !fingerprints.isEmpty else { return }
        controlQueue.async { [weak self] in
            guard let self = self else { return }
            for fp in fingerprints {
                self.downloadedFingerprints.insert(fp)
            }
            self.scheduleOutboxBroadcastOnControlQueue(reason: "downloaded")
        }
    }

    private func resetDownloaded(matchingPath relativePath: String?) {
        controlQueue.async { [weak self] in
            guard let self = self else { return }
            if let path = relativePath, !path.isEmpty {
                let prefix = path + "|"
                self.downloadedFingerprints = self.downloadedFingerprints.filter { !$0.hasPrefix(prefix) }
            } else {
                self.cancelIdleResetOnControlQueue()
                self.downloadedFingerprints.removeAll()
            }
            self.scheduleOutboxBroadcastOnControlQueue(reason: "reset")
        }
    }

    private func removeDownloaded(fingerprints: Set<String>, deletedPaths: Set<String>) {
        controlQueue.async { [weak self] in
            guard let self = self else { return }
            self.downloadedFingerprints.subtract(fingerprints)
            self.scheduleOutboxBroadcastOnControlQueue(reason: "deleted")
        }
        if !deletedPaths.isEmpty {
            DispatchQueue.main.async {
                OutboxDeduplicator.removePhotoMappings(referencingPaths: deletedPaths)
                self.outboxRevision &+= 1
                self.lastDownloadEvent = "已从待导出区删除 \(deletedPaths.count) 个已下载文件"
            }
        }
    }

    private func handleNewConnection(_ connection: NWConnection) {
        connectionSeq &+= 1
        // 每个连接独立队列：列表刷新 /api/outbox 与大视频流下载/上传彻底并发互不阻塞
        let connQueue = DispatchQueue(
            label: "com.local.livephotoimporter.wifi-conn.\(connectionSeq)",
            qos: .userInitiated
        )
        let handler = HTTPConnectionHandler(
            connection: connection,
            queue: connQueue,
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
            onRegisterSSE: { [weak self] sseHandler in
                guard let self = self else { return false }
                return self.controlQueue.sync {
                    let key = ObjectIdentifier(sseHandler)
                    if self.activeConnections[key] != nil {
                        self.sseHandlers[key] = sseHandler
                        self.cancelIdleResetOnControlQueue()
                    }
                    return self.isAppInBackground
                }
            },
            onRegisterDownload: { [weak self] downloadHandler in
                guard let self = self else { return }
                self.controlQueue.async {
                    let key = ObjectIdentifier(downloadHandler)
                    if self.activeConnections[key] != nil {
                        self.activeDownloadHandlers[key] = downloadHandler
                        if self.isAppInBackground {
                            DispatchQueue.main.async {
                                self.bgIdleEndWorkItem?.cancel()
                                self.bgIdleEndWorkItem = nil
                            }
                        }
                    }
                }
            },
            onSnapshotDownloaded: { [weak self] validFingerprints, clearFirst in
                guard let self = self else { return [] }
                return self.snapshotDownloadedFingerprints(pruningWith: validFingerprints, clearFirst: clearFirst)
            },
            onMarkDownloaded: { [weak self] fingerprints in
                self?.markDownloaded(fingerprints: fingerprints)
            },
            onResetDownloaded: { [weak self] path in
                self?.resetDownloaded(matchingPath: path)
            },
            onRemoveDownloadedFiles: { [weak self] fingerprints, deletedPaths in
                self?.removeDownloaded(fingerprints: fingerprints, deletedPaths: deletedPaths)
            },
            onRegisterChunkUpload: { [weak self] uploadId, tempURL, chunkHandler in
                guard let self = self else { return }
                self.controlQueue.async {
                    if let existing = self.activeChunkHandlers[uploadId], existing !== chunkHandler {
                        existing.cancel()
                    }
                    self.activeChunkHandlers[uploadId] = chunkHandler
                    self.activeChunkTempFiles[uploadId] = tempURL
                }
            },
            onUnregisterChunkTemp: { [weak self] uploadId in
                guard let self = self else { return }
                self.controlQueue.async {
                    self.activeChunkTempFiles.removeValue(forKey: uploadId)
                }
            },
            onCancelChunkUpload: { [weak self] uploadId in
                guard let self = self else { return }
                self.controlQueue.async {
                    if let existing = self.activeChunkHandlers.removeValue(forKey: uploadId) {
                        existing.cancel()
                    }
                    if let trackedURL = self.activeChunkTempFiles.removeValue(forKey: uploadId) {
                        try? FileManager.default.removeItem(at: trackedURL)
                    }
                }
            },
            onFinished: { [weak self] finishedHandler in
                guard let self = self else { return }
                self.controlQueue.async {
                    let key = ObjectIdentifier(finishedHandler)
                    self.activeConnections.removeValue(forKey: key)
                    let wasSSE = self.sseHandlers.removeValue(forKey: key) != nil
                    let wasDownload = self.activeDownloadHandlers.removeValue(forKey: key) != nil
                    let beforeChunks = self.activeChunkHandlers.count
                    self.activeChunkHandlers = self.activeChunkHandlers.filter { $0.value !== finishedHandler }
                    let wasChunk = self.activeChunkHandlers.count != beforeChunks
                    if wasSSE {
                        self.scheduleIdleResetIfNoSSEOnControlQueue()
                    }
                    if (wasDownload || wasChunk) && self.isAppInBackground
                        && self.activeDownloadHandlers.isEmpty && self.activeChunkHandlers.isEmpty {
                        DispatchQueue.main.async {
                            self.scheduleIdleEndBackgroundTaskOnMain(after: 1.5)
                        }
                    }
                }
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
    private let onRegisterSSE: (HTTPConnectionHandler) -> Bool
    private let onRegisterDownload: (HTTPConnectionHandler) -> Void
    private let onSnapshotDownloaded: (Set<String>?, Bool) -> Set<String>
    private let onMarkDownloaded: ([String]) -> Void
    private let onResetDownloaded: (String?) -> Void
    private let onRemoveDownloadedFiles: (Set<String>, Set<String>) -> Void
    private let onRegisterChunkUpload: (String, URL, HTTPConnectionHandler) -> Void
    private let onUnregisterChunkTemp: (String) -> Void
    private let onCancelChunkUpload: (String) -> Void
    private let onFinished: (HTTPConnectionHandler) -> Void

    private var isSSE = false
    private var chunkUploadId: String?
    private var shutdownSent = false

    private var headerBuffer = Data()
    private var headerParsed = false
    private var isUploading = false
    private var isChunkedUpload = false
    private var isFinalChunk = true
    private var remainingBytes: Int64 = 0
    private var tempFileURL: URL?
    private var destFileURL: URL?
    private var fileHandle: FileHandle?
    private var readHandle: FileHandle?
    private var displayName = ""
    private var closed = false
    private let progressLock = NSLock()
    private var bytesSentCount: UInt64 = 0

    private static let maxHeaderBytes = 65536
    private static let streamChunkSize = 65536

    init(
        connection: NWConnection,
        queue: DispatchQueue,
        inboxDirectory: URL,
        outboxDirectory: URL,
        onFileSaved: @escaping (String) -> Void,
        onDownloadActivity: @escaping (String) -> Void,
        onRegisterSSE: @escaping (HTTPConnectionHandler) -> Bool,
        onRegisterDownload: @escaping (HTTPConnectionHandler) -> Void,
        onSnapshotDownloaded: @escaping (Set<String>?, Bool) -> Set<String>,
        onMarkDownloaded: @escaping ([String]) -> Void,
        onResetDownloaded: @escaping (String?) -> Void,
        onRemoveDownloadedFiles: @escaping (Set<String>, Set<String>) -> Void,
        onRegisterChunkUpload: @escaping (String, URL, HTTPConnectionHandler) -> Void,
        onUnregisterChunkTemp: @escaping (String) -> Void,
        onCancelChunkUpload: @escaping (String) -> Void,
        onFinished: @escaping (HTTPConnectionHandler) -> Void
    ) {
        self.connection = connection
        self.queue = queue
        self.inboxDirectory = inboxDirectory
        self.outboxDirectory = outboxDirectory
        self.onFileSaved = onFileSaved
        self.onDownloadActivity = onDownloadActivity
        self.onRegisterSSE = onRegisterSSE
        self.onRegisterDownload = onRegisterDownload
        self.onSnapshotDownloaded = onSnapshotDownloaded
        self.onMarkDownloaded = onMarkDownloaded
        self.onResetDownloaded = onResetDownloaded
        self.onRemoveDownloadedFiles = onRemoveDownloadedFiles
        self.onRegisterChunkUpload = onRegisterChunkUpload
        self.onUnregisterChunkTemp = onUnregisterChunkTemp
        self.onCancelChunkUpload = onCancelChunkUpload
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
        queue.async { [weak self] in
            self?.cleanupAndFinish(deleteTemp: true)
        }
    }

    /// 后台即将被 iOS 冻结或检测到僵死连接时调用：立即下发 TCP RST，让电脑端浏览器立刻结束干等并进入可续传状态
    func forceAbortForSuspension() {
        connection.forceCancel()
        queue.async { [weak self] in
            self?.cleanupAndFinish(deleteTemp: true)
        }
    }

    func currentBytesSent() -> UInt64 {
        progressLock.lock()
        let count = bytesSentCount
        progressLock.unlock()
        return count
    }

    private func recordBytesSent(_ count: Int) {
        guard count > 0 else { return }
        progressLock.lock()
        bytesSentCount &+= UInt64(count)
        progressLock.unlock()
    }

    func sendSSEEvent(event: String, data: String) {
        queue.async { [weak self] in
            guard let self = self, !self.closed, self.isSSE, !self.shutdownSent else { return }
            let payload = Data("event: \(event)\ndata: \(data)\n\n".utf8)
            self.connection.send(content: payload, completion: .contentProcessed { [weak self] error in
                if error != nil {
                    self?.cleanupAndFinish(deleteTemp: false)
                }
            })
        }
    }

    func notifyShutdownAndClose() {
        queue.async { [weak self] in
            guard let self = self, !self.closed, !self.shutdownSent else { return }
            self.shutdownSent = true
            let payload = Data("event: shutdown\ndata: closed\n\n".utf8)
            self.connection.send(
                content: payload,
                contentContext: .finalMessage,
                isComplete: true,
                completion: .contentProcessed { [weak self] _ in
                    self?.queue.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                        self?.cleanupAndFinish(deleteTemp: false)
                    }
                }
            )
            self.queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.cleanupAndFinish(deleteTemp: false)
            }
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

        if method == "GET" && path == "/api/ping" {
            sendJSON(status: "200 OK", json: "{\"ok\":true}")
            return
        }

        if method == "GET" && path == "/api/events" {
            handleSSEConnect()
            return
        }

        if method == "GET" && path == "/api/outbox" {
            let fresh = components?.queryItems?.first(where: { $0.name == "fresh" })?.value == "1"
            handleOutboxList(freshSession: fresh)
            return
        }

        if method == "POST" && path == "/api/outbox/reset-downloaded" {
            let relPath = components?.queryItems?.first(where: { $0.name == "path" })?.value
            onResetDownloaded(relPath)
            sendJSON(status: "200 OK", json: "{\"ok\":true}")
            return
        }

        if method == "POST" && path == "/api/outbox/delete-downloaded" {
            handleDeleteDownloadedFiles()
            return
        }

        // 同时兼容 /download?path=... 与 /download/<文件名>?path=...，避免老旧安卓浏览器忽略 Content-Disposition 存成 download.bin
        if (method == "GET" || method == "HEAD") && (path == "/download" || path.hasPrefix("/download/")) {
            let relPath = components?.queryItems?.first(where: { $0.name == "path" })?.value ?? ""
            handleSingleFileDownload(relativePath: relPath, headers: headers, headOnly: method == "HEAD")
            return
        }

        if method == "GET" && path == "/download-all.zip" {
            let scope = components?.queryItems?.first(where: { $0.name == "scope" })?.value?.lowercased() ?? "pending"
            handleZipDownloadAll(scope: scope)
            return
        }

        if method == "POST" && path == "/upload-cancel" {
            let queryItems = components?.queryItems ?? []
            let rawId = queryItems.first(where: { $0.name == "id" })?.value ?? ""
            let rawFolder = queryItems.first(where: { $0.name == "folder" })?.value ?? ""
            let uploadId = Self.sanitizeUploadId(rawId)
            if !uploadId.isEmpty {
                onCancelChunkUpload(uploadId)
                let folderURL = Self.buildSafeFolderURL(base: inboxDirectory, rawFolder: rawFolder)
                let tempURL = folderURL.appendingPathComponent(".\(uploadId).uploading")
                try? FileManager.default.removeItem(at: tempURL)
            }
            sendJSON(status: "200 OK", json: "{\"ok\":true}")
            return
        }

        if method == "POST" && path == "/upload-chunk" {
            let queryItems = components?.queryItems ?? []
            let rawId = queryItems.first(where: { $0.name == "id" })?.value ?? ""
            let rawName = queryItems.first(where: { $0.name == "name" })?.value ?? ""
            let rawFolder = queryItems.first(where: { $0.name == "folder" })?.value ?? ""
            let rawOffset = queryItems.first(where: { $0.name == "offset" })?.value ?? "0"
            let rawFinal = queryItems.first(where: { $0.name == "final" })?.value ?? "1"

            let uploadId = Self.sanitizeUploadId(rawId)
            let fileName = Self.sanitizeFileName(rawName)
            let offset = Int64(rawOffset) ?? -1
            let isFinal = (rawFinal == "1" || rawFinal.lowercased() == "true")

            guard !uploadId.isEmpty, !fileName.isEmpty, offset >= 0 else {
                sendJSON(status: "400 Bad Request", json: "{\"ok\":false,\"error\":\"分片参数无效\"}")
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
                let tempURL = folderURL.appendingPathComponent(".\(uploadId).uploading")

                onRegisterChunkUpload(uploadId, tempURL, self)

                let handle: FileHandle
                if offset == 0 {
                    fm.createFile(atPath: tempURL.path, contents: nil)
                    handle = try FileHandle(forWritingTo: tempURL)
                } else {
                    guard fm.fileExists(atPath: tempURL.path),
                          let attrs = try? fm.attributesOfItem(atPath: tempURL.path),
                          let currentSize = (attrs[.size] as? NSNumber)?.uint64Value,
                          currentSize >= UInt64(offset) else {
                        sendJSON(status: "409 Conflict", json: "{\"ok\":false,\"error\":\"断点文件已失效，请重新上传\"}")
                        return
                    }
                    handle = try FileHandle(forUpdating: tempURL)
                    try handle.truncate(atOffset: UInt64(offset))
                    try handle.seek(toFileOffset: UInt64(offset))
                }

                self.isUploading = true
                self.isChunkedUpload = true
                self.isFinalChunk = isFinal
                self.chunkUploadId = uploadId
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

    // MARK: - SSE 极轻量单向通知通道（断开通知 + 列表变更实时推送）

    private func handleSSEConnect() {
        isSSE = true
        let inBg = onRegisterSSE(self)
        var response = "HTTP/1.1 200 OK\r\n"
        response += "Content-Type: text/event-stream; charset=utf-8\r\n"
        response += "Cache-Control: no-cache, no-store\r\n"
        response += "Connection: keep-alive\r\n"
        response += "\r\n"
        response += "event: connected\ndata: \(inBg ? "bg" : "ok")\n\n"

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

    private func handleOutboxList(freshSession: Bool) {
        let summary = LivePhotoEngine.listOutboxSummary()
        let itemsWithFP: [(item: StoredFileItem, fp: String)] = summary.files.map { item in
            let fp = Self.fileFingerprint(relativePath: item.relativePath, fileURL: item.fileURL, sizeBytes: item.sizeBytes)
            return (item: item, fp: fp)
        }
        let validSet = Set(itemsWithFP.map { $0.fp })
        let downloadedSet = onSnapshotDownloaded(validSet, freshSession)

        var pendingCount = 0
        var pendingBytes: Int64 = 0
        var downloadedCount = 0
        var downloadedBytes: Int64 = 0

        let fileDicts: [[String: Any]] = itemsWithFP.map { entry in
            let isDone = downloadedSet.contains(entry.fp)
            if isDone {
                downloadedCount += 1
                downloadedBytes += entry.item.sizeBytes
            } else {
                pendingCount += 1
                pendingBytes += entry.item.sizeBytes
            }
            return [
                "path": entry.item.relativePath,
                "name": entry.item.fileName,
                "size": entry.item.sizeBytes,
                "downloaded": isDone
            ]
        }

        let payload: [String: Any] = [
            "files": fileDicts,
            "totalBytes": summary.totalBytes,
            "pendingCount": pendingCount,
            "pendingBytes": pendingBytes,
            "downloadedCount": downloadedCount,
            "downloadedBytes": downloadedBytes,
            "livePairs": summary.livePhotoPairsCount
        ]
        if let jsonData = try? JSONSerialization.data(withJSONObject: payload, options: []) {
            sendResponse(status: "200 OK", contentType: "application/json; charset=utf-8", body: jsonData)
        } else {
            sendJSON(status: "500 Internal Server Error", json: "{\"error\":\"json error\"}")
        }
    }

    private func handleDeleteDownloadedFiles() {
        let summary = LivePhotoEngine.listOutboxSummary()
        let itemsWithFP: [(item: StoredFileItem, fp: String)] = summary.files.map { item in
            let fp = Self.fileFingerprint(relativePath: item.relativePath, fileURL: item.fileURL, sizeBytes: item.sizeBytes)
            return (item: item, fp: fp)
        }
        let downloadedSet = onSnapshotDownloaded(Set(itemsWithFP.map { $0.fp }), false)
        let targets = itemsWithFP.filter { downloadedSet.contains($0.fp) }

        var deletedFingerprints = Set<String>()
        var deletedPaths = Set<String>()
        var failedCount = 0

        for entry in targets {
            do {
                try LivePhotoEngine.removeStoredFile(entry.item)
                deletedFingerprints.insert(entry.fp)
                deletedPaths.insert(entry.item.relativePath)
            } catch {
                failedCount += 1
            }
        }

        if !deletedFingerprints.isEmpty {
            onRemoveDownloadedFiles(deletedFingerprints, deletedPaths)
        }

        sendJSON(
            status: "200 OK",
            json: "{\"ok\":true,\"deleted\":\(deletedPaths.count),\"failed\":\(failedCount)}"
        )
    }

    private enum ByteRangeDecision {
        case full
        case partial(start: UInt64, end: UInt64)
        case unsatisfiable
    }

    private func handleSingleFileDownload(relativePath: String, headers: [String: String], headOnly: Bool) {
        guard let targetURL = Self.resolveSafeFileURL(base: outboxDirectory, relativePath: relativePath) else {
            sendResponse(status: "400 Bad Request", contentType: "text/plain; charset=utf-8", body: Data("Invalid path".utf8))
            return
        }

        let fm = FileManager.default
        guard fm.fileExists(atPath: targetURL.path),
              let attrs = try? fm.attributesOfItem(atPath: targetURL.path),
              let sizeNum = (attrs[.size] as? NSNumber)?.uint64Value else {
            sendResponse(status: "404 Not Found", contentType: "text/plain; charset=utf-8", body: Data("File not found".utf8))
            return
        }

        let normalizedRelPath = Self.normalizedRelativePath(relativePath)
        let modDate = Self.modificationDate(for: targetURL, attrs: attrs)
        let mtimeMs = modDate.map { Int64(($0.timeIntervalSince1970 * 1000.0).rounded()) } ?? 0
        let fingerprint = "\(normalizedRelPath)|\(Int64(sizeNum))|\(mtimeMs)"
        let etag = Self.strongETag(relativePath: normalizedRelPath, sizeBytes: sizeNum, mtimeMs: mtimeMs)
        let lastModified = Self.httpDateString(from: modDate ?? Date(timeIntervalSince1970: 0))

        let rangeDecision = Self.evaluateByteRange(
            rangeHeader: headers["range"],
            ifRangeHeader: headers["if-range"],
            fileSize: sizeNum,
            etag: etag,
            lastModified: lastModified
        )

        let isPartial: Bool
        let rangeStart: UInt64
        let rangeEnd: UInt64
        let lengthToSend: UInt64

        switch rangeDecision {
        case .unsatisfiable:
            sendRangeNotSatisfiable(fileSize: sizeNum, headOnly: headOnly)
            return
        case .full:
            isPartial = false
            rangeStart = 0
            rangeEnd = sizeNum > 0 ? (sizeNum - 1) : 0
            lengthToSend = sizeNum
        case .partial(let start, let end):
            isPartial = true
            rangeStart = start
            rangeEnd = end
            lengthToSend = end - start + 1
        }

        let fileName = targetURL.lastPathComponent
        let disposition = Self.contentDispositionAttachment(filename: fileName)
        let mimeType = Self.mimeType(for: fileName)
        var header = isPartial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
        header += "Content-Type: \(mimeType)\r\n"
        header += "Content-Length: \(lengthToSend)\r\n"
        if isPartial {
            header += "Content-Range: bytes \(rangeStart)-\(rangeEnd)/\(sizeNum)\r\n"
        }
        header += "Accept-Ranges: bytes\r\n"
        header += "ETag: \(etag)\r\n"
        header += "Last-Modified: \(lastModified)\r\n"
        header += "Content-Disposition: \(disposition)\r\n"
        header += "Connection: close\r\n"
        // 使用 no-cache 而非 no-store，允许浏览器保留未完成下载以支持断点续传，同时防止旧缓存误用
        header += "Cache-Control: no-cache\r\n"
        header += "\r\n"

        if headOnly {
            connection.send(
                content: Data(header.utf8),
                contentContext: .finalMessage,
                isComplete: true,
                completion: .contentProcessed { [weak self] _ in
                    self?.queue.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                        self?.cleanupAndFinish(deleteTemp: false)
                    }
                }
            )
            return
        }

        let marksComplete = !isPartial || (sizeNum > 0 && rangeEnd == sizeNum - 1)

        if lengthToSend == 0 {
            onDownloadActivity("电脑正在下载：\(fileName)")
            connection.send(
                content: Data(header.utf8),
                contentContext: .finalMessage,
                isComplete: true,
                completion: .contentProcessed { [weak self] error in
                    guard let self = self, !self.closed else { return }
                    if error == nil {
                        if marksComplete {
                            self.onMarkDownloaded([fingerprint])
                            self.onDownloadActivity("电脑已下载完成：\(fileName)")
                        }
                        self.queue.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                            self?.cleanupAndFinish(deleteTemp: false)
                        }
                    } else {
                        self.cleanupAndFinish(deleteTemp: false)
                    }
                }
            )
            return
        }

        guard let handle = try? FileHandle(forReadingFrom: targetURL) else {
            sendResponse(status: "404 Not Found", contentType: "text/plain; charset=utf-8", body: Data("File not found".utf8))
            return
        }

        if rangeStart > 0 {
            do {
                try handle.seek(toOffset: rangeStart)
            } catch {
                try? handle.close()
                sendResponse(status: "500 Internal Server Error", contentType: "text/plain; charset=utf-8", body: Data("Seek failed".utf8))
                return
            }
        }

        self.readHandle = handle
        onRegisterDownload(self)
        if isPartial && rangeStart > 0 {
            onDownloadActivity("电脑正在断点续传：\(fileName)")
        } else {
            onDownloadActivity("电脑正在下载：\(fileName)")
        }

        connection.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] error in
            guard let self = self, !self.closed else { return }
            if error != nil {
                self.cleanupAndFinish(deleteTemp: true)
                return
            }
            self.streamSingleFileNextChunk(
                fileName: fileName,
                fingerprint: fingerprint,
                remaining: lengthToSend,
                marksComplete: marksComplete
            )
        })
    }

    private func sendRangeNotSatisfiable(fileSize: UInt64, headOnly: Bool) {
        guard !closed else { return }
        let body = headOnly ? Data() : Data("Range Not Satisfiable".utf8)
        var header = "HTTP/1.1 416 Range Not Satisfiable\r\n"
        header += "Content-Type: text/plain; charset=utf-8\r\n"
        header += "Content-Length: \(body.count)\r\n"
        header += "Content-Range: bytes */\(fileSize)\r\n"
        header += "Accept-Ranges: bytes\r\n"
        header += "Connection: close\r\n"
        header += "Cache-Control: no-cache\r\n"
        header += "\r\n"

        var packet = Data(header.utf8)
        packet.append(body)

        connection.send(
            content: packet,
            contentContext: .finalMessage,
            isComplete: true,
            completion: .contentProcessed { [weak self] _ in
                self?.queue.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                    self?.cleanupAndFinish(deleteTemp: false)
                }
            }
        )
    }

    private func streamSingleFileNextChunk(fileName: String, fingerprint: String, remaining: UInt64, marksComplete: Bool) {
        guard !closed, let handle = readHandle else {
            cleanupAndFinish(deleteTemp: true)
            return
        }

        let toRead = Int(min(UInt64(Self.streamChunkSize), remaining))
        do {
            if toRead > 0, let chunk = try handle.read(upToCount: toRead), !chunk.isEmpty {
                let nextRemaining = remaining - UInt64(chunk.count)
                if nextRemaining == 0 {
                    // 最后一块数据随优雅 FIN 一起发出，避免浏览器收到 Content-Length 后立刻关连接导致漏标已下载
                    connection.send(
                        content: chunk,
                        contentContext: .finalMessage,
                        isComplete: true,
                        completion: .contentProcessed { [weak self] error in
                            guard let self = self, !self.closed else { return }
                            if error == nil {
                                if marksComplete {
                                    self.onMarkDownloaded([fingerprint])
                                    self.onDownloadActivity("电脑已下载完成：\(fileName)")
                                }
                                self.queue.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                                    self?.cleanupAndFinish(deleteTemp: false)
                                }
                            } else {
                                self.cleanupAndFinish(deleteTemp: false)
                            }
                        }
                    )
                } else {
                    connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
                        guard let self = self, !self.closed else { return }
                        if error != nil {
                            self.cleanupAndFinish(deleteTemp: true)
                        } else {
                            self.recordBytesSent(chunk.count)
                            self.streamSingleFileNextChunk(
                                fileName: fileName,
                                fingerprint: fingerprint,
                                remaining: nextRemaining,
                                marksComplete: marksComplete
                            )
                        }
                    })
                }
            } else {
                // 兜底：若文件在读取过程中提前到达 EOF
                if remaining == 0 && marksComplete {
                    self.onMarkDownloaded([fingerprint])
                    self.onDownloadActivity("电脑已下载完成：\(fileName)")
                }
                cleanupAndFinish(deleteTemp: false)
            }
        } catch {
            cleanupAndFinish(deleteTemp: true)
        }
    }

    private func handleZipDownloadAll(scope: String) {
        let summary = LivePhotoEngine.listOutboxSummary()
        let allEntries: [(item: StoredFileItem, fp: String)] = summary.files.map { item in
            (item: item, fp: Self.fileFingerprint(relativePath: item.relativePath, fileURL: item.fileURL, sizeBytes: item.sizeBytes))
        }
        let downloadedSet = onSnapshotDownloaded(Set(allEntries.map { $0.fp }), false)

        let targetEntries: [(item: StoredFileItem, fp: String)]
        if scope == "all" {
            targetEntries = allEntries
        } else {
            targetEntries = allEntries.filter { !downloadedSet.contains($0.fp) }
        }

        guard !targetEntries.isEmpty else {
            sendResponse(status: "404 Not Found", contentType: "text/plain; charset=utf-8", body: Data("没有需要打包的未下载文件".utf8))
            return
        }

        onRegisterDownload(self)
        let filesInput = targetEntries.map { (relativePath: $0.item.relativePath, fileURL: $0.item.fileURL) }
        let fingerprints = targetEntries.map { $0.fp }
        onDownloadActivity("正在准备无压缩 ZIP（\(filesInput.count) 个文件）…")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let plan = try PureZipArchivePlan.build(files: filesInput)
                self?.queue.async {
                    guard let self = self, !self.closed else { return }
                    self.startStreamingZip(plan: plan, fingerprints: fingerprints)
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

    private func startStreamingZip(plan: PureZipArchivePlan, fingerprints: [String]) {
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
            self.streamZipEntry(plan: plan, index: 0, zipFilename: zipFilename, fingerprints: fingerprints)
        })
    }

    private func streamZipEntry(plan: PureZipArchivePlan, index: Int, zipFilename: String, fingerprints: [String]) {
        guard !closed else { return }
        if index >= plan.entries.count {
            connection.send(
                content: plan.trailerData,
                contentContext: .finalMessage,
                isComplete: true,
                completion: .contentProcessed { [weak self] error in
                    guard let self = self, !self.closed else { return }
                    if error == nil {
                        self.onMarkDownloaded(fingerprints)
                        self.onDownloadActivity("压缩包下载完成：\(zipFilename)")
                        self.queue.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                            self?.cleanupAndFinish(deleteTemp: false)
                        }
                    } else {
                        self.cleanupAndFinish(deleteTemp: false)
                    }
                }
            )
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
                self.streamZipEntry(plan: plan, index: index + 1, zipFilename: zipFilename, fingerprints: fingerprints)
                return
            }

            do {
                let handle = try FileHandle(forReadingFrom: entry.fileURL)
                self.readHandle = handle
                self.streamZipEntryFileData(
                    plan: plan,
                    index: index,
                    remaining: entry.fileSize,
                    zipFilename: zipFilename,
                    fingerprints: fingerprints
                )
            } catch {
                self.cleanupAndFinish(deleteTemp: true)
            }
        })
    }

    private func streamZipEntryFileData(plan: PureZipArchivePlan, index: Int, remaining: UInt64, zipFilename: String, fingerprints: [String]) {
        guard !closed, let handle = readHandle else {
            cleanupAndFinish(deleteTemp: true)
            return
        }

        if remaining == 0 {
            try? handle.close()
            readHandle = nil
            streamZipEntry(plan: plan, index: index + 1, zipFilename: zipFilename, fingerprints: fingerprints)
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
                        self.recordBytesSent(chunk.count)
                        self.streamZipEntryFileData(
                            plan: plan,
                            index: index,
                            remaining: nextRemaining,
                            zipFilename: zipFilename,
                            fingerprints: fingerprints
                        )
                    }
                })
            } else {
                try? handle.close()
                readHandle = nil
                if remaining > 0 {
                    cleanupAndFinish(deleteTemp: true)
                } else {
                    streamZipEntry(plan: plan, index: index + 1, zipFilename: zipFilename, fingerprints: fingerprints)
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

        if isChunkedUpload && !isFinalChunk {
            isUploading = false
            sendJSON(status: "200 OK", json: "{\"ok\":true,\"final\":false}")
            return
        }

        let fm = FileManager.default
        do {
            if fm.fileExists(atPath: destURL.path) {
                try fm.removeItem(at: destURL)
            }
            try fm.moveItem(at: tempURL, to: destURL)
            if let cid = chunkUploadId {
                onUnregisterChunkTemp(cid)
            }
            tempFileURL = nil
            isUploading = false
            onFileSaved(displayName)
            sendJSON(status: "200 OK", json: "{\"ok\":true,\"final\":true}")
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

        // 使用 finalMessage + isComplete: true 发送优雅 TCP FIN，避免直接 cancel() 引发 RST 拖慢浏览器后续请求
        connection.send(
            content: packet,
            contentContext: .finalMessage,
            isComplete: true,
            completion: .contentProcessed { [weak self] _ in
                self?.queue.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                    self?.cleanupAndFinish(deleteTemp: true)
                }
            }
        )
    }

    private func cleanupAndFinish(deleteTemp: Bool) {
        guard !closed else { return }
        closed = true

        try? fileHandle?.close()
        fileHandle = nil
        try? readHandle?.close()
        readHandle = nil

        if deleteTemp && !isChunkedUpload, let tempURL = tempFileURL {
            try? FileManager.default.removeItem(at: tempURL)
        }
        tempFileURL = nil
        connection.cancel()
        onFinished(self)
    }

    private static func normalizedRelativePath(_ raw: String) -> String {
        let parts = raw
            .replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/")
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0 != "." && $0 != ".." }
        return parts.joined(separator: "/")
    }

    private static func modificationDate(for fileURL: URL, attrs: [FileAttributeKey: Any]? = nil) -> Date? {
        if let values = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]),
           let date = values.contentModificationDate {
            return date
        }
        return attrs?[.modificationDate] as? Date
    }

    private static func fileFingerprint(relativePath: String, fileURL: URL, sizeBytes: Int64) -> String {
        let mtimeMs = modificationDate(for: fileURL).map { Int64(($0.timeIntervalSince1970 * 1000.0).rounded()) } ?? 0
        return "\(relativePath)|\(sizeBytes)|\(mtimeMs)"
    }

    private static func strongETag(relativePath: String, sizeBytes: UInt64, mtimeMs: Int64) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in relativePath.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1_099_511_628_211
        }
        let pathHex = String(hash, radix: 16, uppercase: false)
        return "\"\(sizeBytes)-\(mtimeMs)-\(pathHex)\""
    }

    private static func httpDateString(from date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.string(from: date)
    }

    private static func mimeType(for filename: String) -> String {
        let ext = (filename as NSString).pathExtension.lowercased()
        switch ext {
        case "mov": return "video/quicktime"
        case "mp4", "m4v": return "video/mp4"
        case "mkv": return "video/x-matroska"
        case "avi": return "video/x-msvideo"
        case "webm": return "video/webm"
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "heic": return "image/heic"
        case "heif": return "image/heif"
        case "mp3": return "audio/mpeg"
        case "m4a": return "audio/mp4"
        case "wav": return "audio/wav"
        case "flac": return "audio/flac"
        case "pdf": return "application/pdf"
        case "zip": return "application/zip"
        case "txt", "log", "md": return "text/plain; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        default: return "application/octet-stream"
        }
    }

    private static func evaluateByteRange(
        rangeHeader: String?,
        ifRangeHeader: String?,
        fileSize: UInt64,
        etag: String,
        lastModified: String
    ) -> ByteRangeDecision {
        guard let rawRange = rangeHeader?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawRange.isEmpty else {
            return .full
        }

        // RFC 9110 §13.1.5: If-Range 不匹配时忽略 Range，直接返回完整 200 OK
        if let rawIfRange = ifRangeHeader?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawIfRange.isEmpty {
            if rawIfRange.hasPrefix("\"") || rawIfRange.hasPrefix("W/") || rawIfRange.hasPrefix("w/") {
                guard rawIfRange == etag else { return .full }
            } else {
                guard rawIfRange == lastModified else { return .full }
            }
        }

        let lower = rawRange.lowercased()
        guard lower.hasPrefix("bytes=") else {
            return .full
        }
        let spec = String(rawRange.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spec.isEmpty, !spec.contains(",") else {
            // 多段 Range（multipart/byteranges）浏览器断点续传不使用，按规范回退 200 OK
            return .full
        }

        guard let dashIdx = spec.firstIndex(of: "-") else {
            return .full
        }
        let startPart = spec[..<dashIdx].trimmingCharacters(in: .whitespaces)
        let endPart = spec[spec.index(after: dashIdx)...].trimmingCharacters(in: .whitespaces)

        if startPart.isEmpty {
            // 后缀范围 bytes=-N
            guard let suffixLen = UInt64(endPart) else { return .full }
            guard fileSize > 0 && suffixLen > 0 else { return .unsatisfiable }
            let start = suffixLen >= fileSize ? 0 : (fileSize - suffixLen)
            return .partial(start: start, end: fileSize - 1)
        }

        guard let start = UInt64(startPart) else { return .full }
        if endPart.isEmpty {
            // 开放尾部范围 bytes=N-（浏览器断点续传最常见格式）
            guard fileSize > 0 && start < fileSize else { return .unsatisfiable }
            return .partial(start: start, end: fileSize - 1)
        }

        guard let rawEnd = UInt64(endPart) else { return .full }
        guard fileSize > 0 && start < fileSize && rawEnd >= start else { return .unsatisfiable }
        let clampedEnd = min(rawEnd, fileSize - 1)
        return .partial(start: start, end: clampedEnd)
    }

    private static func sanitizeUploadId(_ raw: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
        let filtered = raw.unicodeScalars.filter { allowed.contains($0) }
        return String(String.UnicodeScalarView(filtered).prefix(64))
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
  .sub{font-size:13px;color:#6b7280;margin:0;line-height:1.5}
  .banner{display:none;align-items:center;justify-content:space-between;flex-wrap:wrap;border-radius:10px;padding:9px 14px;margin-bottom:14px;font-size:12.5px;line-height:1.55}
  .banner.show{display:flex}
  .banner.mode-bg{background:#fffbeb;border:1px solid #fde68a;color:#92400e}
  .banner.mode-stopped,.banner.mode-error{background:#fef2f2;border:1px solid #fecaca;color:#991b1b;border-radius:12px;padding:11px 15px;font-size:13px}
  .banner-msg{flex:1;min-width:200px;font-weight:400;margin-right:10px}
  .banner.mode-stopped .banner-msg,.banner.mode-error .banner-msg{font-weight:500}
  .banner-btn{display:none;border-radius:8px;padding:6px 13px;font-size:12.5px;font-weight:600;cursor:pointer;white-space:nowrap;transition:background-color .15s,border-color .15s,opacity .15s}
  .banner.mode-stopped .banner-btn,.banner.mode-error .banner-btn{display:inline-flex;align-items:center;justify-content:center;background:#dc2626;color:#fff;border:0;padding:7px 14px}
  .banner.mode-stopped .banner-btn:hover:not(:disabled),.banner.mode-error .banner-btn:hover:not(:disabled){background:#b91c1c}
  .banner-btn:disabled{opacity:.55;cursor:not-allowed}
  .tabs{display:flex;margin-bottom:16px;background:#e5e7eb;padding:4px;border-radius:12px}
  .tab{flex:1;border:0;background:transparent;padding:10px 12px;border-radius:9px;font-size:14px;font-weight:600;color:#4b5563;cursor:pointer;transition:.15s;line-height:1.35}
  .tab + .tab{margin-left:8px}
  .tab-sub{font-weight:600}
  .tab.active{background:#fff;color:#0a84ff;box-shadow:0 2px 6px rgba(0,0,0,.08)}
  .card{background:#fff;border-radius:16px;padding:22px;box-shadow:0 8px 26px rgba(0,0,0,.06)}
  .panel{display:none}
  .panel.active{display:block}
  p.desc{font-size:14px;line-height:1.65;color:#4b5563;margin:0 0 16px}
  .btns{display:flex;flex-wrap:wrap;margin:0 -5px 4px -5px;align-items:center}
  .btns > button.btn,.btns > a.btn{margin:0 5px 10px 5px}
  button.btn,a.btn{display:inline-flex;align-items:center;justify-content:center;min-height:42px;padding:0 18px;border:0;border-radius:10px;font-size:14px;font-weight:600;cursor:pointer;text-decoration:none;background:#0a84ff;color:#fff;transition:background-color .15s,opacity .15s;white-space:nowrap}
  button.btn:hover:not(:disabled),a.btn:hover:not(.disabled){background:#006fe6}
  button.btn.secondary,a.btn.secondary{background:#e5e7eb;color:#111827}
  button.btn.secondary:hover:not(:disabled),a.btn.secondary:hover:not(:disabled){background:#d1d5db}
  button.btn.emerald,a.btn.emerald{background:#14a874;color:#fff}
  button.btn.emerald:hover:not(:disabled),a.btn.emerald:hover:not(.disabled){background:#0f8f62}
  button.btn.indigo,a.btn.indigo{background:#5b67e6;color:#fff}
  button.btn.indigo:hover:not(:disabled),a.btn.indigo:hover:not(.disabled){background:#4a55d4}
  button.btn.cyan,a.btn.cyan{background:#0ea5e9;color:#fff}
  button.btn.cyan:hover:not(:disabled),a.btn.cyan:hover:not(.disabled){background:#0284c7}
  button.btn.amber,a.btn.amber{background:#d97706;color:#fff}
  button.btn.amber:hover:not(:disabled),a.btn.amber:hover:not(.disabled){background:#b45309}
  button.btn.danger,a.btn.danger{background:#dc2626;color:#fff}
  button.btn.danger:hover:not(:disabled),a.btn.danger:hover:not(.disabled){background:#b91c1c}
  button.btn.small{min-height:30px;padding:0 11px;font-size:12px;border-radius:7px;background:#eef2f7;color:#1f2937;border:1px solid #d1d5db}
  button.btn.small:hover:not(:disabled){background:#e2e8f0}
  button.btn:disabled,a.btn.disabled{opacity:.42;pointer-events:none;cursor:not-allowed}
  .dl-hint{font-size:12.5px;line-height:1.55;color:#64748b;margin:0 0 14px;padding-left:10px}
  .status{background:#f9fafb;border:1px solid #e5e7eb;border-radius:10px;padding:12px 14px;font-size:13px;line-height:1.65;min-height:44px;word-break:break-word;overflow-wrap:anywhere}
  .status-meta{color:#4b5563;font-size:12.5px;margin-top:3px;font-variant-numeric:tabular-nums}
  .status-meta.paused{color:#b45309;font-weight:500}
  progress{width:100%;height:10px;margin-top:10px;display:none;appearance:none;-webkit-appearance:none;border:0;border-radius:999px;overflow:hidden;background:#e5e7eb}
  progress::-webkit-progress-bar{background:#e5e7eb;border-radius:999px}
  progress::-webkit-progress-value{background:#0a84ff;border-radius:999px;transition:width .12s linear}
  progress.paused::-webkit-progress-value{background:#d97706}
  progress::-moz-progress-bar{background:#0a84ff;border-radius:999px}
  progress.paused::-moz-progress-bar{background:#d97706}
  .log-box{display:none;margin-top:10px;border:1px solid #e5e7eb;border-radius:10px;background:#fafbfc;overflow:hidden}
  .log-box.show{display:block}
  .log-head{display:flex;align-items:center;justify-content:space-between;padding:6px 10px;background:#f3f4f6;border-bottom:1px solid #e5e7eb;font-size:12px;color:#4b5563}
  .log-title{font-weight:600;margin-right:8px}
  .log-clear{border:1px solid #d1d5db;background:#fff;color:#4b5563;border-radius:6px;padding:2px 9px;font-size:11.5px;font-weight:500;cursor:pointer;line-height:1.5;transition:background-color .15s,color .15s,border-color .15s}
  .log-clear:hover:not(:disabled){background:#fee2e2;border-color:#fca5a5;color:#b91c1c}
  .log-clear:disabled{opacity:.45;cursor:not-allowed}
  .log{padding:8px 10px;font-size:12px;line-height:1.55;color:#6b7280;max-height:96px;overflow-y:auto;white-space:pre-line;word-break:break-word;overflow-wrap:anywhere}
  .ok{color:#059669;font-weight:600}
  .warn{color:#b45309;font-weight:600}
  .err{color:#dc2626}
  .sec-box{margin-top:14px;border:1px solid #e5e7eb;border-radius:10px;overflow:hidden;background:#fff}
  .sec-head{display:flex;align-items:center;justify-content:space-between;padding:9px 14px;background:#f8fafc;border-bottom:1px solid #e5e7eb;font-size:12.5px;color:#334155}
  .sec-head-left{display:flex;align-items:center;font-weight:600}
  .sec-dot{width:8px;height:8px;border-radius:50%;display:inline-block;background:#0a84ff;flex-shrink:0;margin-right:7px}
  .sec-meta{font-weight:500;color:#64748b;margin-left:4px}
  .sec-list{max-height:360px;overflow-y:auto}
  .done-box{display:none;margin-top:12px;border:1px solid #d1fae5;border-radius:10px;overflow:hidden;background:#fff}
  .done-box.show{display:block}
  .done-head{display:flex;align-items:center;justify-content:space-between;flex-wrap:wrap;padding:8px 14px;background:#ecfdf5;font-size:12.5px;color:#065f46;user-select:none}
  .done-toggle{display:inline-flex;align-items:center;border:0;background:transparent;padding:2px 0;font:inherit;font-weight:600;color:#065f46;cursor:pointer;margin-right:10px}
  .done-toggle:hover{color:#047857}
  .done-arrow{display:inline-block;width:12px;text-align:center;font-size:11px;transition:transform .15s;margin-right:6px}
  .done-box.open .done-arrow{transform:rotate(90deg)}
  .done-box.open .done-head{border-bottom:1px solid #d1fae5}
  .done-meta{font-weight:500;color:#047857;margin-left:4px}
  .done-actions{display:inline-flex;align-items:center;flex-wrap:wrap}
  .done-actions > button + button{margin-left:8px}
  .done-delete{border:1px solid #fecaca;background:#fff;color:#dc2626;border-radius:6px;padding:3px 10px;font-size:11.5px;font-weight:500;cursor:pointer;line-height:1.45;transition:background-color .15s,border-color .15s,color .15s}
  .done-delete:hover:not(:disabled){background:#fee2e2;border-color:#f87171;color:#b91c1c}
  .done-delete:disabled{opacity:.45;cursor:not-allowed}
  .done-reset{border:1px solid #a7f3d0;background:#fff;color:#065f46;border-radius:6px;padding:3px 10px;font-size:11.5px;font-weight:500;cursor:pointer;line-height:1.45;transition:background-color .15s,border-color .15s}
  .done-reset:hover:not(:disabled){background:#d1fae5;border-color:#6ee7b7}
  .done-reset:disabled{opacity:.45;cursor:not-allowed}
  .done-list{display:none;max-height:240px;overflow-y:auto}
  .done-box.open .done-list{display:block}
  .row{display:flex;align-items:center;justify-content:space-between;padding:10px 14px;border-bottom:1px solid #f0f2f5;font-size:13px}
  .row:last-child{border-bottom:0}
  .row.is-done{background:#fcfdfc}
  .row-name{overflow:hidden;text-overflow:ellipsis;white-space:nowrap;flex:1;min-width:0;font-weight:500;margin-right:10px}
  .row.is-done .row-name{color:#6b7280;font-weight:400}
  .done-tag{background:#dcfce7;color:#15803d;padding:2px 7px;border-radius:999px;font-size:11px;font-weight:600;white-space:nowrap;margin-right:8px}
  .row-size{color:#6b7280;font-size:12px;white-space:nowrap;margin-right:10px}
  .dl-link{background:#eef6ff;color:#0a84ff;padding:5px 11px;border-radius:7px;font-size:12px;font-weight:600;text-decoration:none;white-space:nowrap;flex-shrink:0}
  .dl-link:hover{background:#dbeafe}
  .dl-link.redl{background:#f3f4f6;color:#4b5563}
  .dl-link.redl:hover{background:#e5e7eb;color:#111827}
  .empty{padding:24px 16px;text-align:center;color:#6b7280;font-size:13px}
  .empty.done-empty{padding:16px;color:#059669}
  details.adv{margin-top:16px;border-top:1px solid #e5e7eb;padding-top:12px;font-size:12px;color:#4b5563}
  details.adv summary{cursor:pointer;color:#6b7280;font-weight:500;user-select:none;list-style-position:inside;padding:2px 0}
  details.adv summary:hover{color:#1f2937}
  .adv-body{margin-top:10px;background:#f8fafc;border:1px solid #e2e8f0;border-radius:10px;padding:14px 16px;line-height:1.65}
  .adv-intro{margin:0 0 10px;color:#475569}
  .adv-steps{margin:0;padding-left:18px}
  .adv-steps > li + li{margin-top:10px}
  .code-line{display:flex;align-items:center;flex-wrap:wrap;margin-top:5px}
  code.inline{background:#fff;border:1px solid #cbd5e1;color:#0f172a;padding:4px 8px;border-radius:6px;font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;font-size:12px;word-break:break-all;margin-right:8px;margin-bottom:4px}
  .copy-group{display:inline-flex;align-items:center;flex-wrap:wrap}
  .copy-group > button + button{margin-left:6px}

  /* 移动端窄屏响应式适配（<= 640px，不影响电脑桌面端样式） */
  @media (max-width: 640px) {
    body{padding:14px 12px 24px}
    h1{font-size:20px}
    .card{padding:16px 14px;border-radius:14px}
    .banner{flex-direction:column;align-items:stretch}
    .banner-msg{margin-right:0;min-width:0}
    .banner.mode-stopped .banner-btn,.banner.mode-error .banner-btn{width:100%;margin-top:10px}
    .tabs{padding:4px}
    .tab{padding:9px 6px;font-size:14px}
    .tab-sub{display:block;font-size:12px;font-weight:500;margin-top:2px;opacity:.88}
    .btns{margin:0 -4px 4px -4px}
    .btns > button.btn,.btns > a.btn{margin:0 4px 8px 4px;padding:0 10px;font-size:13.5px}
    #panelUpload .btns > button.btn{flex:1 1 calc(50% - 8px);min-width:128px}
    #btnZipAll,#btnCancelDownload{flex:1 1 calc(100% - 8px)}
    #btnDirectBatch,#btnRefreshOutbox,#btnDownloadDir{flex:1 1 calc(50% - 8px);min-width:128px}
    .dl-hint{padding-left:0;font-size:12px;margin-bottom:12px}
    .done-head{flex-direction:column;align-items:stretch}
    .done-toggle{margin-right:0}
    .done-actions{display:flex;width:100%;margin-top:8px}
    .done-actions > button{flex:1;text-align:center;padding:5px 8px}
    .row{padding:10px 11px}
    .done-tag{display:none}
  }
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
    <button class="tab active" id="tabUpload">上传到手机<span class="tab-sub">（电脑 → 手机）</span></button>
    <button class="tab" id="tabDownload">导出到电脑<span class="tab-sub">（手机 → 电脑）<span id="badgeCount"></span></span></button>
  </div>

  <div class="card" id="mainCard">
    <div class="panel active" id="panelUpload">
      <p class="desc">支持上传<b>任意格式文件</b>（文档、音频、压缩包、图片、视频等），可在 iPhone「文件」→ 我的 iPhone → 文件传输助手 → WiFiInbox 中查看；上传配对原图与 MOV 后，打开「实况照片合成模式」即可合成实况。</p>
      <div class="btns">
        <button class="btn secondary" id="btnFolder">选择整个文件夹</button>
        <button class="btn" id="btnFiles">选择多个文件</button>
        <button class="btn amber" id="btnPauseUpload" style="display:none">暂停</button>
        <button class="btn danger" id="btnStopUpload" style="display:none">停止</button>
      </div>
      <input id="inputFolder" type="file" webkitdirectory multiple hidden>
      <input id="inputFiles" type="file" multiple hidden>
      <div class="status" id="status">等待选择文件…</div>
      <progress id="bar" value="0" max="1000"></progress>
      <div class="log-box" id="uploadLogBox">
        <div class="log-head">
          <span class="log-title" id="uploadLogTitle">上传记录</span>
          <button class="log-clear" type="button" id="btnClearUploadLog">清除记录</button>
        </div>
        <div class="log" id="log"></div>
      </div>
    </div>

    <div class="panel" id="panelDownload">
      <p class="desc">在 iPhone「手机 → 电脑」选好文件或照片后，可在此<b>打包全部下载 (.zip)</b> 或<b>一键逐个下载</b>；已下载的文件会自动归入下方「已下载」区，不重复下载。</p>
      <div class="btns">
        <a class="btn emerald disabled" id="btnZipAll" href="/download-all.zip?scope=pending" download>打包全部下载 (.zip)</a>
        <button class="btn" id="btnDirectBatch" disabled>一键逐个下载</button>
        <button class="btn cyan" id="btnDownloadDir" style="display:none" disabled>选目录下载</button>
        <button class="btn indigo" id="btnRefreshOutbox">刷新待导出列表</button>
        <button class="btn danger" id="btnCancelDownload" style="display:none">取消下载</button>
      </div>
      <p class="dl-hint">提示：一键逐个下载时，若地址栏弹出「允许下载多个文件」，点「允许」即可免解压存入默认「下载」目录。</p>

      <div class="status" id="outboxSummary">正在读取手机待导出列表…</div>
      <progress id="outboxBar" value="0" max="100"></progress>
      <div class="log-box" id="outboxLogBox">
        <div class="log-head">
          <span class="log-title" id="outboxLogTitle">下载记录</span>
          <button class="log-clear" type="button" id="btnClearOutboxLog">清除下载记录</button>
        </div>
        <div class="log" id="outboxLog"></div>
      </div>

      <div class="sec-box" id="pendingBox">
        <div class="sec-head">
          <div class="sec-head-left">
            <span class="sec-dot"></span>
            <span>待下载</span>
            <span class="sec-meta" id="pendingMeta"></span>
          </div>
        </div>
        <div class="sec-list" id="pendingList">
          <div class="empty">暂无待导出文件。请在 iPhone 端添加文件或照片后点击「刷新待导出列表」。</div>
        </div>
      </div>

      <div class="done-box" id="downloadedBox">
        <div class="done-head">
          <button class="done-toggle" type="button" id="btnToggleDownloaded">
            <span class="done-arrow">▸</span>
            <span>✓ 已下载</span>
            <span class="done-meta" id="downloadedMeta"></span>
          </button>
          <div class="done-actions">
            <button class="done-delete" type="button" id="btnDeleteDownloaded">删除已下载文件</button>
            <button class="done-reset" type="button" id="btnResetDownloaded">全部重置为未下载</button>
          </div>
        </div>
        <div class="done-list" id="downloadedList"></div>
      </div>

      <details class="adv" id="advDirUnlock">
        <summary>可选设置：想每次弹窗自由选择保存文件夹？（仅 Chrome / Edge 需设置一次）</summary>
        <div class="adv-body">
          <p class="adv-intro">因浏览器安全策略，局域网 <code>http://</code> 页面默认不开放「选择保存目录」弹窗。如确实需要，按以下步骤解锁一次即可；重启后上方会自动多出「选目录下载」按钮。</p>
          <ol class="adv-steps">
            <li>
              在浏览器地址栏打开对应设置页：
              <div class="code-line">
                <code class="inline">edge://flags/#unsafely-treat-insecure-origin-as-secure</code>
              </div>
              <div class="code-line copy-group">
                <button class="btn small" type="button" id="btnCopyEdgeFlag">复制 Edge 地址</button>
                <button class="btn small" type="button" id="btnCopyChromeFlag">复制 Chrome 地址</button>
              </div>
            </li>
            <li>
              将选项改为 <b>Enabled</b>，并在下方输入框填入当前网址：
              <div class="code-line">
                <code class="inline" id="originCode"></code>
                <button class="btn small" type="button" id="btnCopyOrigin">复制当前网址</button>
              </div>
            </li>
            <li>
              点击浏览器右下角 <b>Relaunch</b> 重启浏览器后再打开本页面即可。（若以后路由器重新分配了手机 IP，需同步更新该网址；请仅添加信任的家庭局域网地址。）
            </li>
          </ol>
        </div>
      </details>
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
const btnPauseUpload = document.getElementById('btnPauseUpload');
const btnStopUpload = document.getElementById('btnStopUpload');
const inputFolder = document.getElementById('inputFolder');
const inputFiles = document.getElementById('inputFiles');
const statusEl = document.getElementById('status');
const bar = document.getElementById('bar');
const uploadLogBox = document.getElementById('uploadLogBox');
const uploadLogTitle = document.getElementById('uploadLogTitle');
const btnClearUploadLog = document.getElementById('btnClearUploadLog');
const logEl = document.getElementById('log');

const btnDirectBatch = document.getElementById('btnDirectBatch');
const btnDownloadDir = document.getElementById('btnDownloadDir');
const btnZipAll = document.getElementById('btnZipAll');
const btnRefreshOutbox = document.getElementById('btnRefreshOutbox');
const btnCancelDownload = document.getElementById('btnCancelDownload');
const advDirUnlock = document.getElementById('advDirUnlock');
const originCode = document.getElementById('originCode');
const btnCopyEdgeFlag = document.getElementById('btnCopyEdgeFlag');
const btnCopyChromeFlag = document.getElementById('btnCopyChromeFlag');
const btnCopyOrigin = document.getElementById('btnCopyOrigin');
const outboxSummary = document.getElementById('outboxSummary');
const outboxBar = document.getElementById('outboxBar');
const outboxLogBox = document.getElementById('outboxLogBox');
const outboxLogTitle = document.getElementById('outboxLogTitle');
const btnClearOutboxLog = document.getElementById('btnClearOutboxLog');
const outboxLog = document.getElementById('outboxLog');
const pendingMeta = document.getElementById('pendingMeta');
const pendingList = document.getElementById('pendingList');
const downloadedBox = document.getElementById('downloadedBox');
const btnToggleDownloaded = document.getElementById('btnToggleDownloaded');
const downloadedMeta = document.getElementById('downloadedMeta');
const btnDeleteDownloaded = document.getElementById('btnDeleteDownloaded');
const btnResetDownloaded = document.getElementById('btnResetDownloaded');
const downloadedList = document.getElementById('downloadedList');

const supportsDirPicker = typeof window.showDirectoryPicker === 'function';
originCode.textContent = location.origin;
if (supportsDirPicker) {
  btnDownloadDir.style.display = 'inline-flex';
  advDirUnlock.style.display = 'none';
}

let noticeMode = 'none'; // 'none' | 'background' | 'stopped' | 'disconnected'
let isManualShutdown = false;
let isUploading = false;
let uploadPaused = false;
let uploadPausedByNetwork = false;
let uploadStopped = false;
let uploadRunToken = 0;
let activeUploadXHR = null;
let uploadResumeResolver = null;
let uploadAbortReason = '';
let isProbingConnection = false;

let isBatchDownloading = false;
let cancelBatchFlag = false;
let currentDownloadController = null;
let outboxFilesData = [];
let pendingFilesData = [];
let downloadedFilesData = [];
let userToggledDoneBox = null;
let outboxFetchController = null;
let sseRefreshTimer = null;
let sseReconnectTimer = null;
let sseBackoffMs = 3000;
let pendingSSERefresh = false;
let sse = null;
let pageUnloading = false;

window.addEventListener('pagehide', () => {
  pageUnloading = true;
  if (sseReconnectTimer) {
    clearTimeout(sseReconnectTimer);
    sseReconnectTimer = null;
  }
  if (activeUploadXHR) {
    try { activeUploadXHR.abort(); } catch (_) {}
  }
  if (outboxFetchController) {
    try { outboxFetchController.abort(); } catch (_) {}
  }
  if (sse) {
    sse.close();
    sse = null;
  }
});

document.addEventListener('visibilitychange', () => {
  if (!document.hidden && !pageUnloading && !sse && !isManualShutdown) {
    connectSSE();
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

let uploadLogCount = 0;
let outboxLogCount = 0;

function resetUploadLog() {
  uploadLogCount = 0;
  logEl.textContent = '';
  uploadLogTitle.textContent = '上传记录';
  uploadLogBox.classList.remove('show');
}

function appendUploadLog(line) {
  uploadLogCount++;
  uploadLogTitle.textContent = `上传记录（${uploadLogCount} 条）`;
  uploadLogBox.classList.add('show');
  logEl.textContent += line + '\n';
  logEl.scrollTop = logEl.scrollHeight;
}

function resetOutboxLog() {
  outboxLogCount = 0;
  outboxLog.textContent = '';
  outboxLogTitle.textContent = '下载记录';
  outboxLogBox.classList.remove('show');
}

function appendOutboxLog(line) {
  outboxLogCount++;
  outboxLogTitle.textContent = `下载记录（${outboxLogCount} 条）`;
  outboxLogBox.classList.add('show');
  outboxLog.textContent += line + '\n';
  outboxLog.scrollTop = outboxLog.scrollHeight;
}

btnClearUploadLog.onclick = () => {
  if (isUploading) return;
  resetUploadLog();
  bar.style.display = 'none';
  bar.value = 0;
};

btnClearOutboxLog.onclick = () => {
  if (isBatchDownloading) return;
  resetOutboxLog();
  outboxBar.style.display = 'none';
  outboxBar.value = 0;
};

btnToggleDownloaded.onclick = () => {
  const nextOpen = !downloadedBox.classList.contains('open');
  userToggledDoneBox = nextOpen;
  downloadedBox.classList.toggle('open', nextOpen);
};

btnDeleteDownloaded.onclick = async () => {
  const count = downloadedFilesData.length;
  if (isBatchDownloading || count === 0 || isProbingConnection) return;
  isProbingConnection = true;
  btnDeleteDownloaded.disabled = true;
  const connected = await ensureConnected('无法连接到手机端，未能删除已下载文件。请确认 iPhone 保持在「文件传输助手」前台亮屏且服务已开启后，点击「重新连接」。');
  isProbingConnection = false;
  if (!connected) {
    syncDownloadButtons();
    return;
  }
  if (!confirm(`确定要删除手机待导出区中这 ${count} 个已下载的文件副本吗？\n（不会删除 iPhone 系统「照片」或「文件」中的原文件）`)) {
    syncDownloadButtons();
    return;
  }
  btnDeleteDownloaded.disabled = true;
  btnResetDownloaded.disabled = true;
  btnDeleteDownloaded.textContent = '正在删除…';
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 4000);
  try {
    const res = await fetch('/api/outbox/delete-downloaded', { method: 'POST', cache: 'no-store', signal: controller.signal });
    clearTimeout(timer);
    if (!res.ok) throw new Error('HTTP ' + res.status);
    const result = await res.json();
    markConnectionAlive();
    userToggledDoneBox = null;
    await refreshOutbox(false, true, false);
    if (result && result.failed > 0) {
      outboxSummary.innerHTML = `<span class="warn">已从手机待导出区删除 ${result.deleted || 0} 个已下载文件，另有 ${result.failed} 个删除失败。</span>`;
    }
  } catch (e) {
    clearTimeout(timer);
    showDisconnectedWarning('无法连接到手机端，删除未能完成。请确认 iPhone 保持在「文件传输助手」前台亮屏且服务已开启后，点击「重新连接」。');
    const msg = (e && e.name === 'AbortError') ? '请求超时' : (e && e.message ? e.message : '网络异常');
    outboxSummary.innerHTML = `<span class="err">删除已下载文件失败（${escapeHTML(msg)}）。</span>`;
  } finally {
    btnDeleteDownloaded.textContent = '删除已下载文件';
    syncDownloadButtons();
  }
};

btnResetDownloaded.onclick = async () => {
  if (isBatchDownloading || downloadedFilesData.length === 0 || isProbingConnection) return;
  btnResetDownloaded.disabled = true;
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 3500);
  try {
    const res = await fetch('/api/outbox/reset-downloaded', { method: 'POST', cache: 'no-store', signal: controller.signal });
    clearTimeout(timer);
    if (!res.ok) throw new Error('HTTP ' + res.status);
    markConnectionAlive();
    userToggledDoneBox = null;
    await refreshOutbox(false, true, false);
  } catch (e) {
    clearTimeout(timer);
    showDisconnectedWarning('无法连接到手机端，重置未能完成。请确认 iPhone 保持在「文件传输助手」前台亮屏且服务已开启后，点击「重新连接」。');
    const msg = (e && e.name === 'AbortError') ? '请求超时' : (e && e.message ? e.message : '网络异常');
    outboxSummary.innerHTML = `<span class="err">重置状态失败（${escapeHTML(msg)}）。</span>`;
  } finally {
    syncDownloadButtons();
  }
};

btnZipAll.onclick = async e => {
  e.preventDefault();
  if (isBatchDownloading || pendingFilesData.length === 0 || isProbingConnection) return;
  isProbingConnection = true;
  btnZipAll.classList.add('disabled');
  const connected = await ensureConnected('无法连接到手机端，未能开始打包下载。请确认 iPhone 保持在「文件传输助手」前台亮屏且服务已开启后，点击「重新连接」。');
  isProbingConnection = false;
  syncDownloadButtons();
  if (!connected) return;
  triggerBrowserDownload(btnZipAll.getAttribute('href') || '/download-all.zip?scope=pending', '');
};

async function handleSingleDownloadClick(e) {
  const link = e.target.closest('a.dl-link');
  if (!link) return;
  e.preventDefault();
  if (isProbingConnection) return;
  isProbingConnection = true;
  const connected = await ensureConnected('无法连接到手机端，未能开始下载。请确认 iPhone 保持在「文件传输助手」前台亮屏且服务已开启后，点击「重新连接」。');
  isProbingConnection = false;
  if (!connected) return;
  triggerBrowserDownload(link.getAttribute('href'), link.getAttribute('download') || '');
}

pendingList.addEventListener('click', handleSingleDownloadClick);
downloadedList.addEventListener('click', handleSingleDownloadClick);

function buildDownloadURL(item) {
  const fileName = item.name || item.path.split('/').pop() || 'file';
  return `/download/${encodeURIComponent(fileName)}?path=${encodeURIComponent(item.path)}`;
}

function syncUploadButtons() {
  btnFolder.disabled = isUploading;
  btnFiles.disabled = isUploading;
  btnPauseUpload.style.display = isUploading ? 'inline-flex' : 'none';
  btnStopUpload.style.display = isUploading ? 'inline-flex' : 'none';
  btnPauseUpload.disabled = false;
  btnStopUpload.disabled = false;
  btnClearUploadLog.disabled = isUploading;

  if (uploadPaused) {
    btnPauseUpload.textContent = '继续';
    btnPauseUpload.classList.remove('amber');
    btnPauseUpload.classList.add('emerald');
    bar.classList.add('paused');
  } else {
    btnPauseUpload.textContent = '暂停';
    btnPauseUpload.classList.remove('emerald');
    btnPauseUpload.classList.add('amber');
    bar.classList.remove('paused');
  }
}

function syncDownloadButtons() {
  const pendingCount = pendingFilesData.length;
  const doneCount = downloadedFilesData.length;
  const blocked = isBatchDownloading || pendingCount === 0;

  btnDirectBatch.disabled = blocked;
  btnDownloadDir.disabled = blocked;
  btnRefreshOutbox.disabled = isBatchDownloading;
  btnDeleteDownloaded.disabled = isBatchDownloading || doneCount === 0;
  btnResetDownloaded.disabled = isBatchDownloading || doneCount === 0;

  btnZipAll.textContent = '打包全部下载 (.zip)';
  if (doneCount > 0 && pendingCount > 0) {
    btnDirectBatch.textContent = `一键逐个下载 (${pendingCount})`;
    btnDownloadDir.textContent = `选目录下载 (${pendingCount})`;
  } else {
    btnDirectBatch.textContent = '一键逐个下载';
    btnDownloadDir.textContent = '选目录下载';
  }

  if (blocked) {
    btnZipAll.classList.add('disabled');
  } else {
    btnZipAll.classList.remove('disabled');
  }
  btnCancelDownload.style.display = isBatchDownloading ? 'inline-flex' : 'none';
  btnClearOutboxLog.disabled = isBatchDownloading;
}

const BG_REMINDER_TEXT = '温馨提示：检测到 iPhone 已切至后台或锁屏，系统可能会在短时间后暂停传输；为避免中断，请尽量保持「文件传输助手」停留在前台且屏幕常亮。';
const STOPPED_NOTICE_TEXT = '手机端已关闭 Wi-Fi 无线服务。如需继续传输，请在 iPhone 重新开启开关后点击「重新连接」。';
const DISCONNECTED_DEFAULT_TEXT = '无法连接到手机端（可能已关闭服务、锁屏或切至后台过久）。请确认 iPhone 保持在「文件传输助手」前台亮屏且服务已开启后，点击「重新连接」。';

function setNotice(mode, message) {
  noticeMode = mode;
  disconnectBanner.classList.remove('show', 'mode-bg', 'mode-stopped', 'mode-error');
  if (mode === 'none') {
    return;
  }
  if (mode === 'background') {
    disconnectMsg.textContent = message || BG_REMINDER_TEXT;
    disconnectBanner.classList.add('show', 'mode-bg');
  } else if (mode === 'stopped') {
    disconnectMsg.textContent = message || STOPPED_NOTICE_TEXT;
    disconnectBanner.classList.add('show', 'mode-stopped');
  } else if (mode === 'disconnected') {
    disconnectMsg.textContent = message || DISCONNECTED_DEFAULT_TEXT;
    disconnectBanner.classList.add('show', 'mode-error');
  }
}

function showDisconnectedWarning(message) {
  setNotice('disconnected', message || DISCONNECTED_DEFAULT_TEXT);
}

function markConnectionAlive() {
  isManualShutdown = false;
  if (noticeMode === 'disconnected' || noticeMode === 'stopped') {
    setNotice('none');
  }
  if (!sse && !pageUnloading) {
    connectSSE();
  }
}

async function ensureConnected(customErrorMsg, timeoutMs) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs || 2000);
  try {
    const res = await fetch('/api/ping?t=' + Date.now(), {
      cache: 'no-store',
      signal: controller.signal
    });
    clearTimeout(timer);
    if (!res.ok) throw new Error('HTTP ' + res.status);
    markConnectionAlive();
    return true;
  } catch (_) {
    clearTimeout(timer);
    if (!pageUnloading) {
      showDisconnectedWarning(customErrorMsg || DISCONNECTED_DEFAULT_TEXT);
    }
    return false;
  }
}

function triggerBrowserDownload(url, filename) {
  const a = document.createElement('a');
  a.href = url;
  if (filename) {
    a.download = filename;
  } else {
    a.setAttribute('download', '');
  }
  a.style.display = 'none';
  document.body.appendChild(a);
  a.click();
  document.body.removeChild(a);
}

function scheduleSSERefresh() {
  if (isBatchDownloading) {
    pendingSSERefresh = true;
    return;
  }
  if (sseRefreshTimer) clearTimeout(sseRefreshTimer);
  sseRefreshTimer = setTimeout(() => {
    sseRefreshTimer = null;
    if (!isBatchDownloading) {
      refreshOutbox(false, true, false);
    }
  }, 220);
}

function scheduleSilentSSEReconnect() {
  if (pageUnloading || isManualShutdown || document.hidden) return;
  if (sseReconnectTimer) return;
  const delay = sseBackoffMs;
  sseBackoffMs = Math.min(10000, Math.round(sseBackoffMs * 1.5));
  sseReconnectTimer = setTimeout(() => {
    sseReconnectTimer = null;
    if (!pageUnloading && !isManualShutdown && !document.hidden && !sse) {
      connectSSE();
    }
  }, delay);
}

function connectSSE() {
  if (typeof EventSource === 'undefined' || pageUnloading) return;
  if (sseReconnectTimer) {
    clearTimeout(sseReconnectTimer);
    sseReconnectTimer = null;
  }
  if (sse) {
    sse.close();
    sse = null;
  }
  const source = new EventSource('/api/events');
  sse = source;

  source.addEventListener('connected', e => {
    sseBackoffMs = 3000;
    isManualShutdown = false;
    if (e && e.data === 'bg') {
      if (noticeMode !== 'disconnected') {
        setNotice('background', BG_REMINDER_TEXT);
      }
    } else if (noticeMode !== 'none') {
      setNotice('none');
    }
  });

  source.addEventListener('app_background', () => {
    if (noticeMode !== 'disconnected' && noticeMode !== 'stopped') {
      setNotice('background', BG_REMINDER_TEXT);
    }
  });

  source.addEventListener('app_active', () => {
    isManualShutdown = false;
    if (noticeMode !== 'none') {
      setNotice('none');
    }
  });

  source.addEventListener('outbox_changed', () => {
    scheduleSSERefresh();
  });

  source.addEventListener('shutdown', () => {
    isManualShutdown = true;
    source.close();
    if (sse === source) sse = null;
    if (sseReconnectTimer) {
      clearTimeout(sseReconnectTimer);
      sseReconnectTimer = null;
    }
    setNotice('stopped', STOPPED_NOTICE_TEXT);
  });

  // SSE 通道偶发中断或切后台抖动时完全静默重连，绝不误报红框、不锁按钮
  source.onerror = () => {
    if (pageUnloading) return;
    source.close();
    if (sse === source) sse = null;
    scheduleSilentSSEReconnect();
  };
}

btnReconnect.onclick = async () => {
  btnReconnect.disabled = true;
  btnReconnect.textContent = '正在重连…';
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 3500);
  try {
    const res = await fetch('/api/outbox?t=' + Date.now(), { cache: 'no-store', signal: controller.signal });
    clearTimeout(timer);
    if (!res.ok) throw new Error('HTTP ' + res.status);
    const data = await res.json();
    isManualShutdown = false;
    setNotice('none');
    renderOutboxData(data, false);
    connectSSE();
  } catch (_) {
    clearTimeout(timer);
    showDisconnectedWarning('仍无法连接到手机端，请确认 iPhone 已打开「开启 Wi-Fi 无线服务」开关并保持 App 在前台亮屏后重试。');
  } finally {
    btnReconnect.disabled = false;
    btnReconnect.textContent = '重新连接';
  }
};

function switchTab(which, skipRefresh) {
  const isUp = which === 'upload';
  tabUpload.classList.toggle('active', isUp);
  tabDownload.classList.toggle('active', !isUp);
  panelUpload.classList.toggle('active', isUp);
  panelDownload.classList.toggle('active', !isUp);
  if (!isUp && !skipRefresh && !isBatchDownloading) {
    refreshOutbox(false, true, false);
  }
}
tabUpload.onclick = () => switchTab('upload', false);
tabDownload.onclick = () => switchTab('download', false);

// --- 上传逻辑（电脑 -> 手机，支持实时进度、速度、暂停/续传、停止并清理临时文件）---
const UPLOAD_CHUNK_SIZE = 8 * 1024 * 1024;

// 同步拉起文件选择框，避免 iOS Safari 因跨 await 网络探测拦截用户手势；连通性探测在选完文件开传前执行
btnFolder.onclick = () => {
  if (isUploading) return;
  inputFolder.value = '';
  inputFolder.click();
};
btnFiles.onclick = () => {
  if (isUploading) return;
  inputFiles.value = '';
  inputFiles.click();
};
inputFolder.onchange = () => uploadList(Array.from(inputFolder.files || []));
inputFiles.onchange = () => uploadList(Array.from(inputFiles.files || []));

btnPauseUpload.onclick = async () => {
  if (!isUploading) return;
  if (!uploadPaused) {
    uploadPaused = true;
    uploadPausedByNetwork = false;
    uploadAbortReason = 'pause';
    syncUploadButtons();
    if (activeUploadXHR) {
      try { activeUploadXHR.abort(); } catch (_) {}
    }
  } else {
    if (isProbingConnection) return;
    isProbingConnection = true;
    btnPauseUpload.disabled = true;
    const connected = await ensureConnected('仍无法连接到手机端，暂时无法继续上传。请确认 iPhone 保持在「文件传输助手」前台亮屏且服务已开启后重试。');
    isProbingConnection = false;
    if (!isUploading || uploadStopped) return;
    btnPauseUpload.disabled = false;
    if (!connected) return;
    uploadPaused = false;
    uploadPausedByNetwork = false;
    uploadAbortReason = '';
    syncUploadButtons();
    if (uploadResumeResolver) {
      const resolve = uploadResumeResolver;
      uploadResumeResolver = null;
      resolve();
    }
  }
};

btnStopUpload.onclick = () => {
  if (!isUploading) return;
  uploadStopped = true;
  uploadAbortReason = 'stop';
  isUploading = false;
  uploadPaused = false;
  uploadPausedByNetwork = false;
  // 立刻隐藏「暂停/继续」与「停止」按钮，彻底消除先闪成橙色暂停再等待的延迟
  syncUploadButtons();
  if (activeUploadXHR) {
    try { activeUploadXHR.abort(); } catch (_) {}
  }
  if (uploadResumeResolver) {
    const resolve = uploadResumeResolver;
    uploadResumeResolver = null;
    resolve();
  }
};

function makeUploadId() {
  return Date.now().toString(36) + '_' + Math.random().toString(36).slice(2, 10);
}

function getFolder(file) {
  const rel = file.webkitRelativePath || '';
  if (!rel) return '';
  const idx = rel.lastIndexOf('/');
  return idx > 0 ? rel.slice(0, idx) : '';
}

function formatDuration(sec) {
  if (!isFinite(sec) || sec < 0) return '计算中…';
  const s = Math.ceil(sec);
  if (s < 60) return s + ' 秒';
  const m = Math.floor(s / 60);
  const rs = s % 60;
  if (m < 60) return rs > 0 ? `${m} 分 ${rs} 秒` : `${m} 分钟`;
  const h = Math.floor(m / 60);
  const rm = m % 60;
  return `${h} 小时 ${rm} 分`;
}

function formatSpeed(bps) {
  if (!isFinite(bps) || bps <= 0) return '计算中…';
  if (bps < 1024 * 1024) return (bps / 1024).toFixed(0) + ' KB/s';
  return (bps / (1024 * 1024)).toFixed(1) + ' MB/s';
}

function waitWhilePaused() {
  return new Promise(resolve => {
    if (!uploadPaused || uploadStopped) {
      resolve();
      return;
    }
    uploadResumeResolver = resolve;
  });
}

function sendChunkXHR(url, blob, onProgress) {
  return new Promise((resolve, reject) => {
    const xhr = new XMLHttpRequest();
    activeUploadXHR = xhr;
    xhr.open('POST', url, true);

    xhr.upload.onprogress = e => {
      if (onProgress) onProgress(e.loaded || 0);
    };

    xhr.onload = () => {
      if (activeUploadXHR === xhr) activeUploadXHR = null;
      if (xhr.status >= 200 && xhr.status < 300) {
        resolve();
      } else {
        let msg = 'HTTP ' + xhr.status;
        try {
          const j = JSON.parse(xhr.responseText);
          if (j && j.error) msg = j.error;
        } catch (_) {}
        const err = new Error(msg);
        if (xhr.status === 409) err.code = 'CONFLICT';
        reject(err);
      }
    };

    xhr.onerror = () => {
      if (activeUploadXHR === xhr) activeUploadXHR = null;
      const err = new Error('网络连接中断');
      err.code = 'NETWORK';
      reject(err);
    };

    xhr.onabort = () => {
      if (activeUploadXHR === xhr) activeUploadXHR = null;
      const err = new Error(uploadAbortReason === 'pause' ? 'PAUSED' : 'STOPPED');
      err.code = uploadAbortReason === 'pause' ? 'PAUSED' : 'STOPPED';
      reject(err);
    };

    xhr.send(blob);
  });
}

async function cleanupServerTemp(folder, uploadId) {
  if (!uploadId) return;
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 1500);
  try {
    const url = `/upload-cancel?folder=${encodeURIComponent(folder)}&id=${encodeURIComponent(uploadId)}`;
    await fetch(url, { method: 'POST', cache: 'no-store', signal: controller.signal });
  } catch (_) {
  } finally {
    clearTimeout(timer);
  }
}

async function uploadList(allFiles) {
  const files = allFiles.filter(f => !f.name.startsWith('.'));
  const skipped = allFiles.length - files.length;

  if (!files.length) {
    statusEl.textContent = '没有选到可上传的文件。';
    return;
  }

  // 选完文件准备开传前快速探测一次（兼顾 iOS Safari 同步手势与断连拦截）
  const connected = await ensureConnected('无法连接到手机端，未能开始上传。请确认 iPhone 保持在「文件传输助手」前台亮屏且服务已开启后，点击「重新连接」。');
  if (!connected) return;

  const myToken = ++uploadRunToken;
  isUploading = true;
  uploadPaused = false;
  uploadPausedByNetwork = false;
  uploadStopped = false;
  uploadAbortReason = '';
  syncUploadButtons();

  const totalBytesAll = files.reduce((sum, f) => sum + (f.size || 0), 0);
  let completedBytesAll = 0;

  bar.style.display = 'block';
  bar.max = 1000;
  bar.value = 0;
  resetUploadLog();

  let speedSamples = [];
  let smoothedBps = 0;
  let lastUIUpdate = 0;

  function resetSpeedWindow() {
    speedSamples = [];
    smoothedBps = 0;
  }

  function updateProgressUI(fileIndex, displayName, fileSize, fileLoaded, force) {
    const now = performance.now();
    const overallLoaded = Math.min(totalBytesAll, completedBytesAll + fileLoaded);

    if (totalBytesAll > 0) {
      bar.value = Math.min(1000, Math.round((overallLoaded / totalBytesAll) * 1000));
    } else {
      bar.value = Math.round(((fileIndex + (fileLoaded >= fileSize ? 1 : 0)) / files.length) * 1000);
    }

    if (!force && now - lastUIUpdate < 120) return;
    lastUIUpdate = now;

    if (!uploadPaused) {
      speedSamples.push({ t: now, b: overallLoaded });
      while (speedSamples.length > 2 && now - speedSamples[0].t > 2200) {
        speedSamples.shift();
      }
      if (speedSamples.length >= 2) {
        const dt = (speedSamples[speedSamples.length - 1].t - speedSamples[0].t) / 1000;
        const db = speedSamples[speedSamples.length - 1].b - speedSamples[0].b;
        if (dt > 0.15 && db >= 0) {
          const instBps = db / dt;
          smoothedBps = smoothedBps > 0 ? (smoothedBps * 0.65 + instBps * 0.35) : instBps;
        }
      }
    }

    const pct = totalBytesAll > 0
      ? ((overallLoaded / totalBytesAll) * 100).toFixed(1)
      : '0.0';
    const remainingBytes = Math.max(0, totalBytesAll - overallLoaded);
    const etaText = smoothedBps > 0 ? formatDuration(remainingBytes / smoothedBps) : '计算中…';
    const scopeLabel = files.length > 1 ? '总进度' : '进度';

    if (uploadPaused) {
      const pauseTitle = uploadPausedByNetwork ? '已暂停（连接已中断）' : '已暂停';
      const pauseHint = uploadPausedByNetwork
        ? '请确认手机端回到前台亮屏后，点击「继续」从断点续传'
        : '点击「继续」将从断点续传';
      statusEl.innerHTML = `<div><span class="warn">${pauseTitle}</span> (${fileIndex + 1}/${files.length})：${escapeHTML(displayName)}</div>`
        + `<div class="status-meta paused">${scopeLabel}：${pct}%（${formatSize(overallLoaded)} / ${formatSize(totalBytesAll)}） · ${pauseHint}</div>`;
    } else {
      statusEl.innerHTML = `<div>正在上传 (${fileIndex + 1}/${files.length})：${escapeHTML(displayName)}</div>`
        + `<div class="status-meta">${scopeLabel}：${pct}%（${formatSize(overallLoaded)} / ${formatSize(totalBytesAll)}） · 速度：${formatSpeed(smoothedBps)} · 预计剩余：${etaText}</div>`;
    }
  }

  let ok = 0, fail = 0;
  for (let i = 0; i < files.length; i++) {
    if (uploadStopped) break;

    const f = files[i];
    const folder = getFolder(f);
    const displayName = folder ? `${folder}/${f.name}` : f.name;
    let uploadId = makeUploadId();
    let offset = 0;
    let fileDone = false;
    let retriedFromZero = false;

    updateProgressUI(i, displayName, f.size, 0, true);

    while (!fileDone && !uploadStopped) {
      if (uploadPaused) {
        updateProgressUI(i, displayName, f.size, offset, true);
        await waitWhilePaused();
        if (uploadStopped) break;
        resetSpeedWindow();
        updateProgressUI(i, displayName, f.size, offset, true);
      }

      const end = Math.min(f.size, offset + UPLOAD_CHUNK_SIZE);
      const chunk = f.size === 0 ? f : f.slice(offset, end);
      const isFinal = end >= f.size ? '1' : '0';
      const url = `/upload-chunk?id=${encodeURIComponent(uploadId)}&folder=${encodeURIComponent(folder)}&name=${encodeURIComponent(f.name)}&offset=${offset}&final=${isFinal}`;

      try {
        await sendChunkXHR(url, chunk, chunkLoaded => {
          const curLoaded = Math.min(f.size, offset + chunkLoaded);
          updateProgressUI(i, displayName, f.size, curLoaded, false);
        });
        markConnectionAlive();
        offset = end;
        updateProgressUI(i, displayName, f.size, offset, true);
        if (isFinal === '1') {
          fileDone = true;
        }
      } catch (e) {
        if (e && e.code === 'PAUSED') {
          updateProgressUI(i, displayName, f.size, offset, true);
          continue;
        }
        if (uploadStopped || (e && e.code === 'STOPPED')) {
          break;
        }
        if (e && e.code === 'NETWORK') {
          uploadPaused = true;
          uploadPausedByNetwork = true;
          syncUploadButtons();
          showDisconnectedWarning('与手机端的连接已中断，上传已自动暂停在当前断点。请回到 iPhone「文件传输助手」保持前台亮屏后，点击「重新连接」或「继续」断点续传。');
          updateProgressUI(i, displayName, f.size, offset, true);
          continue;
        }
        if (e && e.code === 'CONFLICT' && offset > 0 && !retriedFromZero) {
          retriedFromZero = true;
          offset = 0;
          uploadId = makeUploadId();
          resetSpeedWindow();
          updateProgressUI(i, displayName, f.size, 0, true);
          continue;
        }
        cleanupServerTemp(folder, uploadId);
        fail++;
        appendUploadLog(`✗ ${displayName}（${e && e.message ? e.message : '上传失败'}）`);
        break;
      }
    }

    if (uploadStopped) {
      if (!fileDone) {
        // 异步短超时清理手机端临时文件，不阻塞界面停止响应
        cleanupServerTemp(folder, uploadId);
        appendUploadLog(`— 已停止：${displayName}`);
      }
      break;
    }

    if (fileDone) {
      ok++;
      completedBytesAll += f.size;
      appendUploadLog(`✓ ${displayName}（${formatSize(f.size)}）`);
    }
  }

  if (uploadRunToken === myToken) {
    isUploading = false;
    uploadPaused = false;
    uploadPausedByNetwork = false;
    uploadAbortReason = '';
    syncUploadButtons();

    const extra = skipped > 0 ? `（已跳过 ${skipped} 个隐藏文件）` : '';
    if (uploadStopped) {
      statusEl.innerHTML = `<span class="warn">已停止上传：成功 ${ok} 个，失败 ${fail} 个</span>${extra}<br>未传完的临时文件将自动从 iPhone 清理。`;
    } else {
      bar.value = 1000;
      statusEl.innerHTML = `<span class="${fail ? 'err' : 'ok'}">上传结束：成功 ${ok} 个，失败 ${fail} 个</span>${extra}<br>文件已存入 iPhone 本机接收箱（可在手机端点击「查看已接收文件」跳转「文件」查看，或打开「实况照片合成模式」合成实况）。`;
    }
  }
}

// --- 导出下载逻辑（手机 -> 电脑）---
btnRefreshOutbox.onclick = () => refreshOutbox(false, false);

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

// 免解压逐个直接下载：仅下载「待下载」区的文件（开始前及逐个触发前均做连通探测，避免断连刷错）
btnDirectBatch.onclick = async () => {
  if (isBatchDownloading || pendingFilesData.length === 0 || isProbingConnection) return;

  isProbingConnection = true;
  btnDirectBatch.disabled = true;
  const connected = await ensureConnected('无法连接到手机端，未能开始下载。请确认 iPhone 保持在「文件传输助手」前台亮屏且服务已开启后，点击「重新连接」。');
  isProbingConnection = false;
  if (!connected) {
    syncDownloadButtons();
    return;
  }

  isBatchDownloading = true;
  cancelBatchFlag = false;
  pendingSSERefresh = false;
  syncDownloadButtons();

  const items = pendingFilesData.slice();
  outboxBar.style.display = 'block';
  outboxBar.max = items.length;
  outboxBar.value = 0;
  resetOutboxLog();

  let triggered = 0;
  let disconnectedMidBatch = false;
  for (let i = 0; i < items.length; i++) {
    if (cancelBatchFlag) {
      appendOutboxLog('— 已停止触发后续下载 —');
      break;
    }
    if (i > 0) {
      const stillOnline = await ensureConnected(
        '下载过程中与手机端连接中断，已停止发送后续文件。请确认 iPhone 保持在「文件传输助手」前台亮屏且服务已开启后，点击「重新连接」。',
        1500
      );
      if (!stillOnline) {
        disconnectedMidBatch = true;
        appendOutboxLog('— 连接中断，已停止触发后续下载 —');
        break;
      }
    }
    const item = items[i];
    outboxSummary.textContent = `正在触发浏览器下载 (${i + 1}/${items.length})：${item.path}`;

    triggerBrowserDownload(
      buildDownloadURL(item),
      item.name || item.path.split('/').pop()
    );

    triggered++;
    appendOutboxLog(`↓ 已开始下载：${item.path}`);
    outboxBar.value = i + 1;

    if (i < items.length - 1) {
      await new Promise(r => setTimeout(r, 450));
    }
  }

  isBatchDownloading = false;
  if (disconnectedMidBatch) {
    outboxSummary.innerHTML = `<span class="err">连接中断，已停止触发剩余下载（已发送 ${triggered}/${items.length} 个）。</span>`;
  } else {
    const cancelNote = cancelBatchFlag ? '（已中途停止）' : '';
    outboxSummary.innerHTML = `<span class="ok">已向浏览器发送 ${triggered} 个未下载文件的下载请求${cancelNote}。</span>`;
  }
  syncDownloadButtons();

  if (pendingSSERefresh) {
    pendingSSERefresh = false;
    scheduleSSERefresh();
  }
};

// 可选增强：仅下载「待下载」区的文件到指定本地目录
btnDownloadDir.onclick = async () => {
  if (isBatchDownloading || pendingFilesData.length === 0 || isProbingConnection) return;
  if (typeof window.showDirectoryPicker !== 'function') {
    advDirUnlock.open = true;
    advDirUnlock.scrollIntoView({ behavior: 'smooth', block: 'nearest' });
    return;
  }

  isProbingConnection = true;
  btnDownloadDir.disabled = true;
  const connected = await ensureConnected('无法连接到手机端，未能开始下载。请确认 iPhone 保持在「文件传输助手」前台亮屏且服务已开启后，点击「重新连接」。');
  isProbingConnection = false;
  if (!connected) {
    syncDownloadButtons();
    return;
  }

  let rootDir;
  try {
    rootDir = await window.showDirectoryPicker({ mode: 'readwrite' });
  } catch (e) {
    if (e && e.name === 'AbortError') return;
    advDirUnlock.open = true;
    return;
  }

  isBatchDownloading = true;
  cancelBatchFlag = false;
  pendingSSERefresh = false;
  syncDownloadButtons();

  const items = pendingFilesData.slice();
  outboxBar.style.display = 'block';
  outboxBar.max = items.length;
  outboxBar.value = 0;
  resetOutboxLog();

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
      appendOutboxLog('— 已手动取消剩余下载 —');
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
      const res = await fetch(buildDownloadURL(item), {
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
      appendOutboxLog(`✓ ${item.path}${renamedNote}`);
    } catch (e) {
      currentDownloadController = null;
      if (writable) {
        try { await writable.abort(); } catch (_) {}
      }
      if (cancelBatchFlag && e && e.name === 'AbortError') {
        appendOutboxLog(`— 已取消：${item.path}`);
        break;
      }
      fail++;
      if (e && e.name === 'TypeError') {
        showDisconnectedWarning('与手机端的连接已中断，下载未能继续。请确认 iPhone 保持在「文件传输助手」前台亮屏且服务已开启后，点击「重新连接」。');
      }
      appendOutboxLog(`✗ ${item.path}（${e && e.message ? e.message : '写入失败'}）`);
    }

    outboxBar.value = i + 1;
  }

  isBatchDownloading = false;
  currentDownloadController = null;
  const folderLabel = rootDir.name ? `「${escapeHTML(rootDir.name)}」` : '所选目录';
  const cancelNote = cancelBatchFlag ? '（已中途取消）' : '';
  outboxSummary.innerHTML = `<span class="${fail ? 'err' : 'ok'}">下载结束${cancelNote}：成功 ${ok} 个，失败 ${fail} 个</span>，已直接保存至 ${folderLabel}。`;
  syncDownloadButtons();
  scheduleSSERefresh();
};

function renderOutboxData(data, autoFocusIfReady) {
  const files = data.files || [];
  const livePairs = data.livePairs || 0;

  outboxFilesData = files;
  pendingFilesData = files.filter(item => !item.downloaded);
  downloadedFilesData = files.filter(item => !!item.downloaded);

  const pendingCount = pendingFilesData.length;
  const doneCount = downloadedFilesData.length;
  const pendingBytes = pendingFilesData.reduce((s, x) => s + (x.size || 0), 0);
  const doneBytes = downloadedFilesData.reduce((s, x) => s + (x.size || 0), 0);

  badgeCount.textContent = pendingCount > 0 ? ` (${pendingCount})` : '';

  if (files.length === 0) {
    outboxSummary.textContent = '当前待导出区为空。请先在 iPhone 端选择文件或照片，再点「刷新待导出列表」。';
    pendingMeta.textContent = '';
    pendingList.innerHTML = '<div class="empty">暂无待导出文件。请在 iPhone 端添加文件或照片后点击「刷新待导出列表」。</div>';
    downloadedBox.classList.remove('show', 'open');
    downloadedList.innerHTML = '';
    userToggledDoneBox = null;
    syncDownloadButtons();
    return;
  }

  const pairHint = livePairs > 0 ? `（含 <b>${livePairs} 组</b>实况原片双文件）` : '';
  if (pendingCount > 0 && doneCount === 0) {
    outboxSummary.innerHTML = `<span class="ok">待下载：共 ${pendingCount} 个文件（约 ${formatSize(pendingBytes)}）</span>${pairHint}。`;
  } else if (pendingCount > 0 && doneCount > 0) {
    outboxSummary.innerHTML = `<span class="ok">待下载：${pendingCount} 个文件（约 ${formatSize(pendingBytes)}）</span>，另有 ${doneCount} 个已下载（批量下载将自动跳过）。`;
  } else {
    outboxSummary.innerHTML = `<span class="ok">当前 ${doneCount} 个文件已全部下载完成</span>（在手机端新追加的文件会自动出现在「待下载」区）。`;
  }

  pendingMeta.textContent = pendingCount > 0
    ? `（${pendingCount} 个 · ${formatSize(pendingBytes)}）`
    : '（0 个）';

  if (pendingCount === 0) {
    pendingList.innerHTML = '<div class="empty done-empty">全部文件均已下载，手机端新添加的文件会自动出现在这里。</div>';
  } else {
    pendingList.innerHTML = pendingFilesData.map(item => {
      const dlUrl = buildDownloadURL(item);
      return `<div class="row">
        <span class="row-name" title="${escapeHTML(item.path)}">${escapeHTML(item.path)}</span>
        <span class="row-size">${formatSize(item.size)}</span>
        <a class="dl-link" href="${dlUrl}" download="${escapeHTML(item.name || item.path.split('/').pop())}">下载</a>
      </div>`;
    }).join('');
  }

  if (doneCount > 0) {
    downloadedBox.classList.add('show');
    downloadedMeta.textContent = `（${doneCount} 个 · ${formatSize(doneBytes)}）`;
    const shouldOpen = userToggledDoneBox !== null ? userToggledDoneBox : (pendingCount === 0);
    downloadedBox.classList.toggle('open', shouldOpen);
    downloadedList.innerHTML = downloadedFilesData.map(item => {
      const dlUrl = buildDownloadURL(item);
      return `<div class="row is-done">
        <span class="row-name" title="${escapeHTML(item.path)}">${escapeHTML(item.path)}</span>
        <span class="done-tag">已下载</span>
        <span class="row-size">${formatSize(item.size)}</span>
        <a class="dl-link redl" href="${dlUrl}" download="${escapeHTML(item.name || item.path.split('/').pop())}">重新下载</a>
      </div>`;
    }).join('');
  } else {
    downloadedBox.classList.remove('show', 'open');
    downloadedList.innerHTML = '';
    userToggledDoneBox = null;
  }

  syncDownloadButtons();

  if (autoFocusIfReady) {
    switchTab('download', true);
  }
}

async function fetchOutboxOnce(signal, fresh) {
  const qs = fresh ? `fresh=1&t=${Date.now()}` : `t=${Date.now()}`;
  const res = await fetch('/api/outbox?' + qs, {
    cache: 'no-store',
    signal
  });
  if (!res.ok) throw new Error('HTTP ' + res.status);
  return await res.json();
}

async function refreshOutbox(autoFocusIfReady, silent, fresh) {
  if (outboxFetchController) {
    try { outboxFetchController.abort(); } catch (_) {}
  }
  const controller = new AbortController();
  outboxFetchController = controller;

  if (!silent) {
    btnRefreshOutbox.textContent = '刷新中…';
    if (outboxFilesData.length === 0) {
      outboxSummary.textContent = '正在读取手机待导出列表…';
    }
  }

  let timeoutId = null;
  let timedOut = false;
  try {
    timeoutId = setTimeout(() => { timedOut = true; controller.abort(); }, 3000);
    let data;
    try {
      data = await fetchOutboxOnce(controller.signal, !!fresh);
    } catch (firstErr) {
      if (outboxFetchController !== controller || pageUnloading) return;
      if (timedOut) throw firstErr;
      // 首次若撞上旧连接关闭瞬间的重置，120ms 后自动快重试一次
      await new Promise(r => setTimeout(r, 120));
      if (outboxFetchController !== controller || pageUnloading) return;
      clearTimeout(timeoutId);
      const retryController = new AbortController();
      outboxFetchController = retryController;
      timeoutId = setTimeout(() => { timedOut = true; retryController.abort(); }, 3000);
      data = await fetchOutboxOnce(retryController.signal, !!fresh);
    }
    clearTimeout(timeoutId);
    if (outboxFetchController === controller) outboxFetchController = null;
    markConnectionAlive();
    renderOutboxData(data, autoFocusIfReady);
  } catch (e) {
    clearTimeout(timeoutId);
    if (pageUnloading) return;
    if (e && e.name === 'AbortError' && outboxFetchController !== controller) return;
    if (!silent) {
      const msg = (e && e.name === 'AbortError') ? '请求超时，请重试' : (e && e.message ? e.message : '网络异常');
      showDisconnectedWarning(DISCONNECTED_DEFAULT_TEXT);
      outboxSummary.innerHTML = `<span class="err">读取待导出列表失败（${escapeHTML(msg)}），请确认 iPhone 保持亮屏且处于同一 Wi-Fi。</span>`;
    }
  } finally {
    if (!silent) {
      btnRefreshOutbox.textContent = '刷新待导出列表';
    }
  }
}

// 区分「关闭网页后重新打开（清零上次已下载记录）」与「当前标签页按 F5 刷新（保留本轮进度）」
let isFreshTabSession = false;
try {
  if (!sessionStorage.getItem('ft_tab_session_id')) {
    sessionStorage.setItem('ft_tab_session_id', Date.now().toString(36) + '_' + Math.random().toString(36).slice(2, 8));
    isFreshTabSession = true;
  }
} catch (_) {
  isFreshTabSession = true;
}

refreshOutbox(true, false, isFreshTabSession).finally(() => {
  connectSSE();
});
</script>
</body>
</html>
"""#
}