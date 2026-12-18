import SwiftUI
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

    @State private var source: ImportSource?
    @State private var securityURLs: [URL] = []

    @State private var pairs: [LivePhotoPair] = []
    @State private var orphanPhotos: [URL] = []
    @State private var orphanVideos: [URL] = []

    @State private var showFolderPicker = false
    @State private var showFilePicker = false
    @State private var showClearConfirm = false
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
    @State private var copiedTip = false

    private var isScanning: Bool {
        activeAction != .none
    }

    var body: some View {
        NavigationStack {
            List {
                wifiSection
                sourceSection
                scanResultSection
                if isImporting || progressTotal > 0 || successCount > 0 || !failures.isEmpty {
                    resultSection
                }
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
            .confirmationDialog(
                "确认清空本机接收箱？",
                isPresented: $showClearConfirm,
                titleVisibility: .visible
            ) {
                Button("删除接收箱内全部文件", role: .destructive) {
                    clearDocuments()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("仅删除本 App 内的临时副本，不会影响电脑上的原备份，也不会删除系统相册里的照片。")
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
            .onDisappear {
                UIApplication.shared.isIdleTimerDisabled = false
            }
        }
    }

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
                Label("开启 Wi-Fi 无线接收（推荐）", systemImage: "wifi")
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
                    Text("本次已接收 \(wifiServer.receivedCount) 个文件，最新：\(wifiServer.lastUploadedName)")
                        .font(.caption)
                        .foregroundColor(.green)
                } else {
                    Text("等待电脑上传…（传输期间请保持本页面亮屏）")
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
            Text("方式 A：同一 Wi-Fi 浏览器直传")
        } footer: {
            Text("手机和 Windows 连同一个 Wi-Fi，开启开关后在电脑 Chrome/Edge 打开上面的网址，直接选整个文件夹上传（不用插线，也不用配 Windows 共享密码）。")
        }
    }

    private var sourceSection: some View {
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
            Text("第一步：选择或扫描配对文件")
        } footer: {
            Text("方式 B（SMB 共享文件夹）：先打开系统“文件”App → 右上角“…”→ 连接服务器 → 输入 smb://电脑IP 登录共享目录，再点上方第二个选项选中该文件夹。")
        }
    }

    private var scanResultSection: some View {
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
            Text("第二步：核对配对并导入")
        } footer: {
            if source != nil && !pairs.isEmpty {
                Text("按同一文件夹内“主文件名相同”配对（忽略大小写），不会跨文件夹误配；原文件不会被删除。")
            }
        }
    }

    private var resultSection: some View {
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

    private var maintenanceSection: some View {
        Section {
            Button(role: .destructive) {
                showClearConfirm = true
            } label: {
                Label("清空本机接收箱", systemImage: "trash")
            }
            .disabled(isImporting || isScanning)
        } header: {
            Text("存储空间清理")
        } footer: {
            Text("导入完成后，请先到系统“照片 → 实况照片”长按确认动态画面和声音正常，再点清空释放临时空间。")
        }
    }

    private func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = wifiServer.isRunning || isImporting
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

        Task {
            let scanResult = await Task.detached(priority: .userInitiated) {
                let accessed = LivePhotoEngine.beginSecurityAccess(for: urlsForAccess)
                defer { LivePhotoEngine.endSecurityAccess(for: accessed) }

                switch mode {
                case .folder(let root):
                    let files = LivePhotoEngine.collectFiles(in: root)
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
                statusMessage = "未获得“添加照片”权限。请到系统设置 → 实况导入助手 → 照片 中允许“仅添加照片”。"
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

    private func clearDocuments() {
        do {
            let removed = try LivePhotoEngine.clearDocumentsDirectory()
            if source == .wifiInbox {
                pairs = []
                orphanPhotos = []
                orphanVideos = []
            }
            wifiServer.receivedCount = 0
            wifiServer.lastUploadedName = ""
            statusMessage = "已清空接收箱，共删除 \(removed) 个项目。"
        } catch {
            statusMessage = "清理失败：\(error.localizedDescription)"
        }
    }
}
