import SwiftUI

/// Dedicated `SetupPage.assistant` page for configuring LeNotch Personal Assistant:
/// - Provider toggle (`Connected ChatGPT` vs `On this Mac (Local MLX)`)
/// - ChatGPT model selector (`gpt-6-luna` default, `gpt-6.1-sol`, or custom model ID)
/// - Local MLX model downloader, RAM budget telemetry (<= 2.5 GB), and idle unload timer
/// - Daily Brief schedule
/// - Voice Input pause detection and silence duration
/// - Web & safe tool permissions
/// - Memory & storage inspector, export backup, screenshot cache cleanup, and permissions deep-link
struct SetupAssistantPage: View {
    let coordinator: AssistantCoordinator?
    var reviewPermissions: () -> Void

    @Bindable private var preferences: AssistantPreferences
    @ObservedObject private var chatGPT = ChatGPTAccount.shared
    @State private var customModelText: String
    @State private var storageText = ""
    @State private var screenshotsText = ""
    @State private var residentMB = 0
    @State private var statusBanner: String?

    init(
        coordinator: AssistantCoordinator? = nil,
        preferences: AssistantPreferences = .shared,
        reviewPermissions: @escaping () -> Void
    ) {
        self.coordinator = coordinator
        self.preferences = preferences
        self.reviewPermissions = reviewPermissions
        _customModelText = State(initialValue: preferences.chatGPTModel)
    }

