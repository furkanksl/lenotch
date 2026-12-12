import Foundation
import Observation

enum AssistantProviderKind: String, CaseIterable, Identifiable, Codable, Sendable {
    case chatGPT = "chatgpt"
    case localMLX = "local_mlx"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .chatGPT: "Connected ChatGPT"
        case .localMLX: "On this Mac (Local MLX)"
        }
    }

    var shortLabel: String {
        switch self {
        case .chatGPT: "ChatGPT"
        case .localMLX: "Local"
        }
    }
}

enum LocalMLXModelOption: String, CaseIterable, Identifiable, Codable, Sendable {
    case qwen25_3B = "qwen2.5-3b-4bit"
    case qwen25_1_5B = "qwen2.5-1.5b-4bit"
    case qwen3_4B = "qwen3-4b-4bit"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .qwen25_3B: "Qwen 2.5 3B (4-bit)"
        case .qwen25_1_5B: "Qwen 2.5 1.5B Compact (4-bit)"
        case .qwen3_4B: "Qwen 3 4B (4-bit)"
        }
    }

    var detail: String {
        switch self {
        case .qwen25_3B: "Recommended default · ~1.8 GB weights · stays under 2.5 GB active RAM."
        case .qwen25_1_5B: "Compact option for 8 GB Macs · ~1.0 GB weights · very fast responses."
        case .qwen3_4B: "Higher reasoning quality · ~2.3 GB weights · near the 2.5 GB budget ceiling."
        }
    }

    var repository: String {
        switch self {
        case .qwen25_3B: "mlx-community/Qwen2.5-3B-Instruct-4bit"
        case .qwen25_1_5B: "mlx-community/Qwen2.5-1.5B-Instruct-4bit"
        case .qwen3_4B: "mlx-community/Qwen3-4B-4bit"
        }
    }

    /// Pinned HuggingFace commit SHAs so downloaded artifacts never drift silently.
    var revision: String {
        switch self {
        case .qwen25_3B: "4f83f8f146fdf28b512a06562b671d7af4fab457"
        case .qwen25_1_5B: "8b403126fc14f14cfc99bb4cfa72ecbc129ea677"
        case .qwen3_4B: "4dcb3d101c2a062e5c1d4bb173588c54ea6c4d25"
        }
    }

    var estimatedRAMMB: Int {
        switch self {
        case .qwen25_3B: 1950
        case .qwen25_1_5B: 1100
        case .qwen3_4B: 2450
        }
    }
}

@MainActor @Observable
final class AssistantPreferences {
    static let shared = AssistantPreferences()

