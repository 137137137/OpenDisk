import SwiftUI

struct SettingsView: View {
    @State private var isFullDiskAccessGranted = SettingsView.lastKnownAccess
    private static var lastKnownAccess: Bool?
    @State private var isCheckingAccess = false
    @AppStorage("fda_show_prompt_at_startup") private var showPromptAtStartup = true
    @AppStorage(FreeSpaceInfo.defaultsKey) private var showFreeSpace = true
    @AppStorage(TreemapColoring.defaultsKey) private var treemapColoring = TreemapColoring.folder
    @AppStorage(ReviewPrompt.enabledKey) private var asksForRating = true
    @State private var keyBindings = KeyBindingStore.shared
    @State private var language = AppLanguage.current
    @State private var exclusions = ScanExclusionStore.shared
    @State private var newExclusion = ""

    var body: some View {
        Form {
            Section {
                LabeledContent("Status") {
                    HStack {
                        if let granted = isFullDiskAccessGranted {
                            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(granted ? .green : .orange)
                                .accessibilityHidden(true)

                            Text(granted ? "Granted" : "Not Granted")
                                .foregroundStyle(granted ? .green : .orange)
                        }

                        Spacer()

                        Button("Check Again") {
                            checkFullDiskAccessStatus()
                        }
                        .disabled(isCheckingAccess)
                    }
                }

                Text("Full Disk Access allows OpenDisk to analyze all files and folders on your system for accurate disk usage information.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if isFullDiskAccessGranted == false {
                    Button {
                        FullDiskAccess.openSystemSettings()
                    } label: {
                        Label("Open Privacy & Security Settings", systemImage: "arrow.up.forward.square")
                    }

                    Text("After granting access, click 'Check Again' to verify.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Label("Full Disk Access", systemImage: "lock.shield")
            }

            Section {
                Toggle(isOn: $showPromptAtStartup) {
                    VStack(alignment: .leading) {
                        Text("Check Full Disk Access at startup")

                        Text("Shows a prompt if Full Disk Access is not granted")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if isFullDiskAccessGranted == false {
                    Button("Reset Prompt Suppression") {
                        FullDiskAccess.resetPromptSuppression()
                    }
                }
            } header: {
                Label("Startup Behavior", systemImage: "power")
            }

            if ReviewPrompt.isAvailable {
                Section {
                    Toggle(isOn: $asksForRating) {
                        VStack(alignment: .leading) {
                            Text("Ask me to rate OpenDisk")

                            Text("Asks at most once per version, after a scan or a large cleanup.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("settings.asksForRating")
                } header: {
                    Label {
                        Text(verbatim: "App Store")
                    } icon: {
                        Image(systemName: "star")
                    }
                }
            }

            Section {
                Picker("Treemap colors", selection: $treemapColoring) {
                    Text("Folder").tag(TreemapColoring.folder)
                    Text("Kind").tag(TreemapColoring.kind)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("settings.treemapColoring")

                Toggle(isOn: $showFreeSpace) {
                    VStack(alignment: .leading) {
                        Text("Show free space on the chart")

                        Text("Shows unused space in gray when viewing a whole disk.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Label("Chart", systemImage: "chart.pie")
            }

            Section {
                Picker("Language", selection: $language) {
                    Text("Automatic").tag(AppLanguage.automatic)
                    Divider()
                    ForEach(AppLanguage.options) { option in
                        Text(verbatim: option.name).tag(option.code)
                    }
                }
                .onChange(of: language) { _, code in
                    AppLanguage.select(code)
                }

                if language != AppLanguage.atLaunch {
                    HStack {
                        Text("Restart OpenDisk to use the new language.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Restart Now") {
                            FullDiskAccess.relaunch()
                        }
                    }
                }
            } header: {
                Label("Language", systemImage: "globe")
            }

            Section {
                if exclusions.patterns.isEmpty {
                    Text("Nothing is excluded.")
                        .foregroundStyle(.secondary)
                }

                ForEach(exclusions.patterns, id: \.self) { pattern in
                    HStack {
                        Image(systemName: pattern.contains("/") ? "folder" : "text.magnifyingglass")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Text(verbatim: pattern)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(pattern)
                        Spacer()
                        Button {
                            exclusions.remove(pattern)
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .help("Remove from exclusions")
                        .accessibilityLabel(Text("Remove \(pattern)"))
                    }
                }

                HStack {
                    TextField("Name, pattern or path", text: $newExclusion, prompt: Text("Name, pattern or path"))
                        .labelsHidden()
                        .onSubmit(addTypedExclusion)
                    Button("Add", action: addTypedExclusion)
                        .disabled(newExclusion.trimmingCharacters(in: .whitespaces).isEmpty)
                    Button("Choose Folder\u{2026}", action: chooseFolderToExclude)
                }

                Text("Excluded items are skipped by scans and do not count toward any size. A name like node_modules matches everywhere, and * and ? work as wildcards (for example *.vmdk). A path like ~/VMs matches that one location. Changes apply to the next scan.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Label("Excluded from Scans", systemImage: "eye.slash")
            }

            Section {
                ForEach(KeyAction.allCases) { action in
                    LabeledContent {
                        ShortcutRecorder(action: action, store: keyBindings)
                    } label: {
                        Text(action.title)
                        Text(action.detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                HStack {
                    Text("Click a shortcut, then press the keys you want. Shortcuts apply while the file list is focused and never while typing in search.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Restore All Defaults") { keyBindings.resetAll() }
                }
            } header: {
                Label("Keyboard Shortcuts", systemImage: "keyboard")
            }

            Section {
                Text("""
                Why does OpenDisk need Full Disk Access?

                • Analyze system files and protected folders
                • Calculate accurate disk usage across all directories
                • Access application containers and caches
                • Provide complete disk analysis results
                """)
                .font(.callout)
            } header: {
                Label("About Permissions", systemImage: "info.circle")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Settings")
        .onAppear(perform: checkFullDiskAccessStatus)
    }

    private func addTypedExclusion() {
        if exclusions.add(newExclusion) { newExclusion = "" }
    }

    private func chooseFolderToExclude() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = String(localized: "Exclude")
        guard panel.runModal() == .OK else { return }
        for url in panel.urls { exclusions.add(url.path) }
    }

    private func checkFullDiskAccessStatus() {
        isCheckingAccess = true
        Task {
            let granted = await Task.detached(priority: .userInitiated) {
                FullDiskAccess.isGranted
            }.value
            let wasKnown = isFullDiskAccessGranted != nil
            SettingsView.lastKnownAccess = granted
            withAnimation(wasKnown ? .easeInOut(duration: 0.3) : nil) {
                isFullDiskAccessGranted = granted
                isCheckingAccess = false
            }
        }
    }
}

#Preview {
    SettingsView()
        .frame(width: 600, height: 500)
}
