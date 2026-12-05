import XCTest
@testable import OpenUsage

// Shapes captured from kitchen-usage-proxy (/openusage/v1/accounts), values trimmed.
private let kitchenAccountsJSON = #"""
{"accounts":[
  {"id":"c1","name":"AI-TECH 2 - TEAM","provider":"claude","sessionPercent":100,"weeklyPercent":72,
   "sessionResetAt":"2026-11-18T05:10:00.500Z","weeklyResetAt":"2026-11-22T13:00:00.000Z","cost30dUSD":4200.5,"status":"paused","until":null,"errorCode":429},
  {"id":"c2","name":"AI-TECH 2 - PERSONAL MAX 20","provider":"claude","sessionPercent":null,"weeklyPercent":91,
   "sessionResetAt":null,"weeklyResetAt":"2026-11-21T01:00:00.000Z","cost30dUSD":120,"status":"ok","until":null,"errorCode":null},
  {"id":"c3","name":"","provider":"openrouter","sessionPercent":null,"weeklyPercent":null,
   "sessionResetAt":null,"weeklyResetAt":null,"cost30dUSD":0,"status":"cooling_down","until":"2026-11-18T06:00:00.000Z","errorCode":null}
]}
"""#

final class NineRouterUsageMapperTests: XCTestCase {
    func testConnectionsAreReadWithTheirWindowsResetsAndStatus() throws {
        let connections = try XCTUnwrap(NineRouterUsageMapper.connections(Data(kitchenAccountsJSON.utf8)))

        XCTAssertEqual(connections.map(\.id), ["c1", "c2", "c3"])
        XCTAssertEqual(connections[0].status, .paused)
        XCTAssertEqual(connections[0].errorCode, 429)
        XCTAssertEqual(connections[0].sessionPercent, 100)
        XCTAssertEqual(connections[0].sessionResetsAt, OpenUsageISO8601.date(from: "2026-11-18T05:10:00.500Z"))
        XCTAssertEqual(connections[0].weeklyResetsAt, OpenUsageISO8601.date(from: "2026-11-22T13:00:00.000Z"))
        XCTAssertEqual(connections[0].cost30dUSD, 4200.5)
        XCTAssertNil(connections[1].sessionPercent, "a weekly-only account has no session window")
        XCTAssertEqual(connections[1].weeklyPercent, 91)
        XCTAssertEqual(connections[2].status, .coolingDown)
        XCTAssertEqual(connections[2].until, OpenUsageISO8601.date(from: "2026-11-18T06:00:00.000Z"))
        XCTAssertEqual(connections[2].name, "openrouter", "an empty name falls back to the provider")
    }

    func testAnOlderProxysLabelsReadAsPausedNotAsUsedUpQuota() throws {
        let body = #"{"accounts":[{"id":"a","name":"A","provider":"claude","status":"rate_limited"},{"id":"b","name":"B","provider":"claude","status":"error"}]}"#
        let connections = try XCTUnwrap(NineRouterUsageMapper.connections(Data(body.utf8)))
        XCTAssertEqual(connections.map(\.status), [.paused, .paused])
    }

    func testPercentsAreClampedAndABodyWithoutAccountsIsRejected() throws {
        let body = #"{"accounts":[{"id":"a","name":"A","provider":"claude","sessionPercent":140,"weeklyPercent":-5,"status":"ok"}]}"#
        let connection = try XCTUnwrap(NineRouterUsageMapper.connections(Data(body.utf8))?.first)
        XCTAssertEqual(connection.sessionPercent, 100)
        XCTAssertEqual(connection.weeklyPercent, 0)
        XCTAssertNil(NineRouterUsageMapper.connections(Data("{}".utf8)))
        XCTAssertNil(NineRouterUsageMapper.connections(Data("not json".utf8)))
    }

    func testAnEntryWithAnUnsafeIDIsDropped() throws {
        let body = #"{"accounts":[{"id":"../../api/keys","name":"x","provider":"claude","status":"ok"},{"id":"good_1-2","name":"y","provider":"claude","status":"ok"}]}"#
        let connections = try XCTUnwrap(NineRouterUsageMapper.connections(Data(body.utf8)))
        XCTAssertEqual(connections.map(\.id), ["good_1-2"], "an id can never add a path segment")
    }

    func testAPayloadWithoutWindowsStillShowsSessionAndWeekly() throws {
        // An older proxy sends only sessionPercent / weeklyPercent.
        let connections = try XCTUnwrap(NineRouterUsageMapper.connections(Data(kitchenAccountsJSON.utf8)))

        XCTAssertEqual(connections[0].windows.map(\.name), ["Session", "Weekly"])
        XCTAssertEqual(connections[0].windows.map(\.percent), [100, 72])
        XCTAssertEqual(connections[1].windows.map(\.name), ["Weekly"], "no session window, no session row")
        XCTAssertEqual(connections[2].windows, [])
    }

    func testSummaryGroupsFollowTheServersOrderAndCountEachStatus() throws {
        let body = #"{"accounts":[{"id":"a","name":"A","provider":"claude","status":"cooling_down"},{"id":"b","name":"B","provider":"codex","status":"ok"},{"id":"c","name":"C","provider":"claude","status":"paused"},{"id":"d","name":"D","provider":"claude","status":"ok"},{"id":"e","name":"E","provider":"claude","status":"no_balance"},{"id":"f","name":"F","provider":"claude","status":"auth_error"}]}"#
        let list = try XCTUnwrap(NineRouterUsageMapper.connections(Data(body.utf8)))

        let groups = NineRouterUsageMapper.summaryGroups(list)

        XCTAssertEqual(groups.map(\.title), ["Claude", "Codex"])
        XCTAssertEqual(groups[0].text, "5 accounts · 1 cooling down · 1 paused · 1 no balance · 1 auth error")
        XCTAssertEqual(groups[1].text, "1 account")
    }

    func testMoreProvidersThanGroupRowsFoldIntoTheLastRow() throws {
        let providers = ["claude", "codex", "opencode-go", "openrouter", "gemini", "kimi", "glm"]
        let entries = providers.enumerated().map { #"{"id":"p\#($0.offset)","name":"N","provider":"\#($0.element)","status":"ok"}"# }
        let list = try XCTUnwrap(NineRouterUsageMapper.connections(Data(#"{"accounts":[\#(entries.joined(separator: ","))]}"#.utf8)))

        let groups = NineRouterUsageMapper.summaryGroups(list)

        XCTAssertEqual(groups.count, NineRouterUsageMapper.groupSlots)
        XCTAssertEqual(groups.last?.title, "Other Providers")
        XCTAssertEqual(groups.last?.text, "3 accounts")
    }
}
