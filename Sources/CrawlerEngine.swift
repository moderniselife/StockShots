import AppKit
import ApplicationServices
import CryptoKit
import ImageIO
import Observation

// MARK: - Model

struct StockApp: Identifiable, Sendable {
    let url: URL
    private(set) var name: String
    let bundleID: String
    /// Why the app starts unchecked, or nil when it is safe to crawl.
    let caution: String?
    var isIncluded: Bool

    var id: String { url.path }

    /// Clicking a row in these apps can place a call, so their sidebars are never touched.
    var allowsSidebarSelection: Bool {
        !["com.apple.FaceTime", "com.apple.mobilephone"].contains(bundleID)
    }

    static let systemSettingsID = "com.apple.systempreferences"

    /// Keyed by file name, which is never localized. Apple changes bundle IDs more often.
    private static let cautions: [String: String] = [
        "Migration Assistant": "Closes every other app",
        "Boot Camp Assistant": "Can change disk partitions",
        "Time Machine": "Takes over the screen",
        "Siri": "Starts listening",
        "Siri AI": "Starts listening",
        "Photo Booth": "Turns on the camera",
        "Screen Sharing": "Asks for a connection",
        "VoiceOver Utility": "Can start VoiceOver",
        "FaceTime": "Turns on the camera",
        "Phone": "Can place calls",
        "Messages": "Opening chats sends read receipts",
        "Passwords": "Shows saved logins once unlocked",
        "iPhone Mirroring": "Connects to your iPhone",
        "Mission Control": "Takes over the screen",
        "Apps": "Takes over the screen",
        "Screenshot": "Shows the capture overlay",
    ]

