import SwiftUI
import Observation

/// Today's Claude Code usage, read from the logs Claude Code already keeps in
/// ~/.claude/projects. No account, no key, nothing sent anywhere.
///
/// Read only while the System tab is open, and incrementally: each log is
/// remembered by how far it has been read, so a refresh costs the new lines,
/// not the whole folder.
@MainActor
@Observable
final class ClaudeUsage {
    struct Snapshot: Equatable {
        var input = 0          // fresh input + cache writes
        var cacheRead = 0
        var output = 0
        var replies = 0
        var hourly = [Int](repeating: 0, count: 24)
        var topModel: String?
        /// The current 5-hour session: it opens with the first message after
        /// the last one closed (on the hour, the way Claude counts it) and
        /// resets five hours later. `nil` when no session is running.
        var sessionStart: Date?
        var sessionTokens = 0
        var sessionReplies = 0
        /// True when the session and week below come from Claude's servers
        /// (they then include claude.ai and the desktop app), false when the
        /// session is estimated from Claude Code's logs alone.
        var exact = false
        /// Share of the 5-hour limit used, 0…100. Only known when `exact`.
        var sessionPercent: Double?
        var weekPercent: Double?
        var weekResets: Date?
        var opusWeekPercent: Double?

        var total: Int { input + cacheRead + output }
        var sessionEnd: Date? { sessionStart?.addingTimeInterval(ClaudeUsage.sessionLength) }

        func isLive(at now: Date) -> Bool { sessionEnd.map { now < $0 } ?? false }

        /// Replaces the estimated session with the server's, and adds the week.
        mutating func apply(_ limits: ClaudeLimits, now: Date = Date()) {
            exact = true
            if let session = limits.session, let reset = session.resetsAt, reset > now {
                sessionStart = reset.addingTimeInterval(-ClaudeUsage.sessionLength)
                sessionPercent = session.percent
            } else {
                sessionStart = nil
                sessionPercent = nil
                sessionTokens = 0
                sessionReplies = 0
            }
            weekPercent = limits.week?.percent
            weekResets = limits.week?.resetsAt
            opusWeekPercent = limits.weekOpus?.percent
        }
    }

    nonisolated static let sessionLength: TimeInterval = 5 * 3600

    private(set) var today = Snapshot()
    private(set) var available = FileManager.default.fileExists(atPath: UsageScanner.root.path)
    /// Why the exact limits could not be read, for Settings; nil when they were.
    private(set) var limitsProblem: ClaudeLimitsClient.Problem?

    weak var settings: IslandSettings?

    private let scanner = UsageScanner()
    private let limits = ClaudeLimitsClient()
    private var timer: Timer?

    /// Slow background refresh while the System tab is closed, so the
    /// session countdown and the copy published for the tablet stay current.
    private var background: Timer?

    func startBackground() {
        guard available, background == nil else { return }
        refresh()
        let t = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { if self?.timer == nil { self?.refresh() } }
        }
        t.tolerance = 15
        RunLoop.main.add(t, forMode: .common)
        background = t
    }

    func setVisible(_ visible: Bool) {
        if visible, timer == nil, available {
            refresh()
            let t = Timer(timeInterval: 20, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
            t.tolerance = 5
            RunLoop.main.add(t, forMode: .common)
            timer = t
        } else if !visible {
            timer?.invalidate()
            timer = nil
        }
    }

    private func refresh() {
        Task {
            var fresh = await scanner.scan()
            if settings?.claudeAccountLimits ?? true {
                // Once a minute while the System tab is open, else every five.
                if let exact = await limits.fetch(minInterval: timer != nil ? 60 : 300) { fresh.apply(exact) }
                let problem = await limits.problem
                if problem != limitsProblem { limitsProblem = problem }
            } else if limitsProblem != nil {
                limitsProblem = nil
            }
            if fresh != today { withAnimation(.spring(response: 0.4, dampingFraction: 1)) { today = fresh } }
            CloudSync.shared.publishClaude(fresh)
        }
    }
}

