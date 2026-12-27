import Foundation

/// Sample data for the demo, so the app can be tried without a Claude account. Built
/// from `now` in memory and drawn by the same code as real readings.
enum DemoData {
    /// One limit, and how much lower it read some hours ago.
    private struct Sample {
        let limit: UsageLimit
        let drop: (_ hoursAgo: Double) -> Double
    }

    private static func samples(now: Date) -> [Sample] {
        // Enough of the 5-hour window has passed for a curve that picks up lately.
        let sessionElapsed = 2.8
        return [
            Sample(limit: limit("session", percent: 42, resetsIn: 5 - sessionElapsed, now: now),
                   drop: { 42 * (1 - pow(max(0, 1 - $0 / sessionElapsed), 2.5)) }),
            Sample(limit: limit("weekly_all", percent: 58, resetsIn: 54, now: now),
                   drop: { 0.6 * $0 + 0.15 * sin(.pi * $0) }),
            // Ahead of its limit, to show the projection and the warning color.
            Sample(limit: limit("weekly_scoped", scope: "Fable", percent: 74, resetsIn: 54, now: now),
                   drop: { 1.4 * $0 + 0.3 * sin(.pi * $0) }),
        ]
    }

    private static func limit(_ kind: String, scope: String? = nil, percent: Double,
                              resetsIn hours: Double, now: Date) -> UsageLimit {
        UsageLimit(kind: kind, percent: percent, resetsAt: now.addingTimeInterval(hours * 3600),
                   scopeDisplayName: scope)
    }

    static func snapshot(now: Date) -> UsageSnapshot {
        UsageSnapshot(fetchedAt: now, limits: samples(now: now).map(\.limit), extraUsage: nil)
    }

    /// Four hours of five-minute readings, or since the window began if that is sooner.
    static func history(now: Date) -> HistoryStore {
        HistoryStore(samples: samples(now: now).flatMap { sample -> [HistoryStore.Sample] in
            let l = sample.limit
            let id = l.scopeDisplayName.map { "\(l.kind)|\($0)" } ?? l.kind
            return (0..<48).compactMap { reading in
                let hoursAgo = Double(reading) / 12
                let percent = l.percent - sample.drop(hoursAgo)
                guard percent > 0 else { return nil }
                return HistoryStore.Sample(t: now.addingTimeInterval(-hoursAgo * 3600), id: id, p: percent)
            }
        })
    }

    /// Puts the renewal date twelve days out.
    static func billingAnchor(now: Date) -> Date { now.addingTimeInterval(12 * 24 * 3600) }
}