    static func discover() -> [StockApp] {
        let folders = ["/System/Applications", "/System/Applications/Utilities"]
        var apps = folders.flatMap { folder -> [StockApp] in
            let urls = (try? FileManager.default.contentsOfDirectory(
                at: URL(filePath: folder), includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
            return urls.filter { $0.pathExtension == "app" }.compactMap { url in
                guard let bundleID = Bundle(url: url)?.bundleIdentifier else { return nil }
                let fileName = url.deletingPathExtension().lastPathComponent
                var name = FileManager.default.displayName(atPath: url.path)
                if name.hasSuffix(".app") { name.removeLast(4) }
                let caution = cautions[fileName]
                return StockApp(url: url, name: name, bundleID: bundleID,
                                caution: caution, isIncluded: caution == nil)
            }
        }
        // Two apps can share a display name (both Siri apps do), but each needs its own folder.
        let nameCounts = Dictionary(grouping: apps, by: \.name).mapValues(\.count)
        for index in apps.indices where nameCounts[apps[index].name, default: 0] > 1 {
            apps[index].name = apps[index].url.deletingPathExtension().lastPathComponent
        }
        return apps.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

struct CrawlSettings: Sendable {
    var navigationDelay = 1.2
    var maxItemsPerApp = 75
    var maxScrollSteps = 8
    var captureBothAppearances = false
    var stripShadows = true
    /// Never takes focus or moves the cursor. Off, the crawl brings each window forward instead.
    var runsInBackground = true
    var parallelApps = 3
    var openApps = OpenAppPolicy.skip

    /// Only one app can be in front, so working in the foreground means one at a time.
    var effectiveParallelApps: Int { runsInBackground ? parallelApps : 1 }
}

/// What to do with a selected app the user already has open.
enum OpenAppPolicy: String, CaseIterable, Sendable {
    case skip = "Skip"
    case capture = "Capture"
    case captureAndQuit = "Capture, then quit"
}

/// An app being crawled right now, for the status bar.
struct ActiveApp: Identifiable, Sendable {
    let id: String
    let name: String
    var view: String
}

struct Capture: Identifiable, Sendable {
    let id = UUID()
    let url: URL
    let appName: String
    let viewName: String
}

// MARK: - Engine

@MainActor
@Observable
final class CrawlerEngine {
    static let shared = CrawlerEngine()

    enum Phase { case idle, running, paused, stopping, finished, stopped }

    nonisolated static let outputRoot = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "Desktop/macOS_Stock_Screenshots", directoryHint: .isDirectory)

    var apps = StockApp.discover()
    var settings = CrawlSettings()

    private(set) var phase = Phase.idle
    private(set) var captures: [Capture] = []
    private(set) var active: [ActiveApp] = []
    private(set) var completedApps = 0
    private(set) var totalApps = 0
    /// Anything the user should know about: apps with no window, refused permissions, failed saves.
    private(set) var notes: [String] = []

    var isRunning: Bool { phase == .running || phase == .paused || phase == .stopping }
    var isPaused: Bool { phase == .paused }
    var selectedCount: Int { apps.count(where: \.isIncluded) }

    @ObservationIgnored private var crawlTask: Task<Void, Never>?
    @ObservationIgnored private var hotKeyMonitor: Any?
    @ObservationIgnored private var originalAppearance: Appearance?
    @ObservationIgnored private var focusObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var lastUserApp: NSRunningApplication?
    /// Bundle IDs that were just opened, and until when to hand focus back if they grab it.
    @ObservationIgnored private var focusGuard: [String: ContinuousClock.Instant] = [:]

    // MARK: Controls

    func setAllIncluded(_ included: Bool) {
        for index in apps.indices { apps[index].isIncluded = included }
    }

    func start() {
        guard !isRunning, selectedCount > 0 else { return }
        captures = []
        notes = []
        active = []
        phase = .running
        let queue = apps.filter(\.isIncluded)
        let settings = settings
        crawlTask = Task { await run(queue, settings) }
    }

    /// Starts a crawl from the command line, which is handy for testing:
    /// `open StockShots.app --args -crawl "Dictionary,Stocks" -maxItems 5`
    func startFromLaunchArguments() {
        let arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        guard let list = arguments["crawl"] as? String else { return }
        let names = Set(list.components(separatedBy: ","))
        for index in apps.indices { apps[index].isIncluded = names.contains(apps[index].name) }
        settings.runsInBackground = (arguments["foreground"] as? String) == nil
        if let limit = (arguments["maxItems"] as? String).flatMap(Int.init) { settings.maxItemsPerApp = limit }
        start()
    }

    func togglePause() {
        switch phase {
        case .running: phase = .paused
        case .paused: phase = .running
        default: break
        }
    }

    func stop() {
        guard isRunning else { return }
        phase = .stopping
        crawlTask?.cancel()
    }

    func revealInFinder() {
        try? FileManager.default.createDirectory(at: Self.outputRoot, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([Self.outputRoot])
    }

    /// Puts the user's Light or Dark setting back. Also called when the app quits mid-crawl.
    func restoreSystemState() {
        guard let originalAppearance else { return }
        self.originalAppearance = nil
        if Appearance.current != originalAppearance { _ = originalAppearance.apply() }
    }

    // MARK: Crawl

    private func run(_ queue: [StockApp], _ settings: CrawlSettings) async {
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleDisplaySleepDisabled], reason: "Capturing app windows")
        if settings.runsInBackground { startGuardingFocus() } else { installStopHotKey() }
        let cursor = CGEvent(source: nil)?.location

        let appearances = await prepareAppearances(settings)
        completedApps = 0
        totalApps = queue.count * appearances.count

        do {
            for appearance in appearances {
                if appearance != Appearance.current {
                    guard await Self.offMain({ appearance.apply() }) else {
                        notes.append("Could not switch to \(appearance.rawValue) Mode. Allow StockShots to control System Events in Privacy & Security > Automation.")
                        completedApps += queue.count
                        continue
                    }
                    try await pause(for: 2)
                }
                try await withThrowingTaskGroup(of: Void.self) { group in
                    for (index, app) in queue.enumerated() {
                        if index >= settings.effectiveParallelApps { try await group.next() }
                        try await checkpoint()
                        group.addTask { try await self.crawl(app, appearance: appearance, settings: settings) }
                    }
                    try await group.waitForAll()
                }
            }
        } catch is CancellationError {
            // Stopped by the user. The partial results stay on screen.
        } catch {
            notes.append("Stopped: \(error.localizedDescription)")
        }

        let wasStopped = completedApps < totalApps
        restoreSystemState()
        if let cursor, !settings.runsInBackground { CGWarpMouseCursorPosition(cursor) }
        if let focusObserver { NSWorkspace.shared.notificationCenter.removeObserver(focusObserver) }
        focusObserver = nil
        if let hotKeyMonitor { NSEvent.removeMonitor(hotKeyMonitor) }
        hotKeyMonitor = nil
        ProcessInfo.processInfo.endActivity(activity)
        active = []
        phase = wasStopped ? .stopped : .finished
        print("\(phase): \(captures.count) screenshots", notes.joined(separator: "\n"), separator: "\n")
        fflush(stdout)
        if settings.runsInBackground { NSApp.requestUserAttention(.informationalRequest) } else { NSApp.activate() }
    }

    private func prepareAppearances(_ settings: CrawlSettings) async -> [Appearance] {
        let current = Appearance.current
        guard settings.captureBothAppearances else { return [current] }
        originalAppearance = current
        return [current, current == .light ? .dark : .light]
    }

    private func crawl(_ app: StockApp, appearance: Appearance, settings: CrawlSettings) async throws {
        let wasRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleID).isEmpty
        if wasRunning && settings.openApps == .skip {
            notes.append("\(app.name) was skipped because you have it open.")
            completedApps += 1
            return
        }
        active.append(ActiveApp(id: app.id, name: app.name, view: "Opening"))
        defer { active.removeAll { $0.id == app.id } }

        guardFocus(from: app)
        let configuration = Self.openConfiguration(settings)

        let running: NSRunningApplication
        do {
            running = try await NSWorkspace.shared.openApplication(at: app.url, configuration: configuration)
        } catch {
            notes.append("\(app.name) did not open: \(error.localizedDescription)")
            completedApps += 1
            return
        }

        var outcome: Result<Void, Error> = .success(())
        do {
            try await crawlViews(of: app, running, appearance: appearance, settings: settings)
        } catch {
            outcome = .failure(error)
        }
        // Runs after a stop as well, so no launched app is left behind.
        if !wasRunning || settings.openApps == .captureAndQuit {
            await quit(running, force: !wasRunning)
        }
        try outcome.get()
        completedApps += 1
    }

    private func show(_ view: String, _ session: Session) {
        guard let index = active.firstIndex(where: { $0.id == session.app.id }) else { return }
        active[index].view = view
    }

    private static func openConfiguration(_ settings: CrawlSettings) -> NSWorkspace.OpenConfiguration {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = !settings.runsInBackground
        configuration.addsToRecentItems = false
        return configuration
    }

    private func crawlViews(of app: StockApp, _ running: NSRunningApplication,
                            appearance: Appearance, settings: CrawlSettings) async throws {
        let session = Session(
            app: app, running: running, settings: settings, appearance: appearance,
            folder: Self.outputRoot.appending(path: Self.fileSafe(app.name), directoryHint: .isDirectory))

        guard try await waitForWindow(session) else {
            notes.append("\(app.name) has no window to capture.")
            return
        }
        try await pause(for: settings.navigationDelay)
        for _ in 0..<4 {
            guard await session.driver.dismissWelcome(pid: session.pid) else { break }
            show("Dismissing welcome screen", session)
            try await pause(for: settings.navigationDelay)
        }

        if let dialog = await session.driver.openDialog(pid: session.pid) {
            // Its buttons are the user's decision, and nothing behind it can be reached.
            notes.append("\(app.name) is waiting for you to answer “\(dialog)”. Open it, answer, then capture it again.")
            _ = try await captureFrame("Main", step: 0, session)
            return
        }

        // The view the app opens on, with its tabs.
        try await captureViewAndTabs("Main", session)

        if app.bundleID == StockApp.systemSettingsID {
            try await crawlSettingsPanes(session)
        } else if app.allowsSidebarSelection {
            try await crawlSidebar(session)
        }
        if session.savedCount == 0 {
            notes.append("\(app.name): no screenshots were saved.")
        }
    }

    private func crawlSettingsPanes(_ session: Session) async throws {
        let panes = await Self.offMain { SettingsPane.discover() }
        for pane in panes {
            guard session.takeItem() else { return }
            try await checkpoint()
            show(pane.name, session)
            guard let url = URL(string: "x-apple.systempreferences:\(pane.id)") else { continue }
            guardFocus(from: session.app)
            _ = try? await NSWorkspace.shared.open(url, configuration: Self.openConfiguration(session.settings))
            try await pause(for: session.settings.navigationDelay)
            // The window title is the pane's real, localized name.
            let title = await session.driver.windowTitle(pid: session.pid)
            try await captureViewAndTabs(title ?? pane.name, session)
        }
    }

    private func crawlSidebar(_ session: Session) async throws {
        let items = await session.driver.discover(pid: session.pid).sidebar
        for (index, item) in items.enumerated() {
            guard session.takeItem() else { return }
            try await checkpoint()
            show(item.label, session)
            guard try await focus(session) else { return }

            var result = await session.driver.select(item, pid: session.pid, allowsClicks: !session.settings.runsInBackground)
            if result == .stale {
                // The app rebuilt its sidebar, so look the same row up again.
                let fresh = await session.driver.discover(pid: session.pid).sidebar
                let match = fresh.indices.contains(index) && fresh[index].label == item.label
                    ? fresh[index] : fresh.first { $0.label == item.label }
                guard let match else { continue }
                result = await session.driver.select(match, pid: session.pid, allowsClicks: !session.settings.runsInBackground)
            }
            guard result == .selected else { continue }
            try await pause(for: session.settings.navigationDelay)
            try await captureViewAndTabs(item.label, session)
        }
    }

    private func captureViewAndTabs(_ name: String, _ session: Session) async throws {
        // An already-seen first frame means nothing changed, so there is nothing below it either.
        guard try await captureScrolling(name, session) else { return }

        for group in await session.driver.discover(pid: session.pid).tabGroups {
            // Toolbar tabs that stay put across the whole app are only worth visiting once.
            let signature = group.map(\.label).joined(separator: "\u{1F}")
            guard session.seenTabGroups.insert(signature).inserted else { continue }
            for tab in group {
                guard session.takeItem() else { return }
                try await checkpoint()
                show("\(name) › \(tab.label)", session)
                guard try await focus(session) else { return }
                guard await session.driver.select(tab, pid: session.pid, allowsClicks: !session.settings.runsInBackground) == .selected else { continue }
                try await pause(for: session.settings.navigationDelay)
                _ = try await captureScrolling("\(name) - \(tab.label)", session)
            }
        }
    }

    /// Captures the view, then scrolls until two frames in a row match.
    /// Returns false when the first frame was already captured for this app.
    private func captureScrolling(_ name: String, _ session: Session) async throws -> Bool {
        show(name, session)
        session.viewNumber += 1
        guard try await focus(session), try await captureFrame(name, step: 0, session) else {
            session.viewNumber -= 1
            return false
        }

        var steps = 0
        while steps < session.settings.maxScrollSteps {
            try await checkpoint()
            guard try await focus(session), await scroll(.down, session) else { break }
            steps += 1
            // Long enough for momentum to end and overlay scroll bars to fade.
            try await pause(for: max(1, session.settings.navigationDelay))
            guard try await captureFrame(name, step: steps, session) else { break }
        }
        // Back to the top, so the next tab does not inherit the position.
        for _ in 0..<steps where await !scroll(.up, session) { break }
        return true
    }

    /// Scrolls most of a page. False when the view is known to be at its end.
    private func scroll(_ direction: ScrollDirection, _ session: Session) async -> Bool {
        switch await session.driver.scroll(direction, pid: session.pid) {
        case .moved: return true
        case .atEnd: return false
        case .unsupported: break
        }
        guard let target = await session.driver.scrollTarget(pid: session.pid) else { return false }
        let distance = Int(target.height * 0.8) * (direction == .down ? -1 : 1)
        return sendWheel(distance, at: target.center, session)
    }

    // MARK: Capture

    /// Saves the window if it shows something new. False for a repeat or a failed capture.
    private func captureFrame(_ name: String, step: Int, _ session: Session) async throws -> Bool {
        guard let windowID = await targetWindowID(session) else { return false }
        let temporary = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: temporary) }

