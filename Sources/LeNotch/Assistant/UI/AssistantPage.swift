import AppKit
import SwiftUI

/// The Personal Assistant card (`520 × 364`, inner `480 × 324` after the 20 pt inset).
///
/// A voice-first stage. The orb waits in the middle: tap it and talk, tap again to send. While the
/// reply is on its way it swirls under your words; once there's something to read it flies to the
/// top-left corner and the answer (text plus native components) takes the stage. Tap the small orb
/// to talk again. Today, Reminders and Memory live behind ⋯ in the same docked layout.
struct AssistantPage: View {
    let tray: TrayModel
    let director: IslandDirector
    let coordinator: AssistantCoordinator

    @FocusState private var composerFocused: Bool
    @Environment(\.islandMotion) private var motion

    private enum Layout {
        static let header: CGFloat = 28
        static let dockedOrb: CGFloat = 22
        static let orbCenterY: CGFloat = 112
        static let bottom: CGFloat = 36
        /// Where the conversation's viewport starts, just under the docked header.
        static let conversationTop: CGFloat = 32
    }

    /// Docked: the orb sits top-left and the stage shows something to read.
    private var docked: Bool {
        if coordinator.activeTab != .talk { return true }
        return coordinator.orbDocked && !coordinator.speech.isActive
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                ZStack(alignment: .topLeading) {
                    if docked {
                        dockedStage.transition(dockedTransition)
                    } else {
                        centerStage.transition(centerTransition)
                    }
                }
                .animation(fade(0.2), value: docked)

                header
                    .animation(fade(0.18), value: docked)

                orb(in: geo.size)

                // The docked orb is too small for its swirl to read, so a ring says it's working.
                if docked && coordinator.isStreaming {
                    BusyRing(diameter: Layout.dockedOrb + 7)
                        .position(x: Layout.dockedOrb / 2, y: Layout.header / 2)
                        .allowsHitTesting(false)
                        .transition(ringTransition)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
        }
        .foregroundStyle(.white)
        .onAppear {
            Task { @MainActor in await coordinator.refreshReminders() }
        }
        .onChange(of: composerFocused) { _, focused in
            director.replyFocused = focused
            if focused { coordinator.prewarmModel() }
        }
        .onDisappear {
            composerFocused = false
            director.replyFocused = false
            director.onYieldsKey?()
        }
        // Hidden keyboard shortcut `⌘↩` approves all pending proposals in the latest batch.
        .background {
            Button("") { coordinator.approveLatestPendingBatch() }
                .keyboardShortcut(.return, modifiers: .command)
                .opacity(0)
                .frame(width: 0, height: 0)
        }
    }

    // MARK: - Orb

    private func orb(in size: CGSize) -> some View {
        let full = AssistantOrb.diameter
        let side = docked ? Layout.dockedOrb : full
        let center = docked
            ? CGPoint(x: Layout.dockedOrb / 2, y: Layout.header / 2)
            : CGPoint(x: size.width / 2, y: Layout.orbCenterY)
        return Button {
            composerFocused = false
            coordinator.toggleListening()
        } label: {
            LiveOrb(speech: coordinator.speech, mood: orbMood)
                .contentShape(Circle())
        }
        .buttonStyle(PressScaleStyle(pressed: 0.94, hover: docked ? 1.08 : 1.03))
        .frame(width: full, height: full)
        .scaleEffect(side / full)
        .frame(width: side, height: side)
        .position(center)
        .animation(flight, value: docked)
        .help(orbHelp)
        .accessibilityLabel(orbHelp)
    }

    private var orbMood: AssistantOrb.Mood {
        switch coordinator.speech.phase {
        case .listening: return .listening
        case .preparing, .transcribing: return .busy
        case .idle, .failed: return coordinator.isStreaming ? .busy : .resting
        }
    }

