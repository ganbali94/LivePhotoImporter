import Foundation
import Photos

struct LivePhotoPair: Identifiable, Hashable {
    let id: String
    let displayName: String
    let folderName: String
    let photoURL: URL
    let videoURL: URL
}

struct ScanResult {
    let pairs: [LivePhotoPair]
    let orphanPhotos: [URL]
    let orphanVideos: [URL]
}

struct ImportFailure: Identifiable {
    let id = UUID()
    let name: String
    let reason: String
}

struct StoredFileItem: Identifiable, Hashable {
    let id: String
    let relativePath: String
    let fileName: String
    let fileURL: URL
    let sizeBytes: Int64
}

struct FolderFilesSummary {
    let files: [StoredFileItem]
    let totalBytes: Int64
    let livePhotoPairsCount: Int
}

struct ExportBatchResult {
    let exportedFileCount: Int
    let livePhotoPairCount: Int
    let skippedByLimitedPermission: Int
    let failures: [ImportFailure]
}

enum ImportSource: String {
    case wifiInbox = "Wi-Fi 无线接收箱"
    case externalFolder = "“文件”App 文件夹（含 SMB）"
    case selectedFiles = "已选文件"
}

enum LivePhotoEngine {
    static let imagePriority: [String: Int] = [
        "heic": 0,
        "heif": 1,
        "jpg": 2,
        "jpeg": 3,
        "png": 4
    ]
    static let videoExtensions: Set<String> = ["mov"]
    static let ignoredExtensions: Set<String> = ["aae", "db", "thm", "uploading"]
    static let outboxFolderName = "WiFiOutbox"

    private struct PairKey: Hashable {
        let dirPath: String
        let stemLower: String
    }

    static var documentsDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    static var wifiInboxDirectory: URL {
        let url = documentsDirectory.appendingPathComponent("WiFiInbox", isDirectory: true)
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        return url
    }

    static var wifiOutboxDirectory: URL {
        let url = documentsDirectory.appendingPathComponent(outboxFolderName, isDirectory: true)
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        return url
    }

    static func isLivePhotoAllowedFilename(_ filename: String) -> Bool {
        let ext = (filename as NSString).pathExtension.lowercased()
        return imagePriority[ext] != nil || videoExtensions.contains(ext)
    }

    static func beginSecurityAccess(for urls: [URL]) -> [URL] {
        var started: [URL] = []
        for url in urls {
            if url.startAccessingSecurityScopedResource() {
                started.append(url)
            }
        }
        return started
    }

    static func endSecurityAccess(for urls: [URL]) {
        for url in urls {
            url.stopAccessingSecurityScopedResource()
        }
    }

