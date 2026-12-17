#if DEBUG
import AppKit
import DockCore

/// Real ScreenCaptureKit completion -> shared store -> visible switcher card.
/// Captures only this process's disposable window, without an event tap or prefs.
final class ThumbnailDeliveryCheck: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        Task { @MainActor in
            guard CGPreflightScreenCaptureAccess() else {
                print("UNAVAILABLE: existing screen capture permission required")
                fflush(stdout)
                exit(2)
            }
            let fixture = NSWindow(contentRect: CGRect(x: 80, y: 160, width: 420, height: 280),
                                   styleMask: [.titled], backing: .buffered, defer: false)
            fixture.title = "Controlled thumbnail delivery"
            fixture.isReleasedWhenClosed = false
            fixture.contentView?.wantsLayer = true
            fixture.contentView?.layer?.backgroundColor = NSColor.systemTeal.cgColor
            let minimizedTwin = NSPanel(contentRect: fixture.frame, styleMask: [.titled, .miniaturizable, .nonactivatingPanel], backing: .buffered, defer: false)
            minimizedTwin.title = fixture.title
            minimizedTwin.isReleasedWhenClosed = false
            minimizedTwin.setFrame(fixture.frame, display: false)
            minimizedTwin.orderFrontRegardless()
            minimizedTwin.miniaturize(nil)
            fixture.orderFront(nil)
            try? await Task.sleep(nanoseconds: 750_000_000)
            let service = DockService()
            let info = (CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(fixture.windowNumber)) as? [[String: Any]])?.first
            guard let bounds = info?[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds) else {
                print("UNAVAILABLE: controlled fixture window geometry not reported")
                fflush(stdout)
                exit(2)
            }
            let window = AppWindow(element: AXUIElementCreateApplication(getpid()), key: WindowKey(pid: getpid(), id: 7001),
                                   title: fixture.title, frame: frame,
                                   state: WindowState(id: 7001, minimized: false, canMinimize: false, fullScreen: false))
            let candidate = SwitcherCandidate(window: window, app: .current)
            let deliverToViews = service.images.onUpdate
            var deliveries = 0
            service.images.onUpdate = { key in
                guard Thread.isMainThread else {
                    print("FAIL: actual screenshot completion reached switcher UI on a background thread")
                    fflush(stdout)
                    exit(1)
                }
                if key == window.key { deliveries += 1 }
                deliverToViews?(key)
            }
            let iterations = CommandLine.arguments.contains("--stress") ? 50 : 1
            var result: Int32 = 0
            for iteration in 1...iterations {
                service.switcher.panel.show(candidates: [candidate], selected: candidate.id, screen: NSScreen.main)
                service.switcher.panel.panel.contentView?.layoutSubtreeIfNeeded()
                // This isolated delivery check has no running input service;
                // explicitly request capture for its visible controlled panel.
                service.images.setCaptureDemand(active: true)
                await service.images.refresh([window])?.value
                guard deliveries == iteration, let image = service.images.cache[window.key],
                      Self.contains(image, in: service.switcher.panel.panel.contentView) else {
                    print("FAIL: real screenshot did not reach the visible switcher card")
                    result = 1
                    break
                }
                service.switcher.panel.hide()
                service.images.setCaptureDemand(active: false)
                service.images.clear()
            }
            // A window can disappear from the shareable list for one request
            // as it returns to the desktop. Neither panel should need reopening.
            if result == 0 {
                fixture.orderOut(nil)
                try? await Task.sleep(nanoseconds: 350_000_000)
                service.switcher.panel.show(candidates: [candidate], selected: candidate.id, screen: NSScreen.main)
                service.preview.show(item: DockItem(app: .current, frame: CGRect(x: 400, y: 700, width: 48, height: 48)),
                                     windows: [window], images: service.images)
                service.images.setCaptureDemand(active: true)
                await service.images.refresh([window])?.value
                let missed = service.images.cache[window.key] == nil
                fixture.orderFront(nil)
                for _ in 0..<30 where service.images.cache[window.key] == nil {
                    try? await Task.sleep(nanoseconds: 20_000_000)
                }
                if missed, let image = service.images.cache[window.key],
                   Self.contains(image, in: service.switcher.panel.panel.contentView),
                   Self.contains(image, in: service.preview.panel.contentView) {
                    print("PASS: both panels recovered after a missed screenshot")
                } else {
                    print("FAIL: icon placeholder remained after the window returned")
                    result = 1
                }
                service.preview.hide(animated: false)
                service.switcher.panel.hide()
            }
            service.stop()
            minimizedTwin.close()
            fixture.close()
            if result == 0 { print("PASS: \(deliveries) actual screenshots updated visible cards despite a same-title, same-frame minimized window") }
            fflush(stdout)
            exit(result)
        }
    }

    private static func contains(_ image: NSImage, in view: NSView?) -> Bool {
        guard let view else { return false }
        if let imageView = view as? NSImageView, imageView.image === image { return true }
        return view.subviews.contains { contains(image, in: $0) }
    }
}
#endif
