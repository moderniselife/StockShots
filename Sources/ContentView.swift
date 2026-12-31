import SwiftUI

struct ContentView: View {
    @Environment(PermissionManager.self) private var permissions
    @Environment(CrawlerEngine.self) private var engine
    @Environment(\.openWindow) private var openWindow
    @State private var showsSettings = true

    var body: some View {
        NavigationSplitView {
            AppSelector()
                .navigationSplitViewColumnWidth(min: 240, ideal: 280, max: 360)
        } detail: {
            VStack(spacing: 0) {
                PermissionBar()
                Divider()
                Gallery()
                Divider()
                StatusBar()
            }
            .inspector(isPresented: $showsSettings) {
                SettingsPanel()
                    .inspectorColumnWidth(min: 250, ideal: 280, max: 340)
            }
            .toolbar { toolbar }
        }
        .task {
            await permissions.pollUntilGranted()
            if permissions.canCrawl { engine.startFromLaunchArguments() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            permissions.refresh()
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if engine.isRunning {
                Button(engine.isPaused ? "Resume" : "Pause",
                       systemImage: engine.isPaused ? "play.fill" : "pause.fill") { engine.togglePause() }
                    .disabled(engine.phase == .stopping)
                Button("Stop", systemImage: "stop.fill") { engine.stop() }
                    .disabled(engine.phase == .stopping)
            } else {
                Button("Start", systemImage: "play.fill") { engine.start() }
                    .disabled(!permissions.canCrawl || engine.selectedCount == 0)
                    .help(startHelp)
            }
            Button("Extract Icons", systemImage: "square.and.arrow.down.on.square") { openWindow(id: "icons") }
                .help("Save the icons and artwork inside macOS")
            Button("Settings", systemImage: "sidebar.trailing") { showsSettings.toggle() }
                .help("Show or hide crawl settings")
        }
    }

    private var startHelp: String {
        if !permissions.canCrawl { return "Grant both permissions first" }
        if engine.selectedCount == 0 { return "Select at least one app" }
        return "Capture \(engine.selectedCount) apps"
    }
}

// MARK: - Permissions

private struct PermissionBar: View {
    @Environment(PermissionManager.self) private var permissions

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 24) {
                PermissionRow(title: "Accessibility", detail: "Finds and opens each view",
                              granted: permissions.accessibility,
                              request: permissions.requestAccessibility) {
                    permissions.openSettings(.accessibility)
                }
                PermissionRow(title: "Screen & System Audio Recording", detail: "Captures app windows",
                              granted: permissions.screenRecording,
                              request: permissions.requestScreenRecording) {
                    permissions.openSettings(.screenRecording)
                }
            }
            if !permissions.canCrawl {
                HStack {
                    Text("Turned one on and still not seeing a checkmark? macOS may need the app to restart.")
                        .foregroundStyle(.secondary)
                    Button("Relaunch") { permissions.relaunch() }
                        .buttonStyle(.link)
                }
                .font(.callout)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct PermissionRow: View {
    let title: String
    let detail: String
    let granted: Bool
    let request: () -> Void
    let open: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .font(.title2)
                .foregroundStyle(granted ? .green : .orange)
                .contentTransition(.symbolEffect(.replace))
                .accessibilityLabel(granted ? "Granted" : "Not granted")
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(.medium)
                Text(detail).font(.callout).foregroundStyle(.secondary)
                if !granted {
                    HStack {
                        Button("Request Access", action: request)
                        Button("Open Settings", action: open)
                    }
                    .controlSize(.small)
                    .padding(.top, 4)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(.default, value: granted)
    }
}

// MARK: - App selector

private struct AppSelector: View {
    @Environment(CrawlerEngine.self) private var engine
    @State private var search = ""

    private var allSelected: Bool { engine.selectedCount == engine.apps.count }

    var body: some View {
        @Bindable var engine = engine
        List {
            ForEach($engine.apps) { $app in
                if search.isEmpty || app.name.localizedCaseInsensitiveContains(search) {
                    Toggle(isOn: $app.isIncluded) { AppLabel(app: app) }
                        .toggleStyle(.checkbox)
                }
            }
        }
        .listStyle(.sidebar)
        .disabled(engine.isRunning)
        .searchable(text: $search, placement: .sidebar, prompt: "Filter apps")
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack {
                Text("\(engine.selectedCount) of \(engine.apps.count) selected")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer()
                Button(allSelected ? "Deselect All" : "Select All") {
                    engine.setAllIncluded(!allSelected)
                }
                .disabled(engine.isRunning)
            }
            .font(.callout)
            .padding(12)
            .background(.bar)
        }
    }
}

private struct AppLabel: View {
    let app: StockApp

