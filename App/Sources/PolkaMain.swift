import AppKit

@main
enum Main {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        // NSApplication holds its delegate weakly. Keep the composition root
        // alive for the whole event loop, including optimized Release builds.
        withExtendedLifetime(delegate) { app.run() }
    }
}
