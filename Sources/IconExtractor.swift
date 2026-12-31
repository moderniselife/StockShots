import AppKit
import ImageIO
import Observation
import UniformTypeIdentifiers

/// Saves the icons and artwork inside macOS: PNGs out of asset catalogs, plus .icns and .pdf files as they are.
@MainActor
@Observable
final class IconExtractor {
    static let shared = IconExtractor()

    enum Phase { case idle, scanning, running, stopping, finished, stopped }

    struct Source: Identifiable, Sendable {
        let path: String
        let name: String
        var isIncluded = true
        var id: String { path }
    }

    nonisolated static let outputRoot = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "Desktop/ExtractedMacIcons", directoryHint: .isDirectory)

    var sources = [
        Source(path: "/System/Applications", name: "Apps"),
        Source(path: "/System/Library/CoreServices", name: "Finder, Dock and system services"),
        Source(path: "/System/Library/PreferencePanes", name: "Preference panes"),
        Source(path: "/System/Library/PrivateFrameworks", name: "Private frameworks"),
    ]
    /// Off, each image is saved once per appearance at its largest size. SF Symbols alone have
    /// up to 264 variants each, so everything together runs to well over 100,000 files.
    var everyVariant = false
    private(set) var phase = Phase.idle
    private(set) var completedFiles = 0
    private(set) var totalFiles = 0
    private(set) var imageCount = 0
    private(set) var currentBundle = ""
    private(set) var problem: String?

    var isRunning: Bool { [.scanning, .running, .stopping].contains(phase) }

    @ObservationIgnored private var task: Task<Void, Never>?

    func start() {
        guard !isRunning else { return }
        completedFiles = 0
        totalFiles = 0
        imageCount = 0
        currentBundle = ""
        problem = nil
        phase = .scanning
        let everyVariant = everyVariant
        let paths = sources.filter(\.isIncluded).map(\.path)
        task = Task { await run(paths, everyVariant: everyVariant) }
    }

    func stop() {
        guard isRunning else { return }
        phase = .stopping
        task?.cancel()
    }

    func revealInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([Self.outputRoot])
    }

    private func run(_ paths: [String], everyVariant: Bool) async {
        do {
            let root = Self.outputRoot
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let scan = Task.detached(priority: .userInitiated) { try ArtworkFile.find(in: paths, output: root) }
            let files = try await withTaskCancellationHandler { try await scan.value } onCancel: { scan.cancel() }
            try Task.checkCancellation()
            totalFiles = files.count
            phase = .running

            try await withThrowingTaskGroup(of: Int.self) { group in
                for (index, file) in files.enumerated() {
                    if index >= 4, let saved = try await group.next() { record(saved) }
                    try Task.checkCancellation()
                    currentBundle = file.bundleName
                    group.addTask(priority: .utility) { try file.extract(everyVariant: everyVariant) }
                }
                for try await saved in group { record(saved) }
            }
            phase = .finished
        } catch is CancellationError {
            phase = .stopped
        } catch {
            problem = error.localizedDescription
            phase = .stopped
        }
        currentBundle = ""
    }

    private func record(_ saved: Int) {
        completedFiles += 1
        imageCount += saved
    }
}

// MARK: - Files

/// One .car, .icns or .pdf file, and where its contents go.
struct ArtworkFile: Sendable {
    let source: URL
    /// A folder for an asset catalog, or a file for anything else.
    let destination: URL
    let bundleName: String

    private static let bundleExtensions: Set<String> =
        ["app", "bundle", "menu", "framework", "prefPane", "appex", "xpc"]