    private var orbHelp: String {
        switch coordinator.speech.phase {
        case .listening: "Send"
        case .preparing, .transcribing: "Cancel"
        case .idle, .failed: coordinator.isStreaming ? "Interrupt and talk" : "Talk"
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 6) {
            if docked {
                Color.clear.frame(width: Layout.dockedOrb, height: Layout.dockedOrb)
                panelTitle
                    .padding(.leading, 4)
                    .transition(.opacity)
            } else {
                AssistantIconButton(symbol: "chevron.left", help: "All tools", size: 28) {
                    releaseKeyboard()
                    tray.go(.main)
                }
                .transition(.opacity)
            }

            Spacer(minLength: 8)

            if coordinator.activeTab == .brief {
                summarizeButton
            }

            if docked && coordinator.activeTab == .talk {
                AssistantIconButton(symbol: "square.and.pencil", help: "New chat", size: 28, weight: .medium) {
                    close()
                }
                .transition(closeTransition)
            }

            AssistantIconButton(symbol: "ellipsis", help: "More", size: 28, dot: coordinator.scheduler.dueCount > 0) {
                showMoreMenu()
            }

            if docked && coordinator.activeTab != .talk {
                AssistantIconButton(symbol: "xmark", help: "Back to chat", size: 28) {
                    close()
                }
                .transition(closeTransition)
            }
        }
        .frame(height: Layout.header)
        .animation(fade(0.2), value: coordinator.isStreaming)
        .animation(fade(0.2), value: coordinator.activeTab)
    }

    @ViewBuilder private var panelTitle: some View {
        switch coordinator.activeTab {
        case .talk:
            if coordinator.isStreaming {
                AssistantActivityLine(coordinator: coordinator)
                    .transition(.opacity)
            }
        case .brief:
            titled("Today", Date().formatted(.dateTime.weekday(.wide).month(.abbreviated).day()))
        case .reminders:
            let open = coordinator.reminders.filter { $0.status.isPending }.count
            titled("Reminders", open == 0 ? nil : "\(open) upcoming")
        case .memory:
            titled("Memory", coordinator.selectedEntityGraph?.entity.name)
        }
    }

