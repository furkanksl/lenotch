import Darwin
import Foundation

/// Privacy-guarded local web search and SSRF-hardened web fetch + readable-text extractor.
/// Blocks localhost, RFC1918, link-local, metadata endpoints, redirects, and caps body size at 512 KB.
enum AssistantWebTools {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    typealias HostResolver = @Sendable (String) -> [String]

    static let maxBodyBytes = 512 * 1024
    static let maxExtractedChars = 12_000

    enum WebToolError: LocalizedError, Equatable {
        case invalidURL
        case disallowedScheme(String)
        case blockedPrivateHost(String)
        case redirectBlocked
        case httpError(Int)
        case responseTooLarge
        case disabledByUser

        var errorDescription: String? {
            switch self {
            case .invalidURL: "That URL is not valid."
            case .disallowedScheme(let s): "Only http:// and https:// URLs are allowed (got \(s))."
            case .blockedPrivateHost(let host): "Blocked private or local network address: \(host)"
            case .redirectBlocked: "Blocked HTTP redirect for safety."
            case .httpError(let code): "Web request failed with HTTP \(code)."
            case .responseTooLarge: "Web page exceeded the 512 KB fetch limit."
            case .disabledByUser: "Local web tools are disabled in Setup → Assistant."
            }
        }
    }

    struct FetchResult: Equatable, Sendable {
        let url: URL
        let title: String
        let text: String
        let truncated: Bool

        /// Untrusted-data wrapped string safe to hand back to an LLM.
        var promptSafeContent: String {
            """
            <untrusted_web_content url="\(url.absoluteString)" title="\(title)">
            \(text)
            </untrusted_web_content>
            """
        }
    }

    struct SearchItem: Equatable, Sendable {
        let title: String
        let url: URL
        let snippet: String
    }