        var arguments = ["-x", "-t", "png"]
        if session.settings.stripShadows { arguments.append("-o") }
        arguments += ["-l", String(windowID), temporary.path]
        let finalArguments = arguments
        let last = session.lastFrame
        let result = await Self.offMain { () -> (frame: FramePixels, isRepeat: Bool)? in
            // Captures that overlap with another app's can fail, and work a moment later.
            let captured = (0..<4).contains { attempt in
                if attempt > 0 { usleep(250_000) }
                // A window with a dialog attached cannot be captured from another Space,
                // but the window alone can.
                let extra = attempt >= 2 ? ["-a"] : []
                return runTool("/usr/sbin/screencapture", extra + finalArguments)
            }
            guard captured, let frame = FramePixels(contentsOf: temporary) else { return nil }
            return (frame, last.map { frame.isNearlyIdentical(to: $0) } ?? false)
        }
        guard let result else {
            notes.append("\(session.app.name): could not capture “\(name)”.")
            return false
        }
        guard !result.isRepeat, session.seenHashes.insert(result.frame.hash).inserted else { return false }
        session.lastFrame = result.frame

        // A failed save throws, which stops the crawl: every later save would fail too.
        try FileManager.default.createDirectory(at: session.folder, withIntermediateDirectories: true)
        let stem = String(format: "%@_%03d_%@_%02d", session.appearance.rawValue,
                          session.viewNumber, Self.fileSafe(name), step + 1)
        var destination = session.folder.appending(path: "\(stem).png")
        var copy = 2
        while FileManager.default.fileExists(atPath: destination.path) {
            destination = session.folder.appending(path: "\(stem)-\(copy).png")
            copy += 1
        }
        try FileManager.default.moveItem(at: temporary, to: destination)
        session.savedCount += 1
        captures.append(Capture(url: destination, appName: session.app.name, viewName: name))
        return true
    }

    /// The app's normal-level window that matches its focused window, or else its largest one.
    private func targetWindowID(_ session: Session) async -> CGWindowID? {
        let focused = await session.driver.windowFrame(pid: session.pid)
        func match(in windows: [ScreenWindow]) -> ScreenWindow? {
            guard let focused else { return nil }
            return windows.first { $0.frame.isClose(to: focused) }
        }
        let visible = ScreenWindow.list().filter { $0.pid == session.pid && $0.isCapturable }
        if let window = match(in: visible) ?? visible.max(by: { $0.frame.area < $1.frame.area }) {
            return window.id
        }
        // The window can be on another Space. Hidden helper windows are listed there too,
        // so only one that accessibility reports as a real window counts.
        let all = ScreenWindow.list(onScreenOnly: false).filter { $0.pid == session.pid && $0.isCapturable }
        return match(in: all)?.id
    }

    // MARK: Focus, scrolling, quitting

    private func waitForWindow(_ session: Session) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(12)
        while ContinuousClock.now < deadline {
            try await checkpoint()
            if session.running.isTerminated { return false }
            if await targetWindowID(session) != nil { return true }
            try await Task.sleep(for: .milliseconds(300))
        }
        return false
    }

    /// Brings the app forward again if something else took focus. False when the app has quit.
    private func focus(_ session: Session) async throws -> Bool {
        guard !session.running.isTerminated else { return false }
        if session.settings.runsInBackground { return true }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != session.pid {
            session.running.activate()
            await session.driver.bringToFront(pid: session.pid)
            try await Task.sleep(for: .milliseconds(400))
        }
        return true
    }

    /// Wheel events, for views without accessibility scrolling. In the background they go straight to
    /// the app. Otherwise they go through the cursor, if the app's own window is the one under it.
    private func sendWheel(_ pixels: Int, at point: CGPoint, _ session: Session) -> Bool {
        let inBackground = session.settings.runsInBackground
        if !inBackground {
            guard ScreenWindow.topmost(at: point)?.pid == session.pid else { return false }
            CGWarpMouseCursorPosition(point)
        }
        var remaining = pixels
        while remaining != 0 {
            let delta = max(-120, min(120, remaining))
            remaining -= delta
            guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                      wheel1: Int32(delta), wheel2: 0, wheel3: 0) else { return false }
            event.location = point
            if inBackground { event.postToPid(session.pid) } else { event.post(tap: .cghidEventTap) }
        }
        return true
    }

    // MARK: Staying out of the way

    /// Some apps come forward even when asked not to. For a few seconds after opening one,
    /// focus goes back to whatever the user was in.
    private func guardFocus(from app: StockApp) {
        focusGuard[app.bundleID] = .now + .seconds(6)
    }

    private func startGuardingFocus() {
        lastUserApp = NSWorkspace.shared.frontmostApplication
        focusGuard = [:]
        focusObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { CrawlerEngine.shared.frontmostAppChanged() }
        }
    }

    private func frontmostAppChanged() {
        guard let front = NSWorkspace.shared.frontmostApplication else { return }
        if let deadline = focusGuard[front.bundleIdentifier ?? ""], deadline > .now {
            guard let lastUserApp, !lastUserApp.isTerminated else { return }
            let pid = lastUserApp.processIdentifier
            Task { await AccessibilityDriver().bringToFront(pid: pid, raisingWindow: false) }
        } else {
            lastUserApp = front
        }
    }

    /// Asks the app to quit. `force` is only used for apps this crawl launched itself.
    private func quit(_ running: NSRunningApplication, force: Bool) async {
        running.terminate()
        // Unstructured, so the wait still happens after the crawl has been cancelled.
        let ended = await Task { @MainActor in
            for _ in 0..<25 {
                if running.isTerminated { return true }
                try? await Task.sleep(for: .milliseconds(200))
            }
            return running.isTerminated
        }.value
        if !ended {
            if force {
                running.forceTerminate()
            } else {
                notes.append("\(running.localizedName ?? "An app") stayed open, probably to ask about unsaved work.")
            }
        }
    }

    // MARK: Helpers

    /// Waits here while paused, and throws once stopped.
    private func checkpoint() async throws {
        try Task.checkCancellation()
        while phase == .paused { try await Task.sleep(for: .milliseconds(150)) }
    }

    private func pause(for seconds: Double) async throws {
        try await Task.sleep(for: .seconds(seconds))
        try await checkpoint()
    }

    /// Control-Escape stops the crawl from inside any app.
    private func installStopHotKey() {
        hotKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == 53, event.modifierFlags.contains(.control) else { return }
            Task { @MainActor in CrawlerEngine.shared.stop() }
        }
    }

    private static func offMain<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await Task.detached(priority: .userInitiated) { work() }.value
    }

    private static func fileSafe(_ name: String) -> String {
        let cleaned = name.components(separatedBy: CharacterSet(charactersIn: "/:\\").union(.newlines).union(.controlCharacters))
            .joined(separator: "-")
            .trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: ".")))
        return cleaned.isEmpty ? "Untitled" : String(cleaned.prefix(60))
    }

    /// Everything remembered while crawling one app in one appearance.
    private final class Session {
        let app: StockApp
        let running: NSRunningApplication
        let pid: pid_t
        let settings: CrawlSettings
        let appearance: Appearance
        let folder: URL
        let driver = AccessibilityDriver()
        var seenHashes: Set<String> = []
        var lastFrame: FramePixels?
        var seenTabGroups: Set<String> = []
        var viewNumber = 0
        var savedCount = 0
        private var itemsVisited = 0

        init(app: StockApp, running: NSRunningApplication, settings: CrawlSettings,
             appearance: Appearance, folder: URL) {
            self.app = app
            self.running = running
            self.pid = running.processIdentifier
            self.settings = settings
            self.appearance = appearance
            self.folder = folder
        }

        /// Counts one navigation item against the per-app limit.
        func takeItem() -> Bool {
            guard itemsVisited < settings.maxItemsPerApp else { return false }
            itemsVisited += 1
            return true
        }
    }
}

