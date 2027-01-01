import CoreGraphics
import Foundation
import Observation

enum PromptScrollSpeedAdjustment {
    static let minimumSpeed = 0.5
    static let maximumSpeed = 8.0
    static let speedStep = 0.5

    static func isHorizontalSwipe(
        velocity: CGPoint,
        translation: CGPoint = .zero
    ) -> Bool {
        // Very slow drags can cross UIPanGestureRecognizer's movement
        // threshold while reporting almost no instantaneous velocity. Use
        // their accumulated translation only in that low-velocity case.
        let vector = max(abs(velocity.x), abs(velocity.y)) >= 24
            ? velocity
            : translation
        let horizontal = abs(vector.x)
        let vertical = abs(vector.y)
        return horizontal > vertical * 1.35
    }

    static func adjustedSpeed(
        startingSpeed: Double,
        horizontalTranslation: CGFloat,
        viewWidth: CGFloat
    ) -> Double {
        let effectiveWidth = max(160, Double(viewWidth))
        // A full-width swipe changes four words per second. The same gesture
        // therefore has a consistent feel in portrait and landscape.
        let delta = Double(horizontalTranslation) / effectiveWidth * 4
        let unsnapped = startingSpeed + delta
        let snapped = (unsnapped / speedStep).rounded() * speedStep
        return min(maximumSpeed, max(minimumSpeed, snapped))
    }
}

struct ScriptSegment: Identifiable {
    let id: Int
    let text: String
    let prompt: PromptScript
    var recordingURL: URL?
    var duration: TimeInterval?

    var isRecorded: Bool { recordingURL != nil }

    var previewText: String {
        let cleaned = text
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)
        return String(cleaned.prefix(18))
    }
}

enum SegmentFinishMode {
    case merge
    case separate
}

@Observable
@MainActor
final class PromptSessionController {
    let configuration: PromptSessionConfiguration
    private(set) var prompt: PromptScript
    let speechFollower: SpeechFollower
    let captureController: CaptureController

    private(set) var isPrepared = false
    private(set) var isPromptRunning = false
    private(set) var showsCamera: Bool
    private(set) var timerWordProgress: Double = 0
    private(set) var preparationMessage = "准备中…"
    private(set) var isUserScrolling = false
    private(set) var isSpeechReady = false
    private(set) var scrollSpeed: Double
    private(set) var isAdjustingScrollSpeed = false

    // Segment recording (record mode with >= 2 blank-line-separated parts).
    private(set) var segments: [ScriptSegment] = []
    private(set) var currentSegmentIndex = 0
    private(set) var isExportingSegments = false
    private(set) var segmentExportProgress: Double = 0
    private(set) var segmentMessage: String?
    private(set) var segmentErrorMessage: String?

    @ObservationIgnored private var progressTimer: Timer?
    @ObservationIgnored private var lastTickTime: TimeInterval?
    @ObservationIgnored private var wasRunningBeforeManualScroll = false
    @ObservationIgnored private var scrollSpeedAtGestureStart: Double
    @ObservationIgnored private var isShuttingDown = false

    init(configuration: PromptSessionConfiguration) {
        self.configuration = configuration
        let splitSegments = configuration.sessionMode == .record
            ? Self.splitScriptIntoSegments(configuration.script)
            : []
        let activeSegments = splitSegments.count >= 2 ? splitSegments : []
        segments = activeSegments
        prompt = activeSegments.first?.prompt ?? PromptScript(configuration.script)
        showsCamera = configuration.usesCamera
        let initialScrollSpeed = min(
            PromptScrollSpeedAdjustment.maximumSpeed,
            max(PromptScrollSpeedAdjustment.minimumSpeed, configuration.scrollSpeed)
        )
        scrollSpeed = initialScrollSpeed
        scrollSpeedAtGestureStart = initialScrollSpeed
        speechFollower = SpeechFollower()
        captureController = CaptureController()
        captureController.connectSpeechFollower(speechFollower)
    }