    private func titled(_ title: String, _ detail: String?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Text(title)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(AssistantStyle.primary)
            if let detail {
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(AssistantStyle.tertiary)
                    .lineLimit(1)
            }
        }
    }

    private var summarizeButton: some View {
        Button { coordinator.summarizeDailyBriefWithAI() } label: {
            Group {
                if coordinator.isSummarizingBrief {
                    ProgressView().controlSize(.mini).tint(.white)
                } else {
                    Image(systemName: "sparkles")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.55))
                }
            }
            .frame(width: 28, height: 28)
            .contentShape(Circle())
        }
        .buttonStyle(PressScaleStyle(pressed: 0.9, hover: 1.08))
        .disabled(coordinator.isSummarizingBrief)
        .help("Summarize with AI")
    }

    private func showMoreMenu() {
        let due = coordinator.scheduler.dueCount
        var entries: [AssistantPopUpMenu.Entry] = [
            .item("New Conversation", symbol: "square.and.pencil") {
                coordinator.startNewConversation()
                coordinator.activeTab = .talk
            },
        ]
        if !coordinator.conversations.isEmpty {
            entries.append(.submenu("Recent", symbol: "clock.arrow.circlepath", coordinator.conversations.prefix(12).map { conv in
                .item(conv.title.isEmpty ? "Untitled" : conv.title, checked: conv.id == coordinator.conversation.id) {
                    coordinator.selectConversation(conv)
                }
            }))
        }
        entries += [
            .separator,
            .item("Today", symbol: "sun.max", checked: coordinator.activeTab == .brief) { open(.brief) },
            .item(due > 0 ? "Reminders · \(due) due" : "Reminders", symbol: "bell", checked: coordinator.activeTab == .reminders) { open(.reminders) },
            .item("Memory", symbol: "brain", checked: coordinator.activeTab == .memory) { open(.memory) },
            .separator,
            .item("Assistant Settings…", symbol: "gearshape") {
                NotificationCenter.default.post(name: Notification.Name("lenotch.settings.assistant.open"), object: nil)
                director.onNeedsSetup?()
            },
        ]
        AssistantPopUpMenu.show(entries)
    }

    private func open(_ tab: AssistantTab) {
        releaseKeyboard()
        if coordinator.speech.isActive { coordinator.cancelListening() }
        coordinator.activeTab = tab
    }

    private func close() {
        releaseKeyboard()
        if coordinator.activeTab != .talk {
            coordinator.activeTab = .talk
        } else {
            coordinator.startNewConversation()
        }
    }

    // MARK: - Center Stage (your turn)

    private enum CenterPhase: Equatable {
        case idle, preparing, listening, transcribing, thinking
    }

    private var centerPhase: CenterPhase {
        switch coordinator.speech.phase {
        case .preparing: return .preparing
        case .listening: return .listening
        case .transcribing: return .transcribing
        case .idle, .failed: return coordinator.isStreaming ? .thinking : .idle
        }
    }

    private var centerStage: some View {
        let phase = centerPhase
        return VStack(spacing: 0) {
            Color.clear.frame(height: Layout.orbCenterY + AssistantOrb.diameter / 2 + 22)

            VStack(spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    // Equal slots on both sides keep the title centered while the clock comes and goes.
                    Color.clear.frame(width: 40, height: 1)
                    ZStack {
                        Text(centerTitle(phase))
                            .font(.system(size: 17, weight: .semibold))
                            .tracking(-0.2)
                            .foregroundStyle(AssistantStyle.primary)
                            .lineLimit(1)
                            .id(centerTitle(phase))
                            .transition(.blurFade)
                    }
                    ZStack(alignment: .leading) {
                        if phase == .thinking {
                            AssistantElapsedText(coordinator: coordinator)
                        }
                    }
                    .frame(width: 40, alignment: .leading)
                }
                centerDetail(phase)
                    .frame(maxWidth: 360, minHeight: 36, alignment: .top)
            }
            .animation(fade(0.22), value: centerTitle(phase))

            Spacer(minLength: 0)

            ZStack {
                switch phase {
                case .idle:
                    composer(placeholder: "Ask anything")
                        .transition(.opacity)
                case .listening:
                    HStack(spacing: 14) {
                        StageButton(symbol: "xmark", help: "Cancel") { coordinator.cancelListening() }
                        StageButton(symbol: "arrow.up", help: "Send", prominent: true) {
                            composerFocused = false
                            coordinator.toggleListening()
                        }
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))
                case .preparing, .transcribing:
                    StageButton(symbol: "xmark", help: "Cancel") { coordinator.cancelListening() }
                        .transition(.opacity.combined(with: .scale(scale: 0.94)))
                case .thinking:
                    StageButton(symbol: "stop", help: "Stop") { coordinator.cancelCurrentTurn() }
                        .transition(.opacity.combined(with: .scale(scale: 0.94)))
                }
            }
            .frame(height: Layout.bottom)
            .animation(fade(0.18), value: phase)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func centerTitle(_ phase: CenterPhase) -> String {
        switch phase {
        case .idle: return greeting
        case .preparing: return "Getting ready"
        case .listening: return "Listening"
        case .transcribing: return "Got it"
        case .thinking:
            let status = coordinator.streamingStatus.trimmingCharacters(in: CharacterSet(charactersIn: "…. "))
            return status.isEmpty ? "Thinking" : status
        }
    }

    private var greeting: String {
        switch Calendar.current.component(.hour, from: Date()) {
        case 5..<12: "Good morning"
        case 12..<17: "Good afternoon"
        case 17..<23: "Good evening"
        default: "Still up?"
        }
    }

    @ViewBuilder private func centerDetail(_ phase: CenterPhase) -> some View {
        switch phase {
        case .idle:
            if let error = coordinator.errorMessage, !error.isEmpty {
                detailText(error, color: AssistantStyle.accent)
            } else {
                detailText(suggestion, color: AssistantStyle.secondary)
            }
        case .preparing:
            detailText(coordinator.speech.statusText, color: AssistantStyle.secondary)
        case .listening, .transcribing:
            let live = coordinator.speech.liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            if live.isEmpty {
                detailText(phase == .listening ? "Go ahead, I'm listening." : "", color: AssistantStyle.secondary)
            } else {
                detailText(live, color: .white.opacity(0.8), truncateHead: true)
            }
        case .thinking:
            VStack(spacing: 6) {
                detailText(coordinator.lastPrompt.isEmpty ? "" : "“\(coordinator.lastPrompt)”", color: AssistantStyle.secondary)
                AssistantQuietNote(coordinator: coordinator)
            }
        }
    }

    private func detailText(_ text: String, color: Color, truncateHead: Bool = false) -> some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundStyle(color)
            .multilineTextAlignment(.center)
            .lineLimit(2)
            .truncationMode(truncateHead ? .head : .tail)
            .lineSpacing(2)
    }

    /// One quiet nudge at a time teaches what the assistant can do without a row of chips.
    private var suggestion: String {
        switch Calendar.current.component(.hour, from: Date()) {
        case 5..<11: "Tap the orb and ask “What does my day look like?”"
        case 11..<17: "Tap the orb and say “Remind me to stretch at four”"
        default: "Tap the orb and ask “What's still open on my list?”"
        }
    }

    // MARK: - Docked Stage (something to read)

    private var dockedStage: some View {
        ZStack(alignment: .topLeading) {
            if coordinator.activeTab == .talk {
                ConversationView(
                    coordinator: coordinator,
                    topInset: Layout.conversationTop,
                    requestKeyboard: requestKeyboard
                ) {
                    VStack(spacing: 8) {
                        if let notice = noticeView { notice }
                        composer(placeholder: "Reply…", showsVoice: true)
                    }
                }
                .transition(.blurFade)
            } else {
                VStack(spacing: 12) {
                    Color.clear.frame(height: Layout.header - 2)
                    panel
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    if let notice = noticeView { notice }
                }
                .id(coordinator.activeTab)
                .transition(.blurFade)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .animation(fade(0.2), value: coordinator.activeTab)
        .animation(fade(0.2), value: coordinator.undoRecord?.id)
        .animation(fade(0.2), value: coordinator.errorMessage)
    }

    @ViewBuilder private var panel: some View {
        switch coordinator.activeTab {
        case .talk: EmptyView()
        case .brief: AssistantBriefPanel(coordinator: coordinator)
        case .reminders: AssistantRemindersPanel(coordinator: coordinator, requestKeyboard: requestKeyboard)
        case .memory: AssistantMemoryPanel(coordinator: coordinator, requestKeyboard: requestKeyboard)
        }
    }

    private var noticeView: AnyView? {
        if let undo = coordinator.undoRecord {
            return AnyView(
                AssistantNotice(symbol: "checkmark", tint: IslandColor.green, text: undo.summary,
                       actionTitle: "Undo", action: { coordinator.undoLastCommit() },
                       dismiss: { coordinator.dismissUndo() })
                    .transition(.opacity.combined(with: .offset(y: 6)))
            )
        }
        if let error = coordinator.errorMessage, !error.isEmpty {
            return AnyView(
                AssistantNotice(symbol: "exclamationmark", tint: IslandColor.orange, text: error,
                       dismiss: { coordinator.clearError() })
                    .transition(.opacity.combined(with: .offset(y: 6)))
            )
        }
        return nil
    }

    // MARK: - Pieces

    private func composer(placeholder: String, showsVoice: Bool = false) -> some View {
        AssistantComposer(
            coordinator: coordinator,
            placeholder: placeholder,
            showsVoice: showsVoice,
            requestKeyboard: requestKeyboard,
            releaseKeyboard: releaseKeyboard,
            isFocused: $composerFocused
        )
    }

    private var dockedTransition: AnyTransition {
        if motion.stills { return .identity }
        if motion.reduce { return .opacity }
        // The answer rises in just behind the orb's flight; leaving is quick.
        return .asymmetric(
            insertion: .modifier(active: Rise(progress: 0), identity: Rise(progress: 1))
                .animation(.easeOut(duration: motion.seconds(0.36)).delay(motion.seconds(0.15))),
            removal: .opacity.animation(.easeOut(duration: motion.seconds(0.12)))
        )
    }

    private var closeTransition: AnyTransition {
        if motion.stills || motion.reduce { return .opacity }
        return .asymmetric(
            insertion: .opacity.combined(with: .scale(scale: 0.85))
                .animation(.easeOut(duration: motion.seconds(0.18)).delay(motion.seconds(0.1))),
            removal: .opacity.animation(.easeOut(duration: motion.seconds(0.1)))
        )
    }

    /// The ring waits for the orb to land in its corner before it appears.
    private var ringTransition: AnyTransition {
        if motion.stills { return .identity }
        return .asymmetric(
            insertion: .opacity.animation(.easeOut(duration: motion.seconds(0.25)).delay(motion.seconds(0.3))),
            removal: .opacity.animation(.easeOut(duration: motion.seconds(0.2)))
        )
    }

    private var centerTransition: AnyTransition {
        if motion.stills { return .identity }
        return .asymmetric(
            insertion: .opacity.animation(.easeOut(duration: motion.seconds(0.26)).delay(motion.seconds(0.08))),
            removal: .opacity.animation(.easeOut(duration: motion.seconds(0.12)))
        )
    }

    /// The orb's flight between center and corner: a spring with a whisper of bounce, like the island itself.
    private var flight: Animation? {
        if motion.stills || motion.reduce { return nil }
        return .spring(response: motion.seconds(0.52), dampingFraction: 0.8)
    }

    private func fade(_ seconds: Double) -> Animation? {
        motion.stills ? nil : .easeOut(duration: motion.seconds(seconds))
    }

    // MARK: - Focus Plumbing

    private func requestKeyboard() {
        director.onWantsKey?()
    }

    private func releaseKeyboard() {
        composerFocused = false
        director.replyFocused = false
        director.onYieldsKey?()
    }
}

// MARK: - Conversation

/// The conversation, oldest first and newest right above the reply box, like any chat. Text runs
/// under the header and the composer and fades at both edges, so no strip of the card sits idle.
///
/// While an answer arrives the view follows it until the whole exchange no longer fits; then it holds
/// your question at the top and lets the answer read downward. Scrolling yourself takes over, and
/// coming back to the end hands it back.
private struct ConversationView<Footer: View>: View {
    let coordinator: AssistantCoordinator
    let topInset: CGFloat
    let requestKeyboard: () -> Void
    @ViewBuilder let footer: () -> Footer

    /// fit: follow the end while the latest exchange fits, then pin its question and stop.
    /// tail: you parked at the end yourself, so stay there. off: you're reading elsewhere.
    private enum Follow { case fit, tail, off }

    @State private var follow: Follow = .fit
    @State private var userScrolled = false
    @State private var endVisible = true
    @State private var latestHeight: CGFloat = 0
    @State private var viewportHeight: CGFloat = 0
    @State private var footerHeight: CGFloat = 0
    @Environment(\.islandMotion) private var motion

    private static var endID: String { "conversation-end" }
    private static var edgeFade: CGFloat { 10 }
    /// Space above the first message when scrolled to the top.
    private static var headroom: CGFloat { 8 }

    var body: some View {
        let turns = coordinator.turns
        let latestID = turns.last?.id
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 24) {
                        ForEach(turns) { turn in
                            AssistantTurnView(
                                turn: turn,
                                live: coordinator.isStreaming && coordinator.activeTurnID == turn.id,
                                canRetry: turn.id == latestID && !coordinator.isStreaming,
                                coordinator: coordinator,
                                requestKeyboard: requestKeyboard
                            )
                            .id(turn.id)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                                guard turn.id == coordinator.turns.last?.id else { return }
                                latestHeight = height
                                if coordinator.isStreaming { keepUp(proxy) }
                            }
                        }
                    }
                    // Marks the very end, outside the turn spacing, so "scroll to the end" lands flush.
                    Color.clear
                        .frame(height: 1)
                        .id(Self.endID)
                        .onScrollVisibilityChange(threshold: 0.01) { endVisible = $0 }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.never)
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.top, for: .alignment)
            .contentMargins(.top, Self.headroom, for: .scrollContent)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                footer()
                    .padding(.top, Self.edgeFade)
                    .background { bottomScrim }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        let changed = height != footerHeight
                        footerHeight = height
                        // A notice joining the composer shouldn't cover the end you were looking at.
                        guard changed, endVisible, !userScrolled else { return }
                        withAnimation(motion.stills ? nil : .easeOut(duration: motion.seconds(0.2))) {
                            proxy.scrollTo(Self.endID, anchor: .bottom)
                        }
                    }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewportHeight = $0 }
            // The viewport begins under the header, so text never passes behind its controls; it
            // fades out over the last few points instead of being cut.
            .overlay(alignment: .top) { topFade }
            .padding(.top, topInset)
            .onScrollPhaseChange { _, phase in
                switch phase {
                case .tracking, .interacting:
                    userScrolled = true
                    follow = .off
                case .idle where userScrolled:
                    userScrolled = false
                    follow = endVisible ? .tail : .off
                default:
                    break
                }
            }
            .onChange(of: latestID) { _, _ in
                follow = .fit
                scrollToEnd(proxy)
            }
            .onChange(of: coordinator.isStreaming) { _, streaming in
                guard !streaming else { return }
                // Once the last pieces have laid out, settle; a finished answer then stays put.
                Task { @MainActor in
                    keepUp(proxy)
                    follow = .off
                }
            }
        }
    }

    /// Keeps the arriving answer in view.
    private func keepUp(_ proxy: ScrollViewProxy) {
        switch follow {
        case .off:
            return
        case .tail:
            proxy.scrollTo(Self.endID, anchor: .bottom)
        case .fit:
            let room = viewportHeight - Self.headroom - footerHeight - 4
            if room <= 0 || latestHeight <= room {
                proxy.scrollTo(Self.endID, anchor: .bottom)
            } else if let id = coordinator.turns.last?.id {
                // Too long to show whole: keep the question in view and let the answer read top-down.
                proxy.scrollTo(id, anchor: .top)
                follow = .off
            }
        }
    }

    private func scrollToEnd(_ proxy: ScrollViewProxy) {
        // Next tick, so the new turn is laid out before scrolling to it.
        Task { @MainActor in
            if motion.stills || motion.reduce {
                proxy.scrollTo(Self.endID, anchor: .bottom)
            } else {
                withAnimation(.easeOut(duration: motion.seconds(0.28))) {
                    proxy.scrollTo(Self.endID, anchor: .bottom)
                }
            }
        }
    }

    /// A short fade at the viewport's top edge, so scrolled text softens away under the header.
    private var topFade: some View {
        LinearGradient(colors: [.black, .black.opacity(0)], startPoint: .top, endPoint: .bottom)
            .frame(height: Self.edgeFade)
            .allowsHitTesting(false)
    }

    /// The same fade above the composer.
    private var bottomScrim: some View {
        VStack(spacing: 0) {
            LinearGradient(stops: [
                .init(color: .black.opacity(0), location: 0),
                .init(color: .black.opacity(0.85), location: 0.5),
                .init(color: .black, location: 1),
            ], startPoint: .top, endPoint: .bottom)
                .frame(height: Self.edgeFade)
            Color.black
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Turn

/// One exchange: your words in a bubble on the right; the answer on the left, with a one-line trail
/// of the steps it took, its text, then its components. A reply that failed, stopped or came back
/// empty says so in place, with a way to ask again.
private struct AssistantTurnView: View {
    let turn: AssistantTurn
    let live: Bool
    var canRetry = false
    let coordinator: AssistantCoordinator
    let requestKeyboard: () -> Void

    @State private var hovering = false
    @State private var copied = false
    @Environment(\.islandMotion) private var motion

    var body: some View {
        let text = live ? coordinator.streamingText : turn.responseText
        let blocks = live ? coordinator.streamingBlocks : turn.uiBlocks
        let components = blocks.filter { !$0.isToolTrace }
        let steps = live ? coordinator.streamingToolSteps : blocks.flatMap { $0.traceSteps }
        let issue = resolvedIssue(empty: text.isEmpty && components.isEmpty)

        VStack(alignment: .leading, spacing: 10) {
            if !turn.transcript.isEmpty {
                YouBubble(text: turn.transcript)
            }

            if !steps.isEmpty {
                StepSummary(steps: steps)
                    .transition(.opacity)
            }

            if !text.isEmpty {
                AssistantTextBlock(text: text)
            }

            ForEach(components, id: \.id) { block in
                AssistantBlockView(block: block, turnID: live ? nil : turn.id, coordinator: coordinator, requestKeyboard: requestKeyboard)
                    .transition(.opacity.combined(with: .offset(y: 8)))
            }

            if live, !coordinator.streamingSources.isEmpty {
                WebSourcesBlock(sources: coordinator.streamingSources)
                    .transition(.opacity)
            }

            if let issue {
                TurnIssueRow(issue: issue, onRetry: canRetry ? { coordinator.retryTurn(turn.id) } : nil)
                    .transition(.opacity)
            }

            // Copy sits under the answer, out of the text's way, and shows on hover.
            if !live, !text.isEmpty {
                copyButton(text)
                    .opacity(hovering || copied ? 1 : 0)
                    .padding(.top, -6)
                    .padding(.leading, -5)
            }
        }
        .animation(motion.stills ? nil : .easeOut(duration: motion.seconds(0.28)), value: components.map(\.id))
        .animation(motion.stills ? nil : .easeOut(duration: motion.seconds(0.2)), value: steps.count)
        .animation(motion.stills ? nil : .easeOut(duration: motion.seconds(0.15)), value: hovering)
        .onHover { hovering = $0 }
    }

    private func resolvedIssue(empty: Bool) -> AssistantTurnIssue? {
        if live { return nil }
        if let known = coordinator.turnIssues[turn.id] { return known }
        return empty ? .empty : nil
    }

    private func copyButton(_ text: String) -> some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copied = true
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.2))
                copied = false
            }
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(copied ? 0.9 : 0.45))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 24, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressScaleStyle(pressed: 0.9, hover: 1.06))
        .help("Copy answer")
    }
}

