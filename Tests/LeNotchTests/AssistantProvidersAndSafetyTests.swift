import CoreGraphics
import Foundation
import XCTest
@testable import Lenotch

/// Thread-safe accumulator for offline HTTP transport assertions in Swift 6 concurrency mode.
private final class RequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [URLRequest] = []
    private var _refreshFlags: [Bool] = []

    var requests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return _requests
    }

    var refreshFlags: [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return _refreshFlags
    }

    func recordRequest(_ request: URLRequest) -> Int {
        lock.lock()
        defer { lock.unlock() }
        _requests.append(request)
        return _requests.count
    }

    func recordRefresh(_ forceRefresh: Bool) {
        lock.lock()
        defer { lock.unlock() }
        _refreshFlags.append(forceRefresh)
    }
}

private final class LifecycleRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [LocalMLXAssistantProvider.LifecycleEvent] = []

    var events: [LocalMLXAssistantProvider.LifecycleEvent] {
        lock.lock()
        defer { lock.unlock() }
        return _events
    }

    func append(_ event: LocalMLXAssistantProvider.LifecycleEvent) {
        lock.lock()
        defer { lock.unlock() }
        _events.append(event)
    }
}

final class AssistantProvidersAndSafetyTests: XCTestCase {
    private static func byteStream(from string: String) -> AsyncThrowingStream<UInt8, Error> {
        let bytes = Array(string.utf8)
        return AsyncThrowingStream { continuation in
            for b in bytes { continuation.yield(b) }
            continuation.finish()
        }
    }