    var effectiveCharacterCount: Int {
        switch configuration.followMode {
        case .wordTracking:
            speechFollower.recognizedCharacterCount
        case .classic, .voiceActivated:
            prompt.characterOffset(forWordProgress: timerWordProgress)
        }
    }

    /// The fractional word position used by the two timer-driven modes.
    /// Keeping this value fractional is important: a character offset only
    /// changes in integer steps and cannot drive a genuinely smooth scroll.
    var continuousWordProgress: Double? {
        switch configuration.followMode {
        case .classic, .voiceActivated:
            timerWordProgress
        case .wordTracking:
            nil
        }
    }

    var progress: Double {
        guard prompt.characterCount > 0 else { return 0 }
        return min(1, Double(effectiveCharacterCount) / Double(prompt.characterCount))
    }

    var isFinished: Bool {
        prompt.characterCount > 0 && effectiveCharacterCount >= prompt.characterCount
    }

    var isSegmentMode: Bool { !segments.isEmpty }

    var currentSegment: ScriptSegment? {
        segments.indices.contains(currentSegmentIndex) ? segments[currentSegmentIndex] : nil
    }

    var recordedSegmentCount: Int { segments.filter(\.isRecorded).count }
    var unrecordedSegmentCount: Int { segments.count - recordedSegmentCount }
    var allSegmentsRecorded: Bool { isSegmentMode && unrecordedSegmentCount == 0 }

    var canRecord: Bool {
        isPrepared
            && captureController.recordingState == .idle
            && captureController.isCameraAvailable
            && captureController.isAudioAvailable
            && captureController.isPhotosAccessReady
            && !captureController.isSwitchingCamera
            && !captureController.canRetrySave
            && !isExportingSegments
            && !(isSegmentMode && (currentSegment?.isRecorded ?? false))
            && canStartPrompt
    }

    var canStartPrompt: Bool {
        isPrepared
            && (configuration.followMode != .wordTracking || isSpeechReady)
            && (!configuration.requiresAudioCapture || captureController.isAudioAvailable)
    }

    var canAdjustScrollSpeed: Bool {
        configuration.followMode == .classic || configuration.followMode == .voiceActivated
    }

    var errorMessage: String? {
        captureController.errorMessage ?? speechFollower.errorMessage ?? segmentErrorMessage
    }

    var statusText: String {
        if isExportingSegments {
            return "正在导出保存… \(Int(segmentExportProgress * 100))%"
        }
        if captureController.isSaving { return "正在保存到相册…" }
        if captureController.recordingState == .starting { return "正在准备录制…" }
        if captureController.recordingState == .stopping { return "正在结束录制…" }
        if captureController.isActivelyRecording {
            return Self.durationString(captureController.elapsedRecordingTime)
        }
        if !isPrepared { return preparationMessage }
        if isFinished { return "稿子读完了" }
        if !isPromptRunning {
            if configuration.sessionMode == .record {
                if captureController.canRetrySave { return "录制待保存" }
                if allSegmentsRecorded { return "全部段落已录完，点完成保存" }
                if isSegmentMode, currentSegment?.isRecorded == true {
                    return "本段已录，可重录或去下一段"
                }
                return canRecord ? "可以开始录制" : "录制不可用"
            }
            return "已暂停"
        }
        switch configuration.followMode {
        case .classic:
            return "自动滚动中"
        case .voiceActivated:
            return speechFollower.isSpeaking ? "正在跟随你的声音" : "等待你开口"
        case .wordTracking:
            return speechFollower.isStarting ? "正在启动语音识别…" : "正在跟随你的朗读"
        }
    }

