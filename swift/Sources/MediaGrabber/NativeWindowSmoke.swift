#if DEBUG
import AppKit
import Darwin

/// Hosted debug-only verification of the actual application's own window.
/// Never captures the desktop or launches a backend worker.
@MainActor
enum NativeWindowSmoke {
    private static var started = false

    static func runIfRequested() async {
        guard !started, CommandLine.arguments == [CommandLine.arguments[0], "--native-window-smoke"],
              let output = ProcessInfo.processInfo.environment["MEDIAGRABBER_SMOKE_OUTPUT"],
              output.hasPrefix("/") else { return }
        started = true
        do {
            let window = try await visibleWindow()
            let destination = URL(fileURLWithPath: output, isDirectory: true)
            for (appearanceName, label) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
                guard let appearance = NSAppearance(named: appearanceName) else { throw Failure.appearance }
                window.appearance = appearance
                for (width, height) in [(900, 650), (1180, 820)] {
                    window.setContentSize(NSSize(width: width, height: height))
                    try await Task.sleep(nanoseconds: 350_000_000)
                    guard window.isVisible, let view = window.contentView else { throw Failure.window }
                    view.layoutSubtreeIfNeeded()
                    view.displayIfNeeded()
                    let bounds = view.bounds
                    guard bounds.width >= 850, bounds.height >= 550,
                          view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == appearanceName,
                          let bitmap = view.bitmapImageRepForCachingDisplay(in: bounds) else {
                        throw Failure.geometry
                    }
                    view.cacheDisplay(in: bounds, to: bitmap)
                    guard let png = bitmap.representation(using: .png, properties: [:]) else { throw Failure.image }
                    let filename = "\(label)-\(width)x\(height).png"
                    try png.write(to: destination.appendingPathComponent(filename), options: .atomic)
                    print("NATIVE_WINDOW \(filename) actual=\(Int(bounds.width))x\(Int(bounds.height)) pixels=\(bitmap.pixelsWide)x\(bitmap.pixelsHigh)")
                }
            }
            fflush(stdout)
            NSApplication.shared.terminate(nil)
        } catch {
            // Do not serialize raw filesystem errors or environment paths.
            fputs("MediaGrabber native window smoke failed: \((error as? Failure)?.rawValue ?? "output")\n", stderr)
            exit(EXIT_FAILURE)
        }
    }

    private static func visibleWindow() async throws -> NSWindow {
        for _ in 0..<100 {
            if let window = NSApplication.shared.windows.first(where: {
                $0.title == "MediaGrabber" && $0.isVisible && $0.screen != nil && $0.contentView != nil
            }) { return window }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw Failure.window
    }

    private enum Failure: String, Error { case window, geometry, appearance, image }
}
#endif
