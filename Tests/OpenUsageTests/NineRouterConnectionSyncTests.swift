import XCTest
@testable import OpenUsage

private let kitchenThree = #"""
{"accounts":[
  {"id":"c1","name":"personal 5 max","provider":"claude","sessionPercent":40,"weeklyPercent":20,"cost30dUSD":12,"status":"ok"},
  {"id":"c2","name":"Account 2","provider":"claude","sessionPercent":10,"weeklyPercent":5,"cost30dUSD":3,"status":"paused","errorCode":429},
  {"id":"c3","name":"Free Model","provider":"openrouter","cost30dUSD":0,"status":"ok"}
]}
"""#

/// Every active connection behind a Kitchen becomes an account of its own, named after the connection, and
/// goes away when the connection does. The Kitchen account holds the one API key all of them read with.
@MainActor
final class NineRouterConnectionSyncTests: XCTestCase {
    private func makeStore() -> (AccountStore, Account) {
        let store = AccountStore(defaults: isolatedDefaults(), vault: InMemoryCredentialVault())
        let kitchen = store.add(kind: .ninerouterKitchen, label: "Team", credential: .apiKey("sk-team"))
        return (store, kitchen)
    }

    private func connections(_ json: String) throws -> [KitchenConnection] {
        try XCTUnwrap(NineRouterUsageMapper.connections(Data(json.utf8)))
    }

    func testEveryConnectionBecomesAnAccountAfterTheKitchenAccount() throws {
        let (store, kitchen) = makeStore()

        try store.syncKitchenConnections(of: kitchen.id, to: connections(kitchenThree))

        XCTAssertEqual(store.accounts.map(\.label), ["Team", "personal 5 max", "Account 2", "Free Model"])
        XCTAssertEqual(store.accounts.map(\.upstream), [nil, "c1", "c2", "c3"])
        XCTAssertTrue(store.accounts.dropFirst().allSatisfy { $0.kind == .ninerouterKitchen })
    }

    func testTheSameListAppliedTwiceChangesNothing() throws {
        let (store, kitchen) = makeStore()
        let list = try connections(kitchenThree)
        try store.syncKitchenConnections(of: kitchen.id, to: list)
        let before = store.accounts

        try store.syncKitchenConnections(of: kitchen.id, to: list)

        XCTAssertEqual(store.accounts, before, "ids, order, and names are stable across a re-sync")
    }

    func testANewConnectionIsAddedBelowAndAGoneOneIsRemoved() throws {
        let (store, kitchen) = makeStore()
        try store.syncKitchenConnections(of: kitchen.id, to: connections(kitchenThree))
        let kept = store.accounts.first { $0.upstream == "c1" }!.id

        let next = #"{"accounts":[{"id":"c1","name":"personal 5 max","provider":"claude","status":"ok"},{"id":"c4","name":"New one","provider":"claude","status":"ok"}]}"#
        try store.syncKitchenConnections(of: kitchen.id, to: connections(next))

        XCTAssertEqual(store.accounts.map(\.upstream), [nil, "c1", "c4"])
        XCTAssertEqual(store.accounts.first { $0.upstream == "c1" }?.id, kept, "a surviving connection keeps its account")
    }

    func testARenamedConnectionKeepsItsAccountAndTakesTheNewName() throws {
        let (store, kitchen) = makeStore()
        try store.syncKitchenConnections(of: kitchen.id, to: connections(kitchenThree))
        let id = store.accounts.first { $0.upstream == "c2" }!.id

        let renamed = #"{"accounts":[{"id":"c2","name":"Account Two","provider":"claude","status":"ok"}]}"#
        try store.syncKitchenConnections(of: kitchen.id, to: connections(renamed))

        XCTAssertEqual(store.accounts.first { $0.upstream == "c2" }?.id, id)
        XCTAssertEqual(store.accounts.first { $0.upstream == "c2" }?.label, "Account Two")
    }

    func testAnEmptyAnswerRemovesTheConnectionsButNeverTheKitchenAccount() throws {
        let (store, kitchen) = makeStore()
        try store.syncKitchenConnections(of: kitchen.id, to: connections(kitchenThree))

        try store.syncKitchenConnections(of: kitchen.id, to: [])

        XCTAssertEqual(store.accounts.map(\.id), [kitchen.id], "the account that holds the API key is the user's, not the server's")
    }

    func testAConnectionAccountHasNoKeychainItemOfItsOwn() throws {
        let vault = InMemoryCredentialVault()
        let store = AccountStore(defaults: isolatedDefaults(), vault: vault)
        let kitchen = store.add(kind: .ninerouterKitchen, label: "Team", credential: .apiKey("sk-team"))

        try store.syncKitchenConnections(of: kitchen.id, to: connections(kitchenThree))

        for child in store.accounts.dropFirst() { XCTAssertNil(try vault.load(child.id), "no copy of the key per connection") }
        XCTAssertEqual(try vault.load(kitchen.id), .apiKey("sk-team"))
    }

    func testRemovingTheKitchenAccountRemovesItsConnectionAccounts() throws {
        let (store, kitchen) = makeStore()
        try store.syncKitchenConnections(of: kitchen.id, to: connections(kitchenThree))

        store.remove(kitchen.id)

        XCTAssertTrue(store.accounts.isEmpty, "a connection card with no key to read it would only fail")
    }

    func testAnotherKitchenAccountsConnectionsAreLeftAlone() throws {
        let (store, first) = makeStore()
        let second = store.add(kind: .ninerouterKitchen, label: "Second", credential: .apiKey("sk-other"))
        try store.syncKitchenConnections(of: first.id, to: connections(kitchenThree))
        try store.syncKitchenConnections(of: second.id, to: connections(#"{"accounts":[{"id":"z1","name":"Z","provider":"claude","status":"ok"}]}"#))

        try store.syncKitchenConnections(of: first.id, to: [])

        XCTAssertEqual(store.accounts.map(\.label), ["Team", "Second", "Z"], "each Kitchen account owns only its own connections")
    }

    func testAConnectionRuntimeReadsWithTheKitchenAccountsKey() async throws {
        let (store, kitchen) = makeStore()
        try store.syncKitchenConnections(of: kitchen.id, to: connections(kitchenThree))
        let child = store.accounts.first { $0.upstream == "c1" }!
        let http = RoutingHTTPClient { request in
            XCTAssertEqual(request.headers["Authorization"], "Bearer sk-team")
            return .json(kitchenThree)
        }

        let runtime = ProviderCatalog.make(
            accounts: [kitchen, child], vault: store.credentialVault, http: http,
            kitchenHost: URL(string: "https://kitchen.example.com")!)

        XCTAssertEqual(runtime.count, 2)
        let result = await runtime[1].refresh()
        guard case .success(let snapshot) = result else { return XCTFail("the connection card should read: \(result)") }
        XCTAssertEqual(snapshot.lines.map(\.label), ["Window 1", "Window 2", "API Value 30 Days"])
        XCTAssertEqual(http.requests.map(\.url.path), ["/openusage/v1/accounts"])
    }

    func testAKitchenReadServesEveryCardFromOneRequest() async throws {
        let (store, kitchen) = makeStore()
        try store.syncKitchenConnections(of: kitchen.id, to: connections(kitchenThree))
        let http = RoutingHTTPClient { _ in .json(kitchenThree) }
        let runtimes = ProviderCatalog.make(
            accounts: store.accounts, vault: store.credentialVault, http: http,
            kitchenHost: URL(string: "https://kitchen.example.com")!)

        for runtime in runtimes { _ = await runtime.refresh() }

        XCTAssertEqual(http.requests.filter { $0.url.path == "/openusage/v1/accounts" }.count, 1,
                       "four cards, one call: the answer is shared for the refresh interval")
    }
}

/// The list of connection accounts follows the server on every successful read, not only at import, and
/// each Kitchen account reads with its own key.
@MainActor
final class NineRouterResyncTests: XCTestCase {
    private let host = URL(string: "https://kitchen.example.com")!

    private func connections(_ json: String) throws -> [KitchenConnection] {
        try XCTUnwrap(NineRouterUsageMapper.connections(Data(json.utf8)))
    }

    private func wired(_ store: AccountStore, http: RoutingHTTPClient) -> (KitchenReadShare, () -> [AccountProviderRuntime]) {
        let share = KitchenReadShare()
        share.onRead = { id, list in try? store.syncKitchenConnections(of: id, to: list) }
        return (share, {
            ProviderCatalog.make(accounts: store.accounts, vault: store.credentialVault, http: http,
                                 kitchenHost: self.host, kitchenReads: share)
        })
    }

    func testASuccessfulReadAddsNewConnectionsAndRemovesGoneOnes() async throws {
        let store = AccountStore(defaults: isolatedDefaults(), vault: InMemoryCredentialVault())
        let kitchen = store.add(kind: .ninerouterKitchen, label: "Team", credential: .apiKey("sk-team"))
        try store.syncKitchenConnections(of: kitchen.id, to: connections(
            #"{"accounts":[{"id":"old","name":"Old","provider":"claude","status":"ok"}]}"#))
        let http = RoutingHTTPClient { _ in
            .json(#"{"accounts":[{"id":"new","name":"New","provider":"claude","status":"ok"}]}"#)
        }
        let (_, make) = wired(store, http: http)

        _ = await make()[0].refresh()

        XCTAssertEqual(store.accounts.map(\.upstream), [nil, "new"], "the server's list wins after a read")
    }

    func testAFailedReadKeepsTheAccountsAsTheyWere() async throws {
        let store = AccountStore(defaults: isolatedDefaults(), vault: InMemoryCredentialVault())
        let kitchen = store.add(kind: .ninerouterKitchen, label: "Team", credential: .apiKey("sk-team"))
        try store.syncKitchenConnections(of: kitchen.id, to: connections(
            #"{"accounts":[{"id":"a","name":"A","provider":"claude","status":"ok"}]}"#))
        for status in [401, 502] {
            let http = RoutingHTTPClient { _ in .json("{}", status: status) }
            let (_, make) = wired(store, http: http)
            _ = await make()[0].refresh()
            XCTAssertEqual(store.accounts.map(\.upstream), [nil, "a"], "HTTP \(status) is not an empty list")
        }
    }

    func testAKeyThatLosesEveryAccountKeepsOnlyTheKitchenAccount() async throws {
        let store = AccountStore(defaults: isolatedDefaults(), vault: InMemoryCredentialVault())
        let kitchen = store.add(kind: .ninerouterKitchen, label: "Team", credential: .apiKey("sk-team"))
        try store.syncKitchenConnections(of: kitchen.id, to: connections(
            #"{"accounts":[{"id":"a","name":"A","provider":"claude","status":"ok"}]}"#))
        let (_, make) = wired(store, http: RoutingHTTPClient { _ in .json(#"{"accounts":[]}"#) })

        _ = await make()[0].refresh()

        XCTAssertEqual(store.accounts.map(\.id), [kitchen.id])
    }

    func testTwoKitchenAccountsEachReadWithTheirOwnKeyAndKeepTheirOwnConnections() async throws {
        let store = AccountStore(defaults: isolatedDefaults(), vault: InMemoryCredentialVault())
        let alice = store.add(kind: .ninerouterKitchen, label: "Alice", credential: .apiKey("sk-alice"))
        let bob = store.add(kind: .ninerouterKitchen, label: "Bob", credential: .apiKey("sk-bob"))
        let http = RoutingHTTPClient { request in
            request.headers["Authorization"] == "Bearer sk-alice"
                ? .json(#"{"accounts":[{"id":"a1","name":"Alice Claude","provider":"claude","status":"ok"}]}"#)
                : .json(#"{"accounts":[{"id":"b1","name":"Bob Codex","provider":"codex","status":"ok"}]}"#)
        }
        let (_, make) = wired(store, http: http)

        for runtime in make() { _ = await runtime.refresh() }

        XCTAssertEqual(store.accounts.filter { $0.parentID == alice.id }.map(\.upstream), ["a1"])
        XCTAssertEqual(store.accounts.filter { $0.parentID == bob.id }.map(\.upstream), ["b1"])
        XCTAssertEqual(http.requests.filter { $0.url.path == "/openusage/v1/accounts" }.map { $0.headers["Authorization"] ?? "" }.sorted(),
                       ["Bearer sk-alice", "Bearer sk-bob"], "one list read per key, never one key's answer for the other")
    }

    func testANewConnectionLandsBesideItsProviderAndExistingCardsNeverMove() throws {
        let store = AccountStore(defaults: isolatedDefaults(), vault: InMemoryCredentialVault())
        let kitchen = store.add(kind: .ninerouterKitchen, label: "Team", credential: .apiKey("sk-team"))
        try store.syncKitchenConnections(of: kitchen.id, to: connections(#"""
        {"accounts":[{"id":"c1","name":"Claude A","provider":"claude","status":"ok"},
                     {"id":"x1","name":"Codex A","provider":"codex","status":"ok"}]}
        """#))
        let before = store.accounts.map(\.id)

        try store.syncKitchenConnections(of: kitchen.id, to: connections(#"""
        {"accounts":[{"id":"c1","name":"Claude A","provider":"claude","status":"ok"},
                     {"id":"x1","name":"Codex A","provider":"codex","status":"ok"},
                     {"id":"c2","name":"Claude B","provider":"claude","status":"ok"}]}
        """#))

        XCTAssertEqual(store.accounts.map(\.upstream), [nil, "c1", "c2", "x1"], "after the last Claude card")
        XCTAssertEqual(store.accounts.map(\.id).filter(before.contains), before, "existing cards keep their order and ids")
    }
}
