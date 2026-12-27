import Foundation
import OSLog

enum Diagnostics {
    private static let subsystem = Bundle.main.bundleIdentifier ?? "OpenDisk"
    static let files = Logger(subsystem: subsystem, category: "FileOperations")
    static let cache = Logger(subsystem: subsystem, category: "ScanCache")
    static let scanning = Logger(subsystem: subsystem, category: "Scanning")
    static let search = Logger(subsystem: subsystem, category: "Search")
}
