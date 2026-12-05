import Foundation

/// One quota window of a Kitchen connection, under 9router's own name (`weekly fable (7d)`, `Rolling`).
struct KitchenWindow: Equatable, Sendable {
    var name: String
    var percent: Double
    var resetsAt: Date?
}

/// One upstream connection behind a 9router Kitchen, as kitchen-usage-proxy reports it.
struct KitchenConnection: Equatable, Sendable {
    /// How 9router is treating the connection right now, not how long ago it last failed: cooling down
    /// (a model lock runs), paused (it stopped routing here after an error), or refused (no balance, or the
    /// upstream rejected 9router's credentials).
    enum Status: String, Sendable {
        case ok
        case coolingDown = "cooling_down"
        case paused
        case noBalance = "no_balance"
        case authError = "auth_error"

        var isProblem: Bool { self != .ok }
        var label: String {
            switch self {
            case .ok: "OK"
            case .coolingDown: "Cooling down"
            case .paused: "Paused"
            case .noBalance: "No balance"
            case .authError: "Auth error"
            }
        }
    }

    var id: String
    var name: String
    var provider: String?
    var sessionPercent: Double?
    var weeklyPercent: Double?
    var sessionResetsAt: Date?
    var weeklyResetsAt: Date?
    /// Every quota window, in the server's order. A proxy older than `windows` gives Session and Weekly.
    var windows: [KitchenWindow] = []
    var cost30dUSD: Double
    var status: Status
    var until: Date?
    var errorCode: Int?
}

enum NineRouterUsageMapper {