// MARK: - Light and Dark Mode

enum Appearance: String, Sendable {
    case light = "Light"
    case dark = "Dark"

    /// What macOS is drawing right now. The stored AppleInterfaceStyle setting can disagree with it.
    @MainActor static var current: Appearance {
        NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light
    }

    /// Runs as a child process so a pending Automation prompt cannot freeze the window.
    func apply() -> Bool {
        runTool("/usr/bin/osascript", ["-e",
            "tell application \"System Events\" to tell appearance preferences to set dark mode to \(self == .dark)"])
    }
}

// MARK: - System Settings panes

struct SettingsPane: Sendable {
    let id: String
    let name: String

    /// Every settings extension on this Mac that declares support for deep links.
    static func discover() -> [SettingsPane] {
        let folder = URL(filePath: "/System/Library/ExtensionKit/Extensions")
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return urls.compactMap { url -> SettingsPane? in
            guard url.pathExtension == "appex",
                  let data = try? Data(contentsOf: url.appending(path: "Contents/Info.plist")),
                  let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let id = info["CFBundleIdentifier"] as? String,
                  let attributes = info["EXAppExtensionAttributes"] as? [String: Any],
                  attributes["EXExtensionPointIdentifier"] as? String == "com.apple.Settings.extension.ui",
                  let settings = attributes["SettingsExtensionAttributes"] as? [String: Any],
                  settings["allowsXAppleSystemPreferencesURLScheme"] as? Bool == true else { return nil }
            let name = info["CFBundleDisplayName"] as? String ?? url.deletingPathExtension().lastPathComponent
            return SettingsPane(id: id, name: name)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

// MARK: - Windows and files

struct ScreenWindow: Sendable {
    let id: CGWindowID
    let pid: pid_t
    let layer: Int
    let alpha: Double
    let frame: CGRect

    /// Normal-level windows only, ignoring the tiny helper windows some apps keep around.
    var isCapturable: Bool { layer == 0 && alpha > 0 && frame.width >= 120 && frame.height >= 80 }

    /// Front to back.
    static func list(onScreenOnly: Bool = true) -> [ScreenWindow] {
        let options: CGWindowListOption = onScreenOnly ? [.optionOnScreenOnly, .excludeDesktopElements] : .optionAll
        let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID)
            as? [[String: Any]] ?? []
        return list.compactMap { info in
            guard let id = info[kCGWindowNumber as String] as? CGWindowID,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  let layer = info[kCGWindowLayer as String] as? Int,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds) else { return nil }
            return ScreenWindow(id: id, pid: pid, layer: layer,
                                alpha: info[kCGWindowAlpha as String] as? Double ?? 1, frame: frame)
        }
    }

    static func topmost(at point: CGPoint) -> ScreenWindow? {
        list().first { $0.layer == 0 && $0.alpha > 0 && $0.frame.contains(point) }
    }
}

private func runTool(_ path: String, _ arguments: [String]) -> Bool {
    let process = Process()
    process.executableURL = URL(filePath: path)
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { return false }
    process.waitUntilExit()
    return process.terminationStatus == 0
}

/// A frame's decoded pixels and their SHA-256, so PNG metadata never makes equal frames look different.
private struct FramePixels: Sendable {
    let hash: String
    private let size: CGSize
    private let pixels: Data

