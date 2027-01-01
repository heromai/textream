@preconcurrency import AVFoundation
import Foundation

enum SegmentMergeError: LocalizedError {
    case noSegments
    case missingVideoTrack
    case exportFailed(String)

    var errorDescription: String? {
        switch self {
        case .noSegments:
            "没有可合并的段落。"
        case .missingVideoTrack:
            "某段视频缺少画面轨，无法合并。"
        case .exportFailed(let detail):
            "合并失败：\(detail)"
        }
    }
}

/// Concatenates segment recordings into one movie, in order.
enum SegmentVideoMerger {
    nonisolated static func merge(
        segmentURLs: [URL],
        onProgress: @escaping @MainActor (Double) -> Void
    ) async throws -> URL {
        guard !segmentURLs.isEmpty else { throw SegmentMergeError.noSegments }

        let composition = AVMutableComposition()
        guard let compositionVideoTrack = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw SegmentMergeError.missingVideoTrack
        }
        let compositionAudioTrack = composition.addMutableTrack(
            withMediaType: .audio,
            preferredTrackID: kCMPersistentTrackID_Invalid
        )

        var cursor = CMTime.zero
        var isFirstSegment = true
        for url in segmentURLs {
            let asset = AVURLAsset(url: url)
            let videoTracks = try await asset.loadTracks(withMediaType: .video)
            guard let videoTrack = videoTracks.first else {
                throw SegmentMergeError.missingVideoTrack
            }
            let duration = try await videoTrack.load(.timeRange).duration
            guard duration.isNumeric, duration > .zero else { continue }
            let timeRange = CMTimeRange(start: .zero, duration: duration)

            try compositionVideoTrack.insertTimeRange(timeRange, of: videoTrack, at: cursor)
            if isFirstSegment {
                compositionVideoTrack.preferredTransform =
                    try await videoTrack.load(.preferredTransform)
                isFirstSegment = false
            }

            if let compositionAudioTrack {
                let audioTracks = try await asset.loadTracks(withMediaType: .audio)
                if let audioTrack = audioTracks.first {
                    let audioDuration = try await audioTrack.load(.timeRange).duration
                    let audioRange = CMTimeRange(
                        start: .zero,
                        duration: min(duration, audioDuration)
                    )
                    try compositionAudioTrack.insertTimeRange(
                        audioRange,
                        of: audioTrack,
                        at: cursor
                    )
                }
            }
            cursor = cursor + duration
        }
        guard cursor > .zero else { throw SegmentMergeError.noSegments }

        let outputURL = try CaptureController.segmentRecordingsDirectory()
            .appendingPathComponent("Textream-merged-\(UUID().uuidString)")
            .appendingPathExtension("mov")

        guard let exportSession = AVAssetExportSession(
            asset: composition,
            presetName: AVAssetExportPresetHighestQuality
        ) else {
            throw SegmentMergeError.exportFailed("无法创建导出任务。")
        }
        exportSession.outputURL = outputURL
        exportSession.outputFileType = .mov
        exportSession.shouldOptimizeForNetworkUse = false

        let progressTask = Task {
            while !Task.isCancelled {
                await onProgress(Double(exportSession.progress))
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        defer { progressTask.cancel() }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            exportSession.exportAsynchronously {
                switch exportSession.status {
                case .completed:
                    continuation.resume()
                case .cancelled:
                    continuation.resume(
                        throwing: SegmentMergeError.exportFailed("导出已取消。")
                    )
                default:
                    continuation.resume(
                        throwing: SegmentMergeError.exportFailed(
                            exportSession.error?.localizedDescription ?? "导出未完成。"
                        )
                    )
                }
            }
        }
        await onProgress(1)
        return outputURL
    }
}