    static func find(in paths: [String], output: URL) throws -> [ArtworkFile] {
        var files: [ArtworkFile] = []
        var seen: Set<String> = []
        var taken: Set<String> = []
        for path in paths {
            guard let enumerator = FileManager.default.enumerator(
                at: URL(filePath: path), includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in enumerator {
                try Task.checkCancellation()
                let type = url.pathExtension.lowercased()
                guard ["car", "icns", "pdf"].contains(type) else { continue }
                // Frameworks reach the same file through several symlinks.
                let source = url.resolvingSymlinksInPath()
                guard seen.insert(source.path).inserted else { continue }

                let bundle = source.pathComponents.last {
                    bundleExtensions.contains(($0 as NSString).pathExtension)
                } ?? "Misc"
                let folder = output.appending(path: bundle, directoryHint: .isDirectory)
                let name = source.deletingPathExtension().lastPathComponent
                // Different bundles can share a name, so number the later ones.
                var destination: URL
                var copy = 1
                repeat {
                    let suffix = copy == 1 ? "" : "-\(copy)"
                    destination = type == "car"
                        ? folder.appending(path: name + suffix, directoryHint: .isDirectory)
                        : folder.appending(path: "RawFiles/\(name)\(suffix).\(type)")
                    copy += 1
                } while !taken.insert(destination.path.lowercased()).inserted
                files.append(ArtworkFile(source: source, destination: destination, bundleName: bundle))
            }
        }
        return files
    }

    /// Returns how many images were saved.
    func extract(everyVariant: Bool) throws -> Int {
        if source.pathExtension.lowercased() == "car" {
            guard let catalog = AssetCatalog(url: source) else { return 0 }
            return !everyVariant && bundleName.hasPrefix("CoreGlyphs")
                ? try catalog.exportSymbols(to: destination)
                : try catalog.export(to: destination, everyVariant: everyVariant)
        }
        let files = FileManager.default
        guard !files.fileExists(atPath: destination.path) else { return 1 }
        try files.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.copyItem(at: source, to: destination)
        return 1
    }
}

// MARK: - Asset catalogs

/// Reads a compiled asset catalog with Apple's private CoreUI framework, which has no public equivalent.
/// Every method is looked up before it is called, so a macOS update can make this find less but not crash on it.
private struct AssetCatalog {
    private let catalog: NSObject

    private static let catalogClass: AnyClass? = {
        dlopen("/System/Library/PrivateFrameworks/CoreUI.framework/CoreUI", RTLD_LAZY)
        return NSClassFromString("CUICatalog")
    }()

