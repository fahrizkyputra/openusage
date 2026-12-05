import XCTest
@testable import OpenUsage

// The live shapes of 5 Dec: a Claude account with Fable, Codex with a multi-day "session", OpenCode Go with
// Rolling / Weekly / Monthly. Windows come from kitchen-usage-proxy verbatim.
private let windowsJSON = #"""
{"accounts":[
  {"id":"claude1","name":"AI-tech 2 - Team","provider":"claude","sessionPercent":0,"weeklyPercent":100,"cost30dUSD":2401.2,
   "status":"paused","until":null,"errorCode":429,
   "windows":[{"name":"session (5h)","percent":0,"resetAt":null},
              {"name":"weekly (7d)","percent":100,"resetAt":"2026-12-07T12:59:59.504Z"},
              {"name":"weekly fable (7d)","percent":2,"resetAt":"2026-12-07T12:59:59.504Z"}]},
  {"id":"codex1","name":"itsme.arhen@gmail.com","provider":"codex","sessionPercent":100,"cost30dUSD":19.5,"status":"ok",
   "windows":[{"name":"session","percent":100,"resetAt":"2026-12-11T02:59:56.000Z"}]},
  {"id":"ocg1","name":"ocg arhen","provider":"opencode-go","weeklyPercent":65,"cost30dUSD":1.5,"status":"ok",
   "windows":[{"name":"Rolling","percent":0,"resetAt":"2026-12-05T15:05:30.000Z"},
              {"name":"Weekly","percent":65,"resetAt":"2026-12-07T00:00:00.000Z"},
              {"name":"Monthly","percent":32,"resetAt":"2026-12-31T11:03:35.000Z"}]},
  {"id":"cool1","name":"PERSONAL MAX 20","provider":"claude","weeklyPercent":100,"cost30dUSD":0,"status":"cooling_down",
   "until":"2026-12-05T13:18:31.354Z","windows":[]},
  {"id":"compat1","name":"claude-cli-jeff","provider":"anthropic-compatible-5b9b0d90-e2ce","cost30dUSD":3759.6,"status":"ok","windows":[]}
]}
"""#

final class NineRouterWindowTests: XCTestCase {
    private func connections() throws -> [KitchenConnection] {
        try XCTUnwrap(NineRouterUsageMapper.connections(Data(windowsJSON.utf8)))
    }

    func testWindowTitlesKeep9routersNamesTitleCasedWithoutThePeriod() {
        XCTAssertEqual(NineRouterUsageMapper.windowTitle("session (5h)"), "Session")
        XCTAssertEqual(NineRouterUsageMapper.windowTitle("weekly (7d)"), "Weekly")
        XCTAssertEqual(NineRouterUsageMapper.windowTitle("weekly fable (7d)"), "Weekly Fable")
        XCTAssertEqual(NineRouterUsageMapper.windowTitle("Rolling"), "Rolling")
        XCTAssertEqual(NineRouterUsageMapper.windowTitle("session"), "Session")
        XCTAssertEqual(NineRouterUsageMapper.windowTitle("  "), "Window", "a blank name still reads as something")
    }

    func testAPeriodComesOnlyFromTheParentheses() {
        XCTAssertEqual(NineRouterUsageMapper.windowPeriodMs("session (5h)"), 5 * 3_600_000)
        XCTAssertEqual(NineRouterUsageMapper.windowPeriodMs("weekly fable (7d)"), 7 * 86_400_000)
        XCTAssertEqual(NineRouterUsageMapper.windowPeriodMs("monthly (30d)"), 30 * 86_400_000)
        XCTAssertNil(NineRouterUsageMapper.windowPeriodMs("session"), "Codex resets its 'session' days away: no 5 h guess")
        XCTAssertNil(NineRouterUsageMapper.windowPeriodMs("Rolling"))
    }

    func testEveryWindowIsShownSeparatelyInServerOrderUnderItsOwnName() throws {
        let usage = NineRouterUsageMapper.connectionUsage(try connections()[0])

        XCTAssertEqual(usage.lines.map(\.label), ["Window 1", "Window 2", "Window 3", "Status", "API Value 30 Days"])
        XCTAssertEqual(usage.lineTitles, ["Window 1": "Session", "Window 2": "Weekly", "Window 3": "Weekly Fable"])
        guard case .progress("Window 3", 2, 100, .percent, let reset, let period) = usage.lines[2] else { return XCTFail("fable") }
        XCTAssertEqual(reset, OpenUsageISO8601.date(from: "2026-12-07T12:59:59.504Z"))
        XCTAssertEqual(period, 7 * 86_400_000)
        XCTAssertEqual(usage.plan, "Claude")
    }

    func testCodexsSessionHasNoFiveHourPeriodAndOpenCodeKeepsAllThree() throws {
        let list = try connections()
        let codex = NineRouterUsageMapper.connectionUsage(list[1])
        guard case .progress("Window 1", 100, 100, .percent, _, let period) = codex.lines[0] else { return XCTFail("codex") }
        XCTAssertNil(period)
        XCTAssertEqual(codex.plan, "Codex")
        let ocg = NineRouterUsageMapper.connectionUsage(list[2])
        XCTAssertEqual(ocg.lineTitles.values.sorted(), ["Monthly", "Rolling", "Weekly"])
        XCTAssertEqual(ocg.plan, "OpenCode Go")
    }

    func testOnlyTheFirstSixWindowsFitTheCard() throws {
        let windows = (1...8).map { #"{"name":"w\#($0)","percent":\#($0),"resetAt":null}"# }.joined(separator: ",")
        let body = #"{"accounts":[{"id":"x","name":"X","provider":"claude","status":"ok","windows":[\#(windows)]}]}"#
        let connection = try XCTUnwrap(NineRouterUsageMapper.connections(Data(body.utf8))?.first)

        let usage = NineRouterUsageMapper.connectionUsage(connection)

        XCTAssertEqual(usage.lines.count, NineRouterUsageMapper.windowSlots)
        XCTAssertEqual(usage.lineTitles["Window 6"], "W6")
    }

    func testStatusIsShownOnlyWhenTheAccountIsNotOK() throws {
        let list = try connections()
        let utc = TimeZone(secondsFromGMT: 0)!
        XCTAssertEqual(NineRouterUsageMapper.statusText(list[0], timeZone: utc), "Paused (429)")
        XCTAssertNil(NineRouterUsageMapper.statusText(list[1], timeZone: utc))
        XCTAssertEqual(NineRouterUsageMapper.statusText(list[3], timeZone: utc), "Cooling Down Until 13:18")
        let wib = TimeZone(identifier: "Asia/Jakarta")!
        XCTAssertEqual(NineRouterUsageMapper.statusText(list[3], timeZone: wib), "Cooling Down Until 20:18")
        XCTAssertFalse(NineRouterUsageMapper.connectionUsage(list[1]).lines.contains { $0.label == "Status" })
    }

    func testAnAccountWithoutQuotaShowsItsAPIValueOnly() throws {
        let usage = NineRouterUsageMapper.connectionUsage(try connections()[4])

        XCTAssertEqual(usage.lines.map(\.label), ["API Value 30 Days"])
        XCTAssertEqual(usage.plan, "Anthropic Compatible")
    }

    func testProviderNamesReadAsPeopleWriteThem() {
        XCTAssertEqual(NineRouterUsageMapper.providerName("claude"), "Claude")
        XCTAssertEqual(NineRouterUsageMapper.providerName("codex"), "Codex")
        XCTAssertEqual(NineRouterUsageMapper.providerName("opencode-go"), "OpenCode Go")
        XCTAssertEqual(NineRouterUsageMapper.providerName("openrouter"), "OpenRouter")
        XCTAssertEqual(NineRouterUsageMapper.providerName("anthropic-compatible-5b9b0d90"), "Anthropic Compatible")
        XCTAssertEqual(NineRouterUsageMapper.providerName("glm-coding"), "Glm Coding")
        XCTAssertEqual(NineRouterUsageMapper.providerName(nil), "Other")
    }
}
