import Observation
import SwiftUI
import UIKit

enum SessionMode: String, CaseIterable, Identifiable, Codable {
    case read
    case record

    var id: String { rawValue }

    var label: String {
        switch self {
        case .read: "提词"
        case .record: "录制"
        }
    }

    var icon: String {
        switch self {
        case .read: "text.line.first.and.arrowtriangle.forward"
        case .record: "video.fill"
        }
    }
}

enum FollowMode: String, CaseIterable, Identifiable, Codable {
    case wordTracking
    case classic
    case voiceActivated

    var id: String { rawValue }

    var label: String {
        switch self {
        case .wordTracking: "逐字跟随"
        case .classic: "匀速滚动"
        case .voiceActivated: "声控滚动"
        }
    }

    var shortLabel: String {
        switch self {
        case .wordTracking: "跟随"
        case .classic: "匀速"
        case .voiceActivated: "声控"
        }
    }

    var description: String {
        switch self {
        case .wordTracking: "跟随并高亮你正在读的字词。"
        case .classic: "以固定速度滚动，不使用麦克风。"
        case .voiceActivated: "说话时滚动，停顿时暂停。"
        }
    }

    var icon: String {
        switch self {
        case .wordTracking: "text.word.spacing"
        case .classic: "arrow.down.circle"
        case .voiceActivated: "waveform.circle"
        }
    }

    var requiresMicrophone: Bool { self != .classic }
}

enum PromptReadingPosition: String, CaseIterable, Identifiable, Codable {
    case nearCamera
    case center

    var id: String { rawValue }

    var label: String {
        switch self {
        case .nearCamera: "靠近镜头"
        case .center: "居中"
        }
    }

    var description: String {
        switch self {
        case .nearCamera: "让当前行靠近前置镜头，眼神更自然。"
        case .center: "让当前行保持在屏幕中央。"
        }
    }
}

enum PromptMirrorAxis: String, CaseIterable, Identifiable, Codable {
    case horizontal
    case vertical
    case both

    var id: String { rawValue }

    var label: String {
        switch self {
        case .horizontal: "水平"
        case .vertical: "垂直"
        case .both: "双向"
        }
    }

    var description: String {
        switch self {
        case .horizontal: "左右翻转，适用于标准提词器玻璃。"
        case .vertical: "上下翻转。"
        case .both: "两个方向都翻转。"
        }
    }

    var scaleX: CGFloat {
        switch self {
        case .horizontal, .both: -1
        case .vertical: 1
        }
    }

    var scaleY: CGFloat {
        switch self {
        case .vertical, .both: -1
        case .horizontal: 1
        }
    }
}

struct PromptMirrorPresentation {
    static func isActive(
        enabled: Bool,
        sessionMode: SessionMode,
        viewportSize: CGSize
    ) -> Bool {
        enabled
            && sessionMode == .read
            && viewportSize.width > viewportSize.height
    }

    /// SwiftUI's negative horizontal scale also reverses the UIKit view's
    /// local pan coordinates. Convert that content-space translation back to
    /// the direction of the user's gesture on the physical device so swiping
    /// right always increases speed.
    static func deviceHorizontalTranslation(
        from contentTranslation: CGFloat,
        isActive: Bool,
        axis: PromptMirrorAxis
    ) -> CGFloat {
        guard isActive else { return contentTranslation }
        return contentTranslation * axis.scaleX
    }
}

enum PromptFontFamily: String, CaseIterable, Identifiable, Codable {
    case sans
    case serif
    case mono
    case dyslexia

    var id: String { rawValue }

    var label: String {
        switch self {
        case .sans: "无衬线"
        case .serif: "衬线"
        case .mono: "等宽"
        case .dyslexia: "阅读障碍友好"
        }
    }

    func uiFont(size: CGFloat, weight: UIFont.Weight = .semibold) -> UIFont {
        let base = UIFont.systemFont(ofSize: size, weight: weight)
        switch self {
        case .sans:
            return base
        case .serif:
            guard let descriptor = base.fontDescriptor.withDesign(.serif) else { return base }
            return UIFont(descriptor: descriptor, size: size)
        case .mono:
            guard let descriptor = base.fontDescriptor.withDesign(.monospaced) else {
                return UIFont.monospacedSystemFont(ofSize: size, weight: weight)
            }
            return UIFont(descriptor: descriptor, size: size)
        case .dyslexia:
            return UIFont(name: "OpenDyslexicThree-Regular", size: size)
                ?? UIFont(name: "OpenDyslexic3", size: size)
                ?? UIFont(descriptor: base.fontDescriptor.withDesign(.rounded) ?? base.fontDescriptor, size: size)
        }
    }

