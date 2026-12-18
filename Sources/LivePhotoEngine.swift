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

    static func collectFiles(in folderURL: URL) -> [URL] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: folderURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var files: [URL] = []
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey])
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

    static func clearDocumentsDirectory() throws -> Int {
        let fm = FileManager.default
        let docs = documentsDirectory
        let contents = try fm.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil)
        for item in contents {
            try fm.removeItem(at: item)
        }
        return contents.count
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
}
