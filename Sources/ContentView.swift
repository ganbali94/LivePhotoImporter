import SwiftUI
import Photos
import PhotosUI
import UniformTypeIdentifiers
import UIKit

private enum ScanMode {
    case folder(URL)
    case files([URL])
}

private enum ActiveAction {
    case none
    case scanningInbox
    case scanningFolder
    case scanningFiles
}

struct ContentView: View {
    @StateObject private var wifiServer = WiFiUploadServer()

    // MARK: - 导入状态（电脑 -> 手机）
    @State private var source: ImportSource?
    @State private var securityURLs: [URL] = []

    @State private var pairs: [LivePhotoPair] = []
    @State private var orphanPhotos: [URL] = []
    @State private var orphanVideos: [URL] = []

    @State private var showFolderPicker = false
    @State private var showFilePicker = false
    @State private var showPairedList = false
    @State private var showOrphans = false

    @State private var testFirstThreeOnly = false
    @State private var activeAction: ActiveAction = .none
    @State private var isImporting = false
    @State private var importTask: Task<Void, Never>?

    @State private var progressCurrent = 0
    @State private var progressTotal = 0
    @State private var currentItemName = ""

    @State private var successCount = 0
    @State private var failures: [ImportFailure] = []
    @State private var statusMessage: String?

    // MARK: - 导出状态（手机 -> 电脑）
    @State private var showPhotoPicker = false
    @State private var showExportFilePicker = false
    @State private var showOutboxList = false

    @State private var isPreparingExport = false
    @State private var exportProgressCurrent = 0
    @State private var exportProgressTotal = 0
    @State private var exportCurrentName = ""
    @State private var exportStatusMessage: String?
    @State private var exportFailures: [ImportFailure] = []

    @State private var outboxFiles: [OutboxFileItem] = []
    @State private var outboxTotalBytes: Int64 = 0
    @State private var outboxLivePairCount = 0

    // MARK: - 清理与通用状态
    @State private var showClearInboxConfirm = false
    @State private var showClearOutboxConfirm = false
    @State private var copiedTip = false

    private var isScanning: Bool {
        activeAction != .none
    }

