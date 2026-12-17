import AppKit
import SwiftUI

struct LocationsSidebar: View {
    let devices: [DeviceInfo]
    let folders: [DeviceInfo]
    @Binding var selection: String?
    let onAddFolder: () -> Void
    let onRemoveFolder: (DeviceInfo) -> Void

    @Environment(ScanAccess.self) private var scanAccess
    @State private var folderSizes = FolderSizeStore.shared

    var body: some View {
        List(selection: $selection) {
            Section("Locations") {
                if devices.isEmpty {
                    Text("No Disks Found")
                        .foregroundStyle(.secondary)
                }
                ForEach(devices) { device in
                    LocationRow(
                        location: device,
                        needsAccess: ScanAccess.isSandboxed && !scanAccess.isGranted(device.path)
                    )
                    .tag(device.path)
                    .contextMenu {
                        Button("Show in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: device.path)])
                        }
                    }
                }
            }

            if !folders.isEmpty {
                Section("Folders") {
                    ForEach(folders) { folder in
                        LocationRow(
                            location: folder,
                            needsAccess: false,
                            folderSize: folderSizes.sizes[folder.path]
                        )
                            .tag(folder.path)
                            .contextMenu {
                                Button("Show in Finder") {
                                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: folder.path)])
                                }
                                Divider()
                                Button("Remove from Sidebar") { onRemoveFolder(folder) }
                            }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Button(
                ScanAccess.isSandboxed ? "Choose a Folder…" : "Scan Folder…",
                systemImage: "plus",
                action: onAddFolder
            )
            .buttonStyle(SidebarFooterButtonStyle())
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
    }
}

private struct SidebarFooterButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        FooterLabel(configuration: configuration)
    }

    private struct FooterLabel: View {
        let configuration: ButtonStyleConfiguration
        @State private var isHovered = false

        var body: some View {
            configuration.label
                .foregroundStyle(isHovered || configuration.isPressed ? .primary : .secondary)
                .opacity(configuration.isPressed ? 0.7 : 1)
                .contentShape(Rectangle())
                .onHover { isHovered = $0 }
        }
    }
}

private struct LocationRow: View {
    let location: DeviceInfo
    let needsAccess: Bool
    var folderSize: Int64? = nil

    @State private var resolvedIcon: NSImage?

    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .frame(width: 18, height: 18)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Text(location.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if needsAccess {
                        Spacer(minLength: 4)
                        Image(systemName: "lock")
                            .font(.caption)
                            .informativeTertiary()
                            .help("OpenDisk asks for access the first time you scan this disk.")
                            .accessibilityLabel(Text("OpenDisk asks for access the first time you scan this disk."))
                    }
                }

                if let folderSize, location.totalBytes == 0 {
                    Text(ByteFormatter.formatFileSize(folderSize))
                        .font(.caption2)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                if !location.isResponding {
                    Text("Not responding")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if location.totalBytes > 0 {
                    GeometryReader { geometry in
                        let fractionUsed = min(max(Double(location.usedBytes) / Double(location.totalBytes), 0), 1)
                        ZStack(alignment: .leading) {
                            Capsule().fill(.quaternary)
                            Capsule()
                                .fill(.secondary)
                                .frame(width: geometry.size.width * fractionUsed)
                        }
                    }
                    .frame(height: 4)
                    .accessibilityHidden(true)

                    ViewThatFits(in: .horizontal) {
                        Text("\(ByteFormatter.formatCapacity(location.availableBytes)) available of \(location.formattedTotalStorage)")
                        Text("\(ByteFormatter.formatCapacity(location.availableBytes)) free")
                    }
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
            }
        }
        .padding(.vertical, location.totalBytes > 0 || folderSize != nil || !location.isResponding ? 3 : 0)
        .help(location.path)
        .accessibilityElement(children: .combine)
        .task(id: IconRequest(path: location.path, isResponding: location.isResponding)) {
            await loadIcon()
        }
    }

    private var icon: NSImage {
        resolvedIcon
            ?? FileIcon.cached(for: location.path)
            ?? (location.totalBytes > 0 || !location.isResponding ? FileIcon.volume : FileIcon.folder)
    }

    private func loadIcon() async {
        let path = location.path
        guard location.isResponding, FileIcon.cached(for: path) == nil else { return }
        let loaded = await VolumeProbe.shared.run(
            "icon:" + path, timeout: VolumeProbe.timeout
        ) { () -> Bool in
            _ = FileIcon.icon(for: path)
            return true
        }
        if loaded == true { resolvedIcon = FileIcon.cached(for: path) }
    }
}

private struct IconRequest: Equatable {
    let path: String
    let isResponding: Bool
}