/// What you said, right-aligned in a soft bubble.
private struct YouBubble: View {
    let text: String

    var body: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 72)
            Text(text)
                .font(.system(size: 13))
                .lineSpacing(2.5)
                .foregroundStyle(AssistantStyle.primary)
                .lineLimit(6)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 15, style: .continuous))
        }
    }
}

/// The steps a reply took, on one quiet line with the newest kept in view; click to list them all.
private struct StepSummary: View {
    let steps: [String]
    @State private var expanded = false

    var body: some View {
        Button {
            if steps.count > 1 { expanded.toggle() }
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                if expanded {
                    ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
                        row(step)
                    }
                } else {
                    row(steps.joined(separator: " · "))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(steps.count > 1 ? (expanded ? "Show less" : "Show every step") : "")
    }

    private func row(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: "checkmark")
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(AssistantStyle.tertiary)
            Text(text)
                .font(.system(size: 11.5))
                .foregroundStyle(AssistantStyle.tertiary)
                .lineLimit(1)
                .truncationMode(.head)
        }
    }
}

/// How a reply ended without a full answer, in place of the answer, with a way to ask again.
private struct TurnIssueRow: View {
    let issue: AssistantTurnIssue
    let onRetry: (() -> Void)?

    var body: some View {
        HStack(alignment: .center, spacing: 7) {
            if isFailure {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(IslandColor.orange)
            }
            Text(message)
                .font(.system(size: 12.5))
                .foregroundStyle(isFailure ? .white.opacity(0.85) : AssistantStyle.tertiary)
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 8)
            if let onRetry {
                AssistantPillButton(title: "Try again", symbol: "arrow.clockwise", height: 24, action: onRetry)
                    .help("Ask again")
            }
        }
    }

    private var isFailure: Bool {
        if case .failed = issue { return true }
        return false
    }

    private var message: String {
        switch issue {
        case .failed(let reason): "Couldn't finish. \(reason)"
        case .stopped: "Stopped"
        case .empty: "Nothing came back."
        }
    }
}