/// Off the main thread: file reading and JSON parsing.
actor UsageScanner {
    static let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects")

    private struct Usage { var input: Int; var cacheRead: Int; var output: Int; var date: Date; var model: String }

    private var offsets: [String: UInt64] = [:]
    /// Start of the newest 5-hour block, kept between scans. Re-deriving it
    /// each time from whatever replies were still in the read window made the
    /// boundaries slide as the window moved, so the reset time drifted by
    /// hours during a long working day.
    private var blockStart: Date?
    /// Keyed by message id: Claude Code writes one line per content block,
    /// each repeating the reply's usage, so the last line of a reply wins.
    private var replies: [String: Usage] = [:]

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    func scan() -> ClaudeUsage.Snapshot {
        let cal = Calendar.current
        let now = Date()
        let dayStart = cal.startOfDay(for: now)
        // Read back two days: far enough to find a 5-hour gap (a night's
        // sleep, usually), which is the one place a block is known to begin.
        let since = min(dayStart, now.addingTimeInterval(-48 * 3600))
        replies = replies.filter { $0.value.date >= since }

        let fm = FileManager.default
        guard let walker = fm.enumerator(at: Self.root, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]) else {
            return ClaudeUsage.Snapshot()
        }
        for case let url as URL in walker where url.pathExtension == "jsonl" {
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                  let modified = values.contentModificationDate, modified >= since,
                  let size = values.fileSize
            else { continue }
            var offset = offsets[url.path] ?? 0
            if UInt64(size) < offset { offset = 0 }
            guard UInt64(size) > offset, let handle = try? FileHandle(forReadingFrom: url) else { continue }
            defer { try? handle.close() }
            try? handle.seek(toOffset: offset)
            guard let data = try? handle.readToEnd() else { continue }
            // Only whole lines; a line still being written is read next time.
            guard let lastNewline = data.lastIndex(of: UInt8(ascii: "\n")) else { continue }
            let complete = data[data.startIndex...lastNewline]
            offsets[url.path] = offset + UInt64(complete.count)
            for line in complete.split(separator: UInt8(ascii: "\n")) {
                parse(line, since: since)
            }
        }

        var snap = ClaudeUsage.Snapshot()
        var byModel: [String: Int] = [:]
        var todayCount = 0
        for u in replies.values where u.date >= dayStart {
            snap.input += u.input
            snap.cacheRead += u.cacheRead
            snap.output += u.output
            snap.hourly[cal.component(.hour, from: u.date)] += u.input + u.output
            byModel[u.model, default: 0] += u.output
            todayCount += 1
        }
        snap.replies = todayCount
        snap.topModel = byModel.max { $0.value < $1.value }?.key

        // Walk the replies in time order, opening a new 5-hour block whenever
        // one arrives after the previous block ran out. Blocks chain, so the
        // walk has to start where a block really began: the block found last
        // time, or else the first reply after a gap of five hours or more,
        // which opens a block whatever came before it.
        let sorted = replies.values.sorted { $0.date < $1.date }
        var start = blockStart
        var first = sorted.startIndex
        if start == nil,
           let gap = sorted.indices.last(where: { i in
               i > sorted.startIndex && sorted[i].date.timeIntervalSince(sorted[i - 1].date) >= ClaudeUsage.sessionLength
           }) {
            first = gap
        }
        var tokens = 0, count = 0
        for u in sorted[first...] {
            if let s = start, u.date < s { continue }
            if start == nil || u.date >= start!.addingTimeInterval(ClaudeUsage.sessionLength) {
                start = cal.dateInterval(of: .hour, for: u.date)?.start ?? u.date
                tokens = 0
                count = 0
            }
            tokens += u.input + u.output
            count += 1
        }
        blockStart = start
        if let start, now < start.addingTimeInterval(ClaudeUsage.sessionLength) {
            snap.sessionStart = start
            snap.sessionTokens = tokens
            snap.sessionReplies = count
        }
        return snap
    }

    private func parse(_ line: Data.SubSequence, since: Date) {
        // Cheap check before paying for JSON: most lines carry no usage.
        guard line.count > 40, line.firstRange(of: Data("\"usage\"".utf8)) != nil,
              let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
              let message = object["message"] as? [String: Any],
              let usage = message["usage"] as? [String: Any],
              let stamp = object["timestamp"] as? String,
              let date = Self.iso.date(from: stamp), date >= since
        else { return }
        let id = message["id"] as? String ?? (object["requestId"] as? String ?? UUID().uuidString)
        func n(_ k: String) -> Int { usage[k] as? Int ?? 0 }
        replies[id] = Usage(
            input: n("input_tokens") + n("cache_creation_input_tokens"),
            cacheRead: n("cache_read_input_tokens"),
            output: n("output_tokens"),
            date: date,
            model: (message["model"] as? String ?? "claude").replacingOccurrences(of: "claude-", with: "")
        )
    }
}

/// The System tab's fourth tile.
struct ClaudeTile: View {
    let usage: ClaudeUsage
    let accent: Color

