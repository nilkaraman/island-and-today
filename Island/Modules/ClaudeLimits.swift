import Foundation
import Security

/// Claude's limits as Claude's own servers count them: the 5-hour session and
/// the weekly window, each with how much is used and when it resets. These
/// include use on claude.ai and in the desktop app, which Claude Code's local
/// logs never see.
struct ClaudeLimits: Equatable, Sendable {
    struct Window: Equatable, Sendable {
        /// 0…100, the share of the limit already used.
        var percent: Double
        var resetsAt: Date?
    }

    var session: Window?
    var week: Window?
    /// Separate weekly limit for Opus on plans that have one.
    var weekOpus: Window?
}

/// Reads the limits with the sign-in Claude Code already keeps on this Mac
/// (the login Keychain item "Claude Code-credentials", or
/// ~/.claude/.credentials.json). macOS asks once whether Island may read it.
///
/// The token stays in memory, goes only to api.anthropic.com, and is never
/// refreshed here: refreshing would hand Claude Code a revoked token and sign
/// it out. When it has expired, Island waits for Claude Code to renew it.
actor ClaudeLimitsClient {
    enum Problem: Equatable, Sendable {
        /// No Claude Code sign-in on this Mac, or macOS was told not to share it.
        case noSignIn
        /// The sign-in has expired or was refused; Claude Code renews it on its next use.
        case expired
        /// The server could not be reached or answered something unexpected.
        case unavailable
    }

    private(set) var problem: Problem?
    private var token: (value: String, expiresAt: Date?)?
    private var cached: ClaudeLimits?
    private var cachedAt: Date?
    private var nextAllowed = Date.distantPast

    private static let endpoint = URL(string: "https://api.anthropic.com/api/oauth/usage")!

    /// The latest limits, asking the server at most once per `minInterval`
    /// (and less often after a refusal or a rate limit). `nil` while nothing
    /// trustworthy is known, so the caller falls back to its own estimate.
    func fetch(minInterval: TimeInterval) async -> ClaudeLimits? {
        let now = Date()
        guard now >= nextAllowed else { return fresh(now) }

        if token == nil || token?.expiresAt.map({ $0 <= now }) == true {
            token = Self.readCredentials()
        }
        guard let current = token else {
            problem = .noSignIn
            nextAllowed = now.addingTimeInterval(600)
            return nil
        }
        if let expiry = current.expiresAt, expiry <= now {
            problem = .expired
            nextAllowed = now.addingTimeInterval(120)
            return fresh(now)
        }

        var request = URLRequest(url: Self.endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue("Bearer \(current.value)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        guard let result = try? await URLSession.shared.data(for: request),
              let http = result.1 as? HTTPURLResponse else {
            problem = .unavailable
            nextAllowed = now.addingTimeInterval(300)
            return fresh(now)
        }
        switch http.statusCode {
        case 200:
            guard let limits = Self.parse(result.0) else {
                problem = .unavailable
                nextAllowed = now.addingTimeInterval(600)
                return fresh(now)
            }
            cached = limits
            cachedAt = now
            problem = nil
            nextAllowed = now.addingTimeInterval(minInterval)
            return limits
        case 401, 403:
            // Read the Keychain again next time: Claude Code may have renewed it.
            token = nil
            problem = .expired
            nextAllowed = now.addingTimeInterval(120)
            return nil
        case 429:
            let wait = (http.value(forHTTPHeaderField: "Retry-After")).flatMap(Double.init) ?? 600
            nextAllowed = now.addingTimeInterval(max(60, wait))
            return fresh(now)
        default:
            problem = .unavailable
            nextAllowed = now.addingTimeInterval(300)
            return fresh(now)
        }
    }

    /// The last good answer while it is under 15 minutes old.
    private func fresh(_ now: Date) -> ClaudeLimits? {
        guard let cached, let cachedAt, now.timeIntervalSince(cachedAt) < 15 * 60 else { return nil }
        return cached
    }

    // MARK: - Sign-in

    private static func readCredentials() -> (value: String, expiresAt: Date?)? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Claude Code-credentials",
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
           let data = item as? Data,
           let found = credentials(from: data) {
            return found
        }
        let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/.credentials.json")
        return (try? Data(contentsOf: file)).flatMap(credentials(from:))
    }

    private static func credentials(from data: Data) -> (value: String, expiresAt: Date?)? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = object["claudeAiOauth"] as? [String: Any],
              let value = oauth["accessToken"] as? String, !value.isEmpty
        else { return nil }
        let expiresAt = (oauth["expiresAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
        return (value, expiresAt)
    }

    // MARK: - Answer

    static func parse(_ data: Data) -> ClaudeLimits? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        func window(_ key: String) -> ClaudeLimits.Window? {
            guard let w = object[key] as? [String: Any],
                  let percent = (w["utilization"] as? NSNumber)?.doubleValue
            else { return nil }
            return ClaudeLimits.Window(percent: min(100, max(0, percent)), resetsAt: (w["resets_at"] as? String).flatMap(date))
        }
        let limits = ClaudeLimits(session: window("five_hour"), week: window("seven_day"), weekOpus: window("seven_day_opus"))
        return limits.session == nil && limits.week == nil ? nil : limits
    }

    /// ISO 8601 with or without fractional seconds; the server sends six
    /// digits, which ISO8601DateFormatter does not take, so they are cut off.
    static func date(_ text: String) -> Date? {
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let d = plain.date(from: text) { return d }
        let trimmed = text.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
        return plain.date(from: trimmed)
    }
}
