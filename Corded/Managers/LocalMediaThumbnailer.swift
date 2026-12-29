import AppKit
import AVFoundation
import Foundation
import QuickLookThumbnailing

/// Asynchronous thumbnail generator for local/imported media using AVAssetImageGenerator
/// (for videos) and QLThumbnailGenerator (for images/RAW/HEIC), plus video duration extraction.
enum LocalMediaThumbnailer {
    static func generateThumbnail(for fileURL: URL, isVideo: Bool, maxPixelSize: CGFloat = 480) async -> NSImage? {
        if isVideo {
            if let frame = await generateVideoFrame(for: fileURL, maxPixelSize: maxPixelSize) {
                return frame
            }
        }
        return await generateQuickLookThumbnail(for: fileURL, maxPixelSize: maxPixelSize)
    }

    static func generateVideoFrame(for fileURL: URL, maxPixelSize: CGFloat = 480) async -> NSImage? {
        let asset = AVURLAsset(url: fileURL)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)

        let targetTime = CMTime(seconds: 0.5, preferredTimescale: 600)
        do {
            let (cgImage, _) = try await generator.image(at: targetTime)
            return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        } catch {
            // Retry at time zero for very short clips
            do {
                let (cgImage, _) = try await generator.image(at: .zero)
                return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            } catch {
                return nil
            }
        }
    }

    static func generateQuickLookThumbnail(for fileURL: URL, maxPixelSize: CGFloat = 480) async -> NSImage? {
        let request = QLThumbnailGenerator.Request(
            fileAt: fileURL,
            size: CGSize(width: maxPixelSize, height: maxPixelSize),
            scale: 2.0,
            representationTypes: .thumbnail
        )
        return await withCheckedContinuation { continuation in
            QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { rep, _ in
                continuation.resume(returning: rep?.nsImage)
            }
        }
    }

    static func extractVideoDuration(for fileURL: URL) async -> TimeInterval? {
        let asset = AVURLAsset(url: fileURL)
        guard let duration = try? await asset.load(.duration) else { return nil }
        let seconds = CMTimeGetSeconds(duration)
        return seconds.isFinite && seconds > 0 ? seconds : nil
    }
}
