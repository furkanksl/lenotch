import AppKit
import SwiftUI

/// The one typing surface: a slim capsule with a context menu (+), the field, and one round button
/// that talks while the field is empty, sends once there's text, and stops a reply that's arriving.
struct AssistantComposer: View {
    let coordinator: AssistantCoordinator
    let placeholder: String
    /// Mid-conversation the orb is a small corner mark, so the composer offers voice itself.
    var showsVoice = false
    let requestKeyboard: () -> Void
    let releaseKeyboard: () -> Void
    var isFocused: FocusState<Bool>.Binding

    @Environment(\.islandMotion) private var motion

    private var focused: Bool { isFocused.wrappedValue }

    private var canSend: Bool {
        !coordinator.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !coordinator.pendingAttachments.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !coordinator.pendingAttachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(coordinator.pendingAttachments) { attachmentChip($0) }
                    }
                }
                .transition(.opacity.combined(with: .offset(y: 4)))
            }

            HStack(spacing: 2) {
                contextMenu

                TextField(
                    "",
                    text: Binding(get: { coordinator.draftText }, set: { coordinator.draftText = $0 }),
                    prompt: Text(placeholder).foregroundStyle(AssistantStyle.tertiary)
                )
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundStyle(AssistantStyle.primary)
                .focused(isFocused)
                .onTapGesture { requestKeyboard() }
                .onSubmit { coordinator.submitDraft() }
                .onExitCommand {
                    if coordinator.isStreaming {
                        coordinator.cancelCurrentTurn()
                    } else {
                        releaseKeyboard()
                    }
                }

                trailingButton
            }
            .padding(.leading, 5)
            .padding(.trailing, 5)
            .frame(height: 36)
            .background(.white.opacity(focused ? 0.085 : 0.06), in: Capsule())
            .overlay {
                Capsule().strokeBorder(.white.opacity(focused ? 0.14 : 0.06), lineWidth: 0.5)
            }
            .contentShape(Capsule())
            .onTapGesture {
                requestKeyboard()
                isFocused.wrappedValue = true
            }
            .animation(motion.stills ? nil : .easeOut(duration: motion.seconds(0.15)), value: focused)
        }
        .animation(motion.stills ? nil : .easeOut(duration: motion.seconds(0.18)), value: coordinator.pendingAttachments.count)
        .animation(motion.stills ? nil : .easeOut(duration: motion.seconds(0.15)), value: canSend)
    }

    private var contextMenu: some View {
        Button {
            AssistantPopUpMenu.show([
                .item("Area Under Pointer", symbol: "cursorarrow.rays") { coordinator.captureContext(.pointerCrop) },
                .item("Active Window", symbol: "macwindow") { coordinator.captureContext(.activeWindow) },
                .item("Selected Text", symbol: "text.cursor") { coordinator.captureContext(.selection) },
            ])
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.5))
                .frame(width: 26, height: 26)
                .contentShape(Circle())
        }
        .buttonStyle(PressScaleStyle(pressed: 0.9, hover: 1.08))
        .help("Add what's on screen")
        .accessibilityLabel("Add context")
    }

    @ViewBuilder private var trailingButton: some View {
        if coordinator.isStreaming {
            Button { coordinator.cancelCurrentTurn() } label: {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(.black)
                    .frame(width: 8, height: 8)
                    .frame(width: 26, height: 26)
                    .background(.white.opacity(0.92), in: Circle())
            }
            .buttonStyle(PressScaleStyle(pressed: 0.92, hover: 1.04))
            .help("Stop")
            .accessibilityLabel("Stop answer")
            .transition(.opacity.combined(with: .scale(scale: 0.8)))
        } else if canSend || showsVoice {
            Button {
                if canSend {
                    coordinator.submitDraft()
                } else {
                    isFocused.wrappedValue = false
                    releaseKeyboard()
                    coordinator.toggleListening()
                }
            } label: {
                Image(systemName: canSend ? "arrow.up" : "waveform")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.black)
                    .contentTransition(.symbolEffect(.replace.downUp))
                    .frame(width: 26, height: 26)
                    .background(.white.opacity(0.95), in: Circle())
            }
            .buttonStyle(PressScaleStyle(pressed: 0.92, hover: 1.04))
            .help(canSend ? "Send (Return)" : "Talk")
            .accessibilityLabel(canSend ? "Send" : "Talk")
            .transition(.opacity.combined(with: .scale(scale: 0.8)))
        }
    }

    private func attachmentChip(_ attachment: AssistantAttachment) -> some View {
        HStack(spacing: 5) {
            if let data = attachment.ephemeralImageData, let nsImage = NSImage(data: data) {
                Image(nsImage: nsImage)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 18, height: 14)
                    .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
            } else {
                Image(systemName: attachment.kind == .selection ? "text.cursor" : "photo")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.7))
            }
            Text(attachment.label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.85))
                .lineLimit(1)
            Button { coordinator.removeAttachment(id: attachment.id) } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.white.opacity(0.5))
                    .frame(width: 14, height: 14)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Remove")
        }
        .padding(.leading, 8).padding(.trailing, 4).padding(.vertical, 4)
        .background(AssistantStyle.surface, in: Capsule())
        .overlay { Capsule().strokeBorder(AssistantStyle.hairline, lineWidth: 0.5) }
    }
}
