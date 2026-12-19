import AppKit
import ScreenCaptureKit

/// Shared, memory-only image delivery for Dock hover and the window switcher.
/// The injectable boundary is the operating system's async screenshot operation.
final class PreviewImages {
    // The async capture and its callbacks share the UI executor. An enclosing
    // MainActor task alone does not isolate an async nonisolated callee.
    typealias Capture = @MainActor ([AppWindow], @escaping @MainActor () -> Bool,
                                   @escaping @MainActor (WindowKey, NSImage) -> Void) async throws -> Void
    private var storedImages: [WindowKey: NSImage] = [:]
    var cache: [WindowKey: NSImage] { permissionGranted ? storedImages : [:] }
    /// A nil key means all cards need to reread the visible cache.
    var onUpdate: ((WindowKey?) -> Void)?
    private let captureAccess: () -> Bool
    private let sessionAvailable: () -> Bool
    /// Starts a capture and returns its work; the default starts off the main
    /// actor at once, so screenshots need no free main thread to begin.
    private let startCapture: ([AppWindow], @escaping @MainActor () -> Bool,
                                          @escaping @MainActor (WindowKey, NSImage) -> Void) -> Task<Void, Never>
    private let now: () -> TimeInterval
    private struct Observation {
        let minimized: Bool
        let revision: UUID
        let readyAfter: TimeInterval
    }
    private var observations: [WindowKey: Observation] = [:]
    // Used to back off missing background images without expiring good ones.
    private var attempted: [WindowKey: TimeInterval] = [:]
    private struct Request {
        let window: AppWindow
        let background: Bool
        var retry = 0
    }
    private var queued: [Request] = []
    private var delayed: [WindowKey: UUID] = [:]
    private var presentation = 0
    private var activeCapture: UUID?
    private var backgroundBatch = false
    private var captureTask: Task<Void, Never>?
    private static let windowCache = CaptureWindowCache()
    #if DEBUG
    nonisolated(unsafe) static var pipelineRanOnMainThread: Bool?
    #endif
    private var order: [WindowKey] = []
    private var capturedAt: [WindowKey: TimeInterval] = [:]
    private var costs: [WindowKey: Int] = [:]
    private var totalCost = 0
    private let memoryBudget: Int
    private let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
    private var generation = 0
    private var hasConsumers = true
    private var permissionGranted = true
    private var captureDemand = true
    private(set) var sessionSuspended = false
    private var unlockDeadline: TimeInterval?

    init(captureAccess: @escaping () -> Bool = { CGPreflightScreenCaptureAccess() },
         sessionAvailable: @escaping () -> Bool = PreviewImages.isSessionAvailable,
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         memoryBudget: Int = 96 * 1024 * 1024, capture: Capture? = nil) {
        self.memoryBudget = memoryBudget
        self.captureAccess = captureAccess
        self.sessionAvailable = sessionAvailable
        self.now = now
        if let capture {
            startCapture = { windows, isCurrent, publish in
                Task { @MainActor in
                    guard isCurrent() else { return }
                    try? await capture(windows, isCurrent, publish)
                }
            }
        } else {
            startCapture = { windows, isCurrent, publish in
                Task.detached(priority: .userInitiated) { await PreviewImages.captureOffMain(windows, isCurrent: isCurrent, publish: publish) }
            }
        }
        pressure.setEventHandler { [weak self] in
            guard let self else { return }
            self.trim(to: self.totalCost / 2)
        }
        pressure.resume()
    }

    deinit { pressure.cancel() }

    private func trim(to budget: Int) {
        while totalCost > budget, let oldest = order.first {
            let key = order.first(where: { observations[$0]?.minimized != true }) ?? oldest
            discardImage(key)
        }
    }

    private func discardImage(_ key: WindowKey) {
        order.removeAll { $0 == key }
        capturedAt[key] = nil
        totalCost -= costs.removeValue(forKey: key) ?? 0
        if storedImages.removeValue(forKey: key) != nil { onUpdate?(key) }
    }

    // A completed inventory includes retained windows across transient AX failures.
    // Only retire identities the registry has actually forgotten.
    func retireClosedWindows(keeping keys: Set<WindowKey>) {
        let closed = Set(observations.keys).subtracting(keys)
        guard !closed.isEmpty else { return }
        queued.removeAll { closed.contains($0.window.key) }
        Self.windowCache.remove(closed)
        for key in closed {
            delayed[key] = nil
            attempted[key] = nil
            observations[key] = nil
            discardImage(key)
        }
    }

