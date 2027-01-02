import AVFoundation
import MediaPlayer
import SwiftUI

struct PromptSessionView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @State private var controller: PromptSessionController
    @State private var displaySettings: PromptDisplaySettings
    @State private var isClosing = false
    @State private var isConfirmingDiscard = false
    @State private var isShowingSavedRecordings = false
    @State private var isSavedRecordingPlaced = false
    @State private var closeControlMaxY: CGFloat = 0
    @State private var bottomControlOverlayHeight: CGFloat = 0
    @State private var idleTimerOwner = UUID()
    @State private var isPromptSessionVisible = false
    @State private var isShowingMirrorSettings = false
    @State private var showsSessionControls = true
    @State private var isOuterDisplayAvailable = false
    @AppStorage("ios.showsScriptOnOuterDisplay") private var showsScriptOnOuterDisplay = true
    private let onScrollSpeedChanged: (Double) -> Void
    private let onDisplaySettingsChanged: (PromptDisplaySettings) -> Void

    init(
        configuration: PromptSessionConfiguration,
        onScrollSpeedChanged: @escaping (Double) -> Void = { _ in },
        onDisplaySettingsChanged: @escaping (PromptDisplaySettings) -> Void = { _ in }
    ) {
        self.onScrollSpeedChanged = onScrollSpeedChanged
        self.onDisplaySettingsChanged = onDisplaySettingsChanged
        _controller = State(initialValue: PromptSessionController(configuration: configuration))
        _displaySettings = State(
            initialValue: PromptDisplaySettings(configuration: configuration)
        )
    }

    var body: some View {
        GeometryReader { geometry in
            let isLandscape = geometry.size.width > geometry.size.height
            // On a partially folded display the stage and the controls each
            // take one side of the hinge, so nothing is drawn across the fold.
            let foldLayout = PromptFoldLayout.current(in: geometry)
            let stageSize = foldLayout?.stage.size ?? geometry.size
            let controlsSize = foldLayout?.controls.size ?? geometry.size
            let isMirrorActive = PromptMirrorPresentation.isActive(
                enabled: displaySettings.mirrorEnabled,
                sessionMode: controller.configuration.sessionMode,
                viewportSize: geometry.size
            )
            // Narrow near-camera column for portrait recording: a full-width
            // script makes the eyes sweep left/right, which reads as
            // "reading" on camera. Record mode therefore uses a centered
            // column ~56% of the stage width pinned near the front camera,
            // with a mask that only keeps about three lines visible.
            // Read mode and landscape keep the original full-width layout.
            let isNarrowPrompt = controller.configuration.sessionMode == .record
                && foldLayout == nil
                && stageSize.height > stageSize.width
            let narrowColumnWidth = stageSize.width * 0.56
            let baseFontSize = responsiveFontSize(
                isLandscape: stageSize.width > stageSize.height
            )
            // Enlarge one notch over the setting, but cap the size so the
            // narrow column still fits about seven Chinese characters per
            // line; otherwise large presets would break every few characters.
            let promptFontSize = isNarrowPrompt
                ? min(baseFontSize * 1.15, narrowColumnWidth / 7)
                : baseFontSize
            // Line pitch in PromptTextView is font lineHeight (~1.21x size)
            // plus lineSpacing (0.28x size); 1.49x is a close estimate used
            // only for mask placement and anchor clearance.
            let narrowLinePitch = promptFontSize * 1.49
            // The centered column never reaches the corner buttons, so the
            // anchor only needs safe-area clearance plus one line pitch:
            // the current line sits one pitch below the top, leaving room
            // for the previous line above it, close to the front camera.
            let narrowTopClearance = max(geometry.safeAreaInsets.top, 44)
                + narrowLinePitch
            // Mirrors PromptReadingAnchorLayout for .nearCamera:
            // clearance + overlayGap (12) + half the font lineHeight.
            let narrowAnchorY = narrowTopClearance + 12 + promptFontSize * 0.6
            let narrowSideInset = max(0, (stageSize.width - narrowColumnWidth) / 2)
            ZStack {
                ZStack {
                    stageBackground
                        .accessibilityHidden(isShowingMirrorSettings)

                    if controller.showsCamera {
                        Color.black.opacity(controller.configuration.overlayOpacity)
                            .ignoresSafeArea()
                    }

                    PromptTextView(
                        prompt: controller.prompt,
                        highlightedCharacterCount: controller.effectiveCharacterCount,
                        font: controller.configuration.fontFamily.uiFont(
                            size: promptFontSize,
                            weight: .semibold
                        ),
                        textColor: controller.configuration.textColor.uiColor,
                        cueColor: controller.configuration.cueColor.uiColor,
                        cueUnreadOpacity: controller.configuration.cueBrightness.unreadOpacity,
                        cueReadOpacity: controller.configuration.cueBrightness.readOpacity,
                        wordTracking: controller.configuration.followMode == .wordTracking,
                        continuousWordProgress: controller.continuousWordProgress,
                        allowsHorizontalSpeedAdjustment: controller.canAdjustScrollSpeed,
                        // The narrow column only works with the current line
                        // pinned near the camera, whatever the saved setting.
                        readingPosition: isNarrowPrompt
                            ? .nearCamera
                            : displaySettings.readingPosition,
                        topOverlayClearance: isNarrowPrompt
                            ? narrowTopClearance
                            : max(
                                geometry.safeAreaInsets.top,
                                closeControlMaxY
                            ),
                        // Controls on the far side of a fold never cover the text.
                        bottomOverlayClearance: foldLayout == nil ? bottomControlOverlayHeight : 0,
                        // Large symmetric insets are what actually narrow the
                        // column: PromptUITextView lays text out between them
                        // and rebuilds its line anchors for the new width, so
                        // word tracking and scroll positioning stay exact.
                        horizontalTextInsets: UIEdgeInsets(
                            top: 0,
                            left: isNarrowPrompt
                                ? narrowSideInset
                                : max(16, geometry.safeAreaInsets.leading + 12),
                            bottom: 0,
                            right: isNarrowPrompt
                                ? narrowSideInset
                                : max(16, geometry.safeAreaInsets.trailing + 12)
                        ),
                        onWordTap: controller.jump,
                        onManualScrollBegan: controller.beginManualScroll,
                        onManualScrollEnded: controller.finishManualScroll,
                        onSpeedAdjustmentBegan: controller.beginScrollSpeedAdjustment,
                        onSpeedAdjustmentChanged: { translation, width in
                            controller.updateScrollSpeedAdjustment(
                                horizontalTranslation: PromptMirrorPresentation.deviceHorizontalTranslation(
                                    from: translation,
                                    isActive: isMirrorActive,
                                    axis: displaySettings.mirrorAxis
                                ),
                                viewWidth: width
                            )
                        },
                        onSpeedAdjustmentEnded: finishScrollSpeedAdjustment
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea()
                    .scaleEffect(
                        x: isMirrorActive ? displaySettings.mirrorAxis.scaleX : 1,
                        y: isMirrorActive ? displaySettings.mirrorAxis.scaleY : 1
                    )
                    .mask(
                        promptFadeMask(
                            isNarrow: isNarrowPrompt,
                            anchorY: narrowAnchorY,
                            linePitch: narrowLinePitch,
                            height: stageSize.height
                        )
                    )
                    .accessibilityHidden(isShowingMirrorSettings)
                    .accessibilityIdentifier("promptText")
                    .zIndex(0)

                    if controller.isAdjustingScrollSpeed {
                        scrollSpeedIndicator
                            .allowsHitTesting(false)
                            .zIndex(2)
                    }
                }
                .frame(width: foldLayout?.stage.width, height: foldLayout?.stage.height)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

                if showsSessionControls {
                    VStack(spacing: 0) {
                        Spacer(minLength: 0)

                        bottomControls(
                            isLandscape: controlsSize.width > controlsSize.height
                        )
                            .padding(.horizontal, 18)
                            .padding(.bottom, 10)
                            .background {
                                GeometryReader { controlsGeometry in
                                    Color.clear.preference(
                                        key: BottomControlOverlayHeightKey.self,
                                        value: controlsGeometry.size.height
                                    )
                                }
                            }

                        // On a tabletop the controls sit in the middle of the
                        // half that rests on the table.
                        if foldLayout?.posture == .tabletop {
                            Spacer(minLength: 0)
                        }
                    }
                    .frame(width: foldLayout?.controls.width, height: foldLayout?.controls.height)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .transition(.opacity)
                    .accessibilityHidden(isShowingMirrorSettings)
                    .zIndex(3)
                }

                if isShowingMirrorSettings {
                    Color.black.opacity(0.24)
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture {
                            withAnimation(.snappy) { isShowingMirrorSettings = false }
                        }
                        .accessibilityHidden(true)
                        .zIndex(4)

                    MirrorSessionSettingsPanel(
                        settings: $displaySettings,
                        scrollSpeed: Binding(
                            get: { controller.scrollSpeed },
                            set: { speed in
                                controller.setScrollSpeed(speed)
                                onScrollSpeedChanged(controller.scrollSpeed)
                            }
                        ),
                        canAdjustScrollSpeed: controller.canAdjustScrollSpeed,
                        isLandscape: isLandscape,
                        // Half of a book is too narrow for two columns.
                        usesColumns: isLandscape && foldLayout?.posture != .book,
                        showsSessionControls: $showsSessionControls,
                        onClose: {
                            withAnimation(.snappy) { isShowingMirrorSettings = false }
                        }
                    )
                    // The panel opens from the top-trailing mirror button, so it
                    // stays on that side of a fold: within the controls' half
                    // of a book, and within the stage's half of a tabletop.
                    .frame(
                        width: min(
                            isLandscape ? 680 : 360,
                            max(
                                280,
                                (foldLayout?.posture == .book
                                    ? controlsSize.width
                                    : geometry.size.width) - 32
                            )
                        )
                    )
                    .frame(
                        maxHeight: max(
                            180,
                            (foldLayout?.posture == .tabletop
                                ? stageSize.height
                                : geometry.size.height) - 76
                        )
                    )
                    .padding(.top, max(0, closeControlMaxY) + 6)
                    .padding(.trailing, 16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .transition(.scale(scale: 0.94, anchor: .topTrailing).combined(with: .opacity))
                    .zIndex(5)
                }

                VStack(spacing: 0) {
                    HStack {
                        closeButton
                        Spacer(minLength: 0)
                        if controller.configuration.sessionMode == .read {
                            mirrorSettingsButton(isMirrorActive: isMirrorActive)
                        } else if isOuterDisplayAvailable {
                            outerDisplayButton
                        }
                    }
                    .frame(height: 44)
                    .padding(.top, 8)
                    .padding(.leading, 24)
                    .padding(.trailing, 16)
                    .background {
                        GeometryReader { closeGeometry in
                            Color.clear.preference(
                                key: CloseControlMaxYKey.self,
                                value: closeGeometry.frame(in: .named("promptSessionStage")).maxY
                            )
                        }
                    }

                    Spacer(minLength: 0)
                }
                .ignoresSafeArea(edges: .top)
                .zIndex(6)
            }
            .coordinateSpace(name: "promptSessionStage")
            .onPreferenceChange(BottomControlOverlayHeightKey.self) { height in
                guard abs(bottomControlOverlayHeight - height) > 0.5 else { return }
                bottomControlOverlayHeight = height
            }
            .onPreferenceChange(CloseControlMaxYKey.self) { maxY in
                guard abs(closeControlMaxY - maxY) > 0.5 else { return }
                closeControlMaxY = maxY
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black.ignoresSafeArea())
        }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .modifier(
            OuterDisplayPromptAccessory(
                isEnabled: Binding(
                    get: {
                        showsScriptOnOuterDisplay
                            && controller.configuration.sessionMode == .record
                    },
                    set: { isEnabled in
                        guard controller.configuration.sessionMode == .record else { return }
                        showsScriptOnOuterDisplay = isEnabled
                    }
                ),
                isAvailable: $isOuterDisplayAvailable
            ) {
                OuterDisplayPromptView(controller: controller, settings: displaySettings)
            }
        )
        // Volume buttons start/finish one-take recording like the stock
        // Camera app; finishing saves straight to Photos.
        .background(
            VolumeButtonObserverView(
                isEnabled: controller.configuration.sessionMode == .record
                    && isPromptSessionVisible
                    && !isShowingSavedRecordings
            ) {
                Task { await controller.toggleOneTakeRecording() }
            }
        )
        .onChange(of: displaySettings) { _, settings in
            onDisplaySettingsChanged(settings)
        }
        .onChange(of: showsSessionControls) { _, isVisible in
            if !isVisible { bottomControlOverlayHeight = 0 }
        }
        .onAppear {
            isPromptSessionVisible = true
            updateIdleTimer(for: scenePhase)
        }
        .task { await controller.prepare() }
        .onChange(of: scenePhase) { _, phase in
            updateIdleTimer(for: phase)
            if phase != .active {
                finishScrollSpeedAdjustment()
                controller.handleSceneBecameInactive()
            }
        }
        .onDisappear {
            finishScrollSpeedAdjustment()
            isShowingMirrorSettings = false
            if !isShowingSavedRecordings {
                isPromptSessionVisible = false
                PromptSessionIdleTimerCoordinator.shared.release(owner: idleTimerOwner)
                controller.shutdown()
            }
        }
        .confirmationDialog(
            "放弃待保存的录制？",
            isPresented: $isConfirmingDiscard,
            titleVisibility: .visible
        ) {
            Button("放弃录制", role: .destructive) {
                controller.discardPendingRecording()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("这将永久删除这段尚未保存到相册的录制。")
        }
        .sheet(isPresented: $isShowingSavedRecordings) {
            SavedRecordingsGallery(store: controller.captureController.savedRecordingsStore)
        }
        .onChange(of: controller.captureController.lastSavedRecording?.assetIdentifier) { _, identifier in
            guard identifier != nil else {
                isSavedRecordingPlaced = false
                return
            }
            guard !accessibilityReduceMotion else {
                isSavedRecordingPlaced = true
                return
            }
            isSavedRecordingPlaced = false
            Task { @MainActor in
                await Task.yield()
                withAnimation(.spring(response: 0.68, dampingFraction: 0.7)) {
                    isSavedRecordingPlaced = true
                }
            }
        }
    }

    @ViewBuilder
    private var stageBackground: some View {
        if controller.showsCamera, controller.captureController.isCameraAvailable {
            CameraPreview(controller: controller.captureController)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()
                .accessibilityIdentifier("cameraPreview")
        } else {
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.055, green: 0.055, blue: 0.085), .black],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea()

                if controller.showsCamera, controller.isPrepared {
                    VStack(spacing: 12) {
                        Image(systemName: "camera.fill")
                            .font(.system(size: 36, weight: .light))
                        Text(cameraUnavailableMessage)
                            .font(.subheadline.weight(.medium))
                    }
                    .foregroundStyle(.white.opacity(0.2))
                    .accessibilityIdentifier("cameraUnavailablePlaceholder")
                }
            }
        }
    }

    private var closeButton: some View {
        Button {
            closeSession()
        } label: {
            HStack(spacing: 7) {
                if isClosing {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                }
                Text("关闭")
            }
            .font(.body.weight(.semibold))
            .foregroundStyle(.white)
            .frame(minWidth: 44, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isClosing || controller.isFinishingRecording)
        .accessibilityLabel("关闭")
        .accessibilityIdentifier("closeSessionButton")
        .accessibilityHidden(isShowingMirrorSettings)
    }

    private func mirrorSettingsButton(isMirrorActive: Bool) -> some View {
        Button {
            withAnimation(.snappy) { isShowingMirrorSettings.toggle() }
        } label: {
            Image(systemName: "arrow.left.and.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .glassEffect(
                    .regular
                        .tint(
                            (isShowingMirrorSettings || isMirrorActive)
                                ? Color.indigo.opacity(0.32)
                                : Color.black.opacity(0.12)
                        )
                        .interactive(),
                    in: .circle
                )
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("镜像设置")
        .accessibilityValue(isMirrorActive ? "镜像已开启" : "镜像未开启")
        .accessibilityIdentifier("mirrorSessionSettingsButton")
    }

    /// Turns the script on iPhone Duo's outer display on or off. It appears only
    /// while the system can show that display during capture.
    private var outerDisplayButton: some View {
        Button {
            showsScriptOnOuterDisplay.toggle()
        } label: {
            Image(systemName: outerDisplaySymbolName)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .glassEffect(
                    .regular
                        .tint(
                            showsScriptOnOuterDisplay
                                ? Color.indigo.opacity(0.32)
                                : Color.black.opacity(0.12)
                        )
                        .interactive(),
                    in: .circle
                )
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("外屏显示稿子")
        .accessibilityValue(showsScriptOnOuterDisplay ? "开" : "关")
        .accessibilityAddTraits(.isToggle)
        .accessibilityIdentifier("outerDisplayScriptButton")
    }

    private var outerDisplaySymbolName: String {
        if #available(iOS 27.2, *) {
            "iphone.duo.rear.camera"
        } else {
            "iphone.rear.camera"
        }
    }

    private func bottomControls(isLandscape: Bool) -> some View {
        VStack(spacing: isLandscape ? 6 : 7) {
            HStack(spacing: 10) {
                if controller.configuration.audioAnalysisEnabled {
                    AudioMeter(follower: controller.speechFollower)
                        .frame(width: 82, height: 18)
                }

                ProgressView(value: controller.progress)
                    .tint(controller.configuration.textColor.color)

                Text("\(Int(controller.progress * 100))%")
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 34, alignment: .trailing)
            }
            .padding(.horizontal, 12)
            .frame(height: 24)
            .glassEffect(.regular.tint(.black.opacity(0.12)), in: .capsule)
            .frame(maxWidth: isLandscape ? 500 : 340)
            .frame(maxWidth: .infinity)

            if controller.configuration.followMode == .wordTracking,
               !controller.speechFollower.lastSpokenText.isEmpty {
                Text(controller.speechFollower.lastSpokenText.split(separator: " ").suffix(4).joined(separator: " "))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
                    .transition(.opacity)
                    .frame(maxWidth: isLandscape ? 500 : .infinity)
            }

            if controller.configuration.sessionMode == .record {
                if controller.captureController.canRetrySave {
                    GlassEffectContainer(spacing: 10) {
                        HStack(spacing: 10) {
                            Button("重试保存") {
                                Task { await controller.retrySaving() }
                            }
                            .buttonStyle(.glassProminent)
                            .tint(.indigo)
                            .accessibilityIdentifier("retrySaveButton")

                            Button(role: .destructive) {
                                isConfirmingDiscard = true
                            } label: {
                                Image(systemName: "trash")
                                    .frame(width: 40, height: 40)
                            }
                            .buttonStyle(.glass)
                            .accessibilityLabel("放弃待保存的录制")
                            .accessibilityIdentifier("discardPendingRecordingButton")
                        }
                    }
                    .font(.subheadline.weight(.semibold))
                }

                sessionFeedback(isLandscape: isLandscape)

                // Keep the recording row after every state-dependent view.
                // The bottom status has a fixed height, so clearing a saved
                // banner or showing recovery controls cannot move the record
                // button when capture changes state.
                recordingControls
            } else {
                GlassEffectContainer(spacing: 18) {
                    HStack(spacing: 18) {
                        Button {
                            Task { await controller.toggleCameraVisibility() }
                        } label: {
                            Image(systemName: controller.showsCamera ? "camera.fill" : "camera")
                                .frame(width: 42, height: 42)
                        }
                        .buttonStyle(.glass)
                        .accessibilityLabel(controller.showsCamera ? "隐藏相机" : "显示相机")
                        .accessibilityIdentifier("sessionCameraToggle")

                        Button {
                            controller.toggleReadPause()
                        } label: {
                            Image(systemName: controller.isPromptRunning ? "pause.fill" : "play.fill")
                                .font(.system(size: 22, weight: .bold))
                                .frame(width: 58, height: 52)
                        }
                        .buttonStyle(.glassProminent)
                        .tint(.indigo)
                        .disabled(!controller.canStartPrompt || controller.isFinished)
                        .accessibilityLabel(controller.isPromptRunning ? "暂停" : "播放")
                        .accessibilityIdentifier("playPauseButton")

                        Button {
                            controller.jump(to: 0)
                        } label: {
                            Image(systemName: "backward.end.fill")
                                .frame(width: 42, height: 42)
                        }
                        .buttonStyle(.glass)
                        .accessibilityLabel("重新开始")
                        .accessibilityIdentifier("restartScriptButton")
                    }
                }

                sessionFeedback(isLandscape: isLandscape)
            }

            bottomStatus
                .frame(maxWidth: isLandscape ? 500 : .infinity)
                .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity)
    }

    /// One bottom row centered on the red record button: resolution +
    /// album on its left, restart + camera flip on its right. No
    /// full-width bar, so the middle above stays clear of the face.
    private var recordingControls: some View {
        let isRecording = controller.captureController.isRecording
        let canSwitchCamera = controller.showsCamera
            && controller.captureController.isCameraAvailable
            && controller.captureController.recordingState == .idle
            && !controller.captureController.isSwitchingCamera
        let canChangeResolution = !isRecording
            && !controller.captureController.isSaving
            && !controller.captureController.isApplyingVideoResolution
            && !controller.captureController.isSwitchingCamera

        return HStack(alignment: .center, spacing: 10) {
            VStack(spacing: 6) {
                Picker(
                    "清晰度",
                    selection: Binding(
                        get: { controller.captureController.videoResolution },
                        set: { resolution in
                            Task { await controller.setVideoResolution(resolution) }
                        }
                    )
                ) {
                    ForEach(CaptureVideoResolution.allCases) { resolution in
                        Text(resolution.label).tag(resolution)
                    }
                }
                .pickerStyle(.segmented)
                .controlSize(.small)
                .frame(width: 116)
                .disabled(!canChangeResolution)
                .accessibilityIdentifier("videoResolutionPicker")
                .padding(.horizontal, 5)
                .padding(.vertical, 4)
                .glassEffect(.regular.tint(.black.opacity(0.12)), in: .capsule)

                savedRecordingsButton(dropOffset: 0)
                    .scaleEffect(0.78)
                    .frame(height: 46)
            }
            .frame(width: 126)
            .opacity(isRecording ? 0.6 : 1)

            Spacer(minLength: 0)

            VStack(spacing: 2) {
                RecordButton(
                    recordingState: controller.captureController.recordingState,
                    canStartRecording: controller.canToggleOneTakeRecording,
                    reduceMotion: accessibilityReduceMotion,
                    action: { Task { await controller.toggleOneTakeRecording() } }
                )
                Text(
                    isRecording
                        ? "结束 \(PromptSessionController.durationString(controller.totalRecordedDuration))"
                        : "开始"
                )
                .font(.caption2.weight(.semibold).monospacedDigit())
                .foregroundStyle(.white.opacity(0.85))
            }

            Spacer(minLength: 0)

            VStack(spacing: 6) {
                Button {
                    Task { await controller.restartRecording() }
                } label: {
                    Label("重录", systemImage: "arrow.counterclockwise")
                        .font(.caption.weight(.semibold))
                        .frame(width: 84)
                }
                .buttonStyle(.glass)
                .controlSize(.small)
                .disabled(
                    !controller.canRestartRecording
                        || controller.captureController.isSaving
                )
                .accessibilityIdentifier("restartRecordingButton")
                .padding(.horizontal, 5)
                .padding(.vertical, 4)
                .glassEffect(.regular.tint(.black.opacity(0.12)), in: .capsule)

                Button {
                    controller.switchCamera()
                } label: {
                    RecordSideControlSurface {
                        RecordSideControlSymbol(
                            systemName: "arrow.triangle.2.circlepath.camera.fill"
                        )
                    }
                }
                .buttonStyle(.plain)
                .disabled(!canSwitchCamera)
                .opacity(canSwitchCamera ? 1 : 0.45)
                .scaleEffect(0.78)
                .frame(height: 46)
                .accessibilityLabel("切换镜头")
                .accessibilityIdentifier("switchCameraButton")
            }
            .frame(width: 126)
            .opacity(isRecording ? 0.6 : 1)
        }
        .frame(height: 104)
        .frame(maxWidth: .infinity)
        .accessibilityIdentifier("recordPanel")
    }

    @ViewBuilder
    private func savedRecordingsButton(dropOffset: CGFloat) -> some View {
        if let savedRecording = controller.captureController.lastSavedRecording,
           controller.captureController.savedRecordingsStore.recordedAssetIdentifiers.contains(
               savedRecording.assetIdentifier
           ) {
            Button {
                isShowingSavedRecordings = true
            } label: {
                SavedRecordingThumbnail(image: savedRecording.thumbnail)
            }
            .buttonStyle(.plain)
            .disabled(controller.captureController.recordingState != .idle)
            .offset(
                x: isSavedRecordingPlaced ? 0 : dropOffset,
                y: isSavedRecordingPlaced ? 0 : -24
            )
            .scaleEffect(isSavedRecordingPlaced ? 1 : 0.28)
            .rotationEffect(.degrees(isSavedRecordingPlaced ? 0 : 14))
            .opacity(isSavedRecordingPlaced ? 1 : 0.15)
            .allowsHitTesting(isSavedRecordingPlaced)
            .accessibilityLabel("查看 Textream 录制的视频")
            .accessibilityHint("打开相册中由 Textream 保存的视频")
            .accessibilityIdentifier("savedRecordingsButton")
        } else if controller.captureController.savedRecordingsStore.hasRememberedRecordings {
            Button {
                isShowingSavedRecordings = true
            } label: {
                SavedRecordingsLibraryIcon()
            }
            .buttonStyle(.plain)
            .disabled(controller.captureController.recordingState != .idle)
            .accessibilityLabel("查看 Textream 录制的视频")
            .accessibilityHint("打开相册中由 Textream 保存的视频")
            .accessibilityIdentifier("savedRecordingsButton")
        } else {
            Color.clear
                .frame(width: 58, height: 58)
                .accessibilityHidden(true)
        }
    }

    private var bottomStatus: some View {
        HStack(spacing: 6) {
            if controller.captureController.isActivelyRecording {
                Circle()
                    .fill(.red)
                    .frame(width: 6, height: 6)
            }

            Text(controller.statusText)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .font(.caption2.weight(.medium).monospacedDigit())
        .foregroundStyle(.white.opacity(0.68))
        .frame(minHeight: 16)
        .accessibilityIdentifier("sessionStatus")
    }

    @ViewBuilder
    private func sessionFeedback(isLandscape: Bool) -> some View {
        if let message = controller.errorMessage {
            errorBanner(message)
                .frame(maxWidth: isLandscape ? 500 : .infinity)
        }
        // "已保存到相册" is shown once, in bottomStatus; no banner here.
    }

    /// Full-height fade for the original layout; in narrow record mode a
    /// three-line window around the reading anchor instead: the current
    /// line is fully opaque, the previous/next lines sit at 35%, and
    /// everything beyond about 1.5 line pitches is hidden. Transitions fall
    /// in the line-spacing gaps so each visible line has even brightness.
    /// The mask is purely visual — scrolling, word tracking, tap-to-jump
    /// and manual drag keep working on the full text underneath.
    private func promptFadeMask(
        isNarrow: Bool,
        anchorY: CGFloat,
        linePitch: CGFloat,
        height: CGFloat
    ) -> LinearGradient {
        guard isNarrow, height > 0, linePitch > 0 else {
            return LinearGradient(
                stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .white, location: 0.07),
                    .init(color: .white, location: 0.9),
                    .init(color: .clear, location: 1)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        func location(_ y: CGFloat) -> CGFloat {
            min(1, max(0, y / height))
        }
        let dimmed = Color.white.opacity(0.35)
        return LinearGradient(
            stops: [
                .init(color: .clear, location: location(anchorY - linePitch * 1.55)),
                .init(color: dimmed, location: location(anchorY - linePitch * 1.4)),
                .init(color: dimmed, location: location(anchorY - linePitch * 0.62)),
                .init(color: .white, location: location(anchorY - linePitch * 0.42)),
                .init(color: .white, location: location(anchorY + linePitch * 0.42)),
                .init(color: dimmed, location: location(anchorY + linePitch * 0.62)),
                .init(color: dimmed, location: location(anchorY + linePitch * 1.4)),
                .init(color: .clear, location: location(anchorY + linePitch * 1.55))
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    private var scrollSpeedIndicator: some View {
        HStack(spacing: 12) {
            Image(systemName: "chevron.left")
            Text(String(format: "%.1f 字/秒", controller.scrollSpeed))
                .font(.headline.monospacedDigit())
            Image(systemName: "chevron.right")
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 18)
        .frame(height: 50)
        .glassEffect(.regular.tint(.black.opacity(0.38)), in: .capsule)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("滚动速度")
        .accessibilityValue(String(format: "每秒 %.1f 个字", controller.scrollSpeed))
        .accessibilityIdentifier("scrollSpeedSwipeIndicator")
    }

    private func responsiveFontSize(isLandscape: Bool) -> CGFloat {
        displaySettings.fontSize.pointSize * (isLandscape ? 0.86 : 1)
    }

    private func errorBanner(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle.fill")
            .font(.caption.weight(.medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.red.opacity(0.45), in: Capsule())
            .glassEffect(.regular.tint(.red.opacity(0.35)), in: .capsule)
            .lineLimit(2)
            .accessibilityIdentifier("sessionErrorBanner")
    }

    private func closeSession() {
        guard !isClosing else { return }
        isClosing = true
        Task {
            await controller.finish()
            dismiss()
        }
    }

    private func finishScrollSpeedAdjustment() {
        guard controller.isAdjustingScrollSpeed else { return }
        controller.finishScrollSpeedAdjustment()
        onScrollSpeedChanged(controller.scrollSpeed)
    }

    private func updateIdleTimer(for phase: ScenePhase) {
        PromptSessionIdleTimerCoordinator.shared.update(
            isActive: isPromptSessionVisible && phase == .active,
            owner: idleTimerOwner
        )
    }

    private var cameraUnavailableMessage: String {
        #if targetEnvironment(simulator)
        "模拟器中相机不可用"
        #else
        "相机不可用"
        #endif
    }
}

private struct MirrorSessionSettingsPanel: View {
    @Binding var settings: PromptDisplaySettings
    let scrollSpeed: Binding<Double>
    let canAdjustScrollSpeed: Bool
    let isLandscape: Bool
    let usesColumns: Bool
    @Binding var showsSessionControls: Bool
    let onClose: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                panelHeader

                if usesColumns {
                    HStack(alignment: .top, spacing: 16) {
                        mirrorControls
                            .frame(maxWidth: .infinity, alignment: .topLeading)

                        Divider()

                        readingControls
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                } else {
                    mirrorControls
                    Divider()
                    readingControls
                }
            }
            .padding(16)
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .background(.black.opacity(0.48), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .glassEffect(
            .regular.tint(.black.opacity(0.36)),
            in: .rect(cornerRadius: 24)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(.white.opacity(0.14), lineWidth: 1)
        }
        .accessibilityAddTraits(.isModal)
        .accessibilityIdentifier("mirrorSessionSettingsPanel")
    }

    private var panelHeader: some View {
        HStack(spacing: 10) {
            Label("镜像设置", systemImage: "arrow.left.and.right")
                .font(.headline)

            Spacer(minLength: 8)

            Text(isLandscape ? "横屏" : "请旋转")
                .font(.caption2.weight(.bold))
                .foregroundStyle(isLandscape ? Color.green : Color.orange)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(.white.opacity(0.08), in: Capsule())

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .frame(width: 32, height: 32)
                    .background(.white.opacity(0.08), in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭镜像设置")
            .accessibilityIdentifier("closeMirrorSettingsButton")
        }
    }

    private var mirrorControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("镜像提词", isOn: $settings.mirrorEnabled)
                .font(.subheadline.weight(.semibold))
                .tint(.indigo)
                .accessibilityIdentifier("sessionMirrorToggle")

            if settings.mirrorEnabled {
                VStack(alignment: .leading, spacing: 6) {
                    settingLabel("镜像方向")

                    Picker("镜像方向", selection: $settings.mirrorAxis) {
                        ForEach(PromptMirrorAxis.allCases) { axis in
                            Text(axis.label).tag(axis)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("sessionMirrorAxisPicker")

                    Text(
                        isLandscape
                            ? settings.mirrorAxis.description
                            : "将设备旋转到横屏以启用镜像。"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var readingControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                settingLabel("阅读位置")

                Picker("阅读位置", selection: $settings.readingPosition) {
                    ForEach(PromptReadingPosition.allCases) { position in
                        Text(position.label).tag(position)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("sessionReadingPositionPicker")
            }

            VStack(alignment: .leading, spacing: 6) {
                settingLabel("字号")

                Picker("字号", selection: $settings.fontSize) {
                    ForEach(PromptFontSize.allCases) { size in
                        Text(size.label).tag(size)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("sessionFontSizePicker")
            }

            if canAdjustScrollSpeed {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        settingLabel("滚动速度")
                        Spacer()
                        Text(String(format: "%.1f 字/秒", scrollSpeed.wrappedValue))
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.secondary)
                    }

                    Slider(
                        value: scrollSpeed,
                        in: PromptScrollSpeedAdjustment.minimumSpeed...PromptScrollSpeedAdjustment.maximumSpeed,
                        step: PromptScrollSpeedAdjustment.speedStep
                    )
                    .tint(.indigo)
                    .accessibilityIdentifier("sessionScrollSpeedSlider")
                }
            }

            Toggle("显示播放控制", isOn: $showsSessionControls)
                .font(.subheadline.weight(.semibold))
                .tint(.indigo)
                .accessibilityIdentifier("sessionControlsToggle")
        }
    }

    private func settingLabel(_ title: String) -> some View {
        Text(title)
            .font(.caption2.weight(.bold))
            .foregroundStyle(.secondary)
    }
}

private struct BottomControlOverlayHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct CloseControlMaxYKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct AudioMeter: View {
    @Bindable var follower: SpeechFollower

    var body: some View {
        HStack(alignment: .center, spacing: 2) {
            ForEach(Array(follower.audioLevels.suffix(14).enumerated()), id: \.offset) { _, level in
                Capsule()
                    .fill(.white.opacity(0.38 + min(0.5, level * 2)))
                    .frame(width: 3, height: max(3, min(18, 3 + level * 30)))
            }
        }
        .frame(maxHeight: .infinity)
    }
}

struct RecordControlPresentation: Equatable {
    let showsStopShape: Bool
    let showsActivity: Bool
    let isEnabled: Bool
    let accessibilityLabel: String
    let accessibilityValue: String

    init(recordingState: CaptureRecordingState, canStartRecording: Bool) {
        switch recordingState {
        case .idle:
            showsStopShape = false
            showsActivity = false
            isEnabled = canStartRecording
            accessibilityLabel = "开始录制"
            accessibilityValue = canStartRecording ? "待开始" : "录制不可用"
        case .starting:
            showsStopShape = false
            showsActivity = true
            isEnabled = true
            accessibilityLabel = "结束并保存"
            accessibilityValue = "正在准备录制"
        case .recording:
            showsStopShape = true
            showsActivity = false
            isEnabled = true
            accessibilityLabel = "结束并保存"
            accessibilityValue = "录制中"
        case .stopping:
            showsStopShape = true
            showsActivity = true
            isEnabled = false
            accessibilityLabel = "正在结束录制"
            accessibilityValue = "正在结束录制"
        case .saving:
            showsStopShape = false
            showsActivity = true
            isEnabled = false
            accessibilityLabel = "正在保存录制"
            accessibilityValue = "正在保存到相册"
        }
    }
}

private struct RecordButton: View {
    let recordingState: CaptureRecordingState
    let canStartRecording: Bool
    let reduceMotion: Bool
    let action: () -> Void

    private var presentation: RecordControlPresentation {
        RecordControlPresentation(
            recordingState: recordingState,
            canStartRecording: canStartRecording
        )
    }

    private var stateAnimation: Animation? {
        reduceMotion ? nil : .snappy(duration: 0.3)
    }

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .stroke(.white.opacity(presentation.isEnabled ? 0.95 : 0.42), lineWidth: 4)
                    .frame(width: 76, height: 76)

                RoundedRectangle(
                    cornerRadius: presentation.showsStopShape ? 7 : 30,
                    style: .continuous
                )
                .fill(.red)
                .frame(
                    width: presentation.showsStopShape ? 30 : 60,
                    height: presentation.showsStopShape ? 30 : 60
                )
                .animation(stateAnimation, value: presentation.showsStopShape)

                if presentation.showsActivity {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.white)
                        .padding(5)
                        .background(.black.opacity(0.55), in: Circle())
                        .offset(x: 27, y: -27)
                        .transition(.scale.combined(with: .opacity))
                        .accessibilityHidden(true)
                }
            }
            .frame(width: 84, height: 84)
            .animation(stateAnimation, value: presentation.showsActivity)
        }
        .buttonStyle(.plain)
        .disabled(!presentation.isEnabled)
        .accessibilityLabel(presentation.accessibilityLabel)
        .accessibilityValue(presentation.accessibilityValue)
        .accessibilityIdentifier("recordButton")
    }
}

private struct SavedRecordingThumbnail: View {
    let image: UIImage

    var body: some View {
        ZStack {
            Circle()
                .fill(.black.opacity(0.18))
                .glassEffect(.regular.tint(.white.opacity(0.08)).interactive(), in: .circle)

            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: 54, height: 54)
                .clipShape(Circle())
                .accessibilityHidden(true)

            RecordSideControlSymbol(systemName: "photo.on.rectangle.angled")
                .background(.black.opacity(0.36), in: Circle())
        }
        .frame(width: 58, height: 58)
        .overlay {
            Circle()
                .stroke(.white.opacity(0.5), lineWidth: 1)
        }
        .contentShape(Circle())
    }
}

private struct SavedRecordingsLibraryIcon: View {
    var body: some View {
        RecordSideControlSurface {
            RecordSideControlSymbol(systemName: "photo.on.rectangle.angled")
        }
    }
}

private struct RecordSideControlSurface<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        ZStack {
            Circle()
                .fill(.black.opacity(0.18))

            content
        }
        .frame(width: 58, height: 58)
        .glassEffect(.regular.tint(.white.opacity(0.08)).interactive(), in: .circle)
        .overlay {
            Circle()
                .stroke(.white.opacity(0.5), lineWidth: 1)
        }
        .contentShape(Circle())
    }
}

private struct RecordSideControlSymbol: View {
    let systemName: String

    var body: some View {
        Image(systemName: systemName)
            .symbolRenderingMode(.monochrome)
            .imageScale(.medium)
            .font(.system(size: 20, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 42, height: 42)
            .accessibilityHidden(true)
    }
}


/// Detects volume-button presses by observing the system output volume and
/// resetting it to the middle after each press, the classic camera-app
/// technique. AVCaptureEventInteraction did not deliver events in this app,
/// so this uses KVO on AVAudioSession.outputVolume plus a hidden
/// MPVolumeView, which also suppresses the system volume HUD.
private struct VolumeButtonObserverView: UIViewRepresentable {
    let isEnabled: Bool
    let action: () -> Void

    final class Coordinator: NSObject {
        var action: () -> Void = {}
        var isEnabled = false
        private var observation: NSKeyValueObservation?
        private weak var volumeSlider: UISlider?
        private var isResetting = false
        private var lastTrigger = Date.distantPast
        private let targetVolume: Float = 0.5

        func start(volumeView: MPVolumeView) {
            volumeSlider = volumeView.subviews.compactMap { $0 as? UISlider }.first
            let session = AVAudioSession.sharedInstance()
            // Do not change the category: the capture session owns it.
            try? session.setActive(true)
            resetVolume()
            observation = session.observe(\.outputVolume, options: [.new]) { [weak self] _, change in
                guard let self, let volume = change.newValue else { return }
                DispatchQueue.main.async { self.handle(volume: volume) }
            }
        }

        func retryStartIfNeeded(volumeView: MPVolumeView) {
            guard observation == nil else { return }
            start(volumeView: volumeView)
        }

        func stop() {
            observation?.invalidate()
            observation = nil
        }

        func setEnabled(_ enabled: Bool) {
            isEnabled = enabled
            if enabled { resetVolume() }
        }

        private func handle(volume: Float) {
            guard isEnabled, !isResetting else { return }
            guard abs(volume - targetVolume) > 0.01 else { return }
            let now = Date()
            guard now.timeIntervalSince(lastTrigger) > 0.4 else {
                resetVolume()
                return
            }
            lastTrigger = now
            action()
            resetVolume()
        }

        private func resetVolume() {
            isResetting = true
            volumeSlider?.setValue(targetVolume, animated: false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.isResetting = false
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MPVolumeView {
        let view = MPVolumeView(frame: CGRect(x: -1000, y: -1000, width: 10, height: 10))
        view.showsVolumeSlider = true
        view.showsRouteButton = false
        // Must stay technically visible (alpha > 0, offscreen frame) or the
        // system ignores the volume view and its slider.
        view.alpha = 0.01
        view.isUserInteractionEnabled = false
        context.coordinator.action = action
        context.coordinator.isEnabled = isEnabled
        // The slider only exists after the view enters a window; start then.
        DispatchQueue.main.async { context.coordinator.start(volumeView: view) }
        return view
    }

    func updateUIView(_ uiView: MPVolumeView, context: Context) {
        context.coordinator.action = action
        context.coordinator.setEnabled(isEnabled)
        context.coordinator.retryStartIfNeeded(volumeView: uiView)
    }

    static func dismantleUIView(_ uiView: MPVolumeView, coordinator: Coordinator) {
        coordinator.stop()
    }
}