    nonisolated static let defaultChatGPTModel = "gpt-6-luna"
    nonisolated static let presetChatGPTModels = ["gpt-6-luna", "gpt-6.1-sol"]
    nonisolated static let maxLocalRAMBudgetMB = 2560
    nonisolated static let localGPUCacheLimitBytes = 256 * 1024 * 1024
    nonisolated static let silenceDurationRange = 1.0...5.0
    nonisolated static let silenceDurationStep = 0.5
    private static let defaultSilenceDuration = 2.0
    // The picker edits a wall-clock time, independent of any particular day's DST transitions.
    static let dailyBriefTimeCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }()

    enum Key {
        static let provider = "lenotch.assistant.provider"
        static let chatGPTModel = "lenotch.assistant.chatgpt.model"
        static let localModel = "lenotch.assistant.local.model"
        static let idleUnloadMinutes = "lenotch.assistant.local.idleUnloadMinutes"
        static let sendAfterPause = "lenotch.assistant.voice.sendAfterPause"
        static let silenceDuration = "lenotch.assistant.voice.silenceDuration"
        static let dailyBriefEnabled = "lenotch.assistant.dailyBrief.enabled"
        static let dailyBriefHour = "lenotch.assistant.dailyBrief.hour"
        static let dailyBriefMinute = "lenotch.assistant.dailyBrief.minute"
        static let screenshotRetentionDays = "lenotch.assistant.screenshotRetentionDays"
        static let allowLocalWebSearch = "lenotch.assistant.local.webSearch"
        static let allowLocalWebFetch = "lenotch.assistant.local.webFetch"
        static let allowShortcuts = "lenotch.assistant.tools.shortcuts"
        static let allowedShortcuts = "lenotch.assistant.tools.allowedShortcuts"
    }

    @ObservationIgnored private let defaults: UserDefaults

    var provider: AssistantProviderKind {
        didSet { defaults.set(provider.rawValue, forKey: Key.provider) }
    }

    var chatGPTModel: String {
        didSet {
            let trimmed = chatGPTModel.trimmingCharacters(in: .whitespacesAndNewlines)
            let value = trimmed.isEmpty ? Self.defaultChatGPTModel : trimmed
            if value != chatGPTModel { chatGPTModel = value }
            defaults.set(value, forKey: Key.chatGPTModel)
        }
    }

    var localModel: LocalMLXModelOption {
        didSet { defaults.set(localModel.rawValue, forKey: Key.localModel) }
    }

    var idleUnloadMinutes: Int {
        didSet {
            let clamped = min(max(idleUnloadMinutes, 1), 60)
            if clamped != idleUnloadMinutes { idleUnloadMinutes = clamped }
            defaults.set(clamped, forKey: Key.idleUnloadMinutes)
        }
    }

    var sendAfterPause: Bool {
        didSet { defaults.set(sendAfterPause, forKey: Key.sendAfterPause) }
    }

    /// The number of quiet seconds after speech before the Assistant stops listening.
    var silenceDuration: Double {
        didSet {
            let normalized = Self.normalizedSilenceDuration(silenceDuration)
            if normalized != silenceDuration { silenceDuration = normalized }
            defaults.set(normalized, forKey: Key.silenceDuration)
        }
    }

    var dailyBriefEnabled: Bool {
        didSet {
            defaults.set(dailyBriefEnabled, forKey: Key.dailyBriefEnabled)
            onSchedulePreferenceChange?()
        }
    }

    private(set) var dailyBriefHour: Int
    private(set) var dailyBriefMinute: Int

    var dailyBriefTime: Date {
        get {
            // The reference date is midnight UTC; only the time is shown in Settings.
            Date(timeIntervalSinceReferenceDate: TimeInterval(dailyBriefHour * 3600 + dailyBriefMinute * 60))
        }
        set {
            let components = Self.dailyBriefTimeCalendar.dateComponents([.hour, .minute], from: newValue)
            guard let hour = components.hour, let minute = components.minute,
                  hour != dailyBriefHour || minute != dailyBriefMinute else { return }
            dailyBriefHour = hour
            dailyBriefMinute = minute
            defaults.set(hour, forKey: Key.dailyBriefHour)
            defaults.set(minute, forKey: Key.dailyBriefMinute)
            onSchedulePreferenceChange?()
        }
    }

    var screenshotRetentionDays: Int {
        didSet {
            let clamped = min(max(screenshotRetentionDays, 1), 90)
            if clamped != screenshotRetentionDays { screenshotRetentionDays = clamped }
            defaults.set(clamped, forKey: Key.screenshotRetentionDays)
        }
    }

    var allowLocalWebSearch: Bool {
        didSet { defaults.set(allowLocalWebSearch, forKey: Key.allowLocalWebSearch) }
    }

    var allowLocalWebFetch: Bool {
        didSet { defaults.set(allowLocalWebFetch, forKey: Key.allowLocalWebFetch) }
    }

    var allowShortcuts: Bool {
        didSet { defaults.set(allowShortcuts, forKey: Key.allowShortcuts) }
    }

    /// Empty means any shortcut may be proposed and confirmed per run; non-empty restricts execution to listed names.
    var allowedShortcuts: [String] {
        didSet { defaults.set(allowedShortcuts, forKey: Key.allowedShortcuts) }
    }

    @ObservationIgnored var onSchedulePreferenceChange: (() -> Void)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.provider = AssistantProviderKind(rawValue: defaults.string(forKey: Key.provider) ?? "") ?? .chatGPT
        let savedModel = defaults.string(forKey: Key.chatGPTModel)?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.chatGPTModel = (savedModel?.isEmpty == false ? savedModel! : Self.defaultChatGPTModel)
        self.localModel = LocalMLXModelOption(rawValue: defaults.string(forKey: Key.localModel) ?? "") ?? .qwen25_3B
        let savedIdle = defaults.object(forKey: Key.idleUnloadMinutes) as? Int
        self.idleUnloadMinutes = min(max(savedIdle ?? 5, 1), 60)
        self.sendAfterPause = defaults.object(forKey: Key.sendAfterPause) as? Bool ?? false
        let savedDuration = defaults.object(forKey: Key.silenceDuration) as? Double
        self.silenceDuration = Self.normalizedSilenceDuration(savedDuration ?? Self.defaultSilenceDuration)
        self.dailyBriefEnabled = defaults.object(forKey: Key.dailyBriefEnabled) as? Bool ?? true
        let savedHour = defaults.object(forKey: Key.dailyBriefHour) as? Int
        self.dailyBriefHour = min(max(savedHour ?? 9, 0), 23)
        let savedMinute = defaults.object(forKey: Key.dailyBriefMinute) as? Int
        self.dailyBriefMinute = min(max(savedMinute ?? 0, 0), 59)
        let savedRetention = defaults.object(forKey: Key.screenshotRetentionDays) as? Int
        self.screenshotRetentionDays = min(max(savedRetention ?? 7, 1), 90)
        self.allowLocalWebSearch = defaults.object(forKey: Key.allowLocalWebSearch) as? Bool ?? true
        self.allowLocalWebFetch = defaults.object(forKey: Key.allowLocalWebFetch) as? Bool ?? true
        self.allowShortcuts = defaults.object(forKey: Key.allowShortcuts) as? Bool ?? true
        self.allowedShortcuts = defaults.stringArray(forKey: Key.allowedShortcuts) ?? []
    }

    private static func normalizedSilenceDuration(_ duration: Double) -> Double {
        guard duration.isFinite else { return defaultSilenceDuration }
        let clamped = min(max(duration, silenceDurationRange.lowerBound), silenceDurationRange.upperBound)
        return (clamped / silenceDurationStep).rounded() * silenceDurationStep
    }

    func snapshot() -> AssistantPreferencesSnapshot {
        AssistantPreferencesSnapshot(
            provider: provider,
            chatGPTModel: chatGPTModel,
            localModel: localModel,
            idleUnloadMinutes: idleUnloadMinutes,
            dailyBriefEnabled: dailyBriefEnabled,
            dailyBriefHour: dailyBriefHour,
            dailyBriefMinute: dailyBriefMinute,
            screenshotRetentionDays: screenshotRetentionDays,
            allowLocalWebSearch: allowLocalWebSearch,
            allowLocalWebFetch: allowLocalWebFetch,
            allowShortcuts: allowShortcuts,
            allowedShortcuts: allowedShortcuts
        )
    }
}

struct AssistantPreferencesSnapshot: Equatable, Sendable {
    let provider: AssistantProviderKind
    let chatGPTModel: String
    let localModel: LocalMLXModelOption
    let idleUnloadMinutes: Int
    let dailyBriefEnabled: Bool
    let dailyBriefHour: Int
    let dailyBriefMinute: Int
    let screenshotRetentionDays: Int
    let allowLocalWebSearch: Bool
    let allowLocalWebFetch: Bool
    let allowShortcuts: Bool
    let allowedShortcuts: [String]
}
