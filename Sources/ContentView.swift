import SwiftUI
import Photos
import PhotosUI
import UniformTypeIdentifiers
import UIKit
import CryptoKit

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
    @State private var outboxJumpHint: String?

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
                pendingExportSection
                maintenanceSection
            }
            .listStyle(.insetGrouped)
            .compactTopListMargin()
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
                ensureStandardDirectories()
                refreshInboxState()
                refreshOutboxState()
            }
            .onChange(of: scenePhase) { phase in
                switch phase {
                case .active:
                    wifiServer.notifyAppDidBecomeActive()
                    refreshInboxState()
                    refreshOutboxState()
                    if livePhotoModeEnabled && source == .wifiInbox && !isImporting && !isScanning {
                        scanWiFiInbox(silentIfEmpty: true)
                    }
                case .background:
                    wifiServer.notifyAppDidEnterBackground()
                default:
                    break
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
            .onChange(of: wifiServer.outboxRevision) { _ in
                refreshOutboxState()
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

    // MARK: - 顶部：App 标题区（置于首个分组页眉内，随列表自然滚动且不受卡片圆角裁切）

    private var appHeaderContent: some View {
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
        // 分组页眉默认左缩进约 36pt，左移 8pt 后 40pt 图标中心落在 48pt，与下方 Wi-Fi 图标中线（约 47.7pt）对齐
        .padding(.leading, -8)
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
            VStack(alignment: .leading, spacing: 16) {
                appHeaderContent
                Text("Wi-Fi 无线传输（双向）")
            }
            .padding(.top, 3)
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

    // MARK: - 手机 -> 电脑：选取导出文件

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
            Text("支持从「文件」选择任意文件，或从「照片」导出原图、视频及实况双文件（HEIC/JPG + 同名 MOV）放入待导出区。")
        }
    }

    // MARK: - 待电脑下载（独立分组查看目录与清单）

    private var outboxHeaderSummaryText: String {
        if outboxFiles.isEmpty {
            return "0 个文件"
        }
        let sizeText = LivePhotoEngine.formatByteSize(outboxTotalBytes)
        if outboxLivePairCount > 0 {
            return "\(outboxFiles.count) 个（\(sizeText) · \(outboxLivePairCount) 组实况）"
        }
        return "\(outboxFiles.count) 个（\(sizeText)）"
    }

    private var pendingExportSection: some View {
        Section {
            if outboxFiles.isEmpty {
                Text("暂无待导出文件")
                    .foregroundColor(.secondary)
            } else {
                Button {
                    openWiFiOutboxInFilesApp()
                } label: {
                    HStack {
                        Label("查看待导出文件夹", systemImage: "folder")
                        Spacer()
                        Image(systemName: "arrow.up.forward.square")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundColor(.accentColor)

                if let outboxJumpHint = outboxJumpHint {
                    Text(outboxJumpHint)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                DisclosureGroup(isExpanded: $showOutboxList) {
                    let visibleRows = min(outboxFiles.count, 5)
                    let listHeight = CGFloat(visibleRows) * 46
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(outboxFiles.enumerated()), id: \.element.id) { index, item in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.relativePath)
                                            .font(.caption)
                                            .foregroundColor(.primary)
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
                                            .padding(.leading, 8)
                                            .padding(.vertical, 6)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                                .frame(minHeight: 44)
                                if index < outboxFiles.count - 1 {
                                    Divider()
                                }
                            }
                        }
                    }
                    .scrollIndicators(outboxFiles.count > 5 ? .visible : .hidden)
                    .frame(height: listHeight)
                } label: {
                    Label("待导出文件列表", systemImage: "list.bullet")
                        .foregroundColor(.accentColor)
                }
            }
        } header: {
            HStack {
                Text("待电脑下载")
                Spacer()
                Text(outboxHeaderSummaryText)
            }
            .textCase(nil)
        } footer: {
            Text("开启顶部 Wi-Fi 开关后，在电脑浏览器切换到「导出到电脑」即可单文件下载、一键逐个下载或无压缩打包 ZIP 下载。")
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

    // MARK: - 跳转「文件」打开 WiFiInbox / WiFiOutbox

    private func openWiFiInboxInFilesApp() {
        inboxJumpHint = nil
        openDirectoryInFilesApp(
            directoryURL: LivePhotoEngine.wifiInboxDirectory,
            folderDisplayName: "WiFiInbox"
        ) { hint in
            self.inboxJumpHint = hint
        }
    }

    private func openWiFiOutboxInFilesApp() {
        outboxJumpHint = nil
        openDirectoryInFilesApp(
            directoryURL: LivePhotoEngine.wifiOutboxDirectory,
            folderDisplayName: "WiFiOutbox"
        ) { hint in
            self.outboxJumpHint = hint
        }
    }

    private func openDirectoryInFilesApp(
        directoryURL: URL,
        folderDisplayName: String,
        onHint: @escaping (String) -> Void
    ) {
        ensureStandardDirectories()
        guard let targetURL = filesAppURL(for: directoryURL) else {
            onHint("请手动打开系统「文件」→ 我的 iPhone → 文件传输助手 → \(folderDisplayName) 查看。")
            return
        }

        UIApplication.shared.open(targetURL, options: [:]) { success in
            if success { return }
            let docsURL = LivePhotoEngine.documentsDirectory
            if let fallbackURL = filesAppURL(for: docsURL) {
                UIApplication.shared.open(fallbackURL, options: [:]) { fallbackSuccess in
                    if !fallbackSuccess {
                        Task { @MainActor in
                            onHint("当前系统未能自动跳转，请手动打开系统「文件」→ 我的 iPhone → 文件传输助手 → \(folderDisplayName) 查看。")
                        }
                    }
                }
            } else {
                Task { @MainActor in
                    onHint("当前系统未能自动跳转，请手动打开系统「文件」→ 我的 iPhone → 文件传输助手 → \(folderDisplayName) 查看。")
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
            if summary.files.isEmpty {
                showOutboxList = false
            }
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
        // 先去除同一次选择中的重复标识符
        var seenIDs = Set<String>()
        let uniqueIdentifiers = localIdentifiers.filter { seenIDs.insert($0).inserted }

        isPreparingExport = true
        exportProgressCurrent = 0
        exportProgressTotal = uniqueIdentifiers.count
        exportCurrentName = "正在检查重复项…"
        exportStatusMessage = nil
        exportFailures = []

        Task {
            let outcome = await Task.detached(priority: .userInitiated) { () -> (addedFiles: Int, addedLivePairs: Int, skippedDuplicates: Int, skippedByLimited: Int, failures: [ImportFailure]) in
                let initialSummary = LivePhotoEngine.listOutboxSummary()
                var knownFiles: [String: StoredFileItem] = Dictionary(
                    uniqueKeysWithValues: initialSummary.files.map { ($0.relativePath, $0) }
                )
                var knownBySize = OutboxDeduplicator.buildSizeIndex(from: initialSummary.files)
                var hashCache: [String: String] = [:]
                var photoMap = OutboxDeduplicator.pruneAndLoadPhotoMap(existingPaths: Set(knownFiles.keys))

                // 第一层去重：通过相册 localIdentifier 秒级拦截已存在于待导出区的照片（零磁盘写入）
                var idsToExport: [String] = []
                var skippedDuplicates = 0
                for id in uniqueIdentifiers {
                    if photoMap[id] != nil {
                        skippedDuplicates += 1
                    } else {
                        idsToExport.append(id)
                    }
                }

                guard !idsToExport.isEmpty else {
                    OutboxDeduplicator.savePhotoMap(photoMap)
                    return (0, 0, skippedDuplicates, 0, [])
                }

                await MainActor.run {
                    self.exportProgressCurrent = 0
                    self.exportProgressTotal = idsToExport.count
                }

                var addedFiles = 0
                var addedLivePairs = 0
                var skippedByLimited = 0
                var allFailures: [ImportFailure] = []

                for (index, id) in idsToExport.enumerated() {
                    let stepResult = await LivePhotoEngine.exportPhotoAssetsToOutbox(localIdentifiers: [id]) { _, _, name in
                        Task { @MainActor in
                            self.exportProgressCurrent = index + 1
                            self.exportProgressTotal = idsToExport.count
                            self.exportCurrentName = name
                        }
                    }

                    skippedByLimited += stepResult.skippedByLimitedPermission
                    allFailures.append(contentsOf: stepResult.failures)

                    let afterSummary = LivePhotoEngine.listOutboxSummary()
                    let newlyAdded = afterSummary.files.filter { knownFiles[$0.relativePath] == nil }

                    guard !newlyAdded.isEmpty else { continue }

                    // 第二层去重：按文件大小 + SHA-256 兜底（防止旧版本已导出文件或相册重复副本产生 _2 文件）
                    var matchedExistingPaths: [String] = []
                    var allMatchedExisting = true
                    for newItem in newlyAdded {
                        if let existingPath = OutboxDeduplicator.findMatchingExistingPath(
                            for: newItem,
                            existingBySize: knownBySize,
                            hashCache: &hashCache
                        ) {
                            matchedExistingPaths.append(existingPath)
                        } else {
                            allMatchedExisting = false
                            break
                        }
                    }

                    if allMatchedExisting && !matchedExistingPaths.isEmpty {
                        for dupItem in newlyAdded {
                            try? LivePhotoEngine.removeStoredFile(dupItem)
                        }
                        photoMap[id] = matchedExistingPaths
                        skippedDuplicates += 1
                    } else {
                        for newItem in newlyAdded {
                            knownFiles[newItem.relativePath] = newItem
                            knownBySize[newItem.sizeBytes, default: []].append(newItem)
                        }
                        photoMap[id] = newlyAdded.map { $0.relativePath }
                        addedFiles += newlyAdded.count
                        addedLivePairs += stepResult.livePhotoPairCount
                    }
                }

                OutboxDeduplicator.savePhotoMap(photoMap)
                return (addedFiles, addedLivePairs, skippedDuplicates, skippedByLimited, allFailures)
            }.value

            isPreparingExport = false
            exportCurrentName = ""
            exportFailures = outcome.failures

            var msg: String
            if outcome.addedFiles == 0 && outcome.skippedDuplicates > 0 && outcome.failures.isEmpty {
                msg = "所选 \(outcome.skippedDuplicates) 项均已在待导出区，已自动跳过重复项。"
            } else {
                msg = "已新增 \(outcome.addedFiles) 个文件"
                var details: [String] = []
                if outcome.addedLivePairs > 0 {
                    details.append("含 \(outcome.addedLivePairs) 组实况原片双文件")
                }
                if outcome.skippedDuplicates > 0 {
                    details.append("已自动跳过 \(outcome.skippedDuplicates) 项重复")
                }
                if !details.isEmpty {
                    msg += "（" + details.joined(separator: "，") + "）"
                }
                msg += "。请开启顶部 Wi-Fi 开关并在电脑浏览器下载。"
            }
            if outcome.skippedByLimited > 0 {
                msg += " 另有 \(outcome.skippedByLimited) 项因「照片」为受限访问未能读取，请到系统设置改为“完全访问”。"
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
            exportCurrentName = "正在检查重复文件…"
            exportStatusMessage = nil
            exportFailures = []

            Task {
                let outcome = await Task.detached(priority: .userInitiated) { () -> (addedFiles: Int, skippedDuplicates: Int, failures: [ImportFailure]) in
                    let initialSummary = LivePhotoEngine.listOutboxSummary()
                    let existingBySize = OutboxDeduplicator.buildSizeIndex(from: initialSummary.files)
                    var existingHashCache: [String: String] = [:]
                    var batchURLsBySize: [Int64: [URL]] = [:]
                    var batchHashCache: [String: String] = [:]

                    var urlsToCopy: [URL] = []
                    var skippedDuplicates = 0

                    let accessed = LivePhotoEngine.beginSecurityAccess(for: urls)
                    for url in urls {
                        let resValues = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                        if resValues?.isRegularFile == true, let rawSize = resValues?.fileSize {
                            let fileSize = Int64(rawSize)
                            let sameSizeExisting = existingBySize[fileSize] ?? []
                            let sameSizeBatch = batchURLsBySize[fileSize] ?? []

                            if !sameSizeExisting.isEmpty || !sameSizeBatch.isEmpty {
                                if let newHash = OutboxDeduplicator.sha256Hex(of: url) {
                                    var isDup = false
                                    for item in sameSizeExisting {
                                        let h: String?
                                        if let cached = existingHashCache[item.relativePath] {
                                            h = cached
                                        } else {
                                            let computed = OutboxDeduplicator.sha256Hex(of: item.fileURL)
                                            if let c = computed { existingHashCache[item.relativePath] = c }
                                            h = computed
                                        }
                                        if h == newHash {
                                            isDup = true
                                            break
                                        }
                                    }
                                    if !isDup {
                                        for prevURL in sameSizeBatch {
                                            let key = prevURL.path
                                            let h: String?
                                            if let cached = batchHashCache[key] {
                                                h = cached
                                            } else {
                                                let computed = OutboxDeduplicator.sha256Hex(of: prevURL)
                                                if let c = computed { batchHashCache[key] = c }
                                                h = computed
                                            }
                                            if h == newHash {
                                                isDup = true
                                                break
                                            }
                                        }
                                    }
                                    if isDup {
                                        skippedDuplicates += 1
                                        continue
                                    }
                                    batchHashCache[url.path] = newHash
                                }
                            }
                            batchURLsBySize[fileSize, default: []].append(url)
                        }
                        urlsToCopy.append(url)
                    }
                    LivePhotoEngine.endSecurityAccess(for: accessed)

                    guard !urlsToCopy.isEmpty else {
                        return (0, skippedDuplicates, [])
                    }

                    await MainActor.run {
                        self.exportProgressCurrent = 0
                        self.exportProgressTotal = urlsToCopy.count
                    }

                    let batch = LivePhotoEngine.copyFilesToOutbox(urls: urlsToCopy) { cur, tot, name in
                        Task { @MainActor in
                            self.exportProgressCurrent = cur
                            self.exportProgressTotal = tot
                            self.exportCurrentName = name
                        }
                    }
                    return (batch.exportedFileCount, skippedDuplicates, batch.failures)
                }.value

                isPreparingExport = false
                exportCurrentName = ""
                exportFailures = outcome.failures
                if outcome.addedFiles == 0 && outcome.skippedDuplicates > 0 && outcome.failures.isEmpty {
                    exportStatusMessage = "所选 \(outcome.skippedDuplicates) 个文件均已在待导出区，已自动跳过重复项。"
                } else if outcome.skippedDuplicates > 0 {
                    exportStatusMessage = "已新增 \(outcome.addedFiles) 个文件到待导出区（已自动跳过 \(outcome.skippedDuplicates) 个重复文件），请在电脑浏览器下载。"
                } else {
                    exportStatusMessage = "已添加 \(outcome.addedFiles) 个文件到待导出区，请在电脑浏览器下载。"
                }
                refreshOutboxState()
            }
        case .failure(let error):
            exportStatusMessage = "选择文件失败：\(error.localizedDescription)"
        }
    }

    private func deleteSingleOutboxFile(_ item: StoredFileItem) {
        do {
            try LivePhotoEngine.removeStoredFile(item)
            OutboxDeduplicator.removePhotoMappings(referencing: item.relativePath)
            wifiServer.removeDownloadedRecord(forPath: item.relativePath)
            refreshOutboxState()
        } catch {
            exportStatusMessage = "删除待导出文件失败：\(error.localizedDescription)"
        }
    }

    private func ensureStandardDirectories() {
        let fm = FileManager.default
        try? fm.createDirectory(at: LivePhotoEngine.wifiInboxDirectory, withIntermediateDirectories: true)
        try? fm.createDirectory(at: LivePhotoEngine.wifiOutboxDirectory, withIntermediateDirectories: true)
    }

    private func clearInbox() {
        do {
            let removed = try LivePhotoEngine.clearInboxDirectory()
            ensureStandardDirectories()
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
            OutboxDeduplicator.clearPhotoMap()
            wifiServer.clearDownloadedRecords()
            cleanupMessage = "已清空待导出区，共删除 \(removed) 个文件。"
            outboxJumpHint = nil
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
            self.contentMargins(.top, 0, for: .scrollContent)
        } else {
            self
        }
    }
}
enum OutboxDeduplicator {
    private static let photoMapKey = "WiFiOutboxExportedPhotoMap_v1"

    static func pruneAndLoadPhotoMap(existingPaths: Set<String>) -> [String: [String]] {
        guard let raw = UserDefaults.standard.dictionary(forKey: photoMapKey) as? [String: [String]] else {
            return [:]
        }
        var pruned: [String: [String]] = [:]
        for (id, paths) in raw {
            if !paths.isEmpty && paths.allSatisfy({ existingPaths.contains($0) }) {
                pruned[id] = paths
            }
        }
        if pruned.count != raw.count {
            UserDefaults.standard.set(pruned, forKey: photoMapKey)
        }
        return pruned
    }

    static func savePhotoMap(_ map: [String: [String]]) {
        UserDefaults.standard.set(map, forKey: photoMapKey)
    }

    static func removePhotoMappings(referencing relativePath: String) {
        removePhotoMappings(referencingPaths: [relativePath])
    }

    static func removePhotoMappings(referencingPaths paths: Set<String>) {
        guard !paths.isEmpty,
              var raw = UserDefaults.standard.dictionary(forKey: photoMapKey) as? [String: [String]] else {
            return
        }
        let before = raw.count
        raw = raw.filter { entry in
            !entry.value.contains(where: { paths.contains($0) })
        }
        if raw.count != before {
            UserDefaults.standard.set(raw, forKey: photoMapKey)
        }
    }

    static func clearPhotoMap() {
        UserDefaults.standard.removeObject(forKey: photoMapKey)
    }

    static func buildSizeIndex(from items: [StoredFileItem]) -> [Int64: [StoredFileItem]] {
        var index: [Int64: [StoredFileItem]] = [:]
        for item in items {
            index[item.sizeBytes, default: []].append(item)
        }
        return index
    }

    static func findMatchingExistingPath(
        for newItem: StoredFileItem,
        existingBySize: [Int64: [StoredFileItem]],
        hashCache: inout [String: String]
    ) -> String? {
        guard let candidates = existingBySize[newItem.sizeBytes], !candidates.isEmpty else {
            return nil
        }
        guard let newHash = sha256Hex(of: newItem.fileURL) else {
            return nil
        }
        for existing in candidates {
            let existingHash: String?
            if let cached = hashCache[existing.relativePath] {
                existingHash = cached
            } else {
                let computed = sha256Hex(of: existing.fileURL)
                if let c = computed {
                    hashCache[existing.relativePath] = c
                }
                existingHash = computed
            }
            if existingHash == newHash {
                return existing.relativePath
            }
        }
        return nil
    }

    static func sha256Hex(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { try? handle.close() }

        var hasher = SHA256()
        while true {
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: 262_144)
            } catch {
                return nil
            }
            guard let data = chunk, !data.isEmpty else {
                break
            }
            hasher.update(data: data)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