    var body: some View {
        HStack(spacing: 8) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: app.url.path))
                .resizable()
                .frame(width: 26, height: 26)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text(app.name)
                if let caution = app.caution {
                    Text(caution).font(.caption).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
        }
        .padding(.leading, 4)
        .help(app.caution ?? app.name)
    }
}

// MARK: - Settings

private struct SettingsPanel: View {
    @Environment(CrawlerEngine.self) private var engine
    @Environment(PermissionManager.self) private var permissions

    var body: some View {
        @Bindable var engine = engine
        Form {
            Section("Pace and limits") {
                VStack(alignment: .leading) {
                    LabeledContent("Navigation delay") {
                        Text("\(engine.settings.navigationDelay, format: .number.precision(.fractionLength(1))) s")
                            .monospacedDigit()
                    }
                    Slider(value: $engine.settings.navigationDelay, in: 0.4...5, step: 0.1) {
                        Text("Navigation delay")
                    }
                    .labelsHidden()
                }
                LabeledContent("Views per app") {
                    HStack {
                        Text(engine.settings.maxItemsPerApp, format: .number).monospacedDigit()
                        Stepper("Views per app", value: $engine.settings.maxItemsPerApp, in: 0...200, step: 5).labelsHidden()
                    }
                }
                .help("The most sidebar items and tabs to open in each app")
                LabeledContent("Scrolls per view") {
                    HStack {
                        Text(engine.settings.maxScrollSteps, format: .number).monospacedDigit()
                        Stepper("Scrolls per view", value: $engine.settings.maxScrollSteps, in: 0...50).labelsHidden()
                    }
                }
                .help("Scrolling also ends as soon as the view stops moving")
            }
            Section {
                Toggle("Light and Dark Mode", isOn: $engine.settings.captureBothAppearances)
                Toggle("Remove window shadows", isOn: $engine.settings.stripShadows)
            } header: {
                Text("Appearance")
            } footer: {
                if engine.settings.captureBothAppearances {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("macOS will ask to let StockShots control System Events. Your current mode is restored afterwards.")
                        Button("Open Automation Settings") { permissions.openSettings(.automation) }
                            .buttonStyle(.link)
                    }
                    .foregroundStyle(.secondary)
                }
            }
            Section {
                Toggle("Work in the background", isOn: $engine.settings.runsInBackground)
                if engine.settings.runsInBackground {
                    LabeledContent("Apps at once") {
                        HStack {
                            Text(engine.settings.parallelApps, format: .number).monospacedDigit()
                            Stepper("Apps at once", value: $engine.settings.parallelApps, in: 1...6).labelsHidden()
                        }
                    }
                }
                Picker("Apps already open", selection: $engine.settings.openApps) {
                    ForEach(OpenAppPolicy.allCases, id: \.self) { Text($0.rawValue) }
                }
            } header: {
                Text("While you work")
            } footer: {
                Text(engine.settings.runsInBackground
                     ? "Windows open behind yours, so they are captured with the grey title bar buttons of an inactive window."
                     : "Apps come to the front one at a time and use your cursor. Control-Esc stops the crawl.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .disabled(engine.isRunning)
    }
}

// MARK: - Gallery

private struct Gallery: View {
    @Environment(CrawlerEngine.self) private var engine

    var body: some View {
        if engine.captures.isEmpty {
            ContentUnavailableView {
                Label(engine.isRunning ? "Waiting for the first screenshot" : "No screenshots yet",
                      systemImage: "macwindow.on.rectangle")
            } description: {
                Text(engine.isRunning
                     ? (engine.settings.runsInBackground ? "You can keep working. Windows will open behind yours."
                        : "Leave the mouse and keyboard alone while apps open and scroll.")
                     : "Screenshots include whatever they show, such as mail and photos.")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 170, maximum: 260), spacing: 16)], spacing: 16) {
                    // Newest first, so new captures appear without scrolling.
                    ForEach(engine.captures.reversed()) { Thumbnail(capture: $0) }
                }
                .padding(16)
            }
        }
    }
}

private struct Thumbnail: View {
    let capture: Capture
    @State private var image: CGImage?

    var body: some View {
        Button {
            NSWorkspace.shared.open(capture.url)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.5))
                    if let image {
                        Image(decorative: image, scale: 2)
                            .resizable()
                            .scaledToFit()
                            .padding(6)
                    }
                }
                .aspectRatio(1.4, contentMode: .fit)
                VStack(alignment: .leading, spacing: 0) {
                    Text(capture.viewName)
                    Text(capture.appName).foregroundStyle(.secondary)
                }
                .font(.callout)
                .lineLimit(1)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(capture.url.lastPathComponent)
        .contextMenu {
            Button("Open") { NSWorkspace.shared.open(capture.url) }
            Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([capture.url]) }
        }
        .task { image = await Self.load(capture.url) }
    }

    private nonisolated static func load(_ url: URL) async -> CGImage? {
        await Task.detached(priority: .utility) {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 520,
            ]
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }.value
    }
}

