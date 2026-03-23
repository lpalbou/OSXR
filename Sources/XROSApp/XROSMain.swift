import AppKit

@main
@MainActor
struct XROSMain {
    static func main() {
        let application = NSApplication.shared
        let delegate = AppController()
        application.setActivationPolicy(.accessory)
        application.delegate = delegate
        application.run()
    }
}
