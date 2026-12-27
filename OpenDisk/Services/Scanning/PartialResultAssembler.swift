import Foundation

final class PartialResultAssembler: Sendable {
    private struct State {
        var providers: [String: PartialTreeProvider] = [:]
        var compose: (@Sendable ([String: FileTree]) -> FileTree)?
    }

    private let state = Mutex(State())

    func register(_ key: String, provider: @escaping PartialTreeProvider) {
        state.withLock { $0.providers[key] = provider }
    }

    func setComposer(_ compose: @escaping @Sendable ([String: FileTree]) -> FileTree) {
        state.withLock { $0.compose = compose }
    }

    func assemble() -> FileTree? {
        let (providers, compose) = state.withLock { ($0.providers, $0.compose) }
        guard let compose, !providers.isEmpty else { return nil }
        return compose(providers.mapValues { $0() })
    }
}