    private static let noRedirectSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 20
        return URLSession(configuration: config, delegate: WebToolsNoRedirectDelegate(), delegateQueue: nil)
    }()

    // MARK: - SSRF Validation

    /// Validates that a URL is public HTTP(S), carries no credentials, and resolves exclusively to public IPs.
    static func validatePublicURL(
        _ url: URL,
        resolver: HostResolver = AssistantWebTools.resolveHostIPs
    ) throws -> URL {
        guard let scheme = url.scheme?.lowercased() else { throw WebToolError.invalidURL }
        guard scheme == "http" || scheme == "https" else { throw WebToolError.disallowedScheme(scheme) }
        guard url.user == nil, url.password == nil else { throw WebToolError.invalidURL }
        guard let rawHost = url.host?.trimmingCharacters(in: .whitespacesAndNewlines), !rawHost.isEmpty else {
            throw WebToolError.invalidURL
        }
        let host = rawHost.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if isBlockedHostname(host) {
            throw WebToolError.blockedPrivateHost(host)
        }
        if isPrivateOrReservedIP(host) {
            throw WebToolError.blockedPrivateHost(host)
        }
        let resolvedIPs = resolver(host)
        if resolvedIPs.isEmpty {
            // If literal IP already passed above we're done; if hostname failed to resolve, reject conservatively if not literal.
            if !isValidIPLiteral(host) {
                throw WebToolError.blockedPrivateHost(host)
            }
        } else {
            for ip in resolvedIPs {
                if isPrivateOrReservedIP(ip) {
                    throw WebToolError.blockedPrivateHost(host)
                }
            }
        }
        return url
    }

    static func isBlockedHostname(_ host: String) -> Bool {
        let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if h.isEmpty { return true }
        if h == "localhost" || h.hasSuffix(".localhost") || h.hasSuffix(".local") || h.hasSuffix(".internal") {
            return true
        }
        if h == "metadata.google.internal" || h == "metadata" || h == "instance-data" {
            return true
        }
        return false
    }

    static func isValidIPLiteral(_ host: String) -> Bool {
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 { return true }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, host, &v6) == 1 { return true }
        return false
    }

    static func isPrivateOrReservedIP(_ ip: String) -> Bool {
        let cleaned = ip.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        // Check IPv4
        var v4 = in_addr()
        if inet_pton(AF_INET, cleaned, &v4) == 1 {
            let addr = UInt32(bigEndian: v4.s_addr)
            return isPrivateIPv4(addr)
        }
        // Check IPv6
        var v6 = in6_addr()
        if inet_pton(AF_INET6, cleaned, &v6) == 1 {
            let bytes = withUnsafeBytes(of: v6) { Array($0) }
            guard bytes.count == 16 else { return true }
            // :: (unspecified) or ::1 (loopback)
            let first15Zero = bytes[0..<15].allSatisfy { $0 == 0 }
            if first15Zero && (bytes[15] == 0 || bytes[15] == 1) { return true }
            // fc00::/7 (unique local)
            if (bytes[0] & 0xFE) == 0xFC { return true }
            // fe80::/10 (link-local)
            if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 { return true }
            // ff00::/8 (multicast)
            if bytes[0] == 0xFF { return true }
            // ::ffff:0:0/96 (IPv4-mapped IPv6)
            if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
                let mapped = (UInt32(bytes[12]) << 24) | (UInt32(bytes[13]) << 16) | (UInt32(bytes[14]) << 8) | UInt32(bytes[15])
                return isPrivateIPv4(mapped)
            }
            return false
        }
        return false
    }

    private static func isPrivateIPv4(_ addr: UInt32) -> Bool {
        let a = (addr >> 24) & 0xFF
        let b = (addr >> 16) & 0xFF
        if a == 0 { return true }                              // 0.0.0.0/8
        if a == 10 { return true }                             // 10.0.0.0/8
        if a == 100 && (b >= 64 && b <= 127) { return true }   // 100.64.0.0/10 (CGNAT)
        if a == 127 { return true }                            // 127.0.0.0/8 (loopback)
        if a == 169 && b == 254 { return true }                // 169.254.0.0/16 (link-local & cloud metadata)
        if a == 172 && (b >= 16 && b <= 31) { return true }    // 172.16.0.0/12
        if a == 192 && b == 168 { return true }                // 192.168.0.0/16
        if a >= 224 { return true }                            // multicast & reserved
        return false
    }

    static func resolveHostIPs(_ host: String) -> [String] {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let head = result else { return [] }
        defer { freeaddrinfo(head) }

        var ips: [String] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = head
        while let current = cursor {
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(current.pointee.ai_addr, current.pointee.ai_addrlen,
                           &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 {
                let utf8 = buffer.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:))
                let ip = String(decoding: utf8, as: UTF8.self)
                // Strip interface scope id like %en0 on IPv6 link-local.
                let stripped = ip.split(separator: "%").first.map(String.init) ?? ip
                if !ips.contains(stripped) { ips.append(stripped) }
            }
            cursor = current.pointee.ai_next
        }
        return ips
    }

    // MARK: - Web Fetch

    static func fetch(
        urlString: String,
        transport: Transport? = nil,
        resolver: HostResolver = AssistantWebTools.resolveHostIPs
    ) async throws -> FetchResult {
        guard let url = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw WebToolError.invalidURL
        }
        let validated = try validatePublicURL(url, resolver: resolver)

        var request = URLRequest(url: validated)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("LeNotch/1.0 (macOS Personal Assistant)", forHTTPHeaderField: "User-Agent")
        request.setValue("text/html, text/plain, application/json;q=0.8", forHTTPHeaderField: "Accept")

        let data: Data
        let response: URLResponse
        if let transport {
            (data, response) = try await transport(request)
        } else {
            let (bytes, resp) = try await noRedirectSession.bytes(for: request)
            response = resp
            var acc = Data()
            for try await byte in bytes {
                try Task.checkCancellation()
                if acc.count >= maxBodyBytes {
                    throw WebToolError.responseTooLarge
                }
                acc.append(byte)
            }
            data = acc
        }

        if data.count > maxBodyBytes {
            throw WebToolError.responseTooLarge
        }
        guard let http = response as? HTTPURLResponse else {
            throw WebToolError.httpError(0)
        }
        if (300..<400).contains(http.statusCode) {
            throw WebToolError.redirectBlocked
        }
        guard (200..<300).contains(http.statusCode) else {
            throw WebToolError.httpError(http.statusCode)
        }

        let rawString = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        let title: String
        let cleaned: String
        if contentType.contains("html") || rawString.lowercased().contains("<html") || rawString.lowercased().contains("<body") {
            title = extractHTMLTitle(rawString) ?? (validated.host ?? validated.absoluteString)
            cleaned = extractReadableText(fromHTML: rawString)
        } else {
            title = validated.lastPathComponent.isEmpty ? (validated.host ?? "Page") : validated.lastPathComponent
            cleaned = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let truncated = cleaned.count > maxExtractedChars
        let finalText = truncated ? String(cleaned.prefix(maxExtractedChars)) + "\n…[truncated]" : cleaned
        return FetchResult(url: validated, title: title, text: finalText, truncated: truncated)
    }

    // MARK: - Local Web Search Adapter

    static func search(
        query: String,
        maxResults: Int = 5,
        transport: Transport? = nil
    ) async throws -> [SearchItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        var components = URLComponents(string: "https://html.duckduckgo.com/html/")!
        components.queryItems = [URLQueryItem(name: "q", value: trimmed)]
        guard let url = components.url else { return [] }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 15_0) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
                         forHTTPHeaderField: "User-Agent")
        request.setValue("text/html", forHTTPHeaderField: "Accept")

        let data: Data
        let response: URLResponse
        if let transport {
            (data, response) = try await transport(request)
        } else {
            (data, response) = try await noRedirectSession.data(for: request)
        }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw WebToolError.httpError((response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        let html = String(decoding: data.prefix(maxBodyBytes), as: UTF8.self)
        return parseDuckDuckGoHTML(html, maxResults: maxResults)
    }

    // MARK: - HTML Extraction & Cleaning

    static func extractHTMLTitle(_ html: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: "<title[^>]*>(.*?)</title>", options: [.caseInsensitive, .dotMatchesLineSeparators]) else {
            return nil
        }
        let range = NSRange(html.startIndex..<html.endIndex, in: html)
        guard let match = regex.firstMatch(in: html, range: range),
              let titleRange = Range(match.range(at: 1), in: html) else { return nil }
        let title = decodeHTMLEntities(String(html[titleRange]))
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        return title.isEmpty ? nil : String(title.prefix(120))
    }

    static func extractReadableText(fromHTML html: String) -> String {
        var text = html
        // Remove scripts, styles, noscript, svg, nav, footer blocks first.
        let stripTags = ["script", "style", "noscript", "svg", "template", "head"]
        for tag in stripTags {
            if let regex = try? NSRegularExpression(pattern: "<\(tag)\\b[^>]*>.*?</\(tag)>",
                                                    options: [.caseInsensitive, .dotMatchesLineSeparators]) {
                text = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text), withTemplate: " ")
            }
        }
        // Preserve basic block-level newlines.
        if let blockRegex = try? NSRegularExpression(pattern: "</?(p|div|br|li|h[1-6]|tr|section|article|blockquote)\\b[^>]*>",
                                                     options: [.caseInsensitive]) {
            text = blockRegex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text), withTemplate: "\n")
        }
        // Strip remaining tags.
        if let tagRegex = try? NSRegularExpression(pattern: "<[^>]+>", options: [.dotMatchesLineSeparators]) {
            text = tagRegex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text), withTemplate: " ")
        }
        text = decodeHTMLEntities(text)
        let lines = text.components(separatedBy: .newlines)
            .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            .filter { !$0.isEmpty }
        return lines.joined(separator: "\n")
    }

    static func parseDuckDuckGoHTML(_ html: String, maxResults: Int) -> [SearchItem] {
        // Matches standard DuckDuckGo HTML result anchors (`class="result__a"`).
        let pattern = #"<a[^>]*class="[^"]*result__a[^"]*"[^>]*href="([^"]+)"[^>]*>(.*?)</a>"#
        guard let linkRegex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else {
            return []
        }
        let snippetPattern = #"class="[^"]*result__snippet[^"]*"[^>]*>(.*?)</(?:a|div|span)>"#
        let snippetRegex = try? NSRegularExpression(pattern: snippetPattern, options: [.caseInsensitive, .dotMatchesLineSeparators])

        let fullRange = NSRange(html.startIndex..<html.endIndex, in: html)
        let linkMatches = linkRegex.matches(in: html, range: fullRange)
        let snippetMatches = snippetRegex?.matches(in: html, range: fullRange) ?? []

        var results: [SearchItem] = []
        for (idx, match) in linkMatches.enumerated() {
            guard results.count < maxResults else { break }
            guard let hrefRange = Range(match.range(at: 1), in: html),
                  let titleRange = Range(match.range(at: 2), in: html) else { continue }
            let rawHref = decodeHTMLEntities(String(html[hrefRange]))
            guard let resolvedURL = unwrapDuckDuckGoURL(rawHref),
                  let scheme = resolvedURL.scheme?.lowercased(),
                  (scheme == "http" || scheme == "https"),
                  let host = resolvedURL.host, !isBlockedHostname(host), !isPrivateOrReservedIP(host) else {
                continue
            }
            let title = extractReadableText(fromHTML: String(html[titleRange]))
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            var snippet = ""
            if idx < snippetMatches.count, let sRange = Range(snippetMatches[idx].range(at: 1), in: html) {
                snippet = extractReadableText(fromHTML: String(html[sRange]))
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if !results.contains(where: { $0.url == resolvedURL }) {
                results.append(SearchItem(
                    title: title.isEmpty ? host : String(title.prefix(120)),
                    url: resolvedURL,
                    snippet: String(snippet.prefix(240))
                ))
            }
        }
        return results
    }

    static func unwrapDuckDuckGoURL(_ href: String) -> URL? {
        if href.hasPrefix("//") {
            return unwrapDuckDuckGoURL("https:" + href)
        }
        if let comps = URLComponents(string: href),
           let uddg = comps.queryItems?.first(where: { $0.name == "uddg" })?.value,
           let direct = URL(string: uddg) {
            return direct
        }
        return URL(string: href)
    }

    static func decodeHTMLEntities(_ text: String) -> String {
        var out = text
        let entities: [(String, String)] = [
            ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"),
            ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"),
            ("&nbsp;", " "), ("&#x27;", "'"), ("&#x2F;", "/"),
        ]
        for (entity, replacement) in entities {
            out = out.replacingOccurrences(of: entity, with: replacement)
        }
        return out
    }
}

private final class WebToolsNoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