    init?(url: URL) {
        let allocate = NSSelectorFromString("alloc")
        let initialize = NSSelectorFromString("initWithURL:error:")
        guard let type = Self.catalogClass,
              let allocMethod = class_getClassMethod(type, allocate),
              let initMethod = class_getInstanceMethod(type, initialize) else { return nil }
        typealias Alloc = @convention(c) (AnyClass, Selector) -> UnsafeMutableRawPointer?
        typealias Init = @convention(c) (UnsafeMutableRawPointer, Selector, NSURL, UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?
        let alloc = unsafeBitCast(method_getImplementation(allocMethod), to: Alloc.self)
        let start = unsafeBitCast(method_getImplementation(initMethod), to: Init.self)
        guard let memory = alloc(type, allocate), let object = start(memory, initialize, url as NSURL, nil),
              let catalog = Unmanaged<AnyObject>.fromOpaque(object).takeRetainedValue() as? NSObject else { return nil }
        self.catalog = catalog
    }

    func export(to folder: URL, everyVariant: Bool) throws -> Int {
        let allNames = NSSelectorFromString("allImageNames")
        let imagesNamed = NSSelectorFromString("imagesWithName:")
        guard catalog.responds(to: allNames), catalog.responds(to: imagesNamed),
              let names = catalog.perform(allNames)?.takeUnretainedValue() as? [String] else { return 0 }

        var saved = 0
        var taken: Set<String> = []
        for name in Set(names).sorted() {
            try Task.checkCancellation()
            try autoreleasepool {
                let images = catalog.perform(imagesNamed, with: name)?.takeUnretainedValue() as? [NSObject] ?? []
                for (appearance, variants) in Dictionary(grouping: images, by: Self.appearance)
                    .sorted(by: { $0.key < $1.key }) {
                    // Largest first. Some entries only describe other images and have no bitmap of their own.
                    for image in variants.sorted(by: { Self.pixelWidth(of: $0) > Self.pixelWidth(of: $1) }) {
                        guard let bitmap = Self.bitmap(of: image) else { continue }
                        if saved == 0 {
                            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                        }
                        let scale = Self.scale(of: image)
                        let stem = name.replacingOccurrences(of: "/", with: "_") + appearance
                            + (scale > 1 ? "@\(Int(scale))x" : "")
                        var file = stem
                        var copy = 2
                        while !taken.insert(file.lowercased()).inserted {
                            file = "\(stem)-\(copy)"
                            copy += 1
                        }
                        if Self.write(bitmap, to: folder.appending(path: "\(file).png")) { saved += 1 }
                        if !everyVariant { break }
                    }
                }
            }
        }
        return saved
    }

    /// Draws each SF Symbol once, large and in the regular weight. Looking up all its stored variants
    /// means searching the whole catalog again for every name, which takes minutes.
    func exportSymbols(to folder: URL) throws -> Int {
        let allNames = NSSelectorFromString("allImageNames")
        guard catalog.responds(to: allNames),
              let names = catalog.perform(allNames)?.takeUnretainedValue() as? [String] else { return 0 }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var saved = 0
        for name in Set(names).sorted() {
            try Task.checkCancellation()
            autoreleasepool {
                guard let bitmap = Self.symbol(named: name),
                      Self.write(bitmap, to: folder.appending(path: "\(name).png")) else { return }
                saved += 1
            }
        }
        return saved
    }

    private static func symbol(named name: String) -> CGImage? {
        guard let image = (NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? internalSymbol(named: name))?
            .withSymbolConfiguration(.init(pointSize: 200, weight: .regular)) else { return nil }
        let size = image.size
        guard let context = CGContext(
            data: nil, width: Int(size.width.rounded(.up)), height: Int(size.height.rounded(.up)),
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        image.draw(in: CGRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }

    /// Symbols that Apple keeps for its own apps.
    private static func internalSymbol(named name: String) -> NSImage? {
        let selector = NSSelectorFromString("imageWithPrivateSystemSymbolName:accessibilityDescription:")
        guard NSImage.responds(to: selector) else { return nil }
        return (NSImage.self as AnyObject).perform(selector, with: name, with: nil)?.takeUnretainedValue() as? NSImage
    }

    private static func bitmap(of image: NSObject) -> CGImage? {
        let selector = NSSelectorFromString("image")
        guard image.responds(to: selector) else { return nil }
        typealias Getter = @convention(c) (AnyObject, Selector) -> Unmanaged<CGImage>?
        return unsafeBitCast(image.method(for: selector), to: Getter.self)(image, selector)?.takeUnretainedValue()
    }

    private static func scale(of image: NSObject) -> CGFloat {
        let selector = NSSelectorFromString("scale")
        guard image.responds(to: selector) else { return 1 }
        typealias Getter = @convention(c) (AnyObject, Selector) -> CGFloat
        return unsafeBitCast(image.method(for: selector), to: Getter.self)(image, selector)
    }

    private static func pixelWidth(of image: NSObject) -> CGFloat {
        let selector = NSSelectorFromString("size")
        guard image.responds(to: selector) else { return 0 }
        typealias Getter = @convention(c) (AnyObject, Selector) -> CGSize
        return unsafeBitCast(image.method(for: selector), to: Getter.self)(image, selector).width * scale(of: image)
    }

    /// "" for the standard look, or a file name suffix such as "-DarkAqua".
    private static func appearance(of image: NSObject) -> String {
        let selector = NSSelectorFromString("appearance")
        guard image.responds(to: selector),
              let name = image.perform(selector)?.takeUnretainedValue() as? String else { return "" }
        let short = name.replacingOccurrences(of: "NSAppearanceName", with: "")
            .replacingOccurrences(of: "ISAppearance", with: "")
        return ["", "System", "Aqua"].contains(short) ? "" : "-\(short)"
    }

    private static func write(_ image: CGImage, to url: URL) -> Bool {
        guard let output = CGImageDestinationCreateWithURL(
            url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(output, image, nil)
        return CGImageDestinationFinalize(output)
    }
}