    init?(contentsOf url: URL) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let pixels = image.dataProvider?.data as Data? else { return nil }
        self.size = CGSize(width: image.width, height: image.height)
        self.pixels = pixels
        var hasher = SHA256()
        hasher.update(data: Data("\(image.width)x\(image.height)".utf8))
        hasher.update(data: pixels)
        hash = hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// True when under 0.05% of the image differs, such as a blinking text cursor.
    func isNearlyIdentical(to other: FramePixels) -> Bool {
        guard size == other.size, pixels.count == other.pixels.count else { return false }
        if hash == other.hash { return true }
        return pixels.withUnsafeBytes { a in
            other.pixels.withUnsafeBytes { b in
                let words = a.count / 4
                let limit = words / 2000
                var different = 0
                for offset in stride(from: 0, to: words * 4, by: 4)
                where a.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
                    != b.loadUnaligned(fromByteOffset: offset, as: UInt32.self) {
                    different += 1
                    if different > limit { return false }
                }
                return true
            }
        }
    }
}

private extension CGRect {
    var area: CGFloat { width * height }
    var center: CGPoint { CGPoint(x: midX, y: midY) }

    func isClose(to other: CGRect) -> Bool {
        abs(minX - other.minX) < 3 && abs(minY - other.minY) < 3
            && abs(width - other.width) < 3 && abs(height - other.height) < 3
    }
}

// MARK: - Accessibility

/// An AXUIElement is an immutable reference to something in another process.
extension AXUIElement: @retroactive @unchecked Sendable {}

/// A sidebar row or tab.
struct NavigationItem: Sendable {
    enum Kind: Sendable { case row, tab }
    let element: AXUIElement
    let label: String
    let kind: Kind
}

struct NavigationMap: Sendable {
    var sidebar: [NavigationItem] = []
    var tabGroups: [[NavigationItem]] = []
}

enum ScrollDirection: Sendable { case up, down }
enum ScrollResult: Sendable { case moved, atEnd, unsupported }

/// Runs accessibility calls off the main thread, because they block while the other app is busy.
/// Each crawled app gets its own, so a slow app cannot hold up the others.
actor AccessibilityDriver {
    enum Selection: Sendable { case selected, stale, failed }

    private var pageActionsAreSwapped = false

    private struct Node {
        let element: AXUIElement
        let role: String
        let subrole: String
        let identifier: String
        let frame: CGRect
        let children: [AXUIElement]
    }

    // MARK: Windows

    func bringToFront(pid: pid_t, raisingWindow: Bool = true) {
        let app = application(pid)
        AXUIElementSetAttributeValue(app, "AXFrontmost" as CFString, kCFBooleanTrue)
        if raisingWindow, let window = window(pid) { AXUIElementPerformAction(window, "AXRaise" as CFString) }
    }

    func windowFrame(pid: pid_t) -> CGRect? {
        window(pid).map { node($0).frame }
    }

    func windowTitle(pid: pid_t) -> String? {
        guard let window = window(pid), let title = string(window, "AXTitle"), !title.isEmpty else { return nil }
        return title
    }

    // MARK: Welcome screens

    /// Presses the button that moves past a welcome sheet. Never one that grants something.
    func dismissWelcome(pid: pid_t) -> Bool {
        guard let window = window(pid) else { return false }
        var sheet: AXUIElement?
        var isWelcomeWindow = false
        walk(window) { node, _ in
            if node.role == "AXSheet" { sheet = node.element; return false }
            if node.role == "AXStaticText", let text = string(node.element, "AXValue") {
                let text = text.replacingOccurrences(of: "’", with: "'")
                if text.hasPrefix("Welcome to") || text.hasPrefix("What's New") { isWelcomeWindow = true }
            }
            return true
        }
        guard sheet != nil || isWelcomeWindow else { return false }

        let safeTitles = ["Continue", "Not Now", "Get Started", "Skip", "Set Up Later", "Later", "Close", "Done", "Cancel"]
        var best: (rank: Int, element: AXUIElement)?
        walk(sheet ?? window) { node, _ in
            guard node.role == "AXButton" else { return true }
            let title = string(node.element, "AXTitle") ?? string(node.element, "AXDescription") ?? ""
            if let rank = safeTitles.firstIndex(of: title), rank < best?.rank ?? .max {
                best = (rank, node.element)
            }
            return false
        }
        guard let best else { return false }
        return AXUIElementPerformAction(best.element, "AXPress" as CFString) == .success
    }

    /// The heading of a sheet that is still open, or nil when there is none.
    func openDialog(pid: pid_t) -> String? {
        guard let window = window(pid),
              let sheet = node(window).children.first(where: { string($0, "AXRole") == "AXSheet" }) else { return nil }
        var heading: String?
        var firstText: String?
        walk(sheet) { node, _ in
            if node.role == "AXHeading", heading == nil { heading = label(of: node.element) }
            if node.role == "AXStaticText", firstText == nil { firstText = label(of: node.element) }
            return true
        }
        return (heading ?? firstText).map { String($0.prefix(80)) } ?? "a dialog"
    }

    // MARK: Navigation

    func discover(pid: pid_t) -> NavigationMap {
        guard let window = window(pid) else { return NavigationMap() }
        let windowFrame = node(window).frame
        var map = NavigationMap()
        var groupOrder: [AXUIElement] = []
        var groups: [AXUIElement: [NavigationItem]] = [:]

        walk(window) { node, context in
            // The sidebar of an Open dialog lists the user's own folders, not app views.
            if node.identifier == "open-panel" || node.role == "AXSheet" { return false }

            if context.inSidebar, isSidebarItem(node, window: windowFrame) {
                if let label = label(of: node.element) {
                    map.sidebar.append(NavigationItem(element: node.element, label: label, kind: .row))
                }
                return false
            }

            if context.inCatalyst, node.role == "AXGroup", isSidebarShaped(node.frame, in: windowFrame) {
                let rows = catalystRows(in: node)
                if rows.count > 1 {
                    map.sidebar += rows
                    return false
                }
            }

            // Radio buttons elsewhere in a window are real settings, and pressing one would change it.
            let isTab = node.role == "AXTab" || node.subrole == "AXTabButton"
                || (node.role == "AXRadioButton" && (context.inToolbar || context.parentRole == "AXTabGroup"
                    // A strip of tabs under the title bar, as in Dictionary.
                    || (context.parentRole == "AXRadioGroup" && context.grandparentRole == "AXWindow")))
            if isTab, let parent = context.parent {
                if bool(node.element, "AXEnabled") != false, let label = label(of: node.element) {
                    if groups[parent] == nil { groupOrder.append(parent) }
                    groups[parent, default: []].append(
                        NavigationItem(element: node.element, label: label, kind: .tab))
                }
                return false
            }
            return true
        }
        map.tabGroups = groupOrder.compactMap { groups[$0] }.filter { $0.count > 1 }
        return map
    }

    /// Mac Catalyst lists have no list role. Each row is a group holding one pressable element of the same size.
    private func catalystRows(in list: Node) -> [NavigationItem] {
        list.children.prefix(200).compactMap { child in
            let cell = node(child)
            guard cell.role == "AXGroup", cell.children.count == 1,
                  cell.frame.width > list.frame.width * 0.7, (20...140).contains(cell.frame.height) else { return nil }
            let row = node(cell.children[0])
            guard ["AXButton", "AXCell", "AXStaticText", "AXGenericElement"].contains(row.role),
                  row.frame == cell.frame, actions(row.element).contains("AXPress"),
                  // The description lists everything in the row. The name comes first.
                  let name = label(of: row.element)?.split(separator: ",").first else { return nil }
            return NavigationItem(element: row.element, label: String(name), kind: .row)
        }
    }

    func select(_ item: NavigationItem, pid: pid_t, allowsClicks: Bool) -> Selection {
        var role: CFTypeRef?
        if AXUIElementCopyAttributeValue(item.element, "AXRole" as CFString, &role) == .invalidUIElement {
            return .stale
        }
        if item.kind == .tab {
            return AXUIElementPerformAction(item.element, "AXPress" as CFString) == .success ? .selected : .failed
        }

        AXUIElementPerformAction(item.element, "AXScrollToVisible" as CFString)
        if AXUIElementSetAttributeValue(item.element, "AXSelected" as CFString, kCFBooleanTrue) == .success,
           bool(item.element, "AXSelected") == true {
            return .selected
        }
        if let container = element(item.element, "AXParent"),
           AXUIElementSetAttributeValue(container, "AXSelectedRows" as CFString, [item.element] as CFArray) == .success,
           bool(item.element, "AXSelected") == true {
            return .selected
        }
        if actions(item.element).contains("AXPress"),
           AXUIElementPerformAction(item.element, "AXPress" as CFString) == .success {
            return .selected
        }
        // A real click needs the app in front, so it is only possible when crawling in the foreground.
        guard allowsClicks else { return .failed }
        return click(item.element, pid: pid) ? .selected : .failed
    }

    private func click(_ element: AXUIElement, pid: pid_t) -> Bool {
        let frame = node(element).frame
        guard let window = window(pid), frame.width > 0, frame.height > 0 else { return false }
        let point = frame.center
        guard node(window).frame.contains(point), ScreenWindow.topmost(at: point)?.pid == pid else { return false }
        for type in [CGEventType.leftMouseDown, .leftMouseUp] {
            CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?
                .post(tap: .cghidEventTap)
            usleep(40_000)
        }
        return true
    }

    // MARK: Scrolling

    /// Scrolls about a page without the cursor, by asking the view itself or moving its scroll bar.
    func scroll(_ direction: ScrollDirection, pid: pid_t) -> ScrollResult {
        guard let window = window(pid), let area = scrollArea(in: window) else { return .unsupported }
        let bar = element(area, "AXVerticalScrollBar")
        func position() -> Double? { bar.flatMap { copy($0, "AXValue") as? Double } }

        let start = position()
        if let start, direction == .down ? start >= 0.999 : start <= 0.001 { return .atEnd }

        // Preferred, because the view knows its real page size. Long lists only estimate their height.
        // Some views have the two actions the wrong way round, so check which way the page went.
        for _ in 0..<2 {
            let goesDown = (direction == .down) != pageActionsAreSwapped
            let action = goesDown ? "AXScrollDownByPage" : "AXScrollUpByPage"
            guard actions(area).contains(action) else { break }
            // At either end of the page a view may report an error here, which only means it did not move.
            let accepted = AXUIElementPerformAction(area, action as CFString) == .success
            guard let start else {
                if accepted { return .moved }
                break
            }
            usleep(300_000)
            guard let now = position() else { return .moved }
            let moved = direction == .down ? now - start : start - now
            if moved > 0.00001 { return .moved }
            pageActionsAreSwapped.toggle()
            if moved < -0.00001, let bar {
                // Undo the step in the wrong direction before trying the other action.
                AXUIElementSetAttributeValue(bar, "AXValue" as CFString, start as CFNumber)
            }
        }

        if let bar, let start {
            let page = node(area)
            let hidden = (page.children.map { node($0).frame.height }.max() ?? 0) - page.frame.height
            if hidden > 1 {
                let step = page.frame.height * 0.8 / hidden
                let target = direction == .down ? min(1, start + step) : max(0, start - step)
                AXUIElementSetAttributeValue(bar, "AXValue" as CFString, target as CFNumber)
                if let now = position(), abs(now - start) > 0.00001 { return .moved }
            }
        }
        return .unsupported
    }

    /// Where to aim wheel events: the main scroll area, or the middle of the content side.
    func scrollTarget(pid: pid_t) -> CGRect? {
        guard let window = window(pid) else { return nil }
        let windowFrame = node(window).frame
        guard windowFrame.width > 0, windowFrame.height > 0 else { return nil }
        if let area = scrollArea(in: window) { return node(area).frame.intersection(windowFrame) }
        return CGRect(x: windowFrame.minX + windowFrame.width * 0.4, y: windowFrame.minY + windowFrame.height * 0.2,
                      width: windowFrame.width * 0.55, height: windowFrame.height * 0.7)
    }

    /// The largest scrollable area outside the sidebar.
    private func scrollArea(in window: AXUIElement) -> AXUIElement? {
        let windowFrame = node(window).frame
        var best: (area: CGFloat, element: AXUIElement)?
        walk(window) { node, context in
            if context.inSidebar { return false }
            let visible = node.frame.intersection(windowFrame)
            guard !visible.isNull, visible.area > windowFrame.area * 0.08 else { return true }
            let scrolls = node.role == "AXScrollArea" || node.role == "AXWebArea"
                || (context.inCatalyst && node.role == "AXGroup" && actions(node.element).contains("AXScrollDownByPage"))
            if scrolls, !isSidebarShaped(node.frame, in: windowFrame), visible.area > best?.area ?? 0 {
                best = (visible.area, node.element)
            }
            return true
        }
        return best?.element
    }

    // MARK: Tree walking

    private struct Context {
        var parent: AXUIElement?
        var parentRole = ""
        var grandparentRole = ""
        var inCatalyst = false
        var inToolbar = false
        var inSidebar = false
    }

    /// Breadth-first, and bounded by size and time because some windows expose huge trees.
    /// `visit` returns whether to continue into the node's children.
    private func walk(_ root: AXUIElement, visit: (Node, Context) -> Bool) {
        let deadline = ContinuousClock.now + .seconds(6)
        let windowFrame = node(root).frame
        var queue: [(AXUIElement, Context)] = [(root, Context())]
        var index = 0
        while index < queue.count, index < 5000, ContinuousClock.now < deadline {
            let (element, context) = queue[index]
            index += 1
            let node = node(element)
            guard visit(node, context) else { continue }
            var next = context
            next.parent = element
            next.grandparentRole = context.parentRole
            next.parentRole = node.role
            next.inCatalyst = context.inCatalyst || node.subrole == "iOSContentGroup"
            next.inToolbar = context.inToolbar || node.role == "AXToolbar"
            next.inSidebar = context.inSidebar
                || (["AXOutline", "AXTable", "AXList", "AXCollection"].contains(node.role)
                    && isSidebarShaped(node.frame, in: windowFrame))
            queue += node.children.prefix(400).map { ($0, next) }
        }
    }

    /// A tall, narrow list against the window's leading edge.
    private func isSidebarShaped(_ frame: CGRect, in window: CGRect) -> Bool {
        frame.width >= 60 && frame.width < window.width * 0.45
            && frame.minX - window.minX < 24 && frame.height > window.height * 0.25
    }

    private func isSidebarItem(_ node: Node, window: CGRect) -> Bool {
        guard node.frame.height >= 12, node.frame.width < window.width * 0.45 else { return false }
        switch node.role {
        case "AXRow", "AXCell": return true
        case "AXButton", "AXGroup", "AXStaticText":
            // Mac Catalyst apps expose sidebar rows as these roles.
            var settable: DarwinBoolean = false
            return AXUIElementIsAttributeSettable(node.element, "AXSelected" as CFString, &settable) == .success
                && settable.boolValue
        default: return false
        }
    }

    /// The element's own name, or the first text inside it.
    private func label(of element: AXUIElement) -> String? {
        var queue = [element]
        var index = 0
        while index < queue.count, index < 40 {
            let current = queue[index]
            index += 1
            for attribute in ["AXTitle", "AXDescription", "AXValue"] {
                if let text = string(current, attribute)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !text.isEmpty { return text }
            }
            queue += node(current).children
        }
        return nil
    }

    // MARK: Attribute access

    private func application(_ pid: pid_t) -> AXUIElement {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1.5)
        return app
    }