    /// `/v1/accounts`: nil when the body is not an accounts payload. An entry whose id is not a plain token
    /// is dropped, so an id can never add a path segment to a later request. A status an older proxy
    /// sent (`rate_limited`, `error`) reads as paused: it never claims the plan quota is used up.
    static func connections(_ body: Data) -> [KitchenConnection]? {
        guard let list = ProviderParse.jsonObject(body)?["accounts"] as? [[String: Any]] else { return nil }
        return list.compactMap { entry in
            guard let id = entry["id"] as? String, id.range(of: #"^[A-Za-z0-9_-]{1,128}$"#, options: .regularExpression) != nil
            else { return nil }
            let provider = entry["provider"] as? String
            let name = (entry["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            var connection = KitchenConnection(
                id: id,
                name: name ?? provider ?? id,
                provider: provider,
                sessionPercent: ProviderParse.number(entry["sessionPercent"]).map(ProviderParse.clampPercent),
                weeklyPercent: ProviderParse.number(entry["weeklyPercent"]).map(ProviderParse.clampPercent),
                sessionResetsAt: date(entry["sessionResetAt"]),
                weeklyResetsAt: date(entry["weeklyResetAt"]),
                cost30dUSD: max(0, ProviderParse.number(entry["cost30dUSD"]) ?? 0),
                status: (entry["status"] as? String).flatMap(KitchenConnection.Status.init(rawValue:)) ?? .paused,
                until: date(entry["until"]),
                errorCode: ProviderParse.number(entry["errorCode"]).map(Int.init)
            )
            connection.windows = windows(entry["windows"]) ?? legacyWindows(connection)
            return connection
        }
    }

    private static func windows(_ value: Any?) -> [KitchenWindow]? {
        guard let list = value as? [[String: Any]] else { return nil }
        return list.compactMap { entry in
            guard let name = entry["name"] as? String, let percent = ProviderParse.number(entry["percent"]) else { return nil }
            return KitchenWindow(name: name, percent: ProviderParse.clampPercent(percent), resetsAt: date(entry["resetAt"]))
        }
    }

    private static func legacyWindows(_ connection: KitchenConnection) -> [KitchenWindow] {
        var out: [KitchenWindow] = []
        if let session = connection.sessionPercent {
            out.append(KitchenWindow(name: "Session", percent: session, resetsAt: connection.sessionResetsAt))
        }
        if let weekly = connection.weeklyPercent {
            out.append(KitchenWindow(name: "Weekly", percent: weekly, resetsAt: connection.weeklyResetsAt))
        }
        return out
    }

    /// How many windows a connection card has rows for; a seventh window is left out.
    static let windowSlots = 6

    /// 9router's window name, title-cased, without its parenthesised period: `weekly fable (7d)` → `Weekly Fable`.
    static func windowTitle(_ raw: String) -> String {
        let base = raw.split(separator: "(", maxSplits: 1).first.map(String.init) ?? raw
        let words = base.split(whereSeparator: { $0 == " " || $0 == "_" || $0 == "-" })
        guard !words.isEmpty else { return "Window" }
        return words.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }

    /// The window's length when its name states one (`(5h)`, `(7d)`); nil otherwise, never a guess.
    static func windowPeriodMs(_ raw: String) -> Int? {
        guard let match = raw.range(of: #"\((\d+)\s*([hdw])\)"#, options: .regularExpression) else { return nil }
        let inner = raw[match].dropFirst().dropLast().replacingOccurrences(of: " ", with: "")
        guard let unit = inner.last, let count = Int(inner.dropLast()) else { return nil }
        switch unit {
        case "h": return count * 3_600_000
        case "d": return count * 86_400_000
        case "w": return count * 7 * 86_400_000
        default: return nil
        }
    }

    /// The upstream provider as people write it: `opencode-go` → `OpenCode Go`.
    static func providerName(_ provider: String?) -> String {
        guard let provider, !provider.isEmpty else { return "Other" }
        if provider.hasPrefix("anthropic-compatible") { return "Anthropic Compatible" }
        if provider.hasPrefix("openai-compatible") { return "OpenAI Compatible" }
        let known = ["claude": "Claude", "codex": "Codex", "opencode-go": "OpenCode Go", "openrouter": "OpenRouter",
                     "gemini": "Gemini", "kimi": "Kimi", "openai": "OpenAI", "anthropic": "Anthropic"]
        if let name = known[provider] { return name }
        return windowTitle(provider)
    }

    /// The account's routing state when it is not OK, as a row: `Paused (429)`, `Cooling Down Until 20:18`.
    static func statusText(_ connection: KitchenConnection, timeZone: TimeZone = .current) -> String? {
        switch connection.status {
        case .ok: return nil
        case .paused: return connection.errorCode.map { "Paused (\($0))" } ?? "Paused"
        case .noBalance: return "No Balance"
        case .authError: return "Auth Error"
        case .coolingDown:
            guard let until = connection.until else { return "Cooling Down" }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = timeZone
            formatter.dateFormat = "HH:mm"
            return "Cooling Down Until \(formatter.string(from: until))"
        }
    }

    /// A connection's own card: every window as its own row (`Window 1`… renamed to 9router's names through
    /// `lineTitles`, never merged), the routing state when it is not OK, and the API value of its last 30 days.
    /// The plan badge names the upstream provider.
    static func connectionUsage(_ connection: KitchenConnection, timeZone: TimeZone = .current) -> ProviderUsage {
        var lines: [MetricLine] = []
        var titles: [String: String] = [:]
        for (index, window) in connection.windows.prefix(windowSlots).enumerated() {
            let label = "Window \(index + 1)"
            lines.append(.progress(label: label, used: window.percent, limit: 100, format: .percent,
                                   resetsAt: window.resetsAt, periodDurationMs: windowPeriodMs(window.name)))
            titles[label] = windowTitle(window.name)
        }
        if let status = statusText(connection, timeZone: timeZone) {
            lines.append(.badge(label: "Status", text: status))
        }
        if connection.cost30dUSD > 0 {
            lines.append(.values(label: "API Value 30 Days", values: [MetricValue(number: connection.cost30dUSD, kind: .dollars)]))
        }
        return ProviderUsage(plan: providerName(connection.provider), lines: lines, lineTitles: titles)
    }

    /// How many provider rows the summary card has; providers past the last row fold into it.
    static let groupSlots = 5

    /// The summary card: one row per upstream provider, in the server's order, counting its accounts and each
    /// routing state that is not OK (`3 accounts · 1 cooling down · 1 paused`). No bar is copied from any one
    /// account: each account's windows live on its own card.
    static func summaryGroups(_ connections: [KitchenConnection]) -> [(title: String, text: String)] {
        var order: [String] = []
        var members: [String: [KitchenConnection]] = [:]
        for connection in connections {
            let name = providerName(connection.provider)
            if members[name] == nil { order.append(name) }
            members[name, default: []].append(connection)
        }
        var groups = order.map { (title: $0, accounts: members[$0] ?? []) }
        if groups.count > groupSlots {
            let rest = groups[(groupSlots - 1)...].flatMap(\.accounts)
            groups = Array(groups.prefix(groupSlots - 1)) + [(title: "Other Providers", accounts: rest)]
        }
        return groups.map { group in
            var parts = [group.accounts.count == 1 ? "1 account" : "\(group.accounts.count) accounts"]
            for status in [KitchenConnection.Status.coolingDown, .paused, .noBalance, .authError] {
                let count = group.accounts.filter { $0.status == status }.count
                if count > 0 { parts.append("\(count) \(status.label.lowercased())") }
            }
            return (title: group.title, text: parts.joined(separator: " · "))
        }
    }

    private static func date(_ value: Any?) -> Date? {
        (value as? String).flatMap(OpenUsageISO8601.date(from:))
    }
}
