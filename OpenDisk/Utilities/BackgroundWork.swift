final class CancellationFlag: Sendable {
    private let state = Mutex(false)

    var isCancelled: Bool { state.withLock { $0 } }
    func cancel() { state.withLock { $0 = true } }

    func checkCancellation() throws {
        if isCancelled { throw CancellationError() }
    }
}

/// Runs synchronous work with cancellation checks before and after the operation.
///
/// Long-running operations must also check cancellation inside their own loops.
/// Cancellation cannot interrupt a blocking filesystem call.
#if compiler(>=6.2)
@concurrent
#endif
func inBackground<T: Sendable>(_ operation: @Sendable () throws -> T) async throws -> T {
    try Task.checkCancellation()
    let result = try operation()
    try Task.checkCancellation()
    return result
}

final class FirstResult<Value: Sendable>: Sendable {
    private struct State {
        var value: Value?
        var continuation: CheckedContinuation<Value, Never>?
    }

    private let state = Mutex(State())

    func offer(_ value: Value) {
        let continuation = state.withLock { state -> CheckedContinuation<Value, Never>? in
            guard state.value == nil else { return nil }
            state.value = value
            defer { state.continuation = nil }
            return state.continuation
        }
        continuation?.resume(returning: value)
    }

    func value() async -> Value {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { state -> Value? in
                if let value = state.value { return value }
                state.continuation = continuation
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }
}

extension Array {
    func sortedCheckingCancellation(
        check: () throws -> Void = Task.checkCancellation,
        by precedes: (Element, Element) -> Bool
    ) throws -> [Element] {
        try check()
        var comparisons = 0
        return try sorted {
            comparisons += 1
            if comparisons.isMultiple(of: 1024) { try check() }
            return precedes($0, $1)
        }
    }
}