    var body: some View {
        let s = usage.today
        VStack(alignment: .leading, spacing: 6) {
            Text("CLAUDE CODE")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.white.opacity(0.45))
            Text(Self.compact(s.total))
                .font(.system(size: 26, weight: .bold, design: .rounded))
                .monospacedDigit()
                .contentTransition(.numericText(value: Double(s.total)))
            HourBars(values: s.hourly, color: accent)
                .frame(height: 18)
            Text("\(Self.compact(s.output)) out · \(s.replies) replies")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.5))
                .lineLimit(1)
            SessionLine(snapshot: s, accent: accent)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.white.opacity(0.06)))
        .help("Tokens Claude Code used today, read from ~/.claude/projects")
    }

    static func compact(_ n: Int) -> String {
        switch n {
        case 1_000_000...: String(format: "%.1fM", Double(n) / 1_000_000)
        case 10_000...: String(format: "%.0fK", Double(n) / 1_000)
        case 1_000...: String(format: "%.1fK", Double(n) / 1_000)
        default: "\(n)"
        }
    }
}

/// "Session · resets in 2h 14m", with a bar for how much of the limit is
/// used (or, estimated, how much of the five hours has gone), and the week.
/// Ticks on its own.
struct SessionLine: View {
    let snapshot: ClaudeUsage.Snapshot
    let accent: Color

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let now = context.date
            VStack(alignment: .leading, spacing: 3) {
                if let start = snapshot.sessionStart, let end = snapshot.sessionEnd, now < end {
                    let elapsed = now.timeIntervalSince(start) / ClaudeUsage.sessionLength
                    let used = snapshot.sessionPercent.map { $0 / 100 } ?? elapsed
                    HStack(spacing: 4) {
                        Label(Self.remaining(end.timeIntervalSince(now)), systemImage: "arrow.clockwise")
                            .labelStyle(.titleAndIcon)
                            .foregroundStyle(.white.opacity(0.85))
                            .lineLimit(1)
                            .help(snapshot.exact
                                  ? "When Claude resets this session, from your Claude account"
                                  : "Estimated from Claude Code's logs; use on claude.ai is not counted")
                        Spacer(minLength: 2)
                        Text(end, format: .dateTime.hour().minute())
                            .foregroundStyle(.white.opacity(0.45))
                            .lineLimit(1)
                    }
                    .font(.system(size: 10, weight: .semibold))
                    ProgressView(value: min(1, max(0, used)))
                        .tint(snapshot.sessionPercent.map { $0 >= 90 } == true ? .orange : accent)
                        .controlSize(.mini)
                    Text(detail)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.35))
                        .lineLimit(1)
                } else {
                    Text("No session running — the next message starts one")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.35))
                        .lineLimit(1)
                }
                if let week = weekLine {
                    Text(week)
                        .font(.system(size: 10, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(snapshot.weekPercent.map { $0 >= 90 } == true ? 0.85 : 0.45))
                        .lineLimit(1)
                        .help("Claude's weekly limit, from your Claude account")
                }
            }
        }
    }

    private var detail: String {
        let tokens = "\(ClaudeTile.compact(snapshot.sessionTokens)) this session"
        if let percent = snapshot.sessionPercent {
            return "\(Int(percent.rounded()))% used · \(tokens)"
        }
        return "\(tokens) · \(snapshot.sessionReplies) replies · estimated"
    }

    private var weekLine: String? {
        guard let percent = snapshot.weekPercent else { return nil }
        var line = "Week \(Int(percent.rounded()))%"
        if let opus = snapshot.opusWeekPercent { line += " · Opus \(Int(opus.rounded()))%" }
        if let reset = snapshot.weekResets {
            line += " · resets \(reset.formatted(.dateTime.weekday(.abbreviated).hour().minute()))"
        }
        return line
    }

    static func remaining(_ seconds: TimeInterval) -> String {
        let m = max(0, Int(seconds / 60))
        return m >= 60 ? "\(m / 60)h \(m % 60)m" : "\(m)m"
    }
}

/// 24 thin bars, midnight to midnight; the current hour is brightest.
private struct HourBars: View {
    let values: [Int]
    let color: Color

    var body: some View {
        let peak = max(1, values.max() ?? 1)
        let hour = Calendar.current.component(.hour, from: Date())
        HStack(alignment: .bottom, spacing: 1.5) {
            ForEach(values.indices, id: \.self) { i in
                Capsule()
                    .fill(color.opacity(i == hour ? 1 : 0.55))
                    .frame(height: max(2, 18 * CGFloat(values[i]) / CGFloat(peak)))
            }
        }
    }
}
