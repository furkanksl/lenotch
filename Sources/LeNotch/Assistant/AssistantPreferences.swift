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
    case qwen35_2B = "qwen3.5-2b-4bit"
    case qwen35_4B = "qwen3.5-4b-4bit"
    case qwen25_3B = "qwen2.5-3b-4bit"
    case qwen25_1_5B = "qwen2.5-1.5b-4bit"
    case qwen3_4B = "qwen3-4b-4bit"

    static let recommended: LocalMLXModelOption = .qwen35_2B

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .qwen35_2B: "Qwen 3.5 2B"
        case .qwen35_4B: "Qwen 3.5 4B"
        case .qwen25_3B: "Qwen 2.5 3B"
        case .qwen25_1_5B: "Qwen 2.5 1.5B"
        case .qwen3_4B: "Qwen 3 4B"
        }
    }

    var detail: String {
        switch self {
        case .qwen35_2B: "Recommended · 1.7 GB · quick, natural replies and reliable tool use."
        case .qwen35_4B: "Most capable · 3 GB · best for Macs with 16 GB or more."
        case .qwen25_3B: "Older · 1.8 GB · less reliable with tools."
        case .qwen25_1_5B: "Older and smallest · 1 GB · often skips tools in longer chats."
        case .qwen3_4B: "Older · 2.3 GB · capable but slower than Qwen 3.5."
        }
    }

    var repository: String {
        switch self {
        case .qwen35_2B: "mlx-community/Qwen3.5-2B-4bit"
        case .qwen35_4B: "mlx-community/Qwen3.5-4B-4bit"
        case .qwen25_3B: "mlx-community/Qwen2.5-3B-Instruct-4bit"
        case .qwen25_1_5B: "mlx-community/Qwen2.5-1.5B-Instruct-4bit"
        case .qwen3_4B: "mlx-community/Qwen3-4B-4bit"
        }
    }

    /// Pinned HuggingFace commit SHAs so downloaded artifacts never drift silently.
    var revision: String {
        switch self {
        case .qwen35_2B: "674aaa7240b91e8012fcad5d791b7dfe5ba90207"
        case .qwen35_4B: "0e7ffd5c629ef7719d4cbc04069232580bfa9d9c"
        case .qwen25_3B: "4f83f8f146fdf28b512a06562b671d7af4fab457"
        case .qwen25_1_5B: "8b403126fc14f14cfc99bb4cfa72ecbc129ea677"
        case .qwen3_4B: "4dcb3d101c2a062e5c1d4bb173588c54ea6c4d25"
        }
    }

    var estimatedRAMMB: Int {
        switch self {
        case .qwen35_2B: 1700
        case .qwen35_4B: 3100
        case .qwen25_3B: 1950
        case .qwen25_1_5B: 1100
        case .qwen3_4B: 2450
        }
    }

    /// How this model should be sampled and how much conversation it may hold.
    var generation: LocalModelGeneration {
        switch self {
        case .qwen35_2B, .qwen35_4B:
            // Qwen 3.5 model cards, non-thinking "general" settings. Hybrid attention keeps only one
            // layer in four in the KV cache, so these can hold a long conversation cheaply.
            LocalModelGeneration(temperature: 0.7, topP: 0.8, topK: 20, presencePenalty: 1.5, repetitionPenalty: nil, contextBudget: 12_000)
        case .qwen3_4B:
            // Qwen 3 card, non-thinking mode. Full attention on every layer: a smaller budget keeps the
            // KV cache within a few hundred MB.
            LocalModelGeneration(temperature: 0.7, topP: 0.8, topK: 20, presencePenalty: 1.0, repetitionPenalty: nil, contextBudget: 5_000)
        case .qwen25_3B, .qwen25_1_5B:
            // Qwen 2.5's generation_config.json, but cooler: at 0.7 these small models skip tools and
            // invent answers; tool-calling evaluations run them near 0.
            LocalModelGeneration(temperature: 0.2, topP: 0.8, topK: 20, presencePenalty: nil, repetitionPenalty: 1.05, contextBudget: 7_000)
        }
    }
}

/// Sampling and context limits for one local model, taken from its publisher's recommendations.
struct LocalModelGeneration: Equatable, Sendable {
    var temperature: Float
    var topP: Float
    var topK: Int
    var presencePenalty: Float?
    var repetitionPenalty: Float?
    /// Tokens of conversation (prompt, tools and history) to hold before compacting.
    var contextBudget: Int
    var maxOutputTokens = 640
    /// Hybrid-thinking models answer directly: the notch wants a quick reply, not a reasoning trace.
    var templateContext: [String: Bool] { ["enable_thinking": false] }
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
        self.localModel = LocalMLXModelOption(rawValue: defaults.string(forKey: Key.localModel) ?? "") ?? .recommended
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
