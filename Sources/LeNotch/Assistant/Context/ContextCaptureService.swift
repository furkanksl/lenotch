import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import ScreenCaptureKit
import Vision

enum ContextCaptureMode: String, Sendable {
    case selection
    case activeWindow
    case pointerCrop
}

enum ContextCaptureOutcome: Sendable {
    case captured(AssistantAttachment)
    case permissionRequired(String)
    case unavailable(String)
}

/// Explicit, privacy-respecting context capture for LeNotch Personal Assistant:
/// 1. Selected text via Accessibility (`kAXSelectedTextAttribute`, 0.2s timeout, 16k char cap)
/// 2. Frontmost window or pointer-centered 640×480 focus crop via `ScreenCaptureKit` (`SCScreenshotManager`)
/// 3. Asynchronous on-device `Vision` OCR (`VNRecognizeTextRequest`) so both Local and Cloud modes read exact text
/// Automatically blocked while `locked` or `presenting`.
enum ContextCaptureService {
    static let maxSelectionChars = 16_000
    static let maxImageDimension: CGFloat = 1280
    static let maxJPEGBytes = 512 * 1024
    static let pointerCropSize = CGSize(width: 640, height: 480)

    @MainActor
    static func capture(
        mode: ContextCaptureMode,
        isBlockedByPrivacy: Bool
    ) async -> ContextCaptureOutcome {
        guard !isBlockedByPrivacy else {
            return .unavailable("Context capture is paused while your Mac is locked or presenting.")
        }
        switch mode {
        case .selection:
            return await captureSelectedText()
        case .activeWindow:
            return await captureScreen(pointerFocused: false)
        case .pointerCrop:
            return await captureScreen(pointerFocused: true)
        }
    }

    // MARK: - Selected Text (Accessibility)

    @MainActor
    static func captureSelectedText() async -> ContextCaptureOutcome {
        guard AXIsProcessTrusted() else {
            return .permissionRequired("Allow Accessibility in Setup → Permissions to read selected text.")
        }

        let frontApp = NSWorkspace.shared.frontmostApplication
        let ownBundle = Bundle.main.bundleIdentifier
        let appName = (frontApp?.bundleIdentifier == ownBundle) ? nil : frontApp?.localizedName
        let pid = (frontApp?.bundleIdentifier == ownBundle) ? nil : frontApp?.processIdentifier

        let result: (text: String?, windowTitle: String?) = await Task.detached(priority: .userInitiated) {
            let systemWide = AXUIElementCreateSystemWide()
            AXUIElementSetMessagingTimeout(systemWide, 0.2)

            var focusedObj: CFTypeRef?
            var selectedText: String?
            if AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedObj) == .success,
               let focused = focusedObj {
                let element = focused as! AXUIElement
                AXUIElementSetMessagingTimeout(element, 0.2)
                var textObj: CFTypeRef?
                if AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &textObj) == .success,
                   let str = textObj as? String {
                    selectedText = String(str.prefix(maxSelectionChars))
                }
            }