    func swiftUIFont(size: CGFloat, weight: Font.Weight = .semibold) -> Font {
        switch self {
        case .sans:
            return .system(size: size, weight: weight)
        case .serif:
            return .system(size: size, weight: weight, design: .serif)
        case .mono:
            return .system(size: size, weight: weight, design: .monospaced)
        case .dyslexia:
            return .custom("OpenDyslexicThree-Regular", size: size)
        }
    }
}

enum PromptFontSize: String, CaseIterable, Identifiable, Codable {
    case xs
    case sm
    case lg
    case xl

    var id: String { rawValue }
    var label: String {
        switch self {
        case .xs: "特小"
        case .sm: "小"
        case .lg: "大"
        case .xl: "特大"
        }
    }

    /// Fullscreen iPhone sizes corresponding to the four macOS size presets.
    var pointSize: CGFloat {
        switch self {
        case .xs: 28
        case .sm: 34
        case .lg: 44
        case .xl: 56
        }
    }
}

enum PromptColorPreset: String, CaseIterable, Identifiable, Codable {
    case white
    case yellow
    case green
    case blue
    case pink
    case orange

    var id: String { rawValue }

    var label: String {
        switch self {
        case .white: "白色"
        case .yellow: "黄色"
        case .green: "绿色"
        case .blue: "蓝色"
        case .pink: "粉色"
        case .orange: "橙色"
        }
    }

    var uiColor: UIColor {
        switch self {
        case .white: .white
        case .yellow: UIColor(red: 1, green: 214 / 255, blue: 10 / 255, alpha: 1)
        case .green: UIColor(red: 51 / 255, green: 214 / 255, blue: 74 / 255, alpha: 1)
        case .blue: UIColor(red: 79 / 255, green: 140 / 255, blue: 1, alpha: 1)
        case .pink: UIColor(red: 1, green: 97 / 255, blue: 145 / 255, alpha: 1)
        case .orange: UIColor(red: 1, green: 158 / 255, blue: 10 / 255, alpha: 1)
        }
    }

    var color: Color { Color(uiColor: uiColor) }
}

enum CueBrightness: String, CaseIterable, Identifiable, Codable {
    case dim
    case low
    case medium
    case bright

    var id: String { rawValue }
    var label: String {
        switch self {
        case .dim: "暗淡"
        case .low: "较暗"
        case .medium: "适中"
        case .bright: "明亮"
        }
    }

    var unreadOpacity: Double {
        switch self {
        case .dim: 0.2
        case .low: 0.35
        case .medium: 0.5
        case .bright: 0.8
        }
    }

    var readOpacity: Double {
        switch self {
        case .dim: 0.5
        case .low: 0.6
        case .medium: 0.7
        case .bright: 1
        }
    }
}

struct PromptSessionConfiguration: Equatable {
    let script: String
    let sessionMode: SessionMode
    let cameraEnabled: Bool
    let followMode: FollowMode
    let mirrorEnabled: Bool
    let mirrorAxis: PromptMirrorAxis
    let readingPosition: PromptReadingPosition
    let scrollSpeed: Double
    let fontFamily: PromptFontFamily
    let fontSize: PromptFontSize
    let textColor: PromptColorPreset
    let cueColor: PromptColorPreset
    let cueBrightness: CueBrightness
    let overlayOpacity: Double
    let speechLocaleIdentifier: String

    var usesCamera: Bool { cameraEnabled || sessionMode == .record }
    var requiresAudioCapture: Bool { followMode.requiresMicrophone || sessionMode == .record }
    /// Audio analysis powers Word Tracking and Voice-Activated scrolling. A
    /// Classic recording still captures microphone audio in the movie, but it
    /// does not need per-buffer speech or level processing.
    var audioAnalysisEnabled: Bool { followMode.requiresMicrophone }
}

struct PromptDisplaySettings: Equatable {
    var mirrorEnabled: Bool
    var mirrorAxis: PromptMirrorAxis
    var readingPosition: PromptReadingPosition
    var fontSize: PromptFontSize

    init(configuration: PromptSessionConfiguration) {
        mirrorEnabled = configuration.mirrorEnabled
        mirrorAxis = configuration.mirrorAxis
        readingPosition = configuration.readingPosition
        fontSize = configuration.fontSize
    }
}
