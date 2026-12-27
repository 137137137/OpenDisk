import Darwin
import Foundation

/// Shares pending filesystem calls so an unresponsive volume does not consume a thread per request.
final class VolumeProbe: Sendable {
    typealias Spawn = @Sendable (@escaping @Sendable () -> Void) -> Void

    static let shared = VolumeProbe()

    static let timeout: Duration = .seconds(5)

    private let spawn: Spawn
    private let calls = Mutex<[String: Call]>([:])

    init(spawn: @escaping Spawn = VolumeProbe.spawnThread) {
        self.spawn = spawn
    }

    static let spawnThread: Spawn = { body in
        let thread = Thread(block: body)
        thread.name = "OpenDisk.VolumeProbe"
        thread.qualityOfService = .utility
        thread.start()
    }

    var pendingCallCount: Int {
        calls.withLock { $0.count }
    }

    /// Waits for a shared operation, measuring the timeout from when the first caller started it.
    ///
    /// Callers sharing a key must request the same operation and result type. Cancelling or
    /// timing out a waiter leaves the blocking call running for the other waiters.
    func run<T: Sendable>(
        _ key: String,
        timeout: Duration?,
        _ work: @escaping @Sendable () -> T
    ) async -> T? {
        let (call, isNew) = calls.withLock { calls -> (Call, Bool) in
            if let existing = calls[key] { return (existing, false) }
            let call = Call()
            calls[key] = call
            return (call, true)
        }
        if isNew {
            spawn { [self] in
                let value = work()
                calls.withLock { calls in
                    if calls[key] === call { calls[key] = nil }
                }
                call.finish(value)
            }
        }
        let remaining = timeout.map { $0 - call.age }
        if let remaining, remaining <= .zero, !call.isFinished { return nil }
        guard let value = await call.wait(upTo: remaining) else { return nil }
        return value as? T
    }

    private final class Call: Sendable {
        private struct State {
            var isFinished = false
            var value: (any Sendable)?
            var nextWaiterID = 0
            var pending: Set<Int> = []
            var waiters: [Int: CheckedContinuation<(any Sendable)?, Never>] = [:]
        }

        private enum Registration {
            case finished((any Sendable)?)
            case abandoned
            case waiting
        }

        private let startedAt = ContinuousClock.now
        private let state = Mutex(State())

        var age: Duration { ContinuousClock.now - startedAt }
        var isFinished: Bool { state.withLock { $0.isFinished } }

        func finish(_ value: any Sendable) {
            let waiters = state.withLock { state in
                state.isFinished = true
                state.value = value
                state.pending.removeAll()
                defer { state.waiters.removeAll() }
                return Array(state.waiters.values)
            }
            for waiter in waiters { waiter.resume(returning: value) }
        }

        func wait(upTo timeout: Duration?) async -> (any Sendable)? {
            let id = state.withLock { state in
                defer { state.nextWaiterID += 1 }
                state.pending.insert(state.nextWaiterID)
                return state.nextWaiterID
            }
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let registration = state.withLock { state -> Registration in
                        if state.isFinished { return .finished(state.value) }
                        guard state.pending.contains(id) else { return .abandoned }
                        state.waiters[id] = continuation
                        return .waiting
                    }
                    switch registration {
                    case .finished(let value):
                        continuation.resume(returning: value)
                    case .abandoned:
                        continuation.resume(returning: nil)
                    case .waiting:
                        guard let timeout else { return }
                        DispatchQueue.global(qos: .utility).asyncAfter(
                            deadline: .now() + timeout.timeInterval
                        ) { [self] in
                            abandon(id)
                        }
                    }
                }
            } onCancel: {
                abandon(id)
            }
        }

        private func abandon(_ id: Int) {
            let waiter = state.withLock { state -> CheckedContinuation<(any Sendable)?, Never>? in
                guard state.pending.remove(id) != nil else { return nil }
                return state.waiters.removeValue(forKey: id)
            }
            waiter?.resume(returning: nil)
        }
    }
}

enum VolumeAvailability: Equatable, Sendable {
    case available
    case unavailable(errno: Int32)
    case notResponding

    var isAvailable: Bool { self == .available }

    static func check(path: String) -> VolumeAvailability {
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return classify(errno) }
        guard let directory = opendir(path) else { return classify(errno) }
        defer { closedir(directory) }
        errno = 0
        if readdir(directory) == nil, errno != 0 { return classify(errno) }
        return .available
    }

    static func classify(_ code: Int32) -> VolumeAvailability {
        switch code {
        case EACCES, EPERM: .available
        default: .unavailable(errno: code)
        }
    }
}

extension VolumeProbe {
    func availability(
        ofPath path: String,
        timeout: Duration? = VolumeProbe.timeout,
        check: @escaping @Sendable (String) -> VolumeAvailability = VolumeAvailability.check
    ) async -> VolumeAvailability {
        await run("availability:" + path, timeout: timeout) { check(path) } ?? .notResponding
    }
}

extension Duration {
    var timeInterval: TimeInterval {
        let parts = components
        return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
    }
}
