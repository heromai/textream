@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import Observation
import Photos
import UIKit

private final class SavedAssetIdentifier: @unchecked Sendable {
    private let lock = NSLock()
    nonisolated(unsafe) private var storedValue: String?

    nonisolated var value: String? {
        get { lock.withLock { storedValue } }
        set { lock.withLock { storedValue = newValue } }
    }
}

final class AudioLevelCoalescer: @unchecked Sendable {
    private let lock = NSLock()
    nonisolated(unsafe) private var maximumLevel: CGFloat = 0
    nonisolated(unsafe) private var lastPublicationTime = -TimeInterval.infinity

    nonisolated func levelToPublish(_ level: CGFloat, at timestamp: TimeInterval) -> CGFloat? {
        lock.withLock {
            maximumLevel = max(maximumLevel, level)
            guard timestamp - lastPublicationTime >= 1.0 / 15.0 else { return nil }
            lastPublicationTime = timestamp
            defer { maximumLevel = 0 }
            return maximumLevel
        }
    }
}

enum CaptureRecordingState: Equatable {
    case idle
    case starting
    case recording
    case stopping
    case saving

    /// A recording owns an additional idle-timer lease while media capture is
    /// actively starting or running. It shares the process-wide coordinator
    /// with the fullscreen prompter, so overlapping owners restore safely.
    var preventsIdleSleep: Bool {
        self == .starting || self == .recording
    }
}

/// User-selectable recording resolution (720P / 1080P), persisted across
/// launches. Applied by picking a matching device format; see
/// `applyVideoResolution(_:to:session:)`.
enum CaptureVideoResolution: Int, CaseIterable, Identifiable, Hashable {
    case p720 = 720
    case p1080 = 1080

    var id: Int { rawValue }
    var label: String { "\(rawValue)P" }

    nonisolated var dimensions: (width: Int32, height: Int32) {
        switch self {
        case .p720: (1280, 720)
        case .p1080: (1920, 1080)
        }
    }

    /// Session preset used when no device format matches `dimensions`.
    nonisolated var fallbackPreset: AVCaptureSession.Preset {
        switch self {
        case .p720: .hd1280x720
        case .p1080: .high
        }
    }

    static let defaultsKey = "ios.captureVideoResolution"

    static func load(from defaults: UserDefaults = .standard) -> CaptureVideoResolution {
        CaptureVideoResolution(rawValue: defaults.integer(forKey: defaultsKey)) ?? .p1080
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.defaultsKey)
    }
}

enum CaptureIssue: LocalizedError {
    case cameraPermissionDenied
    case microphonePermissionDenied
    case cameraUnavailable
    case microphoneUnavailable
    case configurationFailed(String)
    case recordingUnavailable
    case photosPermissionDenied
    case saveFailed(String)

    var errorDescription: String? {
        switch self {
        case .cameraPermissionDenied:
            "Textream 的相机权限已关闭。"
        case .microphonePermissionDenied:
            "Textream 的麦克风权限已关闭。"
        case .cameraUnavailable:
            "此设备上没有可用的相机。"
        case .microphoneUnavailable:
            "此设备上没有可用的麦克风。"
        case .configurationFailed(let detail):
            "相机设置失败：\(detail)"
        case .recordingUnavailable:
            "视频录制不可用。"
        case .photosPermissionDenied:
            "需要相册权限才能保存这段视频。"
        case .saveFailed(let detail):
            "无法保存视频：\(detail)"
        }
    }
}

