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

        // Freshly recorded segment movies report indefinite duration
        // (asset/track both nan), so first re-export each segment to a
        // normalized movie whose duration is readable, then merge those.
        var normalizedURLs: [URL] = []
        defer { normalizedURLs.forEach { try? FileManager.default.removeItem(at: $0) } }
        var effectiveURLs: [URL] = []
        for url in segmentURLs {
            if let normalized = try? await normalizeSegment(at: url) {
                normalizedURLs.append(normalized)
                effectiveURLs.append(normalized)
            } else {
                effectiveURLs.append(url)
            }
        }
        let segmentURLs = effectiveURLs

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
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw SegmentMergeError.exportFailed("段落文件不存在：\(url.lastPathComponent)")
            }
            let asset = AVURLAsset(
                url: url,
                options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]
            )
            let videoTracks = try await asset.loadTracks(withMediaType: .video)
            guard let videoTrack = videoTracks.first else {
                throw SegmentMergeError.missingVideoTrack
            }
            // Track timeRange duration can be indefinite for freshly recorded
            // .mov files; the asset duration is reliable.
            let assetDuration = try await asset.load(.duration)
            let trackRange = try await videoTrack.load(.timeRange)
            var duration = assetDuration
            if !duration.isNumeric || duration <= .zero {
                duration = trackRange.duration
            }
            guard duration.isNumeric, duration > .zero else {
                throw SegmentMergeError.exportFailed(
                    "读不到段落时长（asset=\(assetDuration.seconds)，track=\(trackRange.duration.seconds)）。"
                )
            }
            if trackRange.duration.isNumeric, trackRange.duration > .zero {
                duration = min(duration, trackRange.duration)
            }
            let insertStart = trackRange.start.isNumeric ? trackRange.start : .zero
            try compositionVideoTrack.insertTimeRange(
                CMTimeRange(start: insertStart, duration: duration),
                of: videoTrack,
                at: cursor
            )
            if isFirstSegment {
                compositionVideoTrack.preferredTransform =
                    try await videoTrack.load(.preferredTransform)
                isFirstSegment = false
            }
            if let compositionAudioTrack {
                let audioTracks = try await asset.loadTracks(withMediaType: .audio)
                if let audioTrack = audioTracks.first {
                    let audioRange = try await audioTrack.load(.timeRange)
                    var audioDuration = duration
                    if audioRange.duration.isNumeric, audioRange.duration > .zero {
                        audioDuration = min(duration, audioRange.duration)
                    }
                    let audioStart = audioRange.start.isNumeric ? audioRange.start : .zero
                    try compositionAudioTrack.insertTimeRange(
                        CMTimeRange(start: audioStart, duration: audioDuration),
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

        exportSession.exportAsynchronously {}
        while exportSession.status == .waiting || exportSession.status == .exporting {
            await onProgress(Double(exportSession.progress))
            try? await Task.sleep(for: .milliseconds(200))
        }
        guard exportSession.status == .completed else {
            throw SegmentMergeError.exportFailed(
                exportSession.error?.localizedDescription ?? "导出未完成。"
            )
        }
        await onProgress(1)
        return outputURL
    }

    /// Re-exports one segment so its container carries a finite duration.
    private nonisolated static func normalizeSegment(at url: URL) async throws -> URL {
        let asset = AVURLAsset(
            url: url,
            options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]
        )
        let outputURL = try CaptureController.segmentRecordingsDirectory()
            .appendingPathComponent("Textream-normalized-\(UUID().uuidString)")
            .appendingPathExtension("mov")
        guard let exportSession = AVAssetExportSession(
            asset: asset,
            presetName: AVAssetExportPresetPassthrough
        ) else {
            throw SegmentMergeError.exportFailed("无法创建段落导出任务。")
        }
        exportSession.outputURL = outputURL
        exportSession.outputFileType = .mov
        exportSession.exportAsynchronously {}
        while exportSession.status == .waiting || exportSession.status == .exporting {
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard exportSession.status == .completed else {
            try? FileManager.default.removeItem(at: outputURL)
            throw SegmentMergeError.exportFailed(
                exportSession.error?.localizedDescription ?? "段落导出未完成。"
            )
        }
        return outputURL
    }
}