    enum BackgroundEvent { case inventory, focusLost, presentationEnded, wake }

    /// Inventory snapshots are frequent. Only new, restored or long-missing
    /// windows need work, except at explicit refresh points.
    @discardableResult
    func preload(_ windows: [AppWindow], for event: BackgroundEvent) -> Task<Void, Never>? {
        guard hasConsumers, !sessionSuspended, permissionGranted else { return nil }
        let time = now()
        let requests = windows.filter { window in
            let key = window.key
            let previous = observations[key]
            if previous?.minimized != window.state.minimized { return true }
            guard !window.state.minimized else { return false }
            switch event {
            case .focusLost, .wake: return true
            case .presentationEnded: return time - (capturedAt[key] ?? -.infinity) >= 30
            case .inventory:
                return storedImages[key] == nil && delayed[key] == nil &&
                    time - (attempted[key] ?? -.infinity) >= 30
            }
        }
        guard !requests.isEmpty else { return nil }
        return refreshRequests(requests.map { Request(window: $0, background: true) })
    }

    static func isSessionAvailable() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return session["CGSSessionScreenIsLocked"] as? Bool != true &&
            session[kCGSessionOnConsoleKey as String] as? Bool == true
    }

    func suspendForLock() {
        guard !sessionSuspended else { return }
        sessionSuspended = true
        Self.windowCache.removeAll()
        suspendCapture()
    }

    /// A consumer leaving must not erase imagery still used by the other one.
    func updateAvailability(hasConsumers: Bool, captureGranted: Bool) {
        self.hasConsumers = hasConsumers
        guard hasConsumers else {
            if sessionSuspended || unlockDeadline != nil || activeCapture != nil || !observations.isEmpty { clear() }
            return
        }
        guard sessionAvailable() else {
            suspendForLock()
            return
        }
        // The console can return before capture preflight settles. Only a
        // witnessed suspension allows this grace period. Repeated polls must
        // never extend it or expose images while permission is unavailable.
        if sessionSuspended {
            sessionSuspended = false
            if !captureGranted && unlockDeadline == nil { unlockDeadline = now() + 15 }
        }
        if let deadline = unlockDeadline {
            if !captureGranted && now() >= deadline {
                clear()
            } else if !captureGranted {
                if permissionGranted {
                    permissionGranted = false
                    onUpdate?(nil)
                }
                return
            } else {
                unlockDeadline = nil
                permissionGranted = true
                onUpdate?(nil)
                return
            }
        }
        permissionGranted = captureGranted
        if !captureGranted && (activeCapture != nil || !observations.isEmpty) { clear() }
    }

    /// Closing the last panel retires the current presentation. Later inventory
    /// and focus events can still request background captures.
    func setCaptureDemand(active: Bool) {
        guard captureDemand != active else { return }
        captureDemand = active
        if !active {
            presentation += 1
            // A quick switch or a brief hover must not cancel startup preloading.
            queued.removeAll { !$0.background }
            if !backgroundBatch, activeCapture != nil {
                cancelActiveCapture()
                // Defer background work out of the keyboard event callback.
                Task { @MainActor [weak self] in self?.startQueuedCapture() }
            }
        }
    }

    @discardableResult
    func refresh(_ windows: [AppWindow]) -> Task<Void, Never>? {
        refreshRequests(windows.map { Request(window: $0, background: false) })
    }

    @discardableResult
    private func refreshRequests(_ requests: [Request]) -> Task<Void, Never>? {
        updateAvailability(hasConsumers: hasConsumers, captureGranted: captureAccess())
        guard hasConsumers, !sessionSuspended, permissionGranted else { return nil }
        let requests = requests.filter { captureDemand || $0.background }
        guard !requests.isEmpty else { return nil }
        // Observe transitions even while another screenshot is suspended. A
        // visible -> minimized -> visible cycle must also retire the old request.
        let time = now()
        var ready: [Request] = []
        var settling: [Request] = []
        var deadline = time
        let keys = Set(requests.map { $0.window.key })
        queued.removeAll { keys.contains($0.window.key) }
        for request in requests {
            let window = request.window
            delayed[window.key] = nil
            let previous = observations[window.key]
            if previous == nil || previous?.minimized != window.state.minimized {
                observations[window.key] = Observation(minimized: window.state.minimized, revision: UUID(),
                    readyAfter: previous?.minimized == true && !window.state.minimized ? time + 0.6 : time)
            }
            guard let observation = observations[window.key], !observation.minimized else { continue }
            if observation.readyAfter <= time {
                ready.append(request)
            } else if cache[window.key] == nil || request.background {
                settling.append(request)
                deadline = max(deadline, observation.readyAfter)
            }
        }
        schedule(settling, after: deadline - time)
        guard !ready.isEmpty else { return nil }
        guard activeCapture == nil else {
            queued.append(contentsOf: ready)
            return nil
        }
        // Keep background work independent of a presentation being dismissed.
        if ready.contains(where: { !$0.background }) {
            queued.append(contentsOf: ready.filter(\.background))
            ready.removeAll(where: \.background)
        }
        let visible = ready.map(\.window)
        let token = UUID()
        activeCapture = token
        backgroundBatch = ready.allSatisfy(\.background)
        let requestedGeneration = generation
        let revisions = Dictionary(visible.map { ($0.key, observations[$0.key]!.revision) }, uniquingKeysWith: { first, _ in first })
        let current: @MainActor () -> Bool = { self.sessionAvailable() && self.generation == requestedGeneration && self.hasConsumers && self.permissionGranted && self.captureAccess() }
        for window in visible { attempted[window.key] = time }
        let work = startCapture(visible, current) { key, image in
            guard current(), let revision = revisions[key],
                  self.observations[key]?.revision == revision,
                  self.observations[key]?.minimized == false else { return }
            guard image.size.width >= 8, image.size.height >= 8 else { return }
            self.storedImages[key] = image
            self.capturedAt[key] = time
            let cost = Int(image.size.width * image.size.height) * 4
            self.totalCost += cost - (self.costs.updateValue(cost, forKey: key) ?? 0)
            self.order.removeAll { $0 == key }
            self.order.append(key)
            self.trim(to: self.memoryBudget)
            self.onUpdate?(key)
        }
        captureTask = work
        return Task { @MainActor in
            defer {
                if self.activeCapture == token {
                    self.activeCapture = nil
                    self.backgroundBatch = false
                    self.captureTask = nil
                    self.startQueuedCapture()
                }
            }
            // Titles, icons and previous images remain usable on capture failure.
            await work.value
            if current() {
                for (retry, delay) in [0.06, 0.30].enumerated() {
                    let missing = ready.filter { request in
                        let key = request.window.key
                        return request.retry == retry && self.cache[key] == nil &&
                            self.observations[key]?.revision == revisions[key] &&
                            !self.queued.contains(where: { $0.window.key == key })
                    }
                    self.schedule(missing.map { Request(window: $0.window, background: $0.background, retry: retry + 1) }, after: delay)
                }
            }
            // A permission change during capture also clears existing images.
            if self.activeCapture == token {
                self.updateAvailability(hasConsumers: self.hasConsumers, captureGranted: self.captureAccess())
            }
        }
    }

    // A newer inventory, minimization or end of demand supersedes the delay.
    // Group windows so recovery still uses a single shareable-window listing.
    private func schedule(_ requests: [Request], after delay: TimeInterval) {
        guard !requests.isEmpty else { return }
        let token = UUID()
        let scheduledPresentation = presentation
        for request in requests { delayed[request.window.key] = token }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self else { return }
            let pending = requests.filter { request in
                let key = request.window.key
                guard self.delayed[key] == token else { return false }
                self.delayed[key] = nil
                return (request.background || self.presentation == scheduledPresentation) &&
                    (request.retry == 0 || self.cache[key] == nil)
            }
            if !pending.isEmpty { self.refreshRequests(pending) }
        }
    }

    // Retire callbacks from captures interrupted by locking, without losing the
    // last usable image (minimized windows cannot be recaptured after unlocking).
    private func suspendCapture() {
        delayed.removeAll()
        queued.removeAll()
        cancelActiveCapture()
    }

    private func startQueuedCapture() {
        guard activeCapture == nil, !queued.isEmpty else { return }
        let next = queued
        queued = []
        refreshRequests(next)
    }

    private func cancelActiveCapture() {
        generation += 1
        activeCapture = nil
        backgroundBatch = false
        captureTask?.cancel()
        captureTask = nil
    }

    func clear() {
        sessionSuspended = false
        unlockDeadline = nil
        suspendCapture()
        Self.windowCache.removeAll()
        storedImages.removeAll()
        observations.removeAll()
        attempted.removeAll()
        order.removeAll()
        costs.removeAll()
        totalCost = 0
        capturedAt.removeAll()
        onUpdate?(nil)
    }

    /// Listing, matching and screenshot submission run off the main actor, so a
    /// busy main thread (building cards) cannot push screenshots past the reveal.
    /// Only delivering a finished image returns to the main actor.
    @concurrent private static func captureOffMain(_ windows: [AppWindow], isCurrent: @escaping @MainActor () -> Bool,
                                                   publish: @escaping @MainActor (WindowKey, NSImage) -> Void) async {
        #if DEBUG
        pipelineRanOnMainThread = pthread_main_np() != 0
        #endif
        // A window matched before is reused while its live geometry is
        // unchanged, which skips listing every shareable window.
        var known: [(AppWindow, SCWindow)] = []
        var unresolved: [AppWindow] = []
        for window in windows {
            if let scWindow = windowCache.window(for: window.key), isReusable(scWindow, for: window) {
                known.append((window, scWindow))
            } else { unresolved.append(window) }
        }
        guard !Task.isCancelled, CGPreflightScreenCaptureAccess() else { return }
        enum Step { case listed(SCShareableContent?), captured(AppWindow, CGWindowID, CGImage?) }
        let pending = unresolved
        await withTaskGroup(of: Step.self) { group in
            // Listing runs alongside screenshots of already known windows.
            if !pending.isEmpty {
                group.addTask { .listed(try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)) }
            }
            var inFlight = 0
            func submit(_ window: AppWindow, _ scWindow: SCWindow) {
                let filter = SCContentFilter(desktopIndependentWindow: scWindow)
                let size = filter.contentRect.size
                guard size.width > 0, size.height > 0 else { return }
                let scale = min(500 / size.width, 400 / size.height)
                let configuration = SCStreamConfiguration()
                // Fit both dimensions together. A fixed width with a capped height
                // leaves a padded canvas around portrait windows in ScreenCaptureKit.
                configuration.width = max(1, Int((size.width * scale).rounded()))
                configuration.height = max(1, Int((size.height * scale).rounded()))
                configuration.showsCursor = false
                configuration.ignoreShadowsSingleWindow = true
                let id = scWindow.windowID
                inFlight += 1
                group.addTask { .captured(window, id, try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)) }
            }
            // Bound startup and wake bursts even with many open windows.
            var remaining = known
            func fillSlots() {
                while inFlight < 4, let (window, scWindow) = remaining.popLast() {
                    submit(window, scWindow)
                }
            }
            fillSlots()
            while let step = await group.next() {
                guard !Task.isCancelled else { group.cancelAll(); return }
                guard case let .captured(window, id, image) = step else {
                    if case let .listed(content?) = step {
                        for (window, scWindow) in match(pending, in: content) {
                            windowCache.store(scWindow, for: window.key)
                            remaining.append((window, scWindow))
                        }
                    }
                    fillSlots()
                    continue
                }
                inFlight -= 1
                fillSlots()
                // The inventory and SCWindow are snapshots. Re-read live state after
                // the await so a minimize animation cannot overwrite the good image.
                guard let image, isUsable(image), isStableOnScreen(window, id: id) else { continue }
                let picture = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
                guard await deliver(window.key, picture, isCurrent: isCurrent, publish: publish) else { group.cancelAll(); return }
            }
        }
    }

    // An otherwise stable window can briefly return a completely transparent
    // surface. Sample alpha only, so legitimate black content is preserved.
    static func isUsable(_ image: CGImage) -> Bool {
        guard image.width >= 8, image.height >= 8 else { return false }
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return true
        default: break
        }
        guard let context = CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let data = context.data else { return true }
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: 16, height: 16))
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        return stride(from: 3, to: 1024, by: 4).contains { bytes[$0] > 0 }
    }

    @MainActor private static func deliver(_ key: WindowKey, _ image: NSImage, isCurrent: @MainActor () -> Bool,
                                           publish: @MainActor (WindowKey, NSImage) -> Void) -> Bool {
        guard isCurrent() else { return false }
        publish(key, image)
        return true
    }

    private static func isReusable(_ scWindow: SCWindow, for window: AppWindow) -> Bool {
        scWindow.owningApplication?.processID == window.key.pid &&
            abs(scWindow.frame.minX - window.frame.minX) < 8 && abs(scWindow.frame.minY - window.frame.minY) < 8 &&
            abs(scWindow.frame.width - window.frame.width) < 8 && abs(scWindow.frame.height - window.frame.height) < 8 &&
            isStableOnScreen(window, id: scWindow.windowID)
    }

    private static func match(_ windows: [AppWindow], in content: SCShareableContent) -> [(AppWindow, SCWindow)] {
        let windowInfo = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let transparent = Set(windowInfo.compactMap { info -> CGWindowID? in
            guard (info[kCGWindowAlpha as String] as? Double) == 0 else { return nil }
            return info[kCGWindowNumber as String] as? CGWindowID
        })
        var used = Set<CGWindowID>()
        var result: [(AppWindow, SCWindow)] = []
        for window in windows {
            let candidates = content.windows.filter {
                $0.owningApplication?.processID == window.key.pid && !used.contains($0.windowID) && !transparent.contains($0.windowID)
            }
            // Offscreen records can retain the same title and frame as a live
            // window. Remove those before deciding whether a match is unique.
            let matches = candidates.filter {
                abs($0.frame.minX - window.frame.minX) < 8 && abs($0.frame.minY - window.frame.minY) < 8 &&
                abs($0.frame.width - window.frame.width) < 8 && abs($0.frame.height - window.frame.height) < 8 &&
                isStableOnScreen(window, id: $0.windowID)
            }
            let exact = matches.filter { $0.title == window.title }
            let appName = NSRunningApplication(processIdentifier: window.key.pid)?.localizedName ?? ""
            let normalized = matches.filter {
                !($0.title ?? "").isEmpty && normalizedTitle($0.title ?? "", appName: appName) == normalizedTitle(window.title, appName: appName)
            }
            guard let capturedWindow = exact.count == 1 ? exact.first :
                    (normalized.count == 1 ? normalized.first : (matches.count == 1 ? matches.first : nil)) else { continue }
            used.insert(capturedWindow.windowID)
            result.append((window, capturedWindow))
        }
        return result
    }

    private static func isStableOnScreen(_ window: AppWindow, id: CGWindowID) -> Bool {
        guard (AX.value(window.element, kAXMinimizedAttribute) as Bool?) != true,
              let info = (CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]])?.first,
              info[kCGWindowIsOnscreen as String] as? Bool == true,
              let alpha = info[kCGWindowAlpha as String] as? Double, alpha > 0,
              let bounds = info[kCGWindowBounds as String] as? NSDictionary,
              let frame = CGRect(dictionaryRepresentation: bounds) else { return false }
        return abs(frame.minX - window.frame.minX) < 8 && abs(frame.minY - window.frame.minY) < 8 &&
            abs(frame.width - window.frame.width) < 8 && abs(frame.height - window.frame.height) < 8
    }

    private static func normalizedTitle(_ title: String, appName: String) -> String {
        var title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        for name in Set([appName, "Google Chrome", "Chrome", "Chromium"]) where !name.isEmpty {
            for separator in [" - ", " — ", " – "] {
                let suffix = separator + name
                if title.hasSuffix(suffix) { title = String(title.dropLast(suffix.count)) }
            }
        }
        return title.precomposedStringWithCanonicalMapping
    }
}

/// Window identities resolved by an earlier listing. Accessed from concurrent
/// capture tasks, so guarded by a lock.
private final class CaptureWindowCache: @unchecked Sendable {
    private let lock = NSLock()
    private var windows: [WindowKey: SCWindow] = [:]
    func window(for key: WindowKey) -> SCWindow? { lock.withLock { windows[key] } }
    func store(_ window: SCWindow, for key: WindowKey) {
        lock.withLock {
            windows[key] = window
            if windows.count > 256 { windows.removeAll() }
        }
    }
    func remove(_ keys: Set<WindowKey>) {
        lock.withLock { for key in keys { windows[key] = nil } }
    }
    func removeAll() { lock.withLock { windows.removeAll() } }
}