    func prepare() async {
        guard !isPrepared else { return }
        preparationMessage = "正在准备语音识别…"
        let speechReady = await speechFollower.prepare(
            source: prompt,
            mode: configuration.followMode,
            localeIdentifier: configuration.speechLocaleIdentifier
        )

        preparationMessage = showsCamera ? "正在准备相机…" : "正在准备麦克风…"
        let captureReady = await captureController.prepare(
            cameraEnabled: showsCamera,
            audioEnabled: configuration.requiresAudioCapture,
            audioAnalysisEnabled: configuration.audioAnalysisEnabled,
            cameraRequired: configuration.sessionMode == .record
        )
        if configuration.sessionMode == .record, captureReady {
            preparationMessage = "正在准备相册…"
            _ = await captureController.preparePhotosAccessForRecording()
        }
        guard !Task.isCancelled else { return }
        isSpeechReady = speechReady
        isPrepared = true
        startProgressTimer()

        guard configuration.sessionMode == .read else {
            isPromptRunning = false
            return
        }

        if canStartPrompt {
            startPrompt()
        } else {
            isPromptRunning = false
        }
    }

    func toggleReadPause() {
        isPromptRunning ? pausePrompt() : startPrompt()
    }

    func toggleRecording() async {
        guard configuration.sessionMode == .record else { return }
        if captureController.isRecording {
            captureController.stopRecording()
            pausePrompt()
        } else {
            guard canRecord else { return }
            if isSegmentMode {
                let segmentIndex = currentSegmentIndex
                segmentMessage = nil
                segmentErrorMessage = nil
                captureController.onRecordingFinished = { [weak self] url, duration in
                    Task { @MainActor [weak self] in
                        await self?.handleSegmentFinished(
                            index: segmentIndex,
                            url: url,
                            duration: duration
                        )
                    }
                }
            }
            let started = await captureController.startRecording()
            if started {
                startPrompt()
            } else if isSegmentMode {
                captureController.onRecordingFinished = nil
            }
        }
    }

    // MARK: - Segment recording