private extension AssistantUIBlock {
    var traceSteps: [String] {
        if case .toolTrace(_, _, let steps) = self { return steps }
        return []
    }
}

// MARK: - Small Controls

/// Reads the mic level in its own body, so only the orb (not the whole page) redraws as you speak.
private struct LiveOrb: View {
    let speech: SpeechCaptureSession
    let mood: AssistantOrb.Mood

    var body: some View {
        AssistantOrb(mood: mood, level: mood == .listening ? Double(speech.meter.level) : 0)
    }
}

/// The centered stage's controls while you talk or wait: cancel, send, stop.
private struct StageButton: View {
    let symbol: String
    let help: String
    var prominent = false
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Group {
                if symbol == "stop" {
                    RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                        .frame(width: 10, height: 10)
                } else {
                    Image(systemName: symbol)
                        .font(.system(size: 13, weight: .bold))
                }
            }
            .foregroundStyle(prominent ? Color.black : .white.opacity(0.85))
            .frame(width: 36, height: 36)
            .background(background, in: Circle())
            .overlay {
                if !prominent {
                    Circle().strokeBorder(AssistantStyle.hairline, lineWidth: 0.5)
                }
            }
            .contentShape(Circle())
        }
        .buttonStyle(PressScaleStyle(pressed: 0.92, hover: 1))
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .help(help)
        .accessibilityLabel(help)
    }

    private var background: Color {
        prominent ? .white.opacity(hovering ? 1 : 0.92) : .white.opacity(hovering ? 0.14 : 0.09)
    }
}