    private var localProvider: LocalMLXAssistantProvider {
        coordinator?.localProvider ?? LocalMLXAssistantProvider(option: preferences.localModel)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 36) {
            // Provider Section
            SetupGroup(title: "Model Provider") {
                SetupSegmented(
                    selection: Binding(
                        get: { preferences.provider.rawValue },
                        set: { raw in
                            if let kind = AssistantProviderKind(rawValue: raw) {
                                preferences.provider = kind
                            }
                        }
                    ),
                    options: AssistantProviderKind.allCases.map { ($0.rawValue, $0.title) }
                )
            } content: {
                if preferences.provider == .chatGPT {
                    chatGPTControls
                } else {
                    localMLXControls
                }
            }

            // Daily Brief Schedule
            SetupGroup("Daily Brief") {
                SetupToggleRow(
                    icon: .calendar,
                    title: "Send a Daily Brief",
                    detail: "Summarizes today's agenda, reminders, open tasks, and linked project notes. Fires on unlock if your Mac was asleep.",
                    isOn: $preferences.dailyBriefEnabled
                )
                if preferences.dailyBriefEnabled {
                    SetupRow(
                        icon: .bell,
                        title: "Delivery time",
                        detail: "Uses your Mac's local time zone."
                    ) {
                        DatePicker("Delivery time", selection: $preferences.dailyBriefTime, displayedComponents: .hourAndMinute)
                            .labelsHidden()
                            .datePickerStyle(.stepperField)
                            .environment(\.calendar, AssistantPreferences.dailyBriefTimeCalendar)
                            .environment(\.timeZone, AssistantPreferences.dailyBriefTimeCalendar.timeZone)
                    }
                }
            }

            SetupGroup("Voice Input") {
                SetupToggleRow(
                    icon: .mic,
                    title: "Send after a pause",
                    detail: "Detects pauses on your Mac. First use may download a small model. You can still stop manually.",
                    isOn: $preferences.sendAfterPause
                )
                if preferences.sendAfterPause {
                    SetupRow(
                        icon: .audioWave,
                        title: "Silence duration",
                        detail: "How long Assistant waits after you stop speaking."
                    ) {
                        Stepper(
                            "\(preferences.silenceDuration, format: .number) s",
                            value: $preferences.silenceDuration,
                            in: AssistantPreferences.silenceDurationRange,
                            step: AssistantPreferences.silenceDurationStep
                        )
                        .fixedSize()
                        .accessibilityLabel("Silence duration")
                        .accessibilityValue(Text("\(preferences.silenceDuration, format: .number) seconds"))
                    }
                }
            }

            // Web & Safe Tools
            SetupGroup("Web & Mac Tools") {
                SetupToggleRow(
                    icon: .external,
                    title: "Allow local web search",
                    detail: "Used when running in On this Mac (Local MLX) mode. All fetched page content is treated strictly as untrusted data.",
                    isOn: $preferences.allowLocalWebSearch
                )
                SetupToggleRow(
                    icon: .shield,
                    title: "Allow SSRF-safe web fetch",
                    detail: "Reads public HTTP(S) pages (blocks localhost, private LAN, and redirects; 512 KB cap).",
                    isOn: $preferences.allowLocalWebFetch
                )
                SetupToggleRow(
                    icon: .terminal,
                    title: "Allow macOS Shortcuts (confirmation required)",
                    detail: "Every Shortcut proposed by Assistant always displays an explicit confirmation card before running.",
                    isOn: $preferences.allowShortcuts
                )
            }

            // Memory & Storage
            SetupGroup("Memory & Storage") {
                SetupRow(
                    icon: .hardDrive,
                    title: "Local knowledge graph & files",
                    detail: storageText.isEmpty
                        ? "Stored locally in ~/Library/Application Support/lenotch/assistant/."
                        : "Using \(storageText) locally (screenshots cache: \(screenshotsText))."
                ) {
                    HStack(spacing: 8) {
                        Button("Export JSON") {
                            if let coordinator {
                                coordinator.exportBackupAndReveal()
                                statusBanner = "Exported assistant backup to backups/."
                            }
                        }
                        .buttonStyle(SetupButtonStyle(kind: .secondary))
                        .disabled(coordinator == nil)

                        Button("Clear Screenshots") {
                            let removed = (coordinator?.fileStore ?? AssistantFileStore()).clearAllScreenshots()
                            refreshStorageMetrics()
                            statusBanner = removed == 0 ? "Screenshot cache is already empty." : "Cleared \(removed) cached screenshots."
                        }
                        .buttonStyle(SetupButtonStyle(kind: .destructive))
                    }
                } below: {
                    if let statusBanner {
                        SetupStatusLine(kind: .info, text: statusBanner)
                    }
                }

                SetupRow(
                    icon: .video,
                    title: "Screenshot retention",
                    detail: "Automatically prunes context capture images older than \(preferences.screenshotRetentionDays) days."
                ) {
                    Stepper("\(preferences.screenshotRetentionDays) days", value: $preferences.screenshotRetentionDays, in: 1...90)
                        .frame(width: 110)
                }

                SetupRow(
                    icon: .shield,
                    title: "Permissions",
                    detail: "Microphone (voice), Accessibility (selected text), Screen Recording (pointer/window capture), and Calendar (daily brief)."
                ) {
                    Button("Review Permissions", action: reviewPermissions)
                        .buttonStyle(SetupButtonStyle(kind: .secondary))
                }
            }
        }
        .onAppear {
            customModelText = preferences.chatGPTModel
            refreshStorageMetrics()
        }
    }

    // MARK: - ChatGPT Provider Controls

    @ViewBuilder private var chatGPTControls: some View {
        SetupRow(
            icon: .chatGPT,
            active: chatGPT.isConnected,
            title: "Connected ChatGPT account",
            detail: chatGPT.isConnected
                ? "Uses LeNotch's independent ChatGPT OAuth session with hosted web search and vision."
                : "Connect your ChatGPT account in Setup → AI & Agents, or switch to On this Mac (Local MLX).",
            badge: chatGPT.isConnected ? SetupBadge(text: "Connected", icon: .tick) : SetupBadge(text: "Disconnected", tone: .neutral)
        ) { EmptyView() }

        SetupRow(
            icon: .magicWand,
            title: "ChatGPT model",
            detail: "Defaults to gpt-6-luna. Pick a preset or enter a custom model ID."
        ) {
            HStack(spacing: 6) {
                ForEach(AssistantPreferences.presetChatGPTModels, id: \.self) { preset in
                    let active = preferences.chatGPTModel == preset
                    Button(preset) {
                        preferences.chatGPTModel = preset
                        customModelText = preset
                    }
                    .buttonStyle(SetupButtonStyle(kind: active ? .primary : .secondary))
                }
            }
        } below: {
            HStack(spacing: 8) {
                TextField("Custom model ID (e.g. gpt-6-luna)", text: $customModelText)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 260)
                Button("Apply") {
                    preferences.chatGPTModel = customModelText
                    customModelText = preferences.chatGPTModel
                }
                .buttonStyle(SetupButtonStyle(kind: .secondary))
            }
        }
    }

    // MARK: - Local MLX Controls

    @ViewBuilder private var localMLXControls: some View {
        let selected = preferences.localModel
        let installed = localProvider.isInstalled(selected)
        let loaded = coordinator?.localProvider.isLoaded ?? false
        let downloading = coordinator?.isDownloadingLocalModel ?? false

        SetupRow(
            icon: .aiBrain,
            active: installed,
            title: selected.displayName,
            detail: selected.detail,
            badge: loaded
                ? SetupBadge(text: "Loaded", icon: .tick)
                : installed ? SetupBadge(text: "Installed", icon: .tick) : SetupBadge(text: "Not Downloaded", tone: .neutral)
        ) {
            HStack(spacing: 8) {
                if installed {
                    if loaded {
                        Button("Unload") {
                            coordinator?.unloadLocalModelNow()
                            refreshStorageMetrics()
                        }
                        .buttonStyle(SetupButtonStyle(kind: .secondary))
                    }
                    Button("Delete") {
                        coordinator?.deleteLocalModel(selected)
                        refreshStorageMetrics()
                    }
                    .buttonStyle(SetupButtonStyle(kind: .destructive))
                } else {
                    Button(downloading ? "Downloading…" : "Download") {
                        coordinator?.downloadSelectedLocalModel()
                    }
                    .buttonStyle(SetupButtonStyle(kind: .primary))
                    .disabled(downloading || coordinator == nil)
                }
            }
        } below: {
            VStack(alignment: .leading, spacing: 8) {
                Picker("Local MLX Model", selection: $preferences.localModel) {
                    ForEach(LocalMLXModelOption.allCases) { option in
                        Text(option.displayName).tag(option)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
                .disabled(downloading)

                if let err = coordinator?.localModelError, !err.isEmpty {
                    SetupStatusLine(kind: .failure, text: err)
                } else if let msg = coordinator?.localModelStatusMessage, !msg.isEmpty {
                    SetupStatusLine(kind: .info, text: msg)
                }
            }
        }

        if downloading {
            SetupProgressCard(
                status: coordinator?.localModelStatusMessage ?? "Downloading model…",
                progress: coordinator?.localDownloadProgress
            )
        }

        SetupRow(
            icon: .hardDrive,
            title: "Memory",
            detail: "About \(selected.estimatedRAMMB / 100 * 100) MB while loaded, plus a conversation cache trimmed to fit. The model stays loaded until idle unless macOS runs short of memory. Current app footprint: \(residentMB) MB."
        ) {
            Stepper("Idle \(preferences.idleUnloadMinutes)m", value: $preferences.idleUnloadMinutes, in: 1...60)
                .frame(width: 112)
        }

        #if !arch(arm64)
        SetupNote(text: "On-device MLX models require an Apple Silicon Mac. Use Connected ChatGPT on Intel Macs.")
        #endif
    }

    private func refreshStorageMetrics() {
        let store = coordinator?.fileStore ?? AssistantFileStore()
        storageText = ByteCountFormatter.string(fromByteCount: store.totalStorageBytes(), countStyle: .file)
        screenshotsText = ByteCountFormatter.string(fromByteCount: store.screenshotsBytes(), countStyle: .file)
        residentMB = LocalMLXAssistantProvider.currentResidentMemoryMB()
    }
}
