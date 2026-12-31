import SwiftUI

@main
struct StockShotsApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var permissions = PermissionManager()
    @State private var engine = CrawlerEngine.shared

    var body: some Scene {
        Window("StockShots", id: "main") {
            ContentView()
                .environment(permissions)
                .environment(engine)
                .frame(minWidth: 940, minHeight: 620)
        }
        .defaultSize(width: 1180, height: 780)
        .commands {
            CommandMenu("Crawl") {
                Button("Start") { engine.start() }
                    .keyboardShortcut("r")
                    .disabled(engine.isRunning || !permissions.canCrawl || engine.selectedCount == 0)
                Button(engine.isPaused ? "Resume" : "Pause") { engine.togglePause() }
                    .keyboardShortcut("p", modifiers: [.command, .shift])
                    .disabled(!engine.isRunning)
                Button("Stop") { engine.stop() }
                    .keyboardShortcut(".")
                    .disabled(!engine.isRunning)
                Divider()
                Button("Reveal Screenshots in Finder") { engine.revealInFinder() }
            }
        }

        Window("Extract Icons", id: "icons") {
            IconExtractorView()
                .environment(IconExtractor.shared)
        }
        .windowResizability(.contentSize)
        .keyboardShortcut("i", modifiers: [.command, .shift])
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Quitting mid-crawl must not leave the Mac in the wrong appearance.
    func applicationWillTerminate(_ notification: Notification) {
        CrawlerEngine.shared.restoreSystemState()
    }
}