    private static func httpResponse(url: URL, status: Int, headers: [String: String] = [:]) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
    }

    // MARK: - ChatGPTAssistantProvider

    func testChatGPTProviderRequestPayloadUsesGPT6LunaHostedSearchAndMultimodalImage() throws {
        XCTAssertEqual(AssistantPreferences.defaultChatGPTModel, "gpt-6-luna")

        let jpegStub = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
        let attachment = AssistantAttachment(
            kind: .pointerCrop,
            label: "Pointer · Xcode",
            textExcerpt: "Build succeeded",
            appName: "Xcode",
            ephemeralImageData: jpegStub
        )
        let messages = [
            AssistantMessage(role: .user, text: "First question"),
            AssistantMessage(role: .assistant, text: "First reply"),
            AssistantMessage(role: .user, text: "What is under my cursor?"),
        ]
        let input = ChatGPTAssistantProvider.buildInitialInput(messages: messages, attachments: [attachment])
        let tools = [
            AssistantToolDefinition(name: "search_memory", description: "Search", parameters: ["type": .string("object")]),
            AssistantToolDefinition(name: "web_search", description: "Local search", parameters: ["type": .string("object")]),
        ]
        let creds = ChatGPTCredentials(accessToken: "tok-123", accountID: "acct-999")
        let req = try ChatGPTAssistantProvider.makeRequest(
            model: AssistantPreferences.defaultChatGPTModel,
            instructions: "System rules",
            input: input,
            tools: tools,
            sessionID: "sess-abc",
            credentials: creds
        )

        XCTAssertEqual(req.url, ChatGPTAssistantProvider.endpoint)
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer tok-123")
        XCTAssertEqual(req.value(forHTTPHeaderField: "ChatGPT-Account-ID"), "acct-999")
        XCTAssertEqual(req.value(forHTTPHeaderField: "originator"), "lenotch")
        XCTAssertEqual(req.value(forHTTPHeaderField: "session_id"), "sess-abc")

        let bodyData = try XCTUnwrap(req.httpBody)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        XCTAssertEqual(json["model"] as? String, "gpt-6-luna")
        XCTAssertEqual(json["stream"] as? Bool, true)
        XCTAssertEqual(json["store"] as? Bool, false)
        XCTAssertEqual(json["prompt_cache_key"] as? String, "sess-abc")

        let toolSchemas = try XCTUnwrap(json["tools"] as? [[String: Any]])
        XCTAssertTrue(toolSchemas.contains { $0["type"] as? String == "web_search" }, "Hosted web_search must be enabled")
        XCTAssertTrue(toolSchemas.contains { $0["name"] as? String == "search_memory" })
        XCTAssertFalse(toolSchemas.contains { $0["name"] as? String == "web_search" }, "Local web_search function must be omitted when hosted search is active")

        // Last user message includes base64 input_image.
        let inputItems = try XCTUnwrap(json["input"] as? [[String: Any]])
        let lastUser = try XCTUnwrap(inputItems.last)
        let parts = try XCTUnwrap(lastUser["content"] as? [[String: Any]])
        let imagePart = try XCTUnwrap(parts.first { $0["type"] as? String == "input_image" })
        let imageURL = try XCTUnwrap(imagePart["image_url"] as? String)
        XCTAssertTrue(imageURL.hasPrefix("data:image/jpeg;base64,"))
    }

    @MainActor
    func testChatGPTProviderRetries401OnceAndExecutesMultiHopFunctionCalls() async throws {
        let recorder = RequestRecorder()
        let endpoint = ChatGPTAssistantProvider.endpoint

        let provider = ChatGPTAssistantProvider(
            modelID: "gpt-6-luna",
            sessionID: "sess-hop-test",
            loadCredentials: { forceRefresh in
                recorder.recordRefresh(forceRefresh)
                return ChatGPTCredentials(
                    accessToken: forceRefresh ? "fresh-token" : "stale-token",
                    accountID: "acct-1"
                )
            },
            transport: { request in
                let attempt = recorder.recordRequest(request)
                if attempt == 1 {
                    return (Self.byteStream(from: ""), Self.httpResponse(url: endpoint, status: 401))
                }
                if attempt == 2 {
                    // Hop 0 after 401 refresh: request a function_call.
                    let sse = """
                    data: {"type":"response.output_item.added","item":{"type":"function_call","name":"search_memory"}}

                    data: {"type":"response.output_item.done","item":{"type":"function_call","call_id":"fc_1","name":"search_memory","arguments":"{\\"query\\":\\"passport\\"}"}}

                    data: {"type":"response.completed","response":{"output":[{"type":"function_call","call_id":"fc_1","name":"search_memory","arguments":"{\\"query\\":\\"passport\\"}"}]}}

                    """
                    return (Self.byteStream(from: sse), Self.httpResponse(url: endpoint, status: 200))
                }
                // Hop 1 after tool output: stream text deltas + web citation.
                let sse = """
                data: {"type":"response.output_text.delta","delta":"Your passport "}

                data: {"type":"response.output_text.delta","delta":"expires in July."}

                data: {"type":"response.completed","response":{"output":[{"type":"message","content":[{"type":"output_text","text":"Your passport expires in July.","annotations":[{"type":"url_citation","title":"Travel.gov","url":"https://travel.state.gov/passport"}]}]}]}}

                """
                return (Self.byteStream(from: sse), Self.httpResponse(url: endpoint, status: 200))
            }
        )

        var streamedChunks: [String] = []
        let output = try await provider.runTurn(
            systemPrompt: "Be concise.",
            messages: [AssistantMessage(role: .user, text: "When does my passport expire?")],
            tools: [AssistantToolDefinition(name: "search_memory", description: "Search", parameters: ["type": .string("object")])],
            attachments: [],
            executeTool: { call in
                XCTAssertEqual(call.name, "search_memory")
                XCTAssertEqual(call.parsedArguments()["query"] as? String, "passport")
                return AssistantToolExecutionResult(
                    toolCallID: call.id,
                    toolName: call.name,
                    outputJSON: #"{"hits":[{"title":"Passport renewal","snippet":"Expires July 2027"}]}"#,
                    summary: "Found 1 match"
                )
            },
            onEvent: { event in
                if case .textDelta(let delta) = event {
                    streamedChunks.append(delta)
                }
            }
        )

        XCTAssertEqual(recorder.refreshFlags, [false, true], "Must refresh credentials once on 401 before any output")
        XCTAssertEqual(recorder.requests.count, 3)
        XCTAssertEqual(recorder.requests[1].value(forHTTPHeaderField: "Authorization"), "Bearer fresh-token")
        XCTAssertEqual(streamedChunks.joined(), "Your passport expires in July.")
        XCTAssertEqual(output.text, "Your passport expires in July.")
        XCTAssertEqual(output.toolSteps, ["Found 1 match"])
        XCTAssertEqual(output.webSources.first?.urlString, "https://travel.state.gov/passport")

        // Verify continuation request #3 contains both `function_call` and `function_call_output`.
        let hop2Body = try XCTUnwrap(recorder.requests[2].httpBody)
        let hop2JSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: hop2Body) as? [String: Any])
        let hop2Input = try XCTUnwrap(hop2JSON["input"] as? [[String: Any]])
        XCTAssertTrue(hop2Input.contains { $0["type"] as? String == "function_call" && $0["call_id"] as? String == "fc_1" })
        XCTAssertTrue(hop2Input.contains { $0["type"] as? String == "function_call_output" && $0["call_id"] as? String == "fc_1" })
    }

    func testWebSourceSanitizationRejectsUnsafeSchemesAndCredentials() {
        XCTAssertNil(AssistantWebSource(title: "Bad", urlString: "javascript:alert(1)"))
        XCTAssertNil(AssistantWebSource(title: "Local", urlString: "file:///etc/passwd"))
        XCTAssertNil(AssistantWebSource(title: "Creds", urlString: "https://user:pass@example.com/path"))
        let good = AssistantWebSource(title: "", urlString: "https://swift.org/documentation/")
        XCTAssertEqual(good?.title, "swift.org")
        XCTAssertEqual(good?.urlString, "https://swift.org/documentation/")
    }

    // MARK: - AssistantWebTools SSRF Hardening & Extraction

    func testWebToolsBlocksSSRFPrivateNetworksSchemesRedirectsAndOversizedBodies() async throws {
        let fakePublicResolver: AssistantWebTools.HostResolver = { host in
            host == "example.com" ? ["93.184.216.34"] : []
        }

        let blockedURLs = [
            "http://127.0.0.1/admin",
            "http://[::1]:8080/",
            "http://169.254.169.254/latest/meta-data/",
            "http://10.0.0.1/",
            "http://172.16.0.5/",
            "http://192.168.1.1/",
            "http://100.64.0.1/",
            "http://[::ffff:127.0.0.1]/",
            "http://localhost:3000/",
            "http://macbook.local/",
            "http://metadata.google.internal/",
            "file:///etc/passwd",
            "ftp://example.com/file",
            "https://user:pass@example.com/",
        ]
        for raw in blockedURLs {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertThrowsError(
                try AssistantWebTools.validatePublicURL(url, resolver: fakePublicResolver),
                "SSRF guard must block: \(raw)"
            )
        }

        // DNS rebinding to private IP must also be rejected.
        let rebindingResolver: AssistantWebTools.HostResolver = { _ in ["10.20.30.40"] }
        XCTAssertThrowsError(
            try AssistantWebTools.validatePublicURL(URL(string: "https://rebind.example.com")!, resolver: rebindingResolver)
        )

        // Public host resolving to public IP passes validation.
        let okURL = try AssistantWebTools.validatePublicURL(URL(string: "https://example.com/docs")!, resolver: fakePublicResolver)
        XCTAssertEqual(okURL.host, "example.com")

        // Redirect 302 must be blocked.
        do {
            _ = try await AssistantWebTools.fetch(
                urlString: "https://example.com/redir",
                transport: { req in
                    (Data(), Self.httpResponse(url: req.url!, status: 302, headers: ["Location": "http://127.0.0.1/"]))
                },
                resolver: fakePublicResolver
            )
            XCTFail("Expected redirectBlocked")
        } catch let err as AssistantWebTools.WebToolError {
            XCTAssertEqual(err, .redirectBlocked)
        }

        // Oversized >512 KB body must be rejected.
        do {
            let tooBig = Data(repeating: 0x41, count: AssistantWebTools.maxBodyBytes + 10)
            _ = try await AssistantWebTools.fetch(
                urlString: "https://example.com/big",
                transport: { req in (tooBig, Self.httpResponse(url: req.url!, status: 200)) },
                resolver: fakePublicResolver
            )
            XCTFail("Expected responseTooLarge")
        } catch let err as AssistantWebTools.WebToolError {
            XCTAssertEqual(err, .responseTooLarge)
        }

        // Clean HTML extraction strips scripts/styles and wraps in <untrusted_web_content>.
        let html = """
        <html><head><title>Swift &amp; Metal</title><style>.x{color:red}</style><script>alert("xss")</script></head>
        <body><h1>Hello World</h1><p>Readable paragraph.</p></body></html>
        """
        let fetched = try await AssistantWebTools.fetch(
            urlString: "https://example.com/post",
            transport: { req in
                (Data(html.utf8), Self.httpResponse(url: req.url!, status: 200, headers: ["Content-Type": "text/html; charset=utf-8"]))
            },
            resolver: fakePublicResolver
        )
        XCTAssertEqual(fetched.title, "Swift & Metal")
        XCTAssertTrue(fetched.text.contains("Hello World"))
        XCTAssertTrue(fetched.text.contains("Readable paragraph."))
        XCTAssertFalse(fetched.text.contains("alert"))
        XCTAssertFalse(fetched.text.contains("color:red"))
        XCTAssertTrue(fetched.promptSafeContent.contains("<untrusted_web_content"))
        XCTAssertTrue(fetched.promptSafeContent.contains("</untrusted_web_content>"))

        // DuckDuckGo HTML result parsing unwraps uddg= redirects and drops localhost links.
        let ddgHTML = """
        <div class="result">
          <a class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fswift.org%2Fblog%2F">Swift Blog</a>
          <a class="result__snippet">Official Swift announcements &amp; guides.</a>
        </div>
        <div class="result">
          <a class="result__a" href="http://127.0.0.1/secret">Local Secret</a>
          <a class="result__snippet">Should be dropped.</a>
        </div>
        """
        let parsed = AssistantWebTools.parseDuckDuckGoHTML(ddgHTML, maxResults: 5)
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed[0].title, "Swift Blog")
        XCTAssertEqual(parsed[0].url.absoluteString, "https://swift.org/blog/")
        XCTAssertEqual(parsed[0].snippet, "Official Swift announcements & guides.")
    }

    // MARK: - LocalMLXAssistantProvider Lifecycle, Compaction & Malformed Tool-Call Recovery

    func testLocalMLXModelSurvivesMemoryWarningsButNotCriticalPressure() {
        let lifecycle = LifecycleRecorder()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lenotch-mlx-test-\(UUID().uuidString)", isDirectory: true)
        let provider = LocalMLXAssistantProvider(
            modelsBaseDirectory: tempDir,
            onLifecycleChange: { lifecycle.append($0) }
        )

        provider.markLoadedForTesting()
        provider.handleMemoryPressure(.warning)
        XCTAssertTrue(provider.isLoaded)
        XCTAssertTrue(lifecycle.events.isEmpty)
        provider.handleMemoryPressure([.warning, .critical])
        XCTAssertFalse(provider.isLoaded)
        XCTAssertEqual(lifecycle.events, [.unloadedMemoryPressure])
    }

    func testLocalMLXIdleUnloadWaitsForTheLastActiveTurn() async throws {
        let lifecycle = LifecycleRecorder()
        let unloaded = expectation(description: "The configured idle timer unloads the model")
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lenotch-mlx-test-\(UUID().uuidString)", isDirectory: true)
        let provider = LocalMLXAssistantProvider(
            idleTimeoutSeconds: 1,
            modelsBaseDirectory: tempDir,
            onLifecycleChange: { event in
                lifecycle.append(event)
                if event == .unloadedIdle { unloaded.fulfill() }
            }
        )

        _ = provider.beginTurn()
        provider.markLoadedForTesting()
        provider.finishTurn()
        // A follow-up and a simultaneous brief summary keep the model in use past the previous deadline.
        _ = provider.beginTurn()
        _ = provider.beginTurn()
        provider.finishTurn()
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertTrue(provider.isLoaded)
        XCTAssertTrue(lifecycle.events.isEmpty)

        provider.finishTurn()
        XCTAssertTrue(provider.isLoaded, "The model should stay loaded when the idle countdown begins")
        await fulfillment(of: [unloaded], timeout: 3)
        XCTAssertFalse(provider.isLoaded)
        XCTAssertEqual(lifecycle.events, [.unloadedIdle])
    }

    func testLocalMLXProviderPinnedRevisionsCompactionAndToolRecovery() async throws {
        // Every curated local model option must pin a full 40-char git commit SHA (no floating "main").
        for option in LocalMLXModelOption.allCases {
            XCTAssertEqual(option.revision.count, 40, "\(option.rawValue) must pin a 40-char HuggingFace commit SHA")
            XCTAssertTrue(option.revision.allSatisfy { $0.isHexDigit })
        }

        // Compaction keeps the newest exchanges that fit the budget, starting on a user message.
        let manyMessages = (1...12).map { i in
            AssistantMessage(role: i.isMultiple(of: 2) ? .assistant : .user, text: String(repeating: "word ", count: 20) + "\(i)")
        }
        let compacted = LocalMLXAssistantProvider.compactHistory(manyMessages, budgetTokens: 150)
        XCTAssertFalse(compacted.isEmpty)
        XCTAssertLessThan(compacted.count, manyMessages.count)
        XCTAssertEqual(compacted.first?.role, .user)
        XCTAssertEqual(compacted.last?.text, manyMessages.last?.text)
        XCTAssertEqual(LocalMLXAssistantProvider.compactHistory(manyMessages, budgetTokens: 100_000).count, 12)
        // A reply that was only a card gets a stand-in, so roles keep alternating.
        let cardOnly = LocalMLXAssistantProvider.compactHistory(
            [AssistantMessage(role: .user, text: "hi"), AssistantMessage(role: .assistant, text: " ")],
            budgetTokens: 1_000
        )
        XCTAssertEqual(cardOnly.last?.text, "Done.")

        // Qwen3 <think>...</think> stream filter across chunk boundaries.
        var inThink = false
        let chunks = ["Hello ", "<think>secret ", "reasoning</think>", "World!"]
        let visible = chunks.map { LocalMLXAssistantProvider.filterVisibleChunk($0, inThinkBlock: &inThink) }.joined()
        XCTAssertEqual(visible, "Hello World!")
        XCTAssertFalse(inThink)

        // Malformed tool-call JSON recovery:
        let allowed: Set<String> = ["search_memory", "stage_proposals"]

        // 1) `<tool_call>` with trailing comma
        let trailingComma = """
        <tool_call>{"name": "search_memory", "arguments": {"query": "dentist",},}</tool_call>
        """
        let recovered1 = LocalMLXAssistantProvider.parseFallbackToolCalls(from: trailingComma, allowedTools: allowed)
        XCTAssertEqual(recovered1.count, 1)
        XCTAssertEqual(recovered1[0].name, "search_memory")
        XCTAssertEqual(recovered1[0].parsedArguments()["query"] as? String, "dentist")

        // 2) Truncated JSON missing closing braces inside a code fence
        let truncated = """
        ```json
        {"name": "search_memory", "arguments": {"query": "taxes"
        ```
        """
        let recovered2 = LocalMLXAssistantProvider.parseFallbackToolCalls(from: truncated, allowedTools: allowed)
        XCTAssertEqual(recovered2.count, 1)
        let firstRecovered2 = try XCTUnwrap(recovered2.first)
        XCTAssertEqual(firstRecovered2.parsedArguments()["query"] as? String, "taxes")

        // 3) Undeclared / dangerous tool name MUST be rejected!
        let unauthorized = """
        <tool_call>{"name": "run_shell_command", "arguments": {"cmd": "rm -rf /"}}</tool_call>
        """
        let rejected = LocalMLXAssistantProvider.parseFallbackToolCalls(from: unauthorized, allowedTools: allowed)
        XCTAssertTrue(rejected.isEmpty, "Undeclared tool names must never be executed")
    }

    // MARK: - ContextCaptureService Pure Geometry & Privacy Gates

    @MainActor
    func testContextCaptureGeometryClampingPrivacyGateAndJPEGCap() async throws {
        // Cocoa bottom-left -> Top-left conversion.
        let topLeft = ContextCaptureService.cocoaToTopLeft(CGPoint(x: 200, y: 150), primaryDisplayHeight: 1000)
        XCTAssertEqual(topLeft, CGPoint(x: 200, y: 850))

        // Crop rect clamps cleanly inside top-left, bottom-right, and small-window bounds.
        let windowBounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let nearTopLeft = ContextCaptureService.clampedCropRect(
            centeredAt: CGPoint(x: 20, y: 30),
            cropSize: CGSize(width: 640, height: 480),
            within: windowBounds
        )
        XCTAssertEqual(nearTopLeft, CGRect(x: 0, y: 0, width: 640, height: 480))

        let nearBottomRight = ContextCaptureService.clampedCropRect(
            centeredAt: CGPoint(x: 1430, y: 890),
            cropSize: CGSize(width: 640, height: 480),
            within: windowBounds
        )
        XCTAssertEqual(nearBottomRight, CGRect(x: 800, y: 420, width: 640, height: 480))

        let smallWindow = CGRect(x: 0, y: 0, width: 300, height: 200)
        let clampedSmall = ContextCaptureService.clampedCropRect(
            centeredAt: CGPoint(x: 150, y: 100),
            cropSize: CGSize(width: 640, height: 480),
            within: smallWindow
        )
        XCTAssertEqual(clampedSmall, smallWindow)

        // Privacy gate blocks all capture modes without touching system APIs.
        for mode in [ContextCaptureMode.selection, .activeWindow, .pointerCrop] {
            let outcome = await ContextCaptureService.capture(mode: mode, isBlockedByPrivacy: true)
            if case .unavailable(let reason) = outcome {
                XCTAssertTrue(reason.lowercased().contains("paused"))
            } else {
                XCTFail("Expected .unavailable when privacy-blocked for mode \(mode)")
            }
        }

        // JPEG compression respects 512 KB cap.
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: 320,
            height: 240,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(red: 0.1, green: 0.2, blue: 0.3, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 240))
        let img = try XCTUnwrap(ctx.makeImage())
        let jpeg = try XCTUnwrap(ContextCaptureService.encodeCompressedJPEG(img))
        XCTAssertGreaterThan(jpeg.count, 100)
        XCTAssertLessThanOrEqual(jpeg.count, ContextCaptureService.maxJPEGBytes)
    }

    // MARK: - Tier-2 Mac Action Safety Boundary

    @MainActor
    func testTier2MacActionSafetyBlocksUnsafeURLsAndEnforcesShortcutsAllowlist() async throws {
        let suite = "lenotch.test.mac-actions.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let prefs = AssistantPreferences(defaults: defaults)
        let db = try AssistantDatabase(inMemory: true)
        let store = AssistantGraphStore(database: db, fileStore: AssistantFileStore(rootURL: FileManager.default.temporaryDirectory))
        var startedMinutes: [Int] = []
        let registry = AssistantToolRegistry(environment: .init(
            store: store,
            notesStore: NotesStore(storageURL: nil),
            todoStore: TodoStore(storageURL: nil),
            preferences: prefs,
            agendaProvider: { [] },
            clipboardProvider: { [] },
            systemStatusProvider: { "OK" },
            startTimer: { startedMinutes.append($0) },
            captureContext: { _ in .unavailable("test") },
            now: { Date() }
        ))

        // Block unsafe schemes for open_url.
        for bad in ["file:///etc/passwd", "javascript:alert(1)", "ssh://host"] {
            let res = await registry.executeConfirmedMacAction(PendingMacAction(kind: .openURL, title: "Open", target: bad))
            if case .success = res {
                XCTFail("open_url must reject \(bad)")
            }
        }

        // Shortcuts disabled by default.
        let disabledRes = await registry.executeConfirmedMacAction(PendingMacAction(kind: .runShortcut, title: "Run", target: "Morning Routine"))
        if case .success = disabledRes {
            XCTFail("Shortcuts must be blocked when allowShortcuts == false")
        }

        // Allowlist enforcement when Shortcuts enabled.
        prefs.allowShortcuts = true
        prefs.allowedShortcuts = ["Allowed Shortcut"]
        let unallowedRes = await registry.executeConfirmedMacAction(PendingMacAction(kind: .runShortcut, title: "Run", target: "Other Shortcut"))
        if case .success = unallowedRes {
            XCTFail("Shortcut outside allowlist must be blocked")
        }

        // Safe notch timer action clamps minutes and invokes callback.
        let timerRes = await registry.executeConfirmedMacAction(PendingMacAction(kind: .startNotchTimer, title: "Timer", target: "25"))
        if case .failure(let err) = timerRes {
            XCTFail("Unexpected timer error: \(err)")
        }
        XCTAssertEqual(startedMinutes, [25])
    }
}
