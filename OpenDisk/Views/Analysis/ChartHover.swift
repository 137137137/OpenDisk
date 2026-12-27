import Observation

@MainActor
@Observable
final class ChartHover {
    var listPath: String?
    var chartPath: String?

    func leaveList(_ path: String) {
        if listPath == path { listPath = nil }
    }
}
