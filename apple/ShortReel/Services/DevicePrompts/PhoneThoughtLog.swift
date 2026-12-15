import Foundation
import os

struct PhoneThoughtEntry: Identifiable, Sendable, Equatable {
    enum Kind: String, Sendable {
        case reasoning
        case action
        case timing
    }

    let id: UUID
    let timestamp: Date
    let kind: Kind
    var text: String

    init(id: UUID = UUID(), timestamp: Date = Date(), kind: Kind, text: String) {
        self.id = id
        self.timestamp = timestamp
        self.kind = kind
        self.text = text
    }
}

/// Off-main-thread storage for model reasoning, executed actions, and timing metadata.
/// Recording never hops to `@MainActor` and emits zero UI updates unless an observer
/// has opted in (i.e. when the user enables Chain of Thought).
final class PhoneThoughtBuffer: Sendable {
    static let showChainOfThoughtKey = "showChainOfThought"

    nonisolated static var isChainOfThoughtEnabled: Bool {
        UserDefaults.standard.bool(forKey: showChainOfThoughtKey)
    }

    private struct State: Sendable {
        var entriesByRun: [UUID: [PhoneThoughtEntry]] = [:]
        var runOrder: [UUID] = []
        var subscribers: [UUID: [UUID: AsyncStream<Void>.Continuation]] = [:]
        var lastDeltaNotify: [UUID: ContinuousClock.Instant] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let maxEntriesPerRun: Int
    private let maxRuns: Int

    init(maxEntriesPerRun: Int = 200, maxRuns: Int = 30) {
        self.maxEntriesPerRun = max(1, maxEntriesPerRun)
        self.maxRuns = max(1, maxRuns)
    }

    nonisolated func record(runID: UUID, kind: PhoneThoughtEntry.Kind, text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let continuations: [AsyncStream<Void>.Continuation] = state.withLock { state in
            touchRun(runID, in: &state)
            var list = state.entriesByRun[runID, default: []]
            list.append(PhoneThoughtEntry(kind: kind, text: trimmed))
            if list.count > maxEntriesPerRun {
                list.removeFirst(list.count - maxEntriesPerRun)
            }
            state.entriesByRun[runID] = list
            return state.subscribers[runID].map { Array($0.values) } ?? []
        }
        for continuation in continuations {
            continuation.yield(())
        }
    }

    /// Coalesces streaming reasoning deltas into the latest reasoning entry off the main thread.
    nonisolated func appendReasoningDelta(_ delta: String, for runID: UUID) {
        guard !delta.isEmpty else { return }
        let now = ContinuousClock.now
        let continuations: [AsyncStream<Void>.Continuation] = state.withLock { state in
            touchRun(runID, in: &state)
            var list = state.entriesByRun[runID, default: []]
            if let last = list.indices.last, list[last].kind == .reasoning, list[last].text.count < 4_000 {
                list[last].text += delta
            } else {
                list.append(PhoneThoughtEntry(kind: .reasoning, text: delta))
                if list.count > maxEntriesPerRun {
                    list.removeFirst(list.count - maxEntriesPerRun)
                }
            }
            state.entriesByRun[runID] = list
            guard let active = state.subscribers[runID], !active.isEmpty else { return [] }
            if let lastNotify = state.lastDeltaNotify[runID], now - lastNotify < .milliseconds(100) {
                return []
            }
            state.lastDeltaNotify[runID] = now
            return Array(active.values)
        }
        for continuation in continuations {
            continuation.yield(())
        }
    }

    /// Marks the end of a reasoning block so the next reasoning turn starts a fresh entry.
    nonisolated func finishReasoningBlock(for runID: UUID) {
        let continuations: [AsyncStream<Void>.Continuation] = state.withLock { state in
            guard var list = state.entriesByRun[runID], let last = list.indices.last,
                  list[last].kind == .reasoning else { return [] }
            let trimmed = list[last].text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                list.removeLast()
            } else {
                list[last].text = trimmed
            }
            state.entriesByRun[runID] = list
            state.lastDeltaNotify.removeValue(forKey: runID)
            return state.subscribers[runID].map { Array($0.values) } ?? []
        }
        for continuation in continuations {
            continuation.yield(())
        }
    }

    nonisolated func entries(for runID: UUID) -> [PhoneThoughtEntry] {
        state.withLock { $0.entriesByRun[runID] ?? [] }
    }

    nonisolated func hasEntries(for runID: UUID) -> Bool {
        state.withLock { !($0.entriesByRun[runID]?.isEmpty ?? true) }
    }

    nonisolated func updates(for runID: UUID) -> AsyncStream<Void> {
        let token = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            state.withLock { state in
                state.subscribers[runID, default: [:]][token] = continuation
            }
            continuation.onTermination = { [weak self] _ in
                self?.state.withLock { state in
                    state.subscribers[runID]?.removeValue(forKey: token)
                    if state.subscribers[runID]?.isEmpty == true {
                        state.subscribers.removeValue(forKey: runID)
                    }
                }
            }
        }
    }

    nonisolated func clear(runID: UUID) {
        let continuations: [AsyncStream<Void>.Continuation] = state.withLock { state in
            state.entriesByRun.removeValue(forKey: runID)
            state.runOrder.removeAll { $0 == runID }
            state.lastDeltaNotify.removeValue(forKey: runID)
            return state.subscribers[runID].map { Array($0.values) } ?? []
        }
        for continuation in continuations {
            continuation.yield(())
        }
    }

    nonisolated func clearAll() {
        let continuations: [AsyncStream<Void>.Continuation] = state.withLock { state in
            state.entriesByRun.removeAll()
            state.runOrder.removeAll()
            state.lastDeltaNotify.removeAll()
            return state.subscribers.values.flatMap { $0.values }
        }
        for continuation in continuations {
            continuation.yield(())
        }
    }

    private func touchRun(_ runID: UUID, in state: inout State) {
        if state.entriesByRun[runID] == nil {
            state.runOrder.append(runID)
            while state.runOrder.count > maxRuns {
                let oldest = state.runOrder.removeFirst()
                if state.subscribers[oldest] == nil {
                    state.entriesByRun.removeValue(forKey: oldest)
                    state.lastDeltaNotify.removeValue(forKey: oldest)
                }
            }
        }
    }
}
