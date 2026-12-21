import AVFoundation
import Darwin
import Foundation

enum VerificationVideo {
    // Accept the usual self-contained ISO Base Media and QuickTime layouts.
    // The AVFoundation reference policy separately rejects external media in a valid container.
    static func containerExtension(_ data: Data) -> String? {
        guard data.count <= 16 * 1024 * 1024, data.count >= 16 else { return nil }
        var offset = data.startIndex
        var boxes = 0
        var kind: String?
        var hasMovie = false
        var hasMedia = false
        while offset + 8 <= data.endIndex, boxes < 64 {
            let shortSize = data[offset..<(offset + 4)].reduce(0) { ($0 << 8) | UInt64($1) }
            let header = shortSize == 1 ? 16 : 8
            guard header <= data.endIndex - offset else { return nil }
            let boxSize =
                shortSize == 1
                ? data[(offset + 8)..<(offset + 16)].reduce(0) { ($0 << 8) | UInt64($1) }
                : shortSize
            guard boxSize >= header, boxSize <= data.endIndex - offset else { return nil }
            let size = Int(boxSize)
            let type = String(decoding: data[(offset + 4)..<(offset + 8)], as: UTF8.self)
            switch type {
            case "ftyp":
                let payload = offset + header
                guard offset == data.startIndex, size >= header + 8 else { return nil }
                let brand = String(decoding: data[payload..<(payload + 4)], as: UTF8.self)
                switch brand {
                case "qt  ": kind = "mov"
                case "isom", "iso2", "mp41", "mp42", "avc1", "M4V ": kind = "mp4"
                default: return nil
                }
            case "moov":
                guard size > header, !hasMovie else { return nil }
                hasMovie = true
            case "mdat":
                hasMedia = hasMedia || size > header
            case "free", "skip", "wide":
                break
            default:
                return nil
            }
            boxes += 1
            offset += size
        }
        return offset == data.endIndex && hasMovie && hasMedia ? kind : nil
    }

    static func asset(_ url: URL) -> AVURLAsset {
        var options: [String: Any] = [
            AVURLAssetReferenceRestrictionsKey: NSNumber(value: AVAssetReferenceRestrictions.forbidAll.rawValue),
            AVURLAssetShouldSupportAliasDataReferencesKey: false,
            AVURLAssetAllowsCellularAccessKey: false,
            AVURLAssetAllowsExpensiveNetworkAccessKey: false,
            AVURLAssetAllowsConstrainedNetworkAccessKey: false,
        ]
        if #available(macOS 26.0, *) { options[AVURLAssetShouldParseExternalSphericalTagsKey] = false }
        return AVURLAsset(url: url, options: options)
    }

    @concurrent static func thumbnail(_ data: Data) async -> CGImage? {
        guard let kind = containerExtension(data) else { return nil }
        var template = Array((NSTemporaryDirectory() + "verification-video-XXXXXX").utf8CString)
        guard
            let folder = template.withUnsafeMutableBufferPointer({ buffer in
                mkdtemp(buffer.baseAddress).map { String(cString: $0) }
            })
        else { return nil }
        let directory = URL(fileURLWithPath: folder, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("preview.\(kind)")
        do {
            try data.write(to: url, options: .withoutOverwriting)
            let movie = asset(url)
            let tracks = try await movie.loadTracks(withMediaType: .video)
            guard tracks.count == 1, let track = tracks.first else { return nil }
            let size = try await track.load(.naturalSize)
            guard size.width > 0, size.width <= 4096, size.height > 0, size.height <= 4096 else { return nil }
            try Task.checkCancellation()
            let generator = AVAssetImageGenerator(asset: movie)
            generator.maximumSize = CGSize(width: 720, height: 720)
            generator.appliesPreferredTrackTransform = true
            return try await generator.image(at: .zero).image
        } catch {
            return nil
        }
    }
}
