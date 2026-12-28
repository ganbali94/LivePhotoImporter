import Foundation

struct PureZipEntry {
    let relativePath: String
    let fileURL: URL
    let fileSize: UInt64
    let localHeaderData: Data
}

struct PureZipArchivePlan {
    let entries: [PureZipEntry]
    let trailerData: Data
    let totalByteLength: UInt64

    static func build(files: [(relativePath: String, fileURL: URL)]) throws -> PureZipArchivePlan {
        var entries: [PureZipEntry] = []
        var centralDirectory = Data()
        var currentOffset: UInt64 = 0

        for item in files {
            let normalizedName = item.relativePath
                .replacingOccurrences(of: "\\", with: "/")
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !normalizedName.isEmpty else { continue }

            let attrs = try FileManager.default.attributesOfItem(atPath: item.fileURL.path)
            let sizeNum = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
            let modDateObj = (attrs[.modificationDate] as? Date) ?? Date()
            let (dosTime, dosDate) = dosDateTime(from: modDateObj)

            let crc = try computeCRC32(fileURL: item.fileURL)
            let nameData = Data(normalizedName.utf8)
            guard nameData.count <= Int(UInt16.max) else { continue }

            let needZip64Size = sizeNum >= UInt64(UInt32.max)
            let needZip64Offset = currentOffset >= UInt64(UInt32.max)
            let versionNeeded: UInt16 = (needZip64Size || needZip64Offset) ? 45 : 20

            // Local file header extra field (ZIP64 only if needed)
            var localExtra = Data()
            if needZip64Size {
                localExtra.appendLE(UInt16(0x0001))
                localExtra.appendLE(UInt16(16))
                localExtra.appendLE(sizeNum)
                localExtra.appendLE(sizeNum)
            }

            var localHeader = Data()
            localHeader.reserveCapacity(30 + nameData.count + localExtra.count)
            localHeader.appendLE(UInt32(0x04034B50))
            localHeader.appendLE(versionNeeded)
            localHeader.appendLE(UInt16(0x0800)) // UTF-8 filename flag
            localHeader.appendLE(UInt16(0))      // STORE (uncompressed)
            localHeader.appendLE(dosTime)
            localHeader.appendLE(dosDate)
            localHeader.appendLE(crc)
            localHeader.appendLE(needZip64Size ? UInt32.max : UInt32(sizeNum))
            localHeader.appendLE(needZip64Size ? UInt32.max : UInt32(sizeNum))
            localHeader.appendLE(UInt16(nameData.count))
            localHeader.appendLE(UInt16(localExtra.count))
            localHeader.append(nameData)
            localHeader.append(localExtra)

            entries.append(
                PureZipEntry(
                    relativePath: normalizedName,
                    fileURL: item.fileURL,
                    fileSize: sizeNum,
                    localHeaderData: localHeader
                )
            )

            // Central directory extra field (ZIP64 only if needed)
            var cdExtraPayload = Data()
            if needZip64Size {
                cdExtraPayload.appendLE(sizeNum)
                cdExtraPayload.appendLE(sizeNum)
            }
            if needZip64Offset {
                cdExtraPayload.appendLE(currentOffset)
            }
            var cdExtra = Data()
            if !cdExtraPayload.isEmpty {
                cdExtra.appendLE(UInt16(0x0001))
                cdExtra.appendLE(UInt16(cdExtraPayload.count))
                cdExtra.append(cdExtraPayload)
            }

            centralDirectory.appendLE(UInt32(0x02014B50))
            centralDirectory.appendLE(versionNeeded) // version made by (MS-DOS)
            centralDirectory.appendLE(versionNeeded) // version needed
            centralDirectory.appendLE(UInt16(0x0800)) // UTF-8 filename flag
            centralDirectory.appendLE(UInt16(0))      // STORE
            centralDirectory.appendLE(dosTime)
            centralDirectory.appendLE(dosDate)
            centralDirectory.appendLE(crc)
            centralDirectory.appendLE(needZip64Size ? UInt32.max : UInt32(sizeNum))
            centralDirectory.appendLE(needZip64Size ? UInt32.max : UInt32(sizeNum))
            centralDirectory.appendLE(UInt16(nameData.count))
            centralDirectory.appendLE(UInt16(cdExtra.count))
            centralDirectory.appendLE(UInt16(0)) // comment length
            centralDirectory.appendLE(UInt16(0)) // disk number start
            centralDirectory.appendLE(UInt16(0)) // internal attrs
            centralDirectory.appendLE(UInt32(0)) // external attrs
            centralDirectory.appendLE(needZip64Offset ? UInt32.max : UInt32(currentOffset))
            centralDirectory.append(nameData)
            centralDirectory.append(cdExtra)

            currentOffset += UInt64(localHeader.count) + sizeNum
        }

        let cdOffset = currentOffset
        let cdSize = UInt64(centralDirectory.count)
        let entryCount = UInt64(entries.count)

        var trailer = centralDirectory
        let needZip64EOCD = entryCount >= UInt64(UInt16.max)
            || cdSize >= UInt64(UInt32.max)
            || cdOffset >= UInt64(UInt32.max)

        if needZip64EOCD {
            let z64EOCDOffset = cdOffset + cdSize
            // ZIP64 End of Central Directory Record
            trailer.appendLE(UInt32(0x06064B50))
            trailer.appendLE(UInt64(44))
            trailer.appendLE(UInt16(45))
            trailer.appendLE(UInt16(45))
            trailer.appendLE(UInt32(0))
            trailer.appendLE(UInt32(0))
            trailer.appendLE(entryCount)
            trailer.appendLE(entryCount)
            trailer.appendLE(cdSize)
            trailer.appendLE(cdOffset)

            // ZIP64 End of Central Directory Locator
            trailer.appendLE(UInt32(0x07064B50))
            trailer.appendLE(UInt32(0))
            trailer.appendLE(z64EOCDOffset)
            trailer.appendLE(UInt32(1))
        }

        // Standard End of Central Directory Record (22 bytes)
        trailer.appendLE(UInt32(0x06054B50))
        trailer.appendLE(UInt16(0))
        trailer.appendLE(UInt16(0))
        trailer.appendLE(entryCount >= UInt64(UInt16.max) ? UInt16.max : UInt16(entryCount))
        trailer.appendLE(entryCount >= UInt64(UInt16.max) ? UInt16.max : UInt16(entryCount))
        trailer.appendLE(cdSize >= UInt64(UInt32.max) ? UInt32.max : UInt32(cdSize))
        trailer.appendLE(cdOffset >= UInt64(UInt32.max) ? UInt32.max : UInt32(cdOffset))
        trailer.appendLE(UInt16(0))

        let totalBytes = cdOffset + UInt64(trailer.count)
        return PureZipArchivePlan(entries: entries, trailerData: trailer, totalByteLength: totalBytes)
    }

