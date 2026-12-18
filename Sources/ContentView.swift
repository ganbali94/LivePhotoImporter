import SwiftUI
import UniformTypeIdentifiers

private enum ScanMode {
    case folder(URL)
    case files([URL])
}

struct ContentView: View {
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
    @State private var isScanning = false
    @State private var isImporting = false
    @State private var importTask: Task<Void, Never>?

    @State private var progressCurrent = 0
    @State private var progressTotal = 0
    @State private var currentItemName = ""

    @State private var successCount = 0
    @State private var failures: [ImportFailure] = []
    @State private var statusMessage: String?

    var body: some View {
        NavigationStack {
            List {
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
                "确认清空本机“文件共享”目录？",
                isPresented: $showClearConfirm,
                titleVisibility: .visible
            ) {
                Button("删除目录内全部文件", role: .destructive) {
                    clearDocuments()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("仅删除本 App 文档目录中的临时副本，不会影响你电脑上的备份，也不会删除“文件”App 中其他目录或系统相册里的照片。")
            }
        }
    }

    private var sourceSection: some View {
        Section {
            Button {
                scanDocumentsFolder()
            } label: {
                Label("扫描本机“文件共享”目录（推荐有线）", systemImage: "externaldrive.connected.to.line.below")
            }
            .disabled(isImporting || isScanning)

            Button {
                showFolderPicker = true
            } label: {
                Label("从“文件”App 选择文件夹", systemImage: "folder")
            }
            .disabled(isImporting || isScanning)

            Button {
                showFilePicker = true
            } label: {
                Label("从“文件”App 多选文件", systemImage: "photo.on.rectangle.angled")
            }
            .disabled(isImporting || isScanning)
        } header: {
            Text("第一步：选择配对文件来源")
        } footer: {
            Text("Windows 有线传输：连接数据线 → 打开“Apple 设备”或 iTunes → 文件共享 → 实况导入助手 → 将包含同名图片（HEIC/JPG）与 MOV 的文件夹直接拖入，再点上方扫描。")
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
                Text("尚未扫描文件。请先通过上方按钮选择来源。")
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
                Label("清空本机“文件共享”目录", systemImage: "trash")
            }
            .disabled(isImporting || isScanning)
        } header: {
            Text("存储空间清理")
        } footer: {
            Text("导入完成后，请先到系统“照片 → 实况照片”里长按确认动态画面和声音正常，再清理这里的临时副本或电脑备份。")
        }
    }

    private func scanDocumentsFolder() {
        let docsURL = LivePhotoEngine.documentsDirectory
        source = .documents
        securityURLs = []
        runScan(mode: .folder(docsURL))
    }

    private func handleFolderSelection(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let folderURL = urls.first else { return }
            source = .externalFolder
            securityURLs = [folderURL]
            runScan(mode: .folder(folderURL))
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
            runScan(mode: .files(urls))
        case .failure(let error):
            statusMessage = "选择文件失败：\(error.localizedDescription)"
        }
    }

    private func runScan(mode: ScanMode) {
        isScanning = true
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
            isScanning = false

            if pairs.isEmpty {
                statusMessage = "未找到同名配对的图片 + MOV 视频，请检查文件名是否一致。"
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
            if source == .documents {
                pairs = []
                orphanPhotos = []
                orphanVideos = []
            }
            statusMessage = "已清理本机“文件共享”目录，共删除 \(removed) 个项目。"
        } catch {
            statusMessage = "清理失败：\(error.localizedDescription)"
        }
    }
}