    var body: some View {
        NavigationStack {
            List {
                wifiSection
                importSourceSection
                importResultSection
                if isImporting || progressTotal > 0 || successCount > 0 || !failures.isEmpty {
                    importProgressSection
                }
                exportSection
                maintenanceSection
            }
            .navigationTitle("实况导入助手")
            .fileImporter(
                isPresented: $showFolderPicker,
                allowedContentTypes: [.folder],
                allowsMultipleSelection: false
            ) { result in
                handleFolderSelection(result)
            }
            .fileImporter(
                isPresented: $showFilePicker,
                allowedContentTypes: [.image, .movie],
                allowsMultipleSelection: true
            ) { result in
                handleFilesSelection(result)
            }
            .sheet(isPresented: $showPhotoPicker) {
                PhotoLibraryPicker(isPresented: $showPhotoPicker) { localIdentifiers in
                    handlePickedPhotoIdentifiers(localIdentifiers)
                }
            }
            .confirmationDialog(
                "确认清空本机接收箱？",
                isPresented: $showClearInboxConfirm,
                titleVisibility: .visible
            ) {
                Button("删除接收箱内全部文件", role: .destructive) {
                    clearInbox()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("仅删除电脑上传到本 App 的临时文件，不影响待导出区、系统相册或电脑备份。")
            }
            .confirmationDialog(
                "确认清空待导出区？",
                isPresented: $showClearOutboxConfirm,
                titleVisibility: .visible
            ) {
                Button("删除待导出区全部副本", role: .destructive) {
                    clearOutbox()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("仅删除为 Wi-Fi 下载准备的临时副本，不会删除系统“照片”或“文件”App 中的原文件。")
            }
            .onAppear {
                refreshOutboxState()
            }
            .onChange(of: wifiServer.receivedCount) { _ in
                if !isImporting && !isScanning {
                    scanWiFiInbox(silentIfEmpty: true)
                }
            }
            .onChange(of: wifiServer.isRunning) { _ in
                updateIdleTimer()
            }
            .onChange(of: isImporting) { _ in
                updateIdleTimer()
            }
            .onChange(of: isPreparingExport) { _ in
                updateIdleTimer()
            }
            .onDisappear {
                UIApplication.shared.isIdleTimerDisabled = false
            }
        }
        // 第三个 fileImporter 挂载在独立外层容器，避免与 List 内前两个产生 SwiftUI 修饰符冲突
        .fileImporter(
            isPresented: $showExportFilePicker,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            handleExportFileSelection(result)
        }
    }

    // MARK: - 顶部：Wi-Fi 双向无线服务

    private var wifiSection: some View {
        Section {
            Toggle(isOn: Binding(
                get: { wifiServer.isRunning },
                set: { enabled in
                    if enabled {
                        wifiServer.start()
                    } else {
                        wifiServer.stop()
                    }
                }
            )) {
                Label("开启 Wi-Fi 无线服务（收发共用）", systemImage: "wifi")
            }
            .disabled(isImporting)

            if let urlText = wifiServer.serverURLString {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("在电脑浏览器打开这个地址：")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Text(urlText)
                            .font(.headline.monospaced())
                            .foregroundColor(.accentColor)
                            .textSelection(.enabled)
                    }
                    Spacer()
                    Button(copiedTip ? "已复制" : "复制") {
                        UIPasteboard.general.string = urlText
                        copiedTip = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            copiedTip = false
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if wifiServer.receivedCount > 0 {
                    Text("已接收电脑上传：\(wifiServer.receivedCount) 个文件（最新：\(wifiServer.lastUploadedName)）")
                        .font(.caption)
                        .foregroundColor(.green)
                }

                if !wifiServer.lastDownloadEvent.isEmpty {
                    Text(wifiServer.lastDownloadEvent)
                        .font(.caption)
                        .foregroundColor(.blue)
                }

                if wifiServer.receivedCount == 0 && wifiServer.lastDownloadEvent.isEmpty {
                    Text("服务运行中（传输期间请保持本页面亮屏）")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            if let err = wifiServer.errorMessage {
                Text(err)
                    .font(.caption)
                    .foregroundColor(.red)
            }
        } header: {
            Text("Wi-Fi 无线传输（电脑 ↔ 手机）")
        } footer: {
            Text("手机和 Windows 连同一个 Wi-Fi，开启开关后在电脑 Chrome/Edge 打开上方网址，即可上传文件到手机，或一键下载下方准备好的手机导出文件。")
        }
    }

    // MARK: - 电脑 -> 手机：导入合成实况

    private var importSourceSection: some View {
        Section {
            Button {
                scanWiFiInbox(silentIfEmpty: false)
            } label: {
                HStack {
                    Label("扫描本机已接收文件", systemImage: "tray.and.arrow.down")
                    Spacer()
                    if activeAction == .scanningInbox {
                        ProgressView()
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundColor(.accentColor)
            .disabled(isImporting)

            Button {
                showFolderPicker = true
            } label: {
                HStack {
                    Label("选择共享或本地文件夹（支持 SMB）", systemImage: "folder")
                    Spacer()
                    if activeAction == .scanningFolder {
                        ProgressView()
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundColor(.accentColor)
            .disabled(isImporting)

            Button {
                showFilePicker = true
            } label: {
                HStack {
                    Label("从“文件”App 多选文件", systemImage: "photo.on.rectangle.angled")
                    Spacer()
                    if activeAction == .scanningFiles {
                        ProgressView()
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundColor(.accentColor)
            .disabled(isImporting)
        } header: {
            Text("电脑 → 手机：选择或扫描配对文件")
        } footer: {
            Text("SMB 共享文件夹说明：先打开系统“文件”App → 右上角“…”→ 连接服务器 → 输入 smb://电脑IP 登录共享目录，再点上方第二个选项选中该文件夹。")
        }
    }

    private var importResultSection: some View {
        Section {
            if isScanning {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("正在扫描并配对同名文件…")
                        .foregroundColor(.secondary)
                }
            } else if let source = source {
                LabeledContent("当前来源", value: source.rawValue)
                LabeledContent("已配对实况", value: "\(pairs.count) 组")
                LabeledContent("未配对图片", value: "\(orphanPhotos.count) 张")
                LabeledContent("未配对视频", value: "\(orphanVideos.count) 个")

                if !pairs.isEmpty {
                    Toggle("仅导入前 3 组用于测试", isOn: $testFirstThreeOnly)
                        .disabled(isImporting)

                    let targetCount = testFirstThreeOnly ? min(3, pairs.count) : pairs.count
                    if isImporting {
                        Button(role: .destructive) {
                            importTask?.cancel()
                        } label: {
                            Label("停止导入", systemImage: "stop.circle")
                        }
                    } else {
                        Button {
                            startImport()
                        } label: {
                            Label("开始合成并导入相册（\(targetCount) 组）", systemImage: "square.and.arrow.down.on.square")
                                .font(.headline)
                        }
                    }

                    DisclosureGroup("查看已配对实况（\(pairs.count) 组）", isExpanded: $showPairedList) {
                        ForEach(pairs.prefix(200)) { pair in
                            Label("\(pair.folderName)/\(pair.displayName)", systemImage: "livephoto")
                                .font(.caption)
                                .foregroundColor(.primary)
                        }
                        if pairs.count > 200 {
                            Text("仅展示前 200 组，其余 \(pairs.count - 200) 组导入时会一并处理。")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                }

                if !orphanPhotos.isEmpty || !orphanVideos.isEmpty {
                    DisclosureGroup("查看未配对文件名", isExpanded: $showOrphans) {
                        ForEach(orphanPhotos, id: \.self) { url in
                            Label("缺视频：\(url.lastPathComponent)", systemImage: "photo")
                                .font(.caption)
                                .foregroundColor(.orange)
                        }
                        ForEach(orphanVideos, id: \.self) { url in
                            Label("缺图片：\(url.lastPathComponent)", systemImage: "video")
                                .font(.caption)
                                .foregroundColor(.orange)
                        }
                    }
                }
            } else {
                Text("尚未扫描文件。请先用 Wi-Fi 接收文件，或从“文件”App 选择文件夹/文件。")
                    .foregroundColor(.secondary)
            }

            if let statusMessage = statusMessage {
                Text(statusMessage)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        } header: {
            Text("核对配对并导入相册")
        } footer: {
            if source != nil && !pairs.isEmpty {
                Text("按同一文件夹内“主文件名相同”配对（忽略大小写），不会跨文件夹误配；原文件不会被删除。")
            }
        }
    }

    private var importProgressSection: some View {
        Section("导入进度与结果") {
            if isImporting {
                VStack(alignment: .leading, spacing: 8) {
                    ProgressView(value: Double(progressCurrent), total: Double(max(progressTotal, 1)))
                    Text("正在处理 (\(progressCurrent)/\(progressTotal))：\(currentItemName)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            LabeledContent("成功", value: "\(successCount) 组")
            LabeledContent("失败", value: "\(failures.count) 组")

            if !failures.isEmpty {
                ForEach(failures) { failure in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(failure.name)
                            .font(.subheadline)
                            .foregroundColor(.red)
                        Text(failure.reason)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
    }

    // MARK: - 手机 -> 电脑：无线导出到电脑

    private var exportSection: some View {
        Section {
            Button {
                requestPhotosAndOpenPicker()
            } label: {
                HStack {
                    Label("从系统“照片”选择（保留实况原片双文件）", systemImage: "livephoto")
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundColor(.accentColor)
            .disabled(isPreparingExport || isImporting)

            Button {
                showExportFilePicker = true
            } label: {
                HStack {
                    Label("从“文件”App 选择普通文件", systemImage: "doc.badge.plus")
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundColor(.accentColor)
            .disabled(isPreparingExport || isImporting)

            if isPreparingExport {
                VStack(alignment: .leading, spacing: 8) {
                    ProgressView(
                        value: Double(exportProgressCurrent),
                        total: Double(max(exportProgressTotal, 1))
                    )
                    Text("正在准备导出 (\(exportProgressCurrent)/\(exportProgressTotal))：\(exportCurrentName)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            LabeledContent(
                "待电脑下载",
                value: outboxFiles.isEmpty
                    ? "0 个文件"
                    : "\(outboxFiles.count) 个（\(LivePhotoEngine.formatByteSize(outboxTotalBytes))）"
            )

            if outboxLivePairCount > 0 {
                LabeledContent("其中实况原片配对", value: "\(outboxLivePairCount) 组")
            }

            if !outboxFiles.isEmpty {
                DisclosureGroup("查看待导出文件（\(outboxFiles.count) 个）", isExpanded: $showOutboxList) {
                    ForEach(outboxFiles.prefix(200)) { item in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.relativePath)
                                    .font(.caption)
                                    .lineLimit(1)
                                Text(LivePhotoEngine.formatByteSize(item.sizeBytes))
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Button(role: .destructive) {
                                deleteSingleOutboxFile(item)
                            } label: {
                                Image(systemName: "minus.circle")
                                    .foregroundColor(.red)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    if outboxFiles.count > 200 {
                        Text("仅展示前 200 个，网页端可完整查看并一键打包下载全部。")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
            }

            if let exportStatusMessage = exportStatusMessage {
                Text(exportStatusMessage)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            if !exportFailures.isEmpty {
                ForEach(exportFailures) { failure in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("导出准备失败：\(failure.name)")
                            .font(.caption)
                            .foregroundColor(.red)
                        Text(failure.reason)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
            }
        } header: {
            Text("手机 → 电脑：无线导出到电脑")
        } footer: {
            Text("实况照片会自动提取未修改的原图（HEIC/JPG）与同名原视频（MOV）放入待导出区；随后开启顶部 Wi-Fi 开关并在电脑浏览器打开该网址，切换到“导出到电脑”即可单文件下载或一键无压缩打包 ZIP 下载。")
        }
    }

    // MARK: - 存储空间清理

    private var maintenanceSection: some View {
        Section {
            Button(role: .destructive) {
                showClearInboxConfirm = true
            } label: {
                Label("清空本机接收箱（电脑传来的文件）", systemImage: "trash")
            }
            .disabled(isImporting || isScanning)

            Button(role: .destructive) {
                showClearOutboxConfirm = true
            } label: {
                Label("清空待导出区（准备给电脑的文件）", systemImage: "trash.slash")
            }
            .disabled(isPreparingExport || outboxFiles.isEmpty)
        } header: {
            Text("存储空间清理")
        } footer: {
            Text("清理仅删除本 App 内的临时副本，不会影响系统“照片”或电脑上的原文件。下载/导入确认无误后再清理即可释放空间。")
        }
    }

    // MARK: - 方法逻辑

    private func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = wifiServer.isRunning || isImporting || isPreparingExport
    }

    private func refreshOutboxState() {
        Task {
            let summary = await Task.detached(priority: .userInitiated) {
                LivePhotoEngine.listOutboxSummary()
            }.value
            outboxFiles = summary.files
            outboxTotalBytes = summary.totalBytes
            outboxLivePairCount = summary.livePhotoPairsCount
        }
    }

    private func scanWiFiInbox(silentIfEmpty: Bool) {
        let docsURL = LivePhotoEngine.documentsDirectory
        source = .wifiInbox
        securityURLs = []
        runScan(mode: .folder(docsURL), action: .scanningInbox, silentIfEmpty: silentIfEmpty)
    }

    private func handleFolderSelection(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let folderURL = urls.first else { return }
            source = .externalFolder
            securityURLs = [folderURL]
            runScan(mode: .folder(folderURL), action: .scanningFolder, silentIfEmpty: false)
        case .failure(let error):
            statusMessage = "选择文件夹失败：\(error.localizedDescription)"
        }
    }

    private func handleFilesSelection(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard !urls.isEmpty else { return }
            source = .selectedFiles
            securityURLs = urls
            runScan(mode: .files(urls), action: .scanningFiles, silentIfEmpty: false)
        case .failure(let error):
            statusMessage = "选择文件失败：\(error.localizedDescription)"
        }
    }

    private func runScan(mode: ScanMode, action: ActiveAction, silentIfEmpty: Bool) {
        guard !isScanning && !isImporting else { return }
        activeAction = action
        statusMessage = nil
        successCount = 0
        failures = []
        progressCurrent = 0
        progressTotal = 0

        let urlsForAccess: [URL]
        switch mode {
        case .folder(let url):
            urlsForAccess = [url]
        case .files(let urls):
            urlsForAccess = urls
        }

        let excludeOutbox: Set<String> = (source == .wifiInbox) ? [LivePhotoEngine.outboxFolderName] : []

        Task {
            let scanResult = await Task.detached(priority: .userInitiated) {
                let accessed = LivePhotoEngine.beginSecurityAccess(for: urlsForAccess)
                defer { LivePhotoEngine.endSecurityAccess(for: accessed) }

                switch mode {
                case .folder(let root):
                    let files = LivePhotoEngine.collectFiles(in: root, excludingFolderNames: excludeOutbox)
                    return LivePhotoEngine.scan(files: files, baseDirectory: root)
                case .files(let list):
                    return LivePhotoEngine.scan(files: list, baseDirectory: nil)
                }
            }.value

            pairs = scanResult.pairs
            orphanPhotos = scanResult.orphanPhotos
            orphanVideos = scanResult.orphanVideos
            activeAction = .none

            if pairs.isEmpty {
                if !silentIfEmpty {
                    statusMessage = "未找到同名配对的图片 + MOV 视频（接收箱可能为空，或文件名未配对）。"
                }
            } else {
                statusMessage = "扫描完成，共找到 \(pairs.count) 组可合成实况的照片。"
            }
        }
    }

    private func startImport() {
        let targets = testFirstThreeOnly ? Array(pairs.prefix(3)) : pairs
        guard !targets.isEmpty else { return }

        isImporting = true
        successCount = 0
        failures = []
        progressCurrent = 0
        progressTotal = targets.count
        currentItemName = ""
        statusMessage = nil

        let urlsToAccess = securityURLs

        importTask = Task {
            let allowed = await LivePhotoEngine.requestAddOnlyPermission()
            guard allowed else {
                isImporting = false
                statusMessage = "未获得“添加照片”权限。请到系统设置 → 实况导入助手 → 照片 中允许“仅添加照片”或“完全访问”。"
                return
            }

            let accessed = LivePhotoEngine.beginSecurityAccess(for: urlsToAccess)
            defer { LivePhotoEngine.endSecurityAccess(for: accessed) }

            for (index, pair) in targets.enumerated() {
                if Task.isCancelled {
                    statusMessage = "已手动停止。成功 \(successCount) 组，失败 \(failures.count) 组。"
                    break
                }

                progressCurrent = index + 1
                currentItemName = "\(pair.folderName)/\(pair.displayName)"

                do {
                    try await Task.detached(priority: .userInitiated) {
                        try await LivePhotoEngine.saveLivePhoto(pair: pair)
                    }.value
                    successCount += 1
                } catch {
                    failures.append(
                        ImportFailure(
                            name: "\(pair.folderName)/\(pair.displayName)",
                            reason: error.localizedDescription
                        )
                    )
                }
            }

            isImporting = false
            currentItemName = ""
            if statusMessage == nil {
                statusMessage = "导入完成：成功 \(successCount) 组，失败 \(failures.count) 组。"
            }
        }
    }

    // MARK: - 导出动作处理

    private func requestPhotosAndOpenPicker() {
        exportStatusMessage = nil
        exportFailures = []
        Task {
            let status = await LivePhotoEngine.requestReadWritePermission()
            switch status {
            case .authorized, .limited:
                showPhotoPicker = true
            default:
                exportStatusMessage = "未获得读取相册权限。请到系统设置 → 实况导入助手 → 照片 中开启“完全访问”（仅读取，不会删除原片）。"
            }
        }
    }

    private func handlePickedPhotoIdentifiers(_ localIdentifiers: [String]) {
        guard !localIdentifiers.isEmpty else { return }
        isPreparingExport = true
        exportProgressCurrent = 0
        exportProgressTotal = localIdentifiers.count
        exportCurrentName = ""
        exportStatusMessage = nil
        exportFailures = []

        Task {
            let result = await Task.detached(priority: .userInitiated) {
                await LivePhotoEngine.exportPhotoAssetsToOutbox(localIdentifiers: localIdentifiers) { cur, tot, name in
                    Task { @MainActor in
                        self.exportProgressCurrent = cur
                        self.exportProgressTotal = tot
                        self.exportCurrentName = name
                    }
                }
            }.value

            isPreparingExport = false
            exportCurrentName = ""
            exportFailures = result.failures

            var msg = "已准备好 \(result.exportedFileCount) 个文件"
            if result.livePhotoPairCount > 0 {
                msg += "（含 \(result.livePhotoPairCount) 组实况原片双文件）"
            }
            msg += "。请开启顶部 Wi-Fi 开关并在电脑浏览器下载。"
            if result.skippedByLimitedPermission > 0 {
                msg += " 另有 \(result.skippedByLimitedPermission) 项因“照片”为受限访问未能读取，请到系统设置改为“完全访问”。"
            }
            exportStatusMessage = msg
            refreshOutboxState()
        }
    }

    private func handleExportFileSelection(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard !urls.isEmpty else { return }
            isPreparingExport = true
            exportProgressCurrent = 0
            exportProgressTotal = urls.count
            exportCurrentName = ""
            exportStatusMessage = nil
            exportFailures = []

            Task {
                let batch = await Task.detached(priority: .userInitiated) {
                    LivePhotoEngine.copyFilesToOutbox(urls: urls) { cur, tot, name in
                        Task { @MainActor in
                            self.exportProgressCurrent = cur
                            self.exportProgressTotal = tot
                            self.exportCurrentName = name
                        }
                    }
                }.value

                isPreparingExport = false
                exportCurrentName = ""
                exportFailures = batch.failures
                exportStatusMessage = "已添加 \(batch.exportedFileCount) 个普通文件到待导出区，请在电脑浏览器下载。"
                refreshOutboxState()
            }
        case .failure(let error):
            exportStatusMessage = "选择普通文件失败：\(error.localizedDescription)"
        }
    }

    private func deleteSingleOutboxFile(_ item: OutboxFileItem) {
        do {
            try LivePhotoEngine.removeOutboxFile(item)
            refreshOutboxState()
        } catch {
            exportStatusMessage = "删除失败：\(error.localizedDescription)"
        }
    }

    private func clearInbox() {
        do {
            let removed = try LivePhotoEngine.clearInboxDirectory()
            if source == .wifiInbox {
                pairs = []
                orphanPhotos = []
                orphanVideos = []
            }
            wifiServer.receivedCount = 0
            wifiServer.lastUploadedName = ""
            statusMessage = "已清空本机接收箱，共删除 \(removed) 个项目。"
        } catch {
            statusMessage = "清理接收箱失败：\(error.localizedDescription)"
        }
    }

    private func clearOutbox() {
        do {
            let removed = try LivePhotoEngine.clearOutboxDirectory()
            exportStatusMessage = "已清空待导出区，共删除 \(removed) 个临时文件。"
            exportFailures = []
            refreshOutboxState()
        } catch {
            exportStatusMessage = "清理待导出区失败：\(error.localizedDescription)"
        }
    }
}

private struct PhotoLibraryPicker: UIViewControllerRepresentable {
    @Binding var isPresented: Bool
    let onSelectIdentifiers: ([String]) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.selectionLimit = 0
        config.filter = .any(of: [.images, .livePhotos, .videos])
        config.preferredAssetRepresentationMode = .current

        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let parent: PhotoLibraryPicker

        init(parent: PhotoLibraryPicker) {
            self.parent = parent
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            parent.isPresented = false
            let ids = results.compactMap(\.assetIdentifier)
            if !ids.isEmpty {
                parent.onSelectIdentifiers(ids)
            }
        }
    }
}