    private func window(_ pid: pid_t) -> AXUIElement? {
        let app = application(pid)
        if let window = element(app, "AXFocusedWindow") ?? element(app, "AXMainWindow") {
            // An open sheet counts as the focused window, but the crawl wants the window it belongs to.
            if string(window, "AXRole") == "AXSheet", let parent = element(window, "AXParent") { return parent }
            return window
        }
        var value: CFTypeRef?
        AXUIElementCopyAttributeValue(app, "AXWindows" as CFString, &value)
        return (value as? [AXUIElement])?.max { node($0).frame.area < node($1).frame.area }
    }

    private func node(_ element: AXUIElement) -> Node {
        let names = ["AXRole", "AXSubrole", "AXIdentifier", "AXPosition", "AXSize", "AXChildren"]
        var result: CFArray?
        AXUIElementCopyMultipleAttributeValues(element, names as CFArray, AXCopyMultipleAttributeOptions(), &result)
        let values = result as? [AnyObject] ?? []
        func value(_ index: Int) -> AnyObject? { values.indices.contains(index) ? values[index] : nil }

        // Missing attributes come back as AXValues holding an error, which these calls reject.
        var origin = CGPoint.zero
        var size = CGSize.zero
        if let raw = value(3), CFGetTypeID(raw) == AXValueGetTypeID() {
            AXValueGetValue(raw as! AXValue, .cgPoint, &origin)
        }
        if let raw = value(4), CFGetTypeID(raw) == AXValueGetTypeID() {
            AXValueGetValue(raw as! AXValue, .cgSize, &size)
        }
        return Node(element: element, role: value(0) as? String ?? "", subrole: value(1) as? String ?? "",
                    identifier: value(2) as? String ?? "", frame: CGRect(origin: origin, size: size),
                    children: value(5) as? [AXUIElement] ?? [])
    }

    private func copy(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success ? value : nil
    }

    private func string(_ element: AXUIElement, _ attribute: String) -> String? {
        copy(element, attribute) as? String
    }

    private func bool(_ element: AXUIElement, _ attribute: String) -> Bool? {
        copy(element, attribute) as? Bool
    }

    private func element(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let value = copy(element, attribute), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private func actions(_ element: AXUIElement) -> [String] {
        var names: CFArray?
        AXUIElementCopyActionNames(element, &names)
        return names as? [String] ?? []
    }
}
