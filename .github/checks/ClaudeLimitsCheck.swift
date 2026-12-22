// Compiled together with Island/Modules/ClaudeLimits.swift by the Build
// workflow: checks how the server's answer is read, without any sign-in.
import Foundation

@main
struct ClaudeLimitsCheck {
    static func main() {
        let reset = ISO8601DateFormatter().date(from: "2026-12-22T23:00:00Z")
        let full = #"{"five_hour":{"utilization":42.0,"resets_at":"2026-12-22T23:00:00.123456+00:00"},"seven_day":{"utilization":17,"resets_at":"2026-12-26T09:00:00.654321+00:00"},"seven_day_opus":null}"#
        guard let a = ClaudeLimitsClient.parse(Data(full.utf8)) else { fatalError("full answer not read") }
        precondition(a.session?.percent == 42, "session percent")
        precondition(a.session?.resetsAt == reset, "session reset with six fraction digits")
        precondition(a.week?.percent == 17, "week percent")
        precondition(a.week?.resetsAt == ISO8601DateFormatter().date(from: "2026-12-26T09:00:00Z"), "week reset")
        precondition(a.weekOpus == nil, "no Opus window")

        let idle = #"{"five_hour":{"utilization":0,"resets_at":null},"seven_day":{"utilization":3,"resets_at":"2026-12-26T09:00:00Z"}}"#
        guard let b = ClaudeLimitsClient.parse(Data(idle.utf8)) else { fatalError("idle answer not read") }
        precondition(b.session?.resetsAt == nil, "no session running")
        precondition(b.week?.percent == 3, "week while idle")

        precondition(ClaudeLimitsClient.parse(Data("{}".utf8)) == nil, "empty answer means unknown")
        precondition(ClaudeLimitsClient.parse(Data("not json".utf8)) == nil, "garbage means unknown")
        print("ClaudeLimits check: all passed")
    }
}
