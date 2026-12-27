import Foundation

enum FileListSortField: Equatable {
    case name
    case size
    case column(FileListColumn)

    var startsAscending: Bool {
        switch self {
        case .name, .column(.kind), .column(.owner): true
        case .size, .column: false
        }
    }
}

struct FileListSort: Equatable {
    var field: FileListSortField = .size
    var ascending = false

    mutating func select(_ newField: FileListSortField) {
        if field == newField {
            ascending.toggle()
        } else {
            field = newField
            ascending = newField.startsAscending
        }
    }

    func resolved(visibleColumns: [FileListColumn]) -> FileListSort {
        guard case .column(let column) = field, !visibleColumns.contains(column) else { return self }
        return FileListSort()
    }

    func sorted(
        _ items: [FolderItem],
        metadata: (String) -> FileMetadata?
    ) throws -> [FolderItem] {
        switch field {
        case .name:
            let names = items.map(\.name)
            return try Array(items.indices)
                .sortedCheckingCancellation { ordered(names[$0].localizedStandardCompare(names[$1])) }
                .map { items[$0] }
        case .size:
            return try items.sortedCheckingCancellation { ascending ? $0.size < $1.size : $0.size > $1.size }
        case .column(.kind):
            var kinds: [String] = []
            kinds.reserveCapacity(items.count)
            for item in items {
                try Task.checkCancellation()
                kinds.append(FileKind.description(for: item) ?? "")
            }
            let distinct = try Array(Set(kinds)).sortedCheckingCancellation {
                $0.localizedStandardCompare($1) == .orderedAscending
            }
            var ranks: [String: Int] = [:]
            var rank = -1
            var previous: String?
            for kind in distinct {
                if previous.map({ $0.localizedStandardCompare(kind) != .orderedSame }) ?? true { rank += 1 }
                ranks[kind] = rank
                previous = kind
            }
            let keys = kinds.map { ranks[$0] ?? 0 }
            return try Array(items.indices)
                .sortedCheckingCancellation { ascending ? keys[$0] < keys[$1] : keys[$0] > keys[$1] }
                .map { items[$0] }
        case .column(.owner):
            return try sortedByOwner(items, metadata: metadata)
        case .column(let column):
            return try sortedByDate(items, column: column, metadata: metadata)
        }
    }

    private func ordered(_ result: ComparisonResult) -> Bool {
        ascending ? result == .orderedAscending : result == .orderedDescending
    }

    private func sortKeys<Value>(for items: [FolderItem], value: (FolderItem) -> Value?) throws -> [String: Value] {
        var keys = [String: Value](minimumCapacity: items.count)
        for item in items {
            try Task.checkCancellation()
            keys[item.path] = value(item)
        }
        return keys
    }

    private func sortedByOwner(
        _ items: [FolderItem],
        metadata: (String) -> FileMetadata?
    ) throws -> [FolderItem] {
        let owners = try sortKeys(for: items) { metadata($0.path)?.ownerName }
        return try items.sortedCheckingCancellation { lhs, rhs in
            switch (owners[lhs.path], owners[rhs.path]) {
            case let (left?, right?) where left != right: ordered(left.localizedStandardCompare(right))
            case (.some, nil): true
            case (nil, .some): false
            default: lhs.size > rhs.size
            }
        }
    }

    private func sortedByDate(
        _ items: [FolderItem],
        column: FileListColumn,
        metadata: (String) -> FileMetadata?
    ) throws -> [FolderItem] {
        let dates = try sortKeys(for: items) { metadata($0.path)?.date(for: column) }
        return try items.sortedCheckingCancellation { lhs, rhs in
            switch (dates[lhs.path], dates[rhs.path]) {
            case let (left?, right?): ascending ? left < right : left > right
            case (.some, nil): true
            case (nil, .some): false
            case (nil, nil): lhs.size > rhs.size
            }
        }
    }
}
