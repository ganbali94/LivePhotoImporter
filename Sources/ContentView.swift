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
    case scanningFiles
}

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var wifiServer = WiFiUploadServer()

    // MARK: - 接收箱与实况合成状态（电脑 -> 手机）
    @State private var livePhotoModeEnabled = false
    @State private var inboxFiles: [StoredFileItem] = []
    @State private var inboxTotalBytes: Int64 = 0
    @State private var inboxJumpHint: String?

    @State private var source: ImportSource?
    @State private var securityURLs: [URL] = []

    @State private var pairs: [LivePhotoPair] = []
    @State private var orphanPhotos: [URL] = []
    @State private var orphanVideos: [URL] = []

    @State private var showFilePicker = false
    @State private var showPairedList = false
    @State private var showOrphans = false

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

    @State private var outboxFiles: [StoredFileItem] = []
    @State private var outboxTotalBytes: Int64 = 0
    @State private var outboxLivePairCount = 0

    // MARK: - 清理与通用状态
    @State private var showClearInboxConfirm = false
    @State private var showClearOutboxConfirm = false
    @State private var cleanupMessage: String?
    @State private var copiedTip = false

    private var isScanning: Bool {
        activeAction != .none
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                appHeaderBar
                List {
                    wifiSection
                    receiveAndLiveModeSection
                    if livePhotoModeEnabled {
                        importResultSection
                        if isImporting || progressTotal > 0 || successCount > 0 || !failures.isEmpty {
                            importProgressSection
                        }
                    }
                    exportSection
                    maintenanceSection
                }
                .listStyle(.insetGrouped)
                .compactTopListMargin()
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .sheet(isPresented: $showPhotoPicker) {
                PhotoLibraryPicker(isPresented: $showPhotoPicker) { localIdentifiers in
                    handlePickedPhotoIdentifiers(localIdentifiers)
                }
            }
            .background {
                // 使用原生 UIDocumentPickerViewController（不指定 App 沙盒目录，并默认显示文件扩展名）
                DocumentPickerPresenter(
                    isPresented: $showFilePicker,
                    contentTypes: [.image, .movie],
                    allowsMultipleSelection: true
                ) { urls in
                    handleFilesSelection(.success(urls))
                }
                .frame(width: 0, height: 0)

                DocumentPickerPresenter(
                    isPresented: $showExportFilePicker,
                    contentTypes: [.item],
                    allowsMultipleSelection: true
                ) { urls in
                    handleExportFileSelection(.success(urls))
                }
                .frame(width: 0, height: 0)
            }
            .onAppear {
                refreshInboxState()
                refreshOutboxState()
            }
            .onChange(of: scenePhase) { phase in
                if phase == .active {
                    refreshInboxState()
                    refreshOutboxState()
                    if livePhotoModeEnabled && source == .wifiInbox && !isImporting && !isScanning {
                        scanWiFiInbox(silentIfEmpty: true)
                    }
                }
            }
            .onChange(of: livePhotoModeEnabled) { enabled in
                if enabled && !isImporting && !isScanning {
                    scanWiFiInbox(silentIfEmpty: true)
                }
            }
            .onChange(of: wifiServer.receivedCount) { _ in
                refreshInboxState()
                if livePhotoModeEnabled && !isImporting && !isScanning {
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
    }

    // MARK: - 顶部：App 标题栏（独立于 List 之外，避免被分组列表圆角遮罩裁切，且与下方卡片外边框严格左对齐）

    private var appHeaderBar: some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.08, green: 0.56, blue: 1.0),
                                Color(red: 0.02, green: 0.40, blue: 0.90)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                ZStack {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 22, weight: .regular))
                        .foregroundColor(.white)
                    Image(systemName: "arrow.right")
                        .font(.system(size: 10.5, weight: .heavy))
                        .foregroundColor(Color(red: 0.04, green: 0.46, blue: 0.94))
                        .offset(y: 1.5)
                }
            }
            .frame(width: 40, height: 40)
            .shadow(color: Color.blue.opacity(0.22), radius: 4, x: 0, y: 2)

            VStack(alignment: .leading, spacing: 2) {
                Text("文件传输助手")
                    .font(.system(size: 22, weight: .bold))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Text("局域网直传 · 支持实况原片")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 6)
        .background(Color(.systemGroupedBackground))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    // MARK: - Wi-Fi 双向无线服务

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
                Label("开启 Wi-Fi 无线服务", systemImage: "wifi")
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
            Text("Wi-Fi 无线传输（双向）")
                .textCase(nil)
        } footer: {
            Text("手机和 Windows 连同一个 Wi-Fi，开启开关后在电脑 Chrome/Edge 打开上方网址，即可双向互传任意文件，或下载手机导出的文件与照片。")
        }
    }

    // MARK: - 电脑 -> 手机：通用接收 + 可选实况合成模式

    private var receiveAndLiveModeSection: some View {
        Section {
            LabeledContent(
                "本机接收箱",
                value: inboxFiles.isEmpty
                    ? "0 个文件"
                    : "\(inboxFiles.count) 个（\(LivePhotoEngine.formatByteSize(inboxTotalBytes))）"
            )

            if !inboxFiles.isEmpty {
                Button {
                    openWiFiInboxInFilesApp()
                } label: {
                    HStack {
                        Label("查看已接收文件（\(inboxFiles.count) 个）", systemImage: "folder")
                        Spacer()
                        Image(systemName: "arrow.up.forward.square")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundColor(.accentColor)
            }

            if let inboxJumpHint = inboxJumpHint {
                Text(inboxJumpHint)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Toggle(isOn: $livePhotoModeEnabled) {
                Label("实况照片合成模式", systemImage: "livephoto")
            }
            .disabled(isImporting)

            if livePhotoModeEnabled {
                Button {
                    scanWiFiInbox(silentIfEmpty: false)
                } label: {
                    HStack {
                        Label("扫描本机接收箱配对实况", systemImage: "tray.and.arrow.down")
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
                    showFilePicker = true
                } label: {
                    HStack {
                        Label("从「文件」中选择文件", systemImage: "photo.on.rectangle.angled")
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
            }
        } header: {
            Text("电脑 → 手机：接收文件与实况合成")
        } footer: {
            if livePhotoModeEnabled {
                Text("扫描时会自动筛选同名图片与 MOV 进行配对，接收箱内的其他格式文件会被忽略；点「从「文件」中选择文件」也可直接多选本机或共享目录中的图片与 MOV。")
            } else {
                Text("当前允许接收任意格式文件，点击「查看已接收文件」可直接跳转到系统「文件」打开 WiFiInbox；需要把原图与 MOV 合成实况照片时，打开上方开关即可。")
            }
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
                            Label("开始合成并导入相册（\(pairs.count) 组）", systemImage: "square.and.arrow.down.on.square")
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
                Text("尚未扫描实况配对。请先通过 Wi-Fi 上传图片和 MOV，或点上方按钮扫描/选择文件。")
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
                showExportFilePicker = true
            } label: {
                HStack {
                    Label("从「文件」中选择文件", systemImage: "doc.badge.plus")
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundColor(.accentColor)
            .disabled(isPreparingExport || isImporting)

            Button {
                requestPhotosAndOpenPicker()
            } label: {
                HStack {
                    Label("从「照片」中导出照片", systemImage: "livephoto")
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
            Text("支持从「文件」选择任意文件，或从「照片」导出原图、视频及实况双文件（HEIC/JPG + 同名 MOV）放入待导出区；开启顶部 Wi-Fi 开关后在电脑浏览器切换到「导出到电脑」即可单文件下载或一键无压缩打包 ZIP 下载。")
        }
    }

    // MARK: - 存储空间清理（确认框分别直接锚定在各自按钮上方）

    private var maintenanceSection: some View {
        Section {
            Button(role: .destructive) {
                showClearInboxConfirm = true
            } label: {
                Label("清空本机接收箱（电脑传来的文件）", systemImage: "trash")
            }
            .disabled(isImporting || isScanning || inboxFiles.isEmpty)
            .confirmationDialog(
                "确认清空本机接收箱？",
                isPresented: $showClearInboxConfirm,
                titleVisibility: .visible
            ) {
                Button("删除接收箱内全部文件（\(inboxFiles.count) 个）", role: .destructive) {
                    clearInbox()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("仅删除电脑上传到本 App 的临时文件，不影响待导出区、系统相册或电脑备份。")
            }

            Button(role: .destructive) {
                showClearOutboxConfirm = true
            } label: {
                Label("清空待导出区（准备给电脑的文件）", systemImage: "trash.slash")
            }
            .disabled(isPreparingExport || outboxFiles.isEmpty)
            .confirmationDialog(
                "确认清空待导出区？",
                isPresented: $showClearOutboxConfirm,
                titleVisibility: .visible
            ) {
                Button("删除待导出区全部副本（\(outboxFiles.count) 个）", role: .destructive) {
                    clearOutbox()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("仅删除为 Wi-Fi 下载准备的临时副本，不会删除系统「照片」或「文件」中的原文件。")
            }

            if let cleanupMessage = cleanupMessage {
                Text(cleanupMessage)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        } header: {
            Text("存储空间清理")
        } footer: {
            Text("红色表示有可清理文件，变暗/黑色表示已清空无文件；清理仅删除本 App 内的临时副本，不会影响系统「照片」或电脑原文件。")
        }
    }

    // MARK: - 跳转「文件」打开 WiFiInbox

    private func openWiFiInboxInFilesApp() {
        inboxJumpHint = nil
        let inboxURL = LivePhotoEngine.wifiInboxDirectory
        guard let targetURL = filesAppURL(for: inboxURL) else {
            inboxJumpHint = "请手动打开系统「文件」→ 我的 iPhone → 文件传输助手 → WiFiInbox 查看。"
            return
        }

        UIApplication.shared.open(targetURL, options: [:]) { success in
            if success { return }
            let docsURL = LivePhotoEngine.documentsDirectory
            if let fallbackURL = filesAppURL(for: docsURL) {
                UIApplication.shared.open(fallbackURL, options: [:]) { fallbackSuccess in
                    if !fallbackSuccess {
                        Task { @MainActor in
                            self.inboxJumpHint = "当前系统未能自动跳转，请手动打开系统「文件」→ 我的 iPhone → 文件传输助手 → WiFiInbox 查看。"
                        }
                    }
                }
            } else {
                Task { @MainActor in
                    self.inboxJumpHint = "当前系统未能自动跳转，请手动打开系统「文件」→ 我的 iPhone → 文件传输助手 → WiFiInbox 查看。"
                }
            }
        }
    }

    private func filesAppURL(for directoryURL: URL) -> URL? {
        var components = URLComponents(url: directoryURL, resolvingAgainstBaseURL: false)
        components?.scheme = "shareddocuments"
        return components?.url
    }

    // MARK: - 方法逻辑

    private func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = wifiServer.isRunning || isImporting || isPreparingExport
    }

    private func refreshInboxState() {
        Task {
            let summary = await Task.detached(priority: .userInitiated) {
                LivePhotoEngine.listInboxSummary()
            }.value
            inboxFiles = summary.files
            inboxTotalBytes = summary.totalBytes
        }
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
        let targets = pairs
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
                statusMessage = "未获得“添加照片”权限。请到系统设置 → 文件传输助手 → 照片 中允许“仅添加照片”或“完全访问”。"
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
                exportStatusMessage = "未获得读取相册权限。请到系统设置 → 文件传输助手 → 照片 中开启“完全访问”（仅读取，不会删除原片）。"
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
                msg += " 另有 \(result.skippedByLimitedPermission) 项因「照片」为受限访问未能读取，请到系统设置改为“完全访问”。"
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
                exportStatusMessage = "已添加 \(batch.exportedFileCount) 个文件到待导出区，请在电脑浏览器下载。"
                refreshOutboxState()
            }
        case .failure(let error):
            exportStatusMessage = "选择文件失败：\(error.localizedDescription)"
        }
    }

    private func deleteSingleOutboxFile(_ item: StoredFileItem) {
        do {
            try LivePhotoEngine.removeStoredFile(item)
            refreshOutboxState()
        } catch {
            exportStatusMessage = "删除待导出文件失败：\(error.localizedDescription)"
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
            inboxJumpHint = nil
            cleanupMessage = "已清空本机接收箱，共删除 \(removed) 个文件。"
            refreshInboxState()
        } catch {
            cleanupMessage = "清理接收箱失败：\(error.localizedDescription)"
        }
    }

    private func clearOutbox() {
        do {
            let removed = try LivePhotoEngine.clearOutboxDirectory()
            cleanupMessage = "已清空待导出区，共删除 \(removed) 个文件。"
            exportStatusMessage = nil
            exportFailures = []
            refreshOutboxState()
        } catch {
            cleanupMessage = "清理待导出区失败：\(error.localizedDescription)"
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
private struct DocumentPickerPresenter: UIViewControllerRepresentable {
    @Binding var isPresented: Bool
    let contentTypes: [UTType]
    let allowsMultipleSelection: Bool
    let onPick: ([URL]) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIViewController(context: Context) -> UIViewController {
        let controller = UIViewController()
        controller.view.backgroundColor = .clear
        controller.view.isUserInteractionEnabled = false
        return controller
    }

    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {
        context.coordinator.parent = self
        guard isPresented else {
            context.coordinator.hasPresented = false
            return
        }
        guard !context.coordinator.hasPresented else { return }

        DispatchQueue.main.async {
            let coord = context.coordinator
            guard coord.parent.isPresented, !coord.hasPresented else { return }
            guard let topVC = Self.topViewController(from: uiViewController),
                  !(topVC is UIDocumentPickerViewController) else {
                coord.parent.isPresented = false
                return
            }

            let picker = UIDocumentPickerViewController(
                forOpeningContentTypes: coord.parent.contentTypes,
                asCopy: false
            )
            picker.allowsMultipleSelection = coord.parent.allowsMultipleSelection
            picker.shouldShowFileExtensions = true
            picker.directoryURL = nil
            picker.delegate = coord
            picker.presentationController?.delegate = coord
            coord.hasPresented = true
            topVC.present(picker, animated: true)
        }
    }

    private static func topViewController(from base: UIViewController) -> UIViewController? {
        let keyRoot = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first(where: { $0.isKeyWindow })?
            .rootViewController
        var current: UIViewController? = base.view.window?.rootViewController ?? keyRoot ?? base
        while let presented = current?.presentedViewController {
            current = presented
        }
        return current
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
        var parent: DocumentPickerPresenter
        var hasPresented = false

        init(parent: DocumentPickerPresenter) {
            self.parent = parent
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            hasPresented = false
            parent.isPresented = false
            if !urls.isEmpty {
                parent.onPick(urls)
            }
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            hasPresented = false
            parent.isPresented = false
        }

        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            hasPresented = false
            parent.isPresented = false
        }
    }
}
private extension View {
    @ViewBuilder
    func compactTopListMargin() -> some View {
        if #available(iOS 17.0, *) {
            self.contentMargins(.top, 6, for: .scrollContent)
        } else {
            self
        }
    }
}
