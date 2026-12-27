import SwiftUI

extension DiskAnalysisView {
    @ViewBuilder
    var mainColumn: some View {
        VStack(spacing: 0) {
            if !analyzer.rootItems.isEmpty {
                AnalysisLayout(
                    analyzer: analyzer, collector: collector, metadataStore: metadataStore, selection: selection,
                    mode: mode, searchText: searchText, windowTitle: windowTitle, prepared: $prepared,
                    quickLookURL: $quickLookURL, sort: $sort, quickLook: quickLook, selectRow: selectRow,
                    openRow: openRow, keepOnly: keepOnly, exitDuplicates: exitDuplicates
                ) { pathBar }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .searchable(
                        text: $searchText,
                        isPresented: $searchPresented,
                        placement: .toolbar,
                        prompt: "Search"
                    )
                ScanStatusBar(
                    isScanning: analyzer.isScanning,
                    phase: analyzer.scan.progress.phase,
                    stepsCompleted: analyzer.scan.progress.stepsCompleted,
                    stepsTotal: analyzer.scan.progress.stepsTotal,
                    progressFraction: progressFraction,
                    scannedBytes: analyzer.scan.progress.scannedBytes,
                    itemsScanned: analyzer.scan.progress.itemsScanned,
                    scanStartDate: analyzer.scan.startDate,
                    scanDuration: analyzer.scanDuration
                ) {
                    if analyzer.scan.hasExclusions {
                        SettingsLink {
                            Label("Some items are excluded", systemImage: "eye.slash")
                                .font(.footnote)
                                .lineLimit(1)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 14)
                        .help("This scan skips the items listed under Excluded from Scans in Settings. Their sizes are not counted.")
                    }
                }
            } else if analyzer.isScanning || analyzer.isCheckingAvailability || analyzer.isPreparingDirectory {
                ProgressView("Preparing scan…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                emptyStateView
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    var pathBar: some View {
        BreadcrumbBar(
            currentPath: currentPath,
            rootPath: rootPath,
            rootName: rootName,
            sizeOfPath: analyzer.size(ofPath:),
            onNavigate: { navigateLeavingSearch(to: $0) }
        )
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    var windowTitle: String {
        if currentPath == rootPath { return rootName }
        return analyzer.currentLocation.displayName
    }

    var windowSubtitle: String {
        guard analyzer.displayedTotalBytes > 0 else {
            return analyzer.isScanning ? String(localized: "Scanning…") : ""
        }
        let count = analyzer.rootItems.count
        return "\(ByteFormatter.formatFileSize(analyzer.displayedTotalBytes)) · " + String(localized: "\(count) items")
    }

    var progressFraction: Double? {
        guard totalUsedDiskSpace > 0 else { return nil }
        return min(1.0, Double(analyzer.scan.progress.scannedBytes) / Double(totalUsedDiskSpace))
    }

    @ViewBuilder
    var emptyStateView: some View {
        if let unavailability = analyzer.unavailability {
            ContentUnavailableView {
                if unavailability == .notResponding {
                    Label("Location Not Responding", systemImage: "externaldrive.badge.exclamationmark")
                } else {
                    Label("Location Not Available", systemImage: "externaldrive.badge.xmark")
                }
            } description: {
                if unavailability == .notResponding {
                    Text("\(rootName) isn't responding. If it's a network volume, make sure the server or device is on and connected, then try again. You can also choose another location in the sidebar.")
                } else {
                    Text("OpenDisk can't open \(rootName). It may have been disconnected or ejected. Reconnect it and try again, or choose another location in the sidebar.")
                }
            } actions: {
                Button("Try Again") {
                    scan(rootPath)
                }
                .buttonStyle(.borderedProminent)
            }
        } else if analyzer.needsFullDiskAccess {
            ContentUnavailableView {
                Label("Full Disk Access Required", systemImage: "exclamationmark.shield")
            } description: {
                Text("OpenDisk needs Full Disk Access to analyze your entire system. Turn it on in System Settings, then **quit and reopen OpenDisk**. macOS only applies the change to a freshly launched app.")
            } actions: {
                Button("Open System Settings") {
                    FullDiskAccess.openSystemSettings()
                }
                .buttonStyle(.borderedProminent)
                Button("Quit & Reopen") {
                    FullDiskAccess.relaunch()
                }
            }
        } else if analyzer.unreadableDirectories > 0 {
            ContentUnavailableView {
                Label("Couldn't Read This Location", systemImage: "lock.slash")
            } description: {
                Text("macOS denied access to this location. Check its permissions, or remove and re-grant it, then rescan.")
            } actions: {
                Button("Rescan") {
                    scan(rootPath)
                }
                .buttonStyle(.borderedProminent)
            }
        } else {
            ContentUnavailableView(
                "Nothing to Show",
                systemImage: "folder",
                description: Text("This folder is empty, or nothing in it was large enough to scan.")
            )
        }
    }
}
