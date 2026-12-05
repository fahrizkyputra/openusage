import Foundation

/// Each Kitchen account's connection list, read once and handed to every card of that account: the summary
/// card and each connection card ask for the same answer, and asking the server once per card would multiply
/// its load by the number of connections. Answers are kept per Kitchen account, because each account reads
/// with its own API key and a key sees only the connections it may use. An answer is reused for
/// `RefreshSetting.interval`; a failed read is not kept, so the next card asks again.
@MainActor
final class KitchenReadShare {
    private var current: [UUID: (at: Date, task: Task<[KitchenConnection], Error>)] = [:]

    /// Called after each successful read, with the Kitchen account it belongs to; never after a failure,
    /// so an unreachable server or a refused key leaves the connection accounts as they were.
    var onRead: (@MainActor (UUID, [KitchenConnection]) -> Void)?

    func connections(
        for kitchenID: UUID, now: Date, read: @escaping @MainActor () async throws -> [KitchenConnection]
    ) async throws -> [KitchenConnection] {
        if let entry = current[kitchenID], now.timeIntervalSince(entry.at) < RefreshSetting.interval {
            return try await entry.task.value
        }
        let task = Task { try await read() }
        current[kitchenID] = (now, task)
        do {
            let list = try await task.value
            onRead?(kitchenID, list)
            return list
        } catch {
            if current[kitchenID]?.task == task { current[kitchenID] = nil }
            throw error
        }
    }
}