    private static let crc32Table: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                if (c & 1) != 0 {
                    c = 0xEDB88320 ^ (c >> 1)
                } else {
                    c >>= 1
                }
            }
            return c
        }
    }()

    private static func computeCRC32(fileURL: URL) throws -> UInt32 {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        var crc: UInt32 = 0xFFFFFFFF
        let table = crc32Table
        while true {
            guard let chunk = try handle.read(upToCount: 65536), !chunk.isEmpty else {
                break
            }
            chunk.withUnsafeBytes { rawBuffer in
                for byte in rawBuffer {
                    let tableIndex = Int((crc ^ UInt32(byte)) & 0xFF)
                    crc = (crc >> 8) ^ table[tableIndex]
                }
            }
        }
        return crc ^ 0xFFFFFFFF
    }

    private static func dosDateTime(from date: Date) -> (UInt16, UInt16) {
        let calendar = Calendar(identifier: .gregorian)
        let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = max(1980, min(2107, comps.year ?? 2026))
        let month = max(1, min(12, comps.month ?? 1))
        let day = max(1, min(31, comps.day ?? 1))
        let hour = max(0, min(23, comps.hour ?? 0))
        let minute = max(0, min(59, comps.minute ?? 0))
        let second = max(0, min(59, comps.second ?? 0))

        let dosTime = UInt16((hour << 11) | (minute << 5) | (second / 2))
        let dosDate = UInt16(((year - 1980) << 9) | (month << 5) | day)
        return (dosTime, dosDate)
    }
}

private extension Data {
    mutating func appendLE(_ value: UInt16) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ value: UInt32) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ value: UInt64) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}