/// A slim, dismissible line above the composer: saved-with-undo, or something went wrong.
private struct AssistantNotice: View {
    let symbol: String
    let tint: Color
    let text: String
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: symbol)
                .font(.system(size: 8.5, weight: .heavy))
                .foregroundStyle(.black)
                .frame(width: 16, height: 16)
                .background(tint, in: Circle())
            Text(text)
                .font(.system(size: 12.5))
                .foregroundStyle(.white.opacity(0.85))
                .lineLimit(2)
            Spacer(minLength: 0)
            if let actionTitle, let action {
                AssistantPillButton(title: actionTitle, height: 22, action: action)
            }
            AssistantIconButton(symbol: "xmark", help: "Dismiss", size: 22, weight: .bold, action: dismiss)
        }
        .padding(.leading, 10).padding(.trailing, 6)
        .frame(minHeight: 34)
        .background(AssistantStyle.surface, in: Capsule())
        .overlay { Capsule().strokeBorder(AssistantStyle.hairline, lineWidth: 0.5) }
    }
}

// MARK: - Transitions

/// Rises a few points while it fades and sharpens in.
private struct Rise: ViewModifier {
    let progress: Double

    func body(content: Content) -> some View {
        content
            .opacity(progress)
            .offset(y: (1 - progress) * 12)
            .blur(radius: (1 - progress) * 4)
    }
}

private struct BlurFade: ViewModifier {
    let progress: Double

    func body(content: Content) -> some View {
        content
            .opacity(progress)
            .blur(radius: (1 - progress) * 3)
    }
}

extension AnyTransition {
    /// A crossfade with a touch of blur, so two states read as one changing thing.
    static var blurFade: AnyTransition {
        .modifier(active: BlurFade(progress: 0), identity: BlurFade(progress: 1))
    }
}
