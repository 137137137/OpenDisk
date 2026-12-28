import Foundation

enum ByteFormatter {
    private static let fileFormatter = Mutex<ByteCountFormatter>({
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB, .useTB]
        return formatter
    }())

    static func formatFileSize(_ bytes: Int64) -> String {
        fileFormatter.withLock { $0.string(fromByteCount: bytes) }
    }

    static func formatCapacity(_ bytes: Int64) -> String {
        bytes >= 1_000_000_000 || bytes <= 0
            ? formatDecimalCapacity(bytes)
            : formatFileSize(bytes)
    }

    static func formatDecimalCapacity(_ bytes: Int64) -> String {
        let gigabytes = (Double(max(bytes, 0)) / 1_000_000_000).rounded()
        guard gigabytes >= 1_000 else {
            return Measurement(value: gigabytes, unit: UnitInformationStorage.gigabytes)
                .formatted(.measurement(width: .abbreviated, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(0))))
        }
        return Measurement(value: Double(bytes) / 1_000_000_000_000, unit: UnitInformationStorage.terabytes)
            .formatted(.measurement(width: .abbreviated, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(0...1))))
    }
}

enum FileDateFormatter {
    static func short(_ date: Date) -> String {
        date.formatted(date: .numeric, time: .omitted)
    }

    static func full(_ date: Date) -> String {
        date.formatted(date: .long, time: .standard)
    }
}

enum PermissionsFormatter {
    private static let symbols: [Character] = ["r", "w", "x"]
    private static let specials: [(position: Int, mask: UInt16, executable: Character, plain: Character)] = [
        (2, 0o4000, "s", "S"),
        (5, 0o2000, "s", "S"),
        (8, 0o1000, "t", "T"),
    ]

    static func symbolic(_ mode: UInt16) -> String {
        var characters: [Character] = (0..<9).map { position in
            let mask = UInt16(1) << UInt16(8 - position)
            return mode & mask != 0 ? symbols[position % 3] : "-"
        }
        for special in specials where mode & special.mask != 0 {
            characters[special.position] = characters[special.position] == "x" ? special.executable : special.plain
        }
        return String(characters)
    }
}

enum DurationFormatter {
    static func scanDuration(_ duration: TimeInterval) -> String {
        let elapsed: String
        if duration < 1 {
            elapsed = Duration.milliseconds(Int64((duration * 1_000).rounded()))
                .formatted(.units(allowed: [.milliseconds], width: .abbreviated))
        } else if duration < 60 {
            elapsed = Duration.milliseconds(Int64((duration * 1_000).rounded()))
                .formatted(.units(allowed: [.seconds], width: .wide, fractionalPart: .show(length: 1)))
        } else {
            let total = Int64(duration.rounded())
            let units: Set<Duration.UnitsFormatStyle.Unit> = total >= 3_600 ? [.hours, .minutes] : [.minutes, .seconds]
            elapsed = Duration.seconds(total)
                .formatted(.units(allowed: units, width: .abbreviated, zeroValueUnits: .show(length: 1)))
        }
        return String(localized: "Scanned in \(elapsed)")
    }
}
