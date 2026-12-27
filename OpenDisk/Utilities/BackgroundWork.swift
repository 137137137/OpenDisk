final class CancellationFlag: Sendable {
    private let state = Mutex(false)

    var isCancelled: Bool { state.withLock { $0 } }
    func cancel() { state.withLock { $0 = true } }

    func checkCancellation() throws {
        if isCancelled { throw CancellationError() }
    }
}

#if compiler(>=6.2)
@concurrent
#endif
func inBackground<T: Sendable>(_ operation: @Sendable () throws -> T) async throws -> T {
    try Task.checkCancellation()
    let result = try operation()
    try Task.checkCancellation()
    return result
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