    static func splitScriptIntoSegments(_ script: String) -> [ScriptSegment] {
        var groups: [[String]] = []
        var current: [String] = []
        for line in script.components(separatedBy: "\n") {
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                if !current.isEmpty {
                    groups.append(current)
                    current = []
                }
            } else {
                current.append(line)
            }
        }
        if !current.isEmpty { groups.append(current) }
        return groups.enumerated().map { index, lines in
            let text = lines.joined(separator: "\n")
            return ScriptSegment(id: index, text: text, prompt: PromptScript(text))
        }
    }

    func goToSegment(_ index: Int) async {
        guard isSegmentMode,
              segments.indices.contains(index),
              !captureController.isRecording,
              !isExportingSegments else { return }
        await activateSegment(index)
    }

    func goToPreviousSegment() async {
        await goToSegment(currentSegmentIndex - 1)
    }

    func goToNextSegment() async {
        await goToSegment(currentSegmentIndex + 1)
    }

    func reRecordCurrentSegment() async {
        guard isSegmentMode, !isExportingSegments else { return }
        let index = currentSegmentIndex
        if captureController.isRecording {
            captureController.discardCurrentRecording()
            pausePrompt()
            let deadline = Date().addingTimeInterval(5)
            while (captureController.isRecording || captureController.isSaving),
                  Date() < deadline {
                try? await Task.sleep(for: .milliseconds(80))
            }
        } else if let url = segments[index].recordingURL {
            try? FileManager.default.removeItem(at: url)
            segments[index].recordingURL = nil
            segments[index].duration = nil
        }
        guard !isShuttingDown else { return }
        await activateSegment(index)
        segmentMessage = "已回到第 \(index + 1) 段开头"
    }

    func finishSegments(mode: SegmentFinishMode) async {
        guard isSegmentMode, !isExportingSegments, !captureController.isRecording else { return }
        let recorded = segments.filter(\.isRecorded)
        guard !recorded.isEmpty else {
            segmentErrorMessage = "还没有录好的段落。"
            return
        }
        isExportingSegments = true
        segmentExportProgress = 0
        segmentErrorMessage = nil
        segmentMessage = nil
        defer { isExportingSegments = false }

        switch mode {
        case .merge:
            do {
                let mergedURL = try await SegmentVideoMerger.merge(
                    segmentURLs: recorded.compactMap(\.recordingURL)
                ) { [weak self] progress in
                    self?.segmentExportProgress = progress
                }
                let saved = await captureController.saveFinishedVideo(
                    at: mergedURL,
                    message: "已合并保存到相册"
                )
                try? FileManager.default.removeItem(at: mergedURL)
                if saved {
                    clearRecordedSegments()
                    segmentMessage = "已合并保存到相册"
                } else {
                    segmentErrorMessage =
                        "\(captureController.errorMessage ?? "保存到相册失败。")段落已保留，可重试。"
                }
            } catch {
                segmentErrorMessage = "\(error.localizedDescription)段落已保留，可重试。"
            }
        case .separate:
            var savedCount = 0
            for segment in recorded {
                guard let url = segment.recordingURL else { continue }
                let saved = await captureController.saveFinishedVideo(
                    at: url,
                    message: "已分段保存到相册"
                )
                guard saved else { break }
                try? FileManager.default.removeItem(at: url)
                if segments.indices.contains(segment.id) {
                    segments[segment.id].recordingURL = nil
                    segments[segment.id].duration = nil
                }
                savedCount += 1
                segmentExportProgress = Double(savedCount) / Double(recorded.count)
            }
            if savedCount == recorded.count {
                segmentMessage = "已分段保存到相册（共 \(savedCount) 段）"
            } else {
                segmentErrorMessage =
                    "已保存 \(savedCount)/\(recorded.count) 段，其余段落已保留，可重试。"
            }
        }
    }

    private func clearRecordedSegments() {
        for index in segments.indices {
            if let url = segments[index].recordingURL {
                try? FileManager.default.removeItem(at: url)
            }
            segments[index].recordingURL = nil
            segments[index].duration = nil
        }
    }

    private func handleSegmentFinished(index: Int, url: URL, duration: TimeInterval) async {
        guard segments.indices.contains(index) else { return }
        var storedURL = url
        if let directory = try? CaptureController.segmentRecordingsDirectory() {
            let destination = directory
                .appendingPathComponent("Textream-segment-\(index + 1)-\(UUID().uuidString)")
                .appendingPathExtension("mov")
            if (try? FileManager.default.moveItem(at: url, to: destination)) != nil {
                storedURL = destination
            }
        }
        segments[index].recordingURL = storedURL
        segments[index].duration = duration
        // Leaving the session keeps segment files in the pending folder.
        guard !isShuttingDown else { return }

        let nextUnrecorded = ((index + 1)..<segments.count).first { !segments[$0].isRecorded }
            ?? (0..<index).first { !segments[$0].isRecorded }
        if let nextUnrecorded {
            await activateSegment(nextUnrecorded)
            segmentMessage = "第 \(index + 1) 段已录好"
        } else {
            await activateSegment(index)
            segmentMessage = "全部 \(segments.count) 段已录完，点完成保存"
        }
    }

    private func activateSegment(_ index: Int) async {
        guard segments.indices.contains(index) else { return }
        pausePrompt()
        currentSegmentIndex = index
        prompt = segments[index].prompt
        timerWordProgress = 0
        segmentMessage = nil
        segmentErrorMessage = nil
        isSpeechReady = false
        let ready = await speechFollower.prepare(
            source: prompt,
            mode: configuration.followMode,
            localeIdentifier: configuration.speechLocaleIdentifier
        )
        isSpeechReady = ready
    }

    func retrySaving() async {
        await captureController.retrySaving()
    }

    func discardPendingRecording() {
        captureController.discardPendingRecording()
    }

    func switchCamera() {
        captureController.switchCamera()
    }

    func toggleCameraVisibility() async {
        guard configuration.sessionMode == .read, !captureController.isRecording else { return }
        showsCamera.toggle()
        _ = await captureController.prepare(
            cameraEnabled: showsCamera,
            audioEnabled: configuration.requiresAudioCapture,
            audioAnalysisEnabled: configuration.audioAnalysisEnabled
        )
    }

    func beginManualScroll() {
        guard !isUserScrolling else { return }
        wasRunningBeforeManualScroll = isPromptRunning
        isUserScrolling = true
    }

    func finishManualScroll(at characterOffset: Int) {
        let clamped = max(0, min(characterOffset, prompt.characterCount))
        switch configuration.followMode {
        case .wordTracking:
            speechFollower.jump(to: clamped)
        case .classic, .voiceActivated:
            timerWordProgress = prompt.wordProgress(forCharacterOffset: clamped)
        }
        isUserScrolling = false
        if wasRunningBeforeManualScroll { lastTickTime = ProcessInfo.processInfo.systemUptime }
    }

    func jump(to characterOffset: Int) {
        finishManualScroll(at: characterOffset)
    }

    func beginScrollSpeedAdjustment() {
        guard canAdjustScrollSpeed else { return }
        scrollSpeedAtGestureStart = scrollSpeed
        isAdjustingScrollSpeed = true
    }

    func updateScrollSpeedAdjustment(horizontalTranslation: CGFloat, viewWidth: CGFloat) {
        guard isAdjustingScrollSpeed, canAdjustScrollSpeed else { return }
        scrollSpeed = PromptScrollSpeedAdjustment.adjustedSpeed(
            startingSpeed: scrollSpeedAtGestureStart,
            horizontalTranslation: horizontalTranslation,
            viewWidth: viewWidth
        )
    }

    func setScrollSpeed(_ speed: Double) {
        scrollSpeed = min(
            PromptScrollSpeedAdjustment.maximumSpeed,
            max(PromptScrollSpeedAdjustment.minimumSpeed, speed)
        )
        scrollSpeedAtGestureStart = scrollSpeed
    }

    func finishScrollSpeedAdjustment() {
        isAdjustingScrollSpeed = false
    }

    func handleSceneBecameInactive() {
        if captureController.isRecording { captureController.stopRecording() }
        finishScrollSpeedAdjustment()
        pausePrompt()
    }

    func finish() async {
        isShuttingDown = true
        if captureController.isRecording { captureController.stopRecording() }
        let deadline = Date().addingTimeInterval(12)
        while (captureController.isRecording || captureController.isSaving), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        shutdown()
    }

    func shutdown() {
        isShuttingDown = true
        progressTimer?.invalidate()
        progressTimer = nil
        speechFollower.stop()
        captureController.stopSession()
        isAdjustingScrollSpeed = false
        isPromptRunning = false
    }

    private func startPrompt() {
        guard canStartPrompt, !isFinished else { return }
        isPromptRunning = true
        lastTickTime = ProcessInfo.processInfo.systemUptime
        switch configuration.followMode {
        case .classic:
            break
        case .wordTracking, .voiceActivated:
            if speechFollower.isListening {
                speechFollower.resume()
            } else {
                speechFollower.start()
            }
        }
    }

    private func pausePrompt() {
        isPromptRunning = false
        lastTickTime = nil
        if configuration.followMode != .classic { speechFollower.pause() }
    }

    private func startProgressTimer() {
        progressTimer?.invalidate()
        lastTickTime = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.tick() }
        }
        progressTimer = timer
        // A scheduled timer uses the default run-loop mode and pauses while
        // UIKit is tracking touches. The prompter must continue advancing while
        // controls are held or the user is interacting with the camera UI.
        RunLoop.main.add(timer, forMode: .common)
    }

    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        defer { lastTickTime = now }
        guard isPromptRunning, !isUserScrolling, !isFinished else { return }
        let elapsed = min(0.25, max(0, now - (lastTickTime ?? now)))
        switch configuration.followMode {
        case .classic:
            timerWordProgress = min(
                Double(prompt.words.count),
                timerWordProgress + scrollSpeed * elapsed
            )
        case .voiceActivated:
            if speechFollower.isListening && speechFollower.isSpeaking {
                timerWordProgress = min(
                    Double(prompt.words.count),
                    timerWordProgress + scrollSpeed * elapsed
                )
            }
        case .wordTracking:
            break
        }
    }

    static func durationString(_ duration: TimeInterval) -> String {
        let seconds = max(0, Int(duration.rounded(.down)))
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
}
