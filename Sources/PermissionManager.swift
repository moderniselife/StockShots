import AppKit
import ApplicationServices
import Observation

/// Tracks the privacy permissions the crawler needs and polls until they are granted.
@MainActor
@Observable
final class PermissionManager {
    enum Pane: String {
        case accessibility = "Privacy_Accessibility"
        case screenRecording = "Privacy_ScreenCapture"
        case automation = "Privacy_Automation"
    }

    private(set) var accessibility = false
    private(set) var screenRecording = false

    var canCrawl: Bool { accessibility && screenRecording }

    /// Refreshes once a second until both permissions are granted, then returns.
    func pollUntilGranted() async {
        refresh()
        while !canCrawl && !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
            refresh()
        }
    }

    func refresh() {
        let ax = AXIsProcessTrusted()
        let screen = CGPreflightScreenCaptureAccess() || Self.canReadOtherWindowTitles()
        if ax != accessibility { accessibility = ax }
        if screen != screenRecording { screenRecording = screen }
    }

    /// Registers the app in the Accessibility list and shows the system prompt.
    func requestAccessibility() {
        // The literal value of kAXTrustedCheckOptionPrompt, which Swift 6 rejects as a mutable global.
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(options) { openSettings(.accessibility) }
        refresh()
    }

    /// Registers the app in the Screen & System Audio Recording list.
    func requestScreenRecording() {
        if !CGRequestScreenCaptureAccess() { openSettings(.screenRecording) }
        refresh()
    }

    func openSettings(_ pane: Pane) {
        let url = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(pane.rawValue)"
        if let url = URL(string: url) { NSWorkspace.shared.open(url) }
    }

    /// macOS applies some grants only to a fresh process.
    func relaunch() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, error in
            guard error == nil else { return }
            Task { @MainActor in NSApp.terminate(nil) }
        }
    }

    /// CGPreflightScreenCaptureAccess can keep a stale "no" for the life of the process.
    /// Titles of other apps' windows are only readable with the permission, so they are a live check.
    private static func canReadOtherWindowTitles() -> Bool {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        let ownPID = ProcessInfo.processInfo.processIdentifier
        return list.contains { info in
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID,
                  info[kCGWindowLayer as String] as? Int == 0,
                  let title = info[kCGWindowName as String] as? String else { return false }
            return !title.isEmpty
        }
    }
}