    static func collectFiles(in folderURL: URL, excludingFolderNames: Set<String> = []) -> [URL] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: folderURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var files: [URL] = []
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
            if values?.isDirectory == true {
                if excludingFolderNames.contains(fileURL.lastPathComponent) {
                    enumerator.skipDescendants()
                }
                continue
            }
            if values?.isRegularFile == true {
                files.append(fileURL)
            }
        }
        return files
    }

    static func scan(files: [URL], baseDirectory: URL?) -> ScanResult {
        var photosByKey: [PairKey: URL] = [:]
        var videosByKey: [PairKey: URL] = [:]
        let basePath = baseDirectory?.standardizedFileURL.path

        for url in files {
            let fileName = url.lastPathComponent
            if fileName.hasPrefix(".") { continue }

            let ext = url.pathExtension.lowercased()
            if ignoredExtensions.contains(ext) { continue }

            let parentURL = url.deletingLastPathComponent().standardizedFileURL
            let stemLower = url.deletingPathExtension().lastPathComponent.lowercased()
            let key = PairKey(dirPath: parentURL.path, stemLower: stemLower)

            if let newRank = imagePriority[ext] {
                if let existing = photosByKey[key],
                   let oldRank = imagePriority[existing.pathExtension.lowercased()],
                   oldRank <= newRank {
                    continue
                }
                photosByKey[key] = url
            } else if videoExtensions.contains(ext) {
                if videosByKey[key] == nil {
                    videosByKey[key] = url
                }
            }
        }

        let allKeys = Set(photosByKey.keys).union(videosByKey.keys)
        var pairs: [LivePhotoPair] = []
        var orphanPhotos: [URL] = []
        var orphanVideos: [URL] = []

        for key in allKeys {
            let photo = photosByKey[key]
            let video = videosByKey[key]

            if let p = photo, let v = video {
                let parentURL = p.deletingLastPathComponent().standardizedFileURL
                let folderName: String
                if let basePath = basePath, parentURL.path == basePath {
                    folderName = "根目录"
                } else {
                    folderName = parentURL.lastPathComponent
                }
                let displayName = p.deletingPathExtension().lastPathComponent
                pairs.append(
                    LivePhotoPair(
                        id: "\(key.dirPath)/\(key.stemLower)",
                        displayName: displayName,
                        folderName: folderName,
                        photoURL: p,
                        videoURL: v
                    )
                )
            } else if let p = photo {
                orphanPhotos.append(p)
            } else if let v = video {
                orphanVideos.append(v)
            }
        }

        pairs.sort {
            if $0.folderName != $1.folderName {
                return $0.folderName.localizedStandardCompare($1.folderName) == .orderedAscending
            }
            return $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
        }
        orphanPhotos.sort {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
        orphanVideos.sort {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }

        return ScanResult(pairs: pairs, orphanPhotos: orphanPhotos, orphanVideos: orphanVideos)
    }

    static func listInboxSummary() -> FolderFilesSummary {
        let root = documentsDirectory.standardizedFileURL
        let urls = collectFiles(in: root, excludingFolderNames: [outboxFolderName])
        return buildSummary(from: urls, baseDirectory: root, stripPrefixFolder: "WiFiInbox/")
    }

    static func listOutboxSummary() -> FolderFilesSummary {
        let root = wifiOutboxDirectory.standardizedFileURL
        let urls = collectFiles(in: root)
        return buildSummary(from: urls, baseDirectory: root, stripPrefixFolder: nil)
    }

    private static func buildSummary(
        from urls: [URL],
        baseDirectory: URL,
        stripPrefixFolder: String?
    ) -> FolderFilesSummary {
        let rootPrefix = baseDirectory.path.hasSuffix("/") ? baseDirectory.path : baseDirectory.path + "/"
        var items: [StoredFileItem] = []
        var totalBytes: Int64 = 0

        for url in urls {
            let name = url.lastPathComponent
            if name.hasPrefix(".") || url.pathExtension.lowercased() == "uploading" {
                continue
            }
            let stdPath = url.standardizedFileURL.path
            var relPath = stdPath.hasPrefix(rootPrefix) ? String(stdPath.dropFirst(rootPrefix.count)) : name
            if let strip = stripPrefixFolder, relPath.hasPrefix(strip) {
                relPath = String(relPath.dropFirst(strip.count))
            }
            let values = try? url.resourceValues(forKeys: [.fileSizeKey])
            let size = Int64(values?.fileSize ?? 0)
            totalBytes += size
            items.append(
                StoredFileItem(
                    id: stdPath,
                    relativePath: relPath,
                    fileName: name,
                    fileURL: url,
                    sizeBytes: size
                )
            )
        }

        items.sort {
            $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending
        }

        let pairScan = scan(files: items.map(\.fileURL), baseDirectory: baseDirectory)
        return FolderFilesSummary(
            files: items,
            totalBytes: totalBytes,
            livePhotoPairsCount: pairScan.pairs.count
        )
    }

    static func clearInboxDirectory() throws -> Int {
        let fm = FileManager.default
        let docs = documentsDirectory
        let fileCount = listInboxSummary().files.count
        let contents = try fm.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil)
        for item in contents {
            if item.lastPathComponent == outboxFolderName {
                continue
            }
            try fm.removeItem(at: item)
        }
        return fileCount
    }

    static func clearOutboxDirectory() throws -> Int {
        let fm = FileManager.default
        let outbox = wifiOutboxDirectory
        let fileCount = listOutboxSummary().files.count
        let contents = try fm.contentsOfDirectory(at: outbox, includingPropertiesForKeys: nil)
        for item in contents {
            try fm.removeItem(at: item)
        }
        return fileCount
    }

    static func removeStoredFile(_ item: StoredFileItem) throws {
        try FileManager.default.removeItem(at: item.fileURL)
    }

    static func formatByteSize(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    static func requestAddOnlyPermission() async -> Bool {
        let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        switch status {
        case .authorized, .limited:
            return true
        case .notDetermined:
            let updated = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            return updated == .authorized || updated == .limited
        default:
            return false
        }
    }

    static func requestReadWritePermission() async -> PHAuthorizationStatus {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined {
            return await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        return status
    }

    private static func coordinatedCopy(from sourceURL: URL, to destinationURL: URL) throws {
        var coordinationError: NSError?
        var copyError: Error?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(readingItemAt: sourceURL, options: [], error: &coordinationError) { readableURL in
            do {
                try FileManager.default.copyItem(at: readableURL, to: destinationURL)
            } catch {
                copyError = error
            }
        }
        if let err = coordinationError {
            throw err
        }
        if let err = copyError {
            throw err
        }
    }

    static func saveLivePhoto(pair: LivePhotoPair) async throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory
            .appendingPathComponent("LivePhotoStaging_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let photoExt = pair.photoURL.pathExtension.lowercased()
        let videoExt = pair.videoURL.pathExtension.lowercased()
        let tempPhoto = tempDir.appendingPathComponent("photo.\(photoExt)")
        let tempVideo = tempDir.appendingPathComponent("video.\(videoExt)")

        defer {
            try? fm.removeItem(at: tempDir)
        }

        try coordinatedCopy(from: pair.photoURL, to: tempPhoto)
        try coordinatedCopy(from: pair.videoURL, to: tempVideo)

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges({
                // 使用 fileURL 避免 iOS 26.6+ 传入二进制 data 导致 EXIF 元数据丢失
                let photoOptions = PHAssetResourceCreationOptions()
                photoOptions.originalFilename = pair.photoURL.lastPathComponent
                photoOptions.shouldMoveFile = false

                let videoOptions = PHAssetResourceCreationOptions()
                videoOptions.originalFilename = pair.videoURL.lastPathComponent
                videoOptions.shouldMoveFile = false

                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, fileURL: tempPhoto, options: photoOptions)
                request.addResource(with: .pairedVideo, fileURL: tempVideo, options: videoOptions)
            }, completionHandler: { success, error in
                if success {
                    continuation.resume(returning: ())
                } else {
                    let message = error?.localizedDescription ?? "系统相册未接受该组合，请确认图片和视频是原始配对文件且未被改名或重编码。"
                    continuation.resume(throwing: NSError(
                        domain: "LivePhotoImporter",
                        code: -1,
                        userInfo: [NSLocalizedDescriptionKey: message]
                    ))
                }
            })
        }
    }

    // MARK: - 导出到 Wi-Fi 待导出区（相册实况原片 + 普通文件）

    static func exportPhotoAssetsToOutbox(
        localIdentifiers: [String],
        onProgress: @escaping (Int, Int, String) -> Void
    ) async -> ExportBatchResult {
        let outbox = wifiOutboxDirectory
        let fetchResult = PHAsset.fetchAssets(withLocalIdentifiers: localIdentifiers, options: nil)
        var assetByID: [String: PHAsset] = [:]
        fetchResult.enumerateObjects { asset, _, _ in
            assetByID[asset.localIdentifier] = asset
        }

        var orderedAssets: [PHAsset] = []
        var skippedByLimited = 0
        for id in localIdentifiers {
            if let asset = assetByID[id] {
                orderedAssets.append(asset)
            } else {
                skippedByLimited += 1
            }
        }

        var exportedCount = 0
        var livePairCount = 0
        var failures: [ImportFailure] = []
        let total = orderedAssets.count

        for (idx, asset) in orderedAssets.enumerated() {
            if Task.isCancelled { break }
            let resources = PHAssetResource.assetResources(for: asset)
            let photoRes = resources.first(where: { $0.type == .photo })
            let pairedVideoRes = resources.first(where: { $0.type == .pairedVideo })
            let videoRes = resources.first(where: { $0.type == .video })

            if let photo = photoRes, let pairedVideo = pairedVideoRes {
                let rawPhotoName = sanitizeFilename(photo.originalFilename, fallback: "IMG_\(idx + 1).HEIC")
                let baseStem = (rawPhotoName as NSString).deletingPathExtension
                let photoExt = nonEmptyExt(of: rawPhotoName, fallback: "HEIC")
                let videoExt = nonEmptyExt(of: pairedVideo.originalFilename, fallback: "MOV")

                let uniqueStem = nextUniqueStem(
                    in: outbox,
                    baseStem: baseStem.isEmpty ? "IMG_\(idx + 1)" : baseStem,
                    extensions: [photoExt, videoExt]
                )
                let photoDest = outbox.appendingPathComponent("\(uniqueStem).\(photoExt)")
                let videoDest = outbox.appendingPathComponent("\(uniqueStem).\(videoExt)")
                onProgress(idx + 1, total, "\(uniqueStem)（实况双文件）")

                do {
                    try await writeAssetResourceAtomically(photo, to: photoDest)
                    do {
                        try await writeAssetResourceAtomically(pairedVideo, to: videoDest)
                        exportedCount += 2
                        livePairCount += 1
                    } catch {
                        try? FileManager.default.removeItem(at: photoDest)
                        throw error
                    }
                } catch {
                    failures.append(ImportFailure(name: uniqueStem, reason: error.localizedDescription))
                }
            } else if let primary = photoRes ?? videoRes ?? resources.first {
                let fallbackExt = (asset.mediaType == .video) ? "MOV" : "HEIC"
                let rawName = sanitizeFilename(primary.originalFilename, fallback: "MEDIA_\(idx + 1).\(fallbackExt)")
                let baseStem = (rawName as NSString).deletingPathExtension
                let ext = nonEmptyExt(of: rawName, fallback: fallbackExt)
                let uniqueStem = nextUniqueStem(
                    in: outbox,
                    baseStem: baseStem.isEmpty ? "MEDIA_\(idx + 1)" : baseStem,
                    extensions: [ext]
                )
                let dest = outbox.appendingPathComponent("\(uniqueStem).\(ext)")
                onProgress(idx + 1, total, dest.lastPathComponent)

                do {
                    try await writeAssetResourceAtomically(primary, to: dest)
                    exportedCount += 1
                } catch {
                    failures.append(ImportFailure(name: dest.lastPathComponent, reason: error.localizedDescription))
                }
            } else {
                failures.append(ImportFailure(name: "第 \(idx + 1) 项", reason: "未找到可导出的原始媒体资源。"))
            }
        }

        return ExportBatchResult(
            exportedFileCount: exportedCount,
            livePhotoPairCount: livePairCount,
            skippedByLimitedPermission: skippedByLimited,
            failures: failures
        )
    }

    static func copyFilesToOutbox(
        urls: [URL],
        onProgress: @escaping (Int, Int, String) -> Void
    ) -> ExportBatchResult {
        let outbox = wifiOutboxDirectory
        let accessed = beginSecurityAccess(for: urls)
        defer { endSecurityAccess(for: accessed) }

        var exportedCount = 0
        var failures: [ImportFailure] = []
        let total = urls.count

        for (idx, url) in urls.enumerated() {
            let rawName = sanitizeFilename(url.lastPathComponent, fallback: "File_\(idx + 1)")
            let baseStem = (rawName as NSString).deletingPathExtension
            let ext = (rawName as NSString).pathExtension

            let destName: String
            if ext.isEmpty {
                destName = nextUniquePlainName(in: outbox, baseName: rawName)
            } else {
                let uniqueStem = nextUniqueStem(
                    in: outbox,
                    baseStem: baseStem.isEmpty ? "File_\(idx + 1)" : baseStem,
                    extensions: [ext]
                )
                destName = "\(uniqueStem).\(ext)"
            }

            let destURL = outbox.appendingPathComponent(destName)
            onProgress(idx + 1, total, destName)

            do {
                let tempURL = outbox.appendingPathComponent(".\(UUID().uuidString).uploading")
                defer { try? FileManager.default.removeItem(at: tempURL) }
                try coordinatedCopy(from: url, to: tempURL)
                try FileManager.default.moveItem(at: tempURL, to: destURL)
                exportedCount += 1
            } catch {
                failures.append(ImportFailure(name: rawName, reason: error.localizedDescription))
            }
        }

        return ExportBatchResult(
            exportedFileCount: exportedCount,
            livePhotoPairCount: 0,
            skippedByLimitedPermission: 0,
            failures: failures
        )
    }

    private static func writeAssetResourceAtomically(_ resource: PHAssetResource, to destURL: URL) async throws {
        let fm = FileManager.default
        let tempURL = destURL.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString).uploading")

        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHAssetResourceManager.default().writeData(for: resource, toFile: tempURL, options: options) { error in
                if let error = error {
                    try? fm.removeItem(at: tempURL)
                    continuation.resume(throwing: error)
                } else {
                    do {
                        if fm.fileExists(atPath: destURL.path) {
                            try fm.removeItem(at: destURL)
                        }
                        try fm.moveItem(at: tempURL, to: destURL)
                        continuation.resume(returning: ())
                    } catch {
                        try? fm.removeItem(at: tempURL)
                        continuation.resume(throwing: error)
                    }
                }
            }
        }
    }

    private static func sanitizeFilename(_ raw: String, fallback: String) -> String {
        let normalized = raw.replacingOccurrences(of: "\\", with: "/")
        let last = (normalized as NSString).lastPathComponent
        let invalid = CharacterSet(charactersIn: "/:\0*?\"<>|")
        let cleaned = last.components(separatedBy: invalid).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            return fallback
        }
        return cleaned
    }

    private static func nonEmptyExt(of filename: String, fallback: String) -> String {
        let ext = (filename as NSString).pathExtension.trimmingCharacters(in: .whitespacesAndNewlines)
        return ext.isEmpty ? fallback : ext
    }

    private static func nextUniqueStem(in directory: URL, baseStem: String, extensions: [String]) -> String {
        let fm = FileManager.default
        var candidate = baseStem
        var counter = 2
        while true {
            let hasConflict = extensions.contains { ext in
                fm.fileExists(atPath: directory.appendingPathComponent("\(candidate).\(ext)").path)
            }
            if !hasConflict {
                return candidate
            }
            candidate = "\(baseStem)_\(counter)"
            counter += 1
        }
    }

    private static func nextUniquePlainName(in directory: URL, baseName: String) -> String {
        let fm = FileManager.default
        var candidate = baseName
        var counter = 2
        while fm.fileExists(atPath: directory.appendingPathComponent(candidate).path) {
            candidate = "\(baseName)_\(counter)"
            counter += 1
        }
        return candidate
    }
}
