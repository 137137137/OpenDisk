import Observation

@MainActor
@Observable
final class ChartHover {
    var listPath: String?
    var chartPath: String?
    var chartDetail: Detail?

    struct Detail: Equatable {
        var trail: [String]
        var bytes: Int64
        var fraction: Double
    }

    func leaveList(_ path: String) {
        if listPath == path { listPath = nil }
    }
}