@Observable
@MainActor
final class CaptureController: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate,
    AVCaptureFileOutputRecordingDelegate, @unchecked Sendable
{
    private(set) var isSessionRunning = false
    private(set) var isCameraAvailable = false
    private(set) var isAudioAvailable = false
    private(set) var recordingState: CaptureRecordingState = .idle {
        didSet {
            idleTimerCoordinator.update(
                isActive: recordingState.preventsIdleSleep,
                owner: recordingIdleTimerOwner
            )
        }
    }
    private(set) var cameraPosition: AVCaptureDevice.Position = .front
    private(set) var activeVideoDevice: AVCaptureDevice?
    private(set) var elapsedRecordingTime: TimeInterval = 0
    private(set) var lastSavedMessage: String?
    private(set) var errorMessage: String?
    private(set) var isInterrupted = false
    private(set) var failedRecordingURL: URL?
    private(set) var isPhotosAccessReady = false
    private(set) var lastSavedRecording: SavedRecording?
    private(set) var isSwitchingCamera = false
    private(set) var isAudioAnalysisEnabled = false
    private(set) var videoResolution = CaptureVideoResolution.load()
    private(set) var isApplyingVideoResolution = false

    @ObservationIgnored let savedRecordingsStore = SavedRecordingsStore()

    var isRecording: Bool {
        switch recordingState {
        case .starting, .recording, .stopping: true
        case .idle, .saving: false
        }
    }

    var isActivelyRecording: Bool {
        recordingState == .recording || recordingState == .stopping
    }

    var isSaving: Bool { recordingState == .saving }
    var canRetrySave: Bool { failedRecordingURL != nil && recordingState == .idle }

    @ObservationIgnored nonisolated let session = AVCaptureSession()
    @ObservationIgnored nonisolated private let sessionQueue = DispatchQueue(
        label: "dev.fka.textream.ios.capture.session",
        qos: .userInitiated
    )
    @ObservationIgnored nonisolated private let sampleQueue = DispatchQueue(
        label: "dev.fka.textream.ios.capture.samples",
        qos: .userInitiated
    )
    @ObservationIgnored nonisolated(unsafe) private let movieOutput = AVCaptureMovieFileOutput()
    @ObservationIgnored nonisolated(unsafe) private let audioDataOutput = AVCaptureAudioDataOutput()
    @ObservationIgnored nonisolated(unsafe) private var videoInput: AVCaptureDeviceInput?
    @ObservationIgnored nonisolated(unsafe) private var audioInput: AVCaptureDeviceInput?
    @ObservationIgnored nonisolated(unsafe) private var captureRotationAngle: CGFloat = 90
    @ObservationIgnored nonisolated(unsafe) private weak var speechFollower: SpeechFollower?
    @ObservationIgnored nonisolated private let audioLevelCoalescer = AudioLevelCoalescer()
    @ObservationIgnored private var elapsedTimer: Timer?
    @ObservationIgnored private var recordingStartedAt: Date?
    @ObservationIgnored private var notificationTokens: [NSObjectProtocol] = []
    /// Name of the microphone currently feeding the session, for the UI.
    private(set) var activeMicrophoneName: String?
    @ObservationIgnored private var configurationGeneration = 0
    /// Last `prepare(...)` parameters, so a resolution change can
    /// reconfigure the session exactly as it was prepared.
    @ObservationIgnored private var preparedCameraEnabled = false
    @ObservationIgnored private var preparedAudioEnabled = false
    @ObservationIgnored private var preparedAudioAnalysisEnabled = false
    @ObservationIgnored private var stopRequested = false
    @ObservationIgnored private var recordingAttemptURL: URL?
    /// When set before `startRecording()`, the finished file is handed to
    /// this closure instead of being saved to Photos (segment recording).
    @ObservationIgnored var onRecordingFinished: ((URL, TimeInterval) -> Void)?
    @ObservationIgnored private var discardNextRecording = false
    @ObservationIgnored private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private let idleTimerCoordinator = PromptSessionIdleTimerCoordinator.shared
    @ObservationIgnored private let recordingIdleTimerOwner = UUID()

    override init() {
        super.init()
        failedRecordingURL = Self.recoverablePendingRecordingURL()
        installSessionObservers()
    }

    deinit {
        for token in notificationTokens { NotificationCenter.default.removeObserver(token) }
    }

    func connectSpeechFollower(_ follower: SpeechFollower) {
        speechFollower = follower
    }

    @discardableResult
    func prepare(
        cameraEnabled: Bool,
        audioEnabled: Bool,
        audioAnalysisEnabled: Bool,
        cameraRequired: Bool = false
    ) async -> Bool {
        preparedCameraEnabled = cameraEnabled
        preparedAudioEnabled = audioEnabled
        preparedAudioAnalysisEnabled = audioAnalysisEnabled
        configurationGeneration &+= 1
        let generation = configurationGeneration
        errorMessage = nil
        lastSavedMessage = nil

        var mayUseCamera = cameraEnabled
        var mayUseAudio = audioEnabled
        var mayAnalyzeAudio = Self.shouldInstallAudioAnalysisOutput(
            audioEnabled: audioEnabled,
            audioAnalysisEnabled: audioAnalysisEnabled
        )

        if !cameraEnabled, !audioEnabled {
            return await disableCaptureSession(generation: generation)
        }

        if cameraEnabled {
            let cameraExists = Self.cameraDevice(position: cameraPosition) != nil
                || Self.cameraDevice(position: cameraPosition == .front ? .back : .front) != nil
            if cameraExists {
                let granted = await Self.requestCaptureAccess(for: .video)
                guard generation == configurationGeneration, !Task.isCancelled else { return false }
                if !granted {
                    errorMessage = CaptureIssue.cameraPermissionDenied.localizedDescription
                    mayUseCamera = false
                }
            } else {
                errorMessage = CaptureIssue.cameraUnavailable.localizedDescription
                mayUseCamera = false
            }
        }

        if cameraRequired, !mayUseCamera {
            _ = await disableCaptureSession(generation: generation)
            return false
        }

        if audioEnabled {
            guard AVCaptureDevice.default(for: .audio) != nil else {
                errorMessage = CaptureIssue.microphoneUnavailable.localizedDescription
                mayUseAudio = false
                _ = await configureAndStart(
                    cameraEnabled: mayUseCamera,
                    audioEnabled: false,
                    audioAnalysisEnabled: false,
                    generation: generation
                )
                return false
            }
            let granted = await Self.requestCaptureAccess(for: .audio)
            guard generation == configurationGeneration, !Task.isCancelled else { return false }
            if !granted {
                errorMessage = CaptureIssue.microphonePermissionDenied.localizedDescription
                mayUseAudio = false
                mayAnalyzeAudio = false
            }
        }

        guard generation == configurationGeneration, !Task.isCancelled else { return false }
        // Remember the effective (post-permission) parameters for later
        // resolution-change reconfigures.
        preparedCameraEnabled = mayUseCamera
        preparedAudioEnabled = mayUseAudio
        preparedAudioAnalysisEnabled = mayAnalyzeAudio
        let configured = await configureAndStart(
            cameraEnabled: mayUseCamera,
            audioEnabled: mayUseAudio,
            audioAnalysisEnabled: mayAnalyzeAudio,
            generation: generation
        )
        return configured
            && (!cameraEnabled || isCameraAvailable)
            && (!audioEnabled || isAudioAvailable)
    }

    func stopSession() {
        configurationGeneration &+= 1
        if isRecording { stopRecording() }
        idleTimerCoordinator.release(owner: recordingIdleTimerOwner)
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.session.isRunning { self.session.stopRunning() }
            Task { @MainActor [weak self] in self?.isSessionRunning = false }
        }
    }

    func preparePhotosAccessForRecording() async -> Bool {
        let ready = await requestPhotosAddPermission()
        guard !Task.isCancelled else { return false }
        isPhotosAccessReady = ready
        if !ready { errorMessage = CaptureIssue.photosPermissionDenied.localizedDescription }
        return ready
    }

    /// Persists the chosen resolution and, when a camera session is live,
    /// reconfigures it so the new format takes effect immediately.
    /// Recording must be idle; the UI disables the picker while recording.
    func setVideoResolution(_ resolution: CaptureVideoResolution) async {
        guard resolution != videoResolution,
              recordingState == .idle,
              !isSwitchingCamera,
              !isApplyingVideoResolution else { return }
        videoResolution = resolution
        resolution.save()
        guard preparedCameraEnabled, isSessionRunning else { return }
        isApplyingVideoResolution = true
        defer { isApplyingVideoResolution = false }
        configurationGeneration &+= 1
        _ = await configureAndStart(
            cameraEnabled: preparedCameraEnabled,
            audioEnabled: preparedAudioEnabled,
            audioAnalysisEnabled: preparedAudioAnalysisEnabled,
            generation: configurationGeneration
        )
    }

    func switchCamera() {
        guard recordingState == .idle, isCameraAvailable, !isSwitchingCamera,
              !isApplyingVideoResolution else { return }
        isSwitchingCamera = true
        let target: AVCaptureDevice.Position = cameraPosition == .front ? .back : .front
        let resolution = videoResolution
        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard let device = Self.cameraDevice(position: target),
                  let newInput = try? AVCaptureDeviceInput(device: device) else {
                Task { @MainActor [weak self] in self?.isSwitchingCamera = false }
                return
            }

            self.session.beginConfiguration()
            let previousInput = self.videoInput
            if let previousInput { self.session.removeInput(previousInput) }
            if self.session.canAddInput(newInput) {
                self.session.addInput(newInput)
                self.videoInput = newInput
                Self.applyVideoResolution(resolution, to: device, session: self.session)
                self.applyMovieConnectionSettings()
                self.session.commitConfiguration()
                Task { @MainActor [weak self] in
                    self?.cameraPosition = target
                    self?.activeVideoDevice = device
                    self?.isSwitchingCamera = false
                }
            } else {
                if let previousInput, self.session.canAddInput(previousInput) {
                    self.session.addInput(previousInput)
                    Self.applyVideoResolution(
                        resolution,
                        to: previousInput.device,
                        session: self.session
                    )
                }
                self.session.commitConfiguration()
                Task { @MainActor [weak self] in self?.isSwitchingCamera = false }
            }
        }
    }

    func setCaptureRotationAngle(_ angle: CGFloat) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.captureRotationAngle = angle
            if Self.shouldApplyCaptureRotationImmediately(isRecording: self.movieOutput.isRecording) {
                self.applyMovieConnectionSettings()
            }
        }
    }

    func startRecording() async -> Bool {
        guard isCameraAvailable,
              isAudioAvailable,
              isSessionRunning,
              !isSwitchingCamera,
              isPhotosAccessReady,
              recordingState == .idle,
              failedRecordingURL == nil else {
            errorMessage = CaptureIssue.recordingUnavailable.localizedDescription
            return false
        }
        let url: URL
        do {
            url = try Self.makePendingRecordingURL()
        } catch {
            errorMessage = CaptureIssue.recordingUnavailable.localizedDescription + " \(error.localizedDescription)"
            return false
        }
        errorMessage = nil
        lastSavedMessage = nil
        stopRequested = false
        recordingAttemptURL = url
        recordingState = .starting

        sessionQueue.async { [weak self, url] in
            guard let self,
                  self.session.isRunning,
                  self.movieOutput.connection(with: .video) != nil else {
                Task { @MainActor [weak self, url] in
                    self?.failRecordingStart(
                        for: url,
                        message: CaptureIssue.recordingUnavailable.localizedDescription
                    )
                }
                return
            }
            self.applyMovieConnectionSettings()
            self.movieOutput.startRecording(to: url, recordingDelegate: self)
        }

        let deadline = Date().addingTimeInterval(5)
        while recordingState == .starting, Date() < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(40))
        }
        if Task.isCancelled {
            stopRecording()
            return false
        }
        if recordingState == .starting {
            errorMessage = CaptureIssue.recordingUnavailable.localizedDescription
            stopRecording()
            return false
        }
        return recordingState == .recording
    }

    func stopRecording() {
        guard recordingState == .starting || recordingState == .recording else { return }
        let wasStarting = recordingState == .starting
        let attemptURL = recordingAttemptURL
        stopRequested = true
        beginBackgroundTaskIfNeeded()
        recordingState = .stopping
        sessionQueue.async { [weak self] in
            guard let self, self.movieOutput.isRecording else { return }
            self.movieOutput.stopRecording()
        }
        if wasStarting, let attemptURL {
            scheduleStartingStopFailsafe(for: attemptURL)
        }
    }

    /// Stops the in-progress recording and deletes its file on finish
    /// instead of saving or handing it back (re-record current segment).
    func discardCurrentRecording() {
        guard isRecording else { return }
        discardNextRecording = true
        onRecordingFinished = nil
        stopRecording()
    }

    func retrySaving() async {
        guard recordingState == .idle, let failedRecordingURL else { return }
        recordingState = .saving
        errorMessage = nil
        beginBackgroundTaskIfNeeded()
        await persistRecording(at: failedRecordingURL)
    }

    func discardPendingRecording() {
        guard recordingState == .idle, let failedRecordingURL else { return }
        do {
            try FileManager.default.removeItem(at: failedRecordingURL)
            self.failedRecordingURL = nil
            errorMessage = nil
        } catch {
            errorMessage = "无法删除待保存的录制：\(error.localizedDescription)"
        }
    }

    nonisolated func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard output === audioDataOutput else { return }
        speechFollower?.consumeAudioSampleBuffer(sampleBuffer)

        let level = AudioSampleLevelMeter.normalizedRMS(from: sampleBuffer) ?? {
            let decibels = connection.audioChannels.map(\.averagePowerLevel).max() ?? -80
            let clamped = max(-80, min(0, Double(decibels)))
            return CGFloat(pow(10, clamped / 20))
        }()
        let now = ProcessInfo.processInfo.systemUptime
        guard let publishedLevel = audioLevelCoalescer.levelToPublish(level, at: now) else { return }
        Task { @MainActor [weak self] in
            self?.speechFollower?.processAudioLevel(publishedLevel, at: now)
        }
    }

    nonisolated func fileOutput(
        _ output: AVCaptureFileOutput,
        didStartRecordingTo fileURL: URL,
        from connections: [AVCaptureConnection]
    ) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard self.recordingAttemptURL?.standardizedFileURL == fileURL.standardizedFileURL else {
                self.sessionQueue.async { [weak self] in
                    guard let self, self.movieOutput.isRecording else { return }
                    self.movieOutput.stopRecording()
                }
                return
            }
            self.recordingStartedAt = Date()
            self.startElapsedTimer()
            if self.stopRequested || self.recordingState != .starting {
                self.beginBackgroundTaskIfNeeded()
                self.recordingState = .stopping
                self.sessionQueue.async { [weak self] in
                    guard let self, self.movieOutput.isRecording else { return }
                    self.movieOutput.stopRecording()
                }
            } else {
                self.recordingState = .recording
            }
        }
    }

    nonisolated func fileOutput(
        _ output: AVCaptureFileOutput,
        didFinishRecordingTo outputFileURL: URL,
        from connections: [AVCaptureConnection],
        error: Error?
    ) {
        let recordingSucceeded = error == nil
            || (error as NSError?)?.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool == true
        let errorDescription = error?.localizedDescription
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard self.recordingAttemptURL?.standardizedFileURL == outputFileURL.standardizedFileURL else {
                try? FileManager.default.removeItem(at: outputFileURL)
                return
            }
            self.recordingAttemptURL = nil
            // The recorded file reports indefinite (nan) duration, so hand
            // back the wall-clock elapsed time measured while recording.
            let recordedDuration = self.recordingStartedAt
                .map { Date().timeIntervalSince($0) } ?? self.elapsedRecordingTime
            self.stopElapsedTimer()
            self.stopRequested = false
            if !recordingSucceeded, let errorDescription {
                self.recordingState = .idle
                self.errorMessage = CaptureIssue.saveFailed(errorDescription).localizedDescription
                self.onRecordingFinished = nil
                self.discardNextRecording = false
                try? FileManager.default.removeItem(at: outputFileURL)
                self.endBackgroundTask()
                return
            }
            if self.discardNextRecording {
                self.discardNextRecording = false
                self.onRecordingFinished = nil
                self.recordingState = .idle
                try? FileManager.default.removeItem(at: outputFileURL)
                self.endBackgroundTask()
                return
            }
            self.recordingState = .saving
            self.beginBackgroundTaskIfNeeded()
            if let handler = self.onRecordingFinished {
                self.onRecordingFinished = nil
                self.recordingState = .idle
                self.endBackgroundTask()
                handler(outputFileURL, max(0, recordedDuration))
                return
            }
            await self.persistRecording(at: outputFileURL)
        }
    }

    private func failRecordingStart(for url: URL, message: String) {
        guard recordingAttemptURL?.standardizedFileURL == url.standardizedFileURL else { return }
        onRecordingFinished = nil
        discardNextRecording = false
        recordingAttemptURL = nil
        stopRequested = false
        recordingState = .idle
        errorMessage = message
        try? FileManager.default.removeItem(at: url)
        endBackgroundTask()
    }

    private func scheduleStartingStopFailsafe(for url: URL) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, let self,
                  self.recordingAttemptURL?.standardizedFileURL == url.standardizedFileURL,
                  self.recordingState == .stopping else { return }
            let outputIsRecording: Bool = await withCheckedContinuation { continuation in
                self.sessionQueue.async { [weak self] in
                    continuation.resume(returning: self?.movieOutput.isRecording == true)
                }
            }
            guard self.recordingAttemptURL?.standardizedFileURL == url.standardizedFileURL,
                  self.recordingState == .stopping else { return }
            if outputIsRecording {
                self.sessionQueue.async { [weak self] in
                    guard let self, self.movieOutput.isRecording else { return }
                    self.movieOutput.stopRecording()
                }
            } else {
                self.failRecordingStart(
                    for: url,
                    message: self.errorMessage ?? CaptureIssue.recordingUnavailable.localizedDescription
                )
            }
        }
    }

    private func configureAndStart(
        cameraEnabled: Bool,
        audioEnabled: Bool,
        audioAnalysisEnabled: Bool,
        generation: Int
    ) async -> Bool {
        if !cameraEnabled, !audioEnabled {
            return await disableCaptureSession(generation: generation)
        }

        let requestedPosition = cameraPosition
        let requestedResolution = videoResolution
        let result: Result<(AVCaptureDevice?, Bool), Error> = await withCheckedContinuation { continuation in
            sessionQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: .failure(CaptureIssue.configurationFailed("会话已结束。")))
                    return
                }
                do {
                    let device = try self.configureSession(
                        cameraEnabled: cameraEnabled,
                        audioEnabled: audioEnabled,
                        audioAnalysisEnabled: audioAnalysisEnabled,
                        cameraPosition: requestedPosition,
                        videoResolution: requestedResolution
                    )
                    if !self.session.isRunning, cameraEnabled || audioEnabled {
                        self.session.startRunning()
                    }
                    if audioEnabled {
                        // The capture session has now configured the audio
                        // session; route the input to the chosen microphone.
                        MicrophoneSelection.apply(MicrophoneSelection.load())
                    }
                    let hasMovieAudio = !cameraEnabled || self.movieOutput.connection(with: .audio) != nil
                    continuation.resume(
                        returning: .success((device, audioEnabled && self.audioInput != nil && hasMovieAudio))
                    )
                } catch {
                    continuation.resume(returning: .failure(error))
                }
            }
        }

        guard generation == configurationGeneration, !Task.isCancelled else {
            return false
        }

        switch result {
        case .success(let (device, audioConfigured)):
            activeVideoDevice = device
            isCameraAvailable = device != nil
            isAudioAvailable = audioConfigured
            isAudioAnalysisEnabled = audioConfigured && audioAnalysisEnabled
            activeMicrophoneName = audioConfigured ? MicrophoneSelection.activeInputName : nil
            isSessionRunning = session.isRunning
            if let device { cameraPosition = device.position }
            return (cameraEnabled ? device != nil : true) && (audioEnabled ? audioConfigured : true)
        case .failure(let error):
            errorMessage = error.localizedDescription
            isSessionRunning = false
            isCameraAvailable = false
            isAudioAvailable = false
            isAudioAnalysisEnabled = false
            return false
        }
    }

    private func disableCaptureSession(generation: Int) async -> Bool {
        await withCheckedContinuation { continuation in
            sessionQueue.async { [weak self] in
                if let self, self.session.isRunning { self.session.stopRunning() }
                continuation.resume()
            }
        }
        guard generation == configurationGeneration, !Task.isCancelled else { return false }
        activeVideoDevice = nil
        isCameraAvailable = false
        isAudioAvailable = false
        isAudioAnalysisEnabled = false
        isSessionRunning = false
        return true
    }

    nonisolated private func configureSession(
        cameraEnabled: Bool,
        audioEnabled: Bool,
        audioAnalysisEnabled: Bool,
        cameraPosition: AVCaptureDevice.Position,
        videoResolution: CaptureVideoResolution
    ) throws -> AVCaptureDevice? {
        if session.isRunning { session.stopRunning() }
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        let fallbackPreset = videoResolution.fallbackPreset
        if session.canSetSessionPreset(fallbackPreset) {
            session.sessionPreset = fallbackPreset
        }
        audioDataOutput.setSampleBufferDelegate(nil, queue: nil)
        for input in session.inputs { session.removeInput(input) }
        for output in session.outputs { session.removeOutput(output) }
        videoInput = nil
        audioInput = nil

        var configuredVideoDevice: AVCaptureDevice?
        if cameraEnabled {
            let preferred = Self.cameraDevice(position: cameraPosition)
                ?? Self.cameraDevice(position: cameraPosition == .front ? .back : .front)
            guard let preferred else { throw CaptureIssue.cameraUnavailable }
            let input = try AVCaptureDeviceInput(device: preferred)
            guard session.canAddInput(input) else {
                throw CaptureIssue.configurationFailed("无法添加视频输入。")
            }
            session.addInput(input)
            videoInput = input
            configuredVideoDevice = preferred
        }

        if audioEnabled {
            guard let device = AVCaptureDevice.default(for: .audio) else {
                throw CaptureIssue.microphoneUnavailable
            }
            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input) else {
                throw CaptureIssue.configurationFailed("无法添加音频输入。")
            }
            session.addInput(input)
            audioInput = input
        }

        if configuredVideoDevice != nil {
            guard session.canAddOutput(movieOutput) else {
                throw CaptureIssue.configurationFailed("无法添加影片输出。")
            }
            session.addOutput(movieOutput)
        }

        if Self.shouldInstallAudioAnalysisOutput(
            audioEnabled: audioEnabled,
            audioAnalysisEnabled: audioAnalysisEnabled
        ) {
            guard session.canAddOutput(audioDataOutput) else {
                throw CaptureIssue.configurationFailed("无法添加音频监听输出。")
            }
            session.addOutput(audioDataOutput)
            audioDataOutput.setSampleBufferDelegate(self, queue: sampleQueue)
        }

        if audioEnabled {
            session.usesApplicationAudioSession = true
            session.automaticallyConfiguresApplicationAudioSession = true
            session.configuresApplicationAudioSessionForBluetoothHighQualityRecording = true
        }
        if let configuredVideoDevice {
            Self.applyVideoResolution(
                videoResolution,
                to: configuredVideoDevice,
                session: session
            )
        }
        applyMovieConnectionSettings()
        return configuredVideoDevice
    }

    /// Picks a device format matching the requested resolution (preferring
    /// the slowest format that still reaches 30 fps, so frame duration can
    /// be pinned to 1/30) and switches the session to `.inputPriority`.
    /// Falls back to the resolution's session preset when nothing matches.
    /// Must be called on the session queue, inside a configuration block
    /// when the session is already running.
    nonisolated private static func applyVideoResolution(
        _ resolution: CaptureVideoResolution,
        to device: AVCaptureDevice,
        session: AVCaptureSession
    ) {
        let target = resolution.dimensions
        let candidates = device.formats.filter { format in
            let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return dimensions.width == target.width
                && dimensions.height == target.height
                && format.videoSupportedFrameRateRanges.contains {
                    $0.maxFrameRate >= 30
                }
        }
        let format = candidates.min { first, second in
            let firstRate = first.videoSupportedFrameRateRanges
                .map { $0.maxFrameRate }.max() ?? 0
            let secondRate = second.videoSupportedFrameRateRanges
                .map { $0.maxFrameRate }.max() ?? 0
            return firstRate < secondRate
        }
        guard let format else {
            let preset = resolution.fallbackPreset
            if session.canSetSessionPreset(preset) {
                session.sessionPreset = preset
            }
            return
        }
        do {
            try device.lockForConfiguration()
        } catch {
            let preset = resolution.fallbackPreset
            if session.canSetSessionPreset(preset) {
                session.sessionPreset = preset
            }
            return
        }
        defer { device.unlockForConfiguration() }
        if session.canSetSessionPreset(.inputPriority) {
            session.sessionPreset = .inputPriority
        }
        device.activeFormat = format
        let supports30 = format.videoSupportedFrameRateRanges.contains {
            $0.minFrameRate <= 30 && $0.maxFrameRate >= 30
        }
        if supports30 {
            let frameDuration = CMTime(value: 1, timescale: 30)
            device.activeVideoMinFrameDuration = frameDuration
            device.activeVideoMaxFrameDuration = frameDuration
        }
    }

    nonisolated static func shouldInstallAudioAnalysisOutput(
        audioEnabled: Bool,
        audioAnalysisEnabled: Bool
    ) -> Bool {
        audioEnabled && audioAnalysisEnabled
    }

    nonisolated static func shouldApplyCaptureRotationImmediately(isRecording: Bool) -> Bool {
        !isRecording
    }

    nonisolated private func applyMovieConnectionSettings() {
        guard let connection = movieOutput.connection(with: .video) else { return }
        if connection.isVideoRotationAngleSupported(captureRotationAngle) {
            connection.videoRotationAngle = captureRotationAngle
        }
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            // Mirror front-camera recordings like the stock selfie camera,
            // so the saved video matches what the presenter saw.
            connection.isVideoMirrored = videoInput?.device.position == .front
        }
        // A connection records without stabilization unless the app asks for it,
        // unlike the Camera app. Only the file is stabilized, not the preview.
        if connection.isVideoStabilizationSupported,
           let format = videoInput?.device.activeFormat,
           let mode = Self.videoStabilizationMode(isSupported: format.isVideoStabilizationModeSupported) {
            connection.preferredVideoStabilizationMode = mode
        }
    }

    /// The smoothest stabilization the camera's format supports. Each step
    /// crops the frame a little more, which suits a hand-held recording.
    nonisolated static func videoStabilizationMode(
        isSupported: (AVCaptureVideoStabilizationMode) -> Bool
    ) -> AVCaptureVideoStabilizationMode? {
        [.cinematicExtended, .cinematic, .standard].first(where: isSupported)
    }

    // Photos invokes both handlers on an arbitrary serial queue. Keep this bridge
    // nonisolated so Swift doesn't attach the app's default MainActor executor.
    nonisolated private static func saveVideoToPhotos(_ url: URL) async throws -> String {
        let status = await photosAddAuthorizationStatus()
        guard status == .authorized || status == .limited else {
            throw CaptureIssue.photosPermissionDenied
        }

        return try await withCheckedThrowingContinuation { continuation in
            let identifier = SavedAssetIdentifier()
            PHPhotoLibrary.shared().performChanges({
                let request = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
                identifier.value = request?.placeholderForCreatedAsset?.localIdentifier
            }, completionHandler: { success, error in
                if success, let assetIdentifier = identifier.value {
                    continuation.resume(returning: assetIdentifier)
                } else {
                    continuation.resume(
                        throwing: CaptureIssue.saveFailed(
                            error?.localizedDescription ?? "相册未能保存这段录制。"
                        )
                    )
                }
            })
        }
    }

    nonisolated private static func photosAddAuthorizationStatus() async -> PHAuthorizationStatus {
        let existing = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        guard existing == .notDetermined else { return existing }

        return await withCheckedContinuation { continuation in
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                continuation.resume(returning: status)
            }
        }
    }

    private func requestPhotosAddPermission() async -> Bool {
        let status = await Self.photosAddAuthorizationStatus()
        return status == .authorized || status == .limited
    }

    /// Saves an already-finished video file to Photos and updates the
    /// saved-recording UI state. Does not delete the file; the caller owns
    /// cleanup. Used by normal recording and by segment finishing.
    @discardableResult
    func saveFinishedVideo(at url: URL, message: String = "已保存到相册") async -> Bool {
        do {
            let thumbnail = await Self.makeVideoThumbnail(at: url)
            let duration = await Self.videoDuration(at: url)
            let assetIdentifier = try await Self.saveVideoToPhotos(url)
            lastSavedMessage = message
            savedRecordingsStore.remember(assetIdentifier: assetIdentifier)
            lastSavedRecording = SavedRecording(
                assetIdentifier: assetIdentifier,
                thumbnail: thumbnail ?? UIImage(systemName: "video.fill") ?? UIImage(),
                createdAt: Date(),
                duration: duration
            )
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    private func persistRecording(at url: URL) async {
        if await saveFinishedVideo(at: url) {
            failedRecordingURL = nil
            try? FileManager.default.removeItem(at: url)
        } else {
            failedRecordingURL = url
            errorMessage = "\(errorMessage ?? "保存失败。") 录制已保留，你可以重试。"
        }
        recordingState = .idle
        endBackgroundTask()
    }

    nonisolated private static func makeVideoThumbnail(at url: URL) async -> UIImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 720, height: 720)
        do {
            let (image, _) = try await generator.image(at: CMTime(seconds: 0.1, preferredTimescale: 600))
            return UIImage(cgImage: image)
        } catch {
            return nil
        }
    }

    nonisolated private static func videoDuration(at url: URL) async -> TimeInterval {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration), duration.isNumeric else { return 0 }
        return max(0, duration.seconds)
    }

    private func beginBackgroundTaskIfNeeded() {
        guard backgroundTaskID == .invalid else { return }
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "Finish Textream Recording") {
            Task { @MainActor [weak self] in self?.endBackgroundTask() }
        }
    }

    private func endBackgroundTask() {
        guard backgroundTaskID != .invalid else { return }
        let identifier = backgroundTaskID
        backgroundTaskID = .invalid
        UIApplication.shared.endBackgroundTask(identifier)
    }

    // AVFoundation also completes permission requests on an arbitrary queue.
    // This bridge must not inherit CaptureController's MainActor isolation.
    nonisolated private static func requestCaptureAccess(for mediaType: AVMediaType) async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: mediaType) {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: mediaType) { granted in
                    continuation.resume(returning: granted)
                }
            }
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    /// Camera types in order of preference. A discovery session returns its
    /// devices in this order, so a wide angle camera wins wherever one exists.
    nonisolated static let preferredCameraDeviceTypes: [AVCaptureDevice.DeviceType] = [
        .builtInWideAngleCamera,
        .builtInUltraWideCamera
    ]

    nonisolated private static func cameraDevice(position: AVCaptureDevice.Position) -> AVCaptureDevice? {
        // iPhone Duo's front camera is a virtual device that follows whichever
        // of the inner and outer cameras faces the person. Only a discovery
        // session finds it, because `AVCaptureDevice.default(_:for:position:)`
        // never returns an ultra wide camera.
        AVCaptureDevice.DiscoverySession(
            deviceTypes: preferredCameraDeviceTypes,
            mediaType: .video,
            position: position
        ).devices.first
    }

    nonisolated private static func makePendingRecordingURL() throws -> URL {
        let baseURL = try pendingRecordingsDirectory(createIfNeeded: true)
        return baseURL
            .appendingPathComponent("Textream-\(UUID().uuidString)")
            .appendingPathExtension("mov")
    }

    nonisolated private static func recoverablePendingRecordingURL() -> URL? {
        guard let directory = try? pendingRecordingsDirectory(createIfNeeded: false),
              let candidates = try? FileManager.default.contentsOfDirectory(
                  at: directory,
                  includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
                  options: [.skipsHiddenFiles]
              ) else { return nil }

        return candidates
            .filter { url in
                guard url.pathExtension.lowercased() == "mov",
                      let values = try? url.resourceValues(forKeys: [.fileSizeKey]) else { return false }
                return (values.fileSize ?? 0) > 0
            }
            .max { first, second in
                let firstDate = (try? first.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                    ?? .distantPast
                let secondDate = (try? second.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                    ?? .distantPast
                return firstDate < secondDate
            }
    }

    nonisolated private static func pendingRecordingsDirectory(createIfNeeded: Bool) throws -> URL {
        var directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Pending Recordings", isDirectory: true)
        if createIfNeeded {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? directory.setResourceValues(values)
        }
        return directory
    }

    /// Segment files live in a subfolder so the pending-recording recovery
    /// scan (top level only) never mistakes a segment for a failed save.
    nonisolated static func segmentRecordingsDirectory() throws -> URL {
        let directory = try pendingRecordingsDirectory(createIfNeeded: true)
            .appendingPathComponent("Segments", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func startElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedRecordingTime = 0
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let recordingStartedAt = self.recordingStartedAt else { return }
                self.elapsedRecordingTime = Date().timeIntervalSince(recordingStartedAt)
            }
        }
    }

    private func stopElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        recordingStartedAt = nil
    }

    private func installSessionObservers() {
        notificationTokens.append(
            NotificationCenter.default.addObserver(
                forName: AVAudioSession.routeChangeNotification,
                object: nil,
                queue: nil
            ) { [weak self] notification in
                let reason = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
                    .flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
                // A new device arriving or the old one leaving is when the
                // preferred input needs re-resolving. Ignore category changes
                // and overrides so we do not fight the capture session.
                guard reason == .newDeviceAvailable || reason == .oldDeviceUnavailable else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.session.isRunning, self.audioInput != nil else { return }
                    MicrophoneSelection.apply(MicrophoneSelection.load())
                    self.activeMicrophoneName = MicrophoneSelection.activeInputName
                }
            }
        )
        notificationTokens.append(
            NotificationCenter.default.addObserver(
                forName: AVCaptureSession.wasInterruptedNotification,
                object: session,
                queue: nil
            ) { [weak self] _ in
                Task { @MainActor [weak self] in self?.isInterrupted = true }
            }
        )
        notificationTokens.append(
            NotificationCenter.default.addObserver(
                forName: AVCaptureSession.interruptionEndedNotification,
                object: session,
                queue: nil
            ) { [weak self] _ in
                Task { @MainActor [weak self] in self?.isInterrupted = false }
            }
        )
        notificationTokens.append(
            NotificationCenter.default.addObserver(
                forName: AVCaptureSession.runtimeErrorNotification,
                object: session,
                queue: nil
            ) { [weak self] notification in
                let message = (notification.userInfo?[AVCaptureSessionErrorKey] as? Error)?.localizedDescription
                    ?? "拍摄会话意外停止。"
                Task { @MainActor [weak self] in self?.errorMessage = message }
            }
        )
    }
}