// MARK: - Status

private struct StatusBar: View {
    @Environment(CrawlerEngine.self) private var engine
    @State private var showsNotes = false

    var body: some View {
        VStack(spacing: 8) {
            if engine.isRunning {
                ProgressView(value: Double(engine.completedApps), total: Double(max(engine.totalApps, 1)))
            }
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).fontWeight(.medium)
                    if let subtitle { Text(subtitle).font(.callout).foregroundStyle(.secondary) }
                }
                .lineLimit(1)
                Spacer()
                if !engine.notes.isEmpty {
                    Button("\(engine.notes.count) skipped or failed", systemImage: "exclamationmark.triangle") {
                        showsNotes = true
                    }
                    .popover(isPresented: $showsNotes, arrowEdge: .top) { NotesList(notes: engine.notes) }
                }
                Text("\(engine.captures.count) screenshots")
                    .monospacedDigit()
                    .contentTransition(.numericText())
                if engine.isRunning {
                    Button(engine.isPaused ? "Resume" : "Pause") { engine.togglePause() }
                    Button("Stop", role: .destructive) { engine.stop() }
                } else if !engine.captures.isEmpty {
                    Button("Reveal in Finder") { engine.revealInFinder() }
                        .buttonStyle(.borderedProminent)
                }
            }
            .disabled(engine.phase == .stopping)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var activeNames: String { engine.active.map(\.name).formatted(.list(type: .and)) }

    private var title: String {
        switch engine.phase {
        case .idle: "Ready"
        case .running: engine.active.isEmpty ? "Starting" : activeNames
        case .paused: "Paused"
        case .stopping: "Stopping"
        case .finished: "Finished"
        case .stopped: "Stopped"
        }
    }

    private var subtitle: String? {
        switch engine.phase {
        case .running:
            (engine.active.count == 1 ? "\(engine.active[0].view) · " : "")
                + "\(engine.completedApps) of \(engine.totalApps) apps done"
                + (engine.settings.runsInBackground ? "" : " · Control-Esc stops")
        case .paused: activeNames
        case .finished, .stopped: "Saved in Desktop/macOS_Stock_Screenshots"
        case .idle, .stopping: nil
        }
    }
}

private struct NotesList: View {
    let notes: [String]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(notes.enumerated()), id: \.offset) { Text($0.element) }
            }
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
        .frame(width: 380)
        .frame(maxHeight: 320)
    }
}

// MARK: - Icons

struct IconExtractorView: View {
    @Environment(IconExtractor.self) private var extractor

    var body: some View {
        @Bindable var extractor = extractor
        VStack(spacing: 0) {
            Form {
                Section {
                    ForEach($extractor.sources) { $source in
                        Toggle(isOn: $source.isIncluded) {
                            Text(source.name)
                            Text(source.path)
                        }
                    }
                } header: {
                    Text("Look in")
                }
                Section {
                    Toggle(isOn: $extractor.everyVariant) {
                        Text("Save every size and variant")
                        Text("Can write well over 100,000 files. Otherwise you get the largest of each.")
                    }
                } footer: {
                    Text("Asset catalogs become PNGs. Icon files and PDFs are copied as they are. The artwork belongs to Apple.")
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .fixedSize(horizontal: false, vertical: true)
            .disabled(extractor.isRunning)
            Divider()
            status
                .padding(16)
        }
        .frame(width: 480)
    }

    private var status: some View {
        VStack(alignment: .leading, spacing: 10) {
            if extractor.phase == .running {
                ProgressView(value: Double(extractor.completedFiles), total: Double(max(extractor.totalFiles, 1)))
            }
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).fontWeight(.medium)
                    Text(detail).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                }
                .monospacedDigit()
                Spacer()
                if extractor.isRunning {
                    Button("Stop") { extractor.stop() }
                        .disabled(extractor.phase == .stopping)
                } else {
                    if extractor.imageCount > 0 {
                        Button("Reveal in Finder") { extractor.revealInFinder() }
                    }
                    Button("Extract") { extractor.start() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!extractor.sources.contains(where: \.isIncluded))
                }
            }
        }
    }

    private var title: String {
        switch extractor.phase {
        case .idle: "Ready"
        case .scanning: "Looking for artwork"
        case .running: extractor.currentBundle
        case .stopping: "Stopping"
        case .finished: "Finished"
        case .stopped: "Stopped"
        }
    }

    private var detail: String {
        if let problem = extractor.problem { return problem }
        let images = "\(extractor.imageCount.formatted()) images"
        return switch extractor.phase {
        case .idle, .scanning, .stopping: "Saves to Desktop/ExtractedMacIcons"
        case .running: "\(images) · \(extractor.completedFiles) of \(extractor.totalFiles) files"
        case .finished, .stopped: "\(images) in Desktop/ExtractedMacIcons"
        }
    }
}