            var windowTitle: String?
            if let pid {
                let appElement = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(appElement, 0.2)
                var winObj: CFTypeRef?
                if AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &winObj) == .success,
                   let win = winObj {
                    var titleObj: CFTypeRef?
                    if AXUIElementCopyAttributeValue(win as! AXUIElement, kAXTitleAttribute as CFString, &titleObj) == .success {
                        windowTitle = titleObj as? String
                    }
                }
            }
            return (selectedText, windowTitle)
        }.value

        let trimmed = (result.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .unavailable("No text is currently selected in the active app.")
        }

        let label = "Selection (\(trimmed.count)c)"
        let attachment = AssistantAttachment(
            kind: .selection,
            label: label,
            textExcerpt: trimmed,
            appName: appName,
            windowTitle: result.windowTitle
        )
        return .captured(attachment)
    }

    // MARK: - Pointer Crop / Window Screenshot (ScreenCaptureKit + Vision OCR)

    @MainActor
    static func captureScreen(pointerFocused: Bool) async -> ContextCaptureOutcome {
        guard CGPreflightScreenCaptureAccess() else {
            return .permissionRequired("Allow Screen Recording in Setup → Permissions to capture windows or pointer regions.")
        }

        let mouseCocoa = NSEvent.mouseLocation
        let primaryHeight = NSScreen.screens.first?.frame.height ?? NSScreen.main?.frame.height ?? 900
        let mouseTopLeft = Self.cocoaToTopLeft(mouseCocoa, primaryDisplayHeight: primaryHeight)
        let ownBundle = Bundle.main.bundleIdentifier
        let frontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            let eligible = content.windows.filter { window in
                window.windowLayer == 0
                    && window.frame.width >= 80
                    && window.frame.height >= 80
                    && window.owningApplication?.bundleIdentifier != ownBundle
            }

            let chosen: SCWindow?
            if pointerFocused {
                chosen = eligible.first(where: { $0.frame.contains(mouseTopLeft) })
                    ?? eligible.first(where: { $0.owningApplication?.bundleIdentifier == frontBundle })
                    ?? eligible.first
            } else {
                chosen = eligible.first(where: { $0.owningApplication?.bundleIdentifier == frontBundle })
                    ?? eligible.first
            }

            guard let window = chosen else {
                return .unavailable("No visible window was found to capture.")
            }

            let filter = SCContentFilter(desktopIndependentWindow: window)
            let config = SCStreamConfiguration()
            config.showsCursor = false

            var localPointerInCrop: CGPoint?
            if pointerFocused && window.frame.contains(mouseTopLeft) {
                let relativePointer = CGPoint(
                    x: mouseTopLeft.x - window.frame.minX,
                    y: mouseTopLeft.y - window.frame.minY
                )
                let crop = Self.clampedCropRect(
                    centeredAt: relativePointer,
                    cropSize: pointerCropSize,
                    within: CGRect(origin: .zero, size: window.frame.size)
                )
                config.sourceRect = crop
                let scale = min(2.0, maxImageDimension / max(crop.width, crop.height, 1))
                config.width = max(1, Int((crop.width * scale).rounded()))
                config.height = max(1, Int((crop.height * scale).rounded()))
                localPointerInCrop = CGPoint(
                    x: (relativePointer.x - crop.minX) * scale,
                    y: (relativePointer.y - crop.minY) * scale
                )
            } else {
                let scale = min(1.5, maxImageDimension / max(window.frame.width, window.frame.height, 1))
                config.width = max(1, Int((window.frame.width * scale).rounded()))
                config.height = max(1, Int((window.frame.height * scale).rounded()))
            }

            let rawCGImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            let appName = window.owningApplication?.applicationName
            let windowTitle = window.title

            // Perform OCR and JPEG encoding off the main thread.
            let processed: (ocrText: String, jpegData: Data?) = await Task.detached(priority: .userInitiated) {
                let annotated = localPointerInCrop.flatMap { Self.drawPointerMarker(on: rawCGImage, atTopLeftPoint: $0) } ?? rawCGImage
                let ocr = Self.recognizeText(in: rawCGImage)
                let jpeg = Self.encodeCompressedJPEG(annotated)
                return (ocr, jpeg)
            }.value

            let label = pointerFocused
                ? (appName.map { "Pointer · \($0)" } ?? "Pointer crop")
                : (appName.map { "Window · \($0)" } ?? "Window capture")

            let attachment = AssistantAttachment(
                kind: pointerFocused ? .pointerCrop : .windowCapture,
                label: label,
                textExcerpt: processed.ocrText,
                appName: appName,
                windowTitle: windowTitle,
                ephemeralImageData: processed.jpegData
            )
            return .captured(attachment)
        } catch {
            return .unavailable("Screen capture failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Pure Geometry & Image Helpers (Tested)

    static func cocoaToTopLeft(_ point: CGPoint, primaryDisplayHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: primaryDisplayHeight - point.y)
    }

    static func clampedCropRect(centeredAt center: CGPoint, cropSize: CGSize, within bounds: CGRect) -> CGRect {
        let width = min(cropSize.width, bounds.width)
        let height = min(cropSize.height, bounds.height)
        var x = center.x - width / 2
        var y = center.y - height / 2
        x = min(max(x, bounds.minX), bounds.maxX - width)
        y = min(max(y, bounds.minY), bounds.maxY - height)
        return CGRect(x: x, y: y, width: width, height: height).integral
    }

    static func recognizeText(in image: CGImage) -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
            let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            return String(lines.joined(separator: "\n").prefix(maxSelectionChars))
        } catch {
            return ""
        }
    }

    static func encodeCompressedJPEG(_ image: CGImage) -> Data? {
        let rep = NSBitmapImageRep(cgImage: image)
        for quality in [0.75, 0.6, 0.45] {
            if let data = rep.representation(using: .jpeg, properties: [.compressionFactor: quality]),
               data.count <= maxJPEGBytes {
                return data
            }
        }
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.35])
    }

    private static func drawPointerMarker(on image: CGImage, atTopLeftPoint pt: CGPoint) -> CGImage? {
        let width = image.width
        let height = image.height
        guard let colorSpace = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }

        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        // Convert top-left pixel point to CoreGraphics bottom-left coordinate.
        let cgPoint = CGPoint(x: pt.x, y: CGFloat(height) - pt.y)
        let radius: CGFloat = 14
        let rect = CGRect(x: cgPoint.x - radius, y: cgPoint.y - radius, width: radius * 2, height: radius * 2)
        ctx.setStrokeColor(CGColor(red: 0.39, green: 0.82, blue: 1.0, alpha: 0.92)) // #64D2FF cyan
        ctx.setLineWidth(3)
        ctx.strokeEllipse(in: rect)
        ctx.setFillColor(CGColor(red: 0.39, green: 0.82, blue: 1.0, alpha: 0.22))
        ctx.fillEllipse(in: rect)
        return ctx.makeImage()
    }
}
