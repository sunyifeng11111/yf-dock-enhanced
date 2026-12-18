#if DEBUG
import AppKit
import DockCore

/// Exercises real preference storage and image delivery at the OS capture boundary.
/// No user window is read, moved, captured or activated by this check.
@MainActor
func checkPreviewSettings() async -> Int32 {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.accessory)
    var failures = 0
    var checks = 0
    func require(_ value: Bool, _ message: String) {
        checks += 1
        if !value { failures += 1 }
        print("\(value ? "PASS" : "FAIL"): \(message)")
    }
    let suite = "dev.yifeng.DockEnhanced.check.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let fresh = SettingsModel(defaults: defaults)
    require(fresh.switcherEnabled && fresh.previewEnabled && fresh.clickEnabled, "new installations enable all three independent features")
    require(fresh.shakeEnabled, "window shake is enabled independently on first launch")
    defaults.set(false, forKey: "enabled")
    defaults.set(true, forKey: "previewEnabled")
    let settings = SettingsModel(defaults: defaults)
    require(settings.switcherEnabled && settings.previewEnabled && !settings.clickEnabled,
            "upgrade enables the new switcher while preserving explicit and legacy Dock choices")
    settings.switcherEnabled = false
    settings.previewEnabled = false
    settings.clickEnabled = true
    settings.shakeEnabled = false
    let reopened = SettingsModel(defaults: defaults)
    require(!reopened.switcherEnabled && !reopened.previewEnabled && reopened.clickEnabled,
            "explicit feature choices survive reopening settings")
    require(!reopened.shakeEnabled, "the independent window shake choice survives reopening")
    reopened.clickEnabled = false
    reopened.shakeEnabled = true
    require(reopened.anyFeatureEnabled, "shake alone keeps the application feature state enabled")
    reopened.clickEnabled = true
    defaults.synchronize()
    let restartedProcess = Process()
    restartedProcess.executableURL = Bundle.main.executableURL
    restartedProcess.arguments = ["--check-preference-restart", suite, "false", "true", "false"]
    do {
        try restartedProcess.run()
        restartedProcess.waitUntilExit()
        require(restartedProcess.terminationStatus == 0, "a separate application process retains the explicit disabled switcher and Dock choices")
    } catch { require(false, "a separate application process could verify saved feature choices") }
    reopened.switcherEnabled = true
    reopened.running = true
    require(reopened.switcherStatus == L("需要辅助功能权限 · 系统 Command+Tab 仍可用"), "a running Dock service does not imply switcher control permission")
    reopened.accessibilityGranted = true
    reopened.switcherAvailable = true
    require(reopened.switcherStatus == L("增强可用 · 图标和标题可用（未授权屏幕录制）"), "missing image permission leaves window switching available")
    reopened.captureGranted = true
    require(reopened.switcherStatus == L("增强可用 · 窗口缩略图已启用"), "settings distinguishes full enhancement from icon-only switching")
    let sample = AppWindow(element: AXUIElementCreateApplication(getpid()), key: WindowKey(pid: getpid(), id: 501),
                           title: "Controlled image", frame: CGRect(x: 0, y: 0, width: 400, height: 300),
                           state: WindowState(id: 501, minimized: false, canMinimize: true, fullScreen: false))
    let picture = NSImage(size: NSSize(width: 40, height: 30))
    let panel = WindowSwitcherPanel()
    let candidate = SwitcherCandidate(window: sample, app: .current)
    panel.prepareContent(candidates: [candidate], screen: NSScreen.main)
    panel.updatePreviewImage(picture, for: candidate.id)
    func containsPicture(_ view: NSView?) -> Bool {
        guard let view else { return false }
        return (view as? NSImageView)?.image === picture || view.subviews.contains { containsPicture($0) }
    }
    require(containsPicture(panel.panel.contentView), "controlled hidden content initially holds its thumbnail")
    panel.hide()
    panel.clearPreviewImages()
    require(!containsPicture(panel.panel.contentView), "hiding then revoking image access releases thumbnails from hidden views")
    panel.prepareContent(candidates: [candidate], screen: NSScreen.main)
    require(!containsPicture(panel.panel.contentView), "reopening after image revocation cannot reuse a retired thumbnail")
    panel.hide()
    let images = PreviewImages(captureAccess: { true }, capture: { windows, _, publish in
        for window in windows { publish(window.key, picture) }
    })
    let pendingImage = images.refresh([sample])
    require(images.cache.isEmpty, "selection can begin with title and icon before capture finishes")
    await pendingImage?.value
    require(images.cache[sample.key] === picture, "completed capture makes the image available without rebuilding a window")
    let minimized = AppWindow(element: sample.element, key: sample.key, title: sample.title, frame: sample.frame,
                              state: WindowState(id: 501, minimized: true, canMinimize: true, fullScreen: false))
    await images.refresh([minimized])?.value
    require(images.cache[minimized.key] === picture, "minimized windows retain the last available image")
    var demandCaptures = 0
    let demandGate = ControlledImageCapture()
    let demandImages = PreviewImages(captureAccess: { true }, capture: { windows, current, publish in
        demandCaptures += 1
        try await demandGate.capture(windows, current: current, publish: publish)
    })
    demandImages.setCaptureDemand(active: false)
    require(demandImages.refresh([sample]) == nil && demandCaptures == 0,
            "idle panels never request a screenshot even with recording permission")
    demandImages.setCaptureDemand(active: true)
    let queuedRequest = demandImages.refresh([sample])
    demandImages.setCaptureDemand(active: false)
    await queuedRequest?.value
    require(demandCaptures == 0, "closing before the queued task runs never reaches the screenshot API")
    demandImages.setCaptureDemand(active: true)
    let initialDemand = demandImages.refresh([sample])
    await demandGate.waitUntilRequested()
    demandGate.finish(key: sample.key, image: picture)
    await initialDemand?.value
    let retiredDemand = demandImages.refresh([sample])
    await demandGate.waitUntilRequested()
    demandImages.setCaptureDemand(active: false)
    require(demandImages.cache[sample.key] === picture && demandImages.refresh([sample]) == nil,
            "hiding the last panel retains its thumbnail while preventing further capture")
    demandImages.setCaptureDemand(active: true)
    demandGate.finish(key: sample.key, image: NSImage(size: NSSize(width: 30, height: 20)))
    await retiredDemand?.value
    require(demandImages.cache[sample.key] === picture, "reopening a panel cannot revive a screenshot retired when it closed")
    let resumedDemand = demandImages.refresh([sample])
    await demandGate.waitUntilRequested()
    let freshPicture = NSImage(size: NSSize(width: 40, height: 30))
    demandGate.finish(key: sample.key, image: freshPicture)
    await resumedDemand?.value
    require(demandImages.cache[sample.key] === freshPicture, "reopening permits a fresh screenshot again")
    demandImages.setCaptureDemand(active: false)
    demandImages.updateAvailability(hasConsumers: true, captureGranted: false)
    require(demandImages.cache.isEmpty, "explicit permission revocation still clears images while capture is idle")
    // Reproduce a screenshot that starts while visible and completes after a
    // later inventory has observed the window being minimized.
    let animationGate = ControlledImageCapture()
    let animationImages = PreviewImages(captureAccess: { true }, capture: animationGate.capture)
    let stableRequest = animationImages.refresh([sample])
    await animationGate.waitUntilRequested()
    animationGate.finish(key: sample.key, image: picture)
    await stableRequest?.value
    let animationFrame = NSImage(size: NSSize(width: 40, height: 30))
    let shrinkingRequest = animationImages.refresh([sample])
    await animationGate.waitUntilRequested()
    _ = animationImages.refresh([minimized])
    animationGate.finish(key: sample.key, image: animationFrame)
    await shrinkingRequest?.value
    require(animationImages.cache[sample.key] === picture,
            "a screenshot completing after minimization cannot replace the stable thumbnail with an animation frame")
    var captureTime: TimeInterval = 10
    let restoreGate = ControlledImageCapture()
    let restoreImages = PreviewImages(captureAccess: { true }, now: { captureTime }, capture: restoreGate.capture)
    let beforeRestore = restoreImages.refresh([sample])
    await restoreGate.waitUntilRequested()
    _ = restoreImages.refresh([minimized])
    require(restoreImages.refresh([sample]) == nil, "restoring a window waits for its animation to settle")
    restoreGate.finish(key: sample.key, image: animationFrame)
    await beforeRestore?.value
    require(restoreImages.cache.isEmpty, "a minimize/restore cycle rejects the old screenshot even though the window is visible again")
    captureTime += 0.5
    require(restoreImages.refresh([sample]) == nil, "capture remains deferred during the restore animation")
    captureTime += 0.2
    let afterRestore = restoreImages.refresh([sample])
    require(afterRestore != nil, "settled windows can refresh their thumbnail again")
    if let afterRestore {
        await restoreGate.waitUntilRequested()
        restoreGate.finish(key: sample.key, image: picture)
        await afterRestore.value
    }
    require(restoreImages.cache[sample.key] === picture, "a fresh stable screenshot replaces the placeholder after restoration")
    var sessionActive = true
    var sessionPermission = true
    var sessionTime: TimeInterval = 0
    var sessionCaptures = 0
    let sessionImages = PreviewImages(captureAccess: { sessionPermission }, sessionAvailable: { sessionActive }, now: { sessionTime }, capture: { windows, _, publish in
        sessionCaptures += 1
        for window in windows { publish(window.key, picture) }
    })
    await sessionImages.refresh([sample])?.value
    sessionActive = false
    sessionPermission = false
    sessionImages.updateAvailability(hasConsumers: true, captureGranted: false)
    await sessionImages.refresh([minimized])?.value
    require(sessionImages.cache[sample.key] === picture, "locking with temporarily unavailable capture retains the thumbnail")
    sessionActive = true
    // The console can return before the first successful capture preflight.
    sessionImages.updateAvailability(hasConsumers: true, captureGranted: false)
    sessionTime += 0.3
    await sessionImages.refresh([sample])?.value
    require(sessionImages.cache.isEmpty && sessionCaptures == 1, "no thumbnail is shown or captured while unlock permission is unresolved")
    sessionPermission = true
    sessionImages.updateAvailability(hasConsumers: true, captureGranted: true)
    await sessionImages.refresh([minimized])?.value
    require(sessionImages.cache[sample.key] === picture, "unlocking preserves thumbnails for minimized windows that cannot be recaptured")
    sessionActive = false
    sessionImages.updateAvailability(hasConsumers: true, captureGranted: true)
    sessionActive = true
    sessionPermission = false
    await sessionImages.refresh([sample])?.value
    sessionTime += 5
    sessionImages.updateAvailability(hasConsumers: true, captureGranted: false)
    sessionPermission = true
    sessionImages.updateAvailability(hasConsumers: true, captureGranted: true)
    require(sessionImages.cache.isEmpty, "persistent denial after unlock discards previous images even if access returns later")
    await sessionImages.refresh([sample])?.value
    sessionActive = false
    sessionImages.updateAvailability(hasConsumers: true, captureGranted: false)
    sessionActive = true
    sessionImages.updateAvailability(hasConsumers: true, captureGranted: true)
    require(sessionImages.cache[sample.key] === picture, "immediate unlock preserves the previous image without another capture")
    sessionActive = false
    sessionImages.updateAvailability(hasConsumers: true, captureGranted: false)
    sessionActive = true
    sessionImages.updateAvailability(hasConsumers: true, captureGranted: false)
    sessionImages.updateAvailability(hasConsumers: false, captureGranted: false)
    sessionImages.updateAvailability(hasConsumers: true, captureGranted: true)
    require(sessionImages.cache.isEmpty, "disabling both panels during unlock permanently clears hidden images")
    var captureAllowed = true
    let gate = ControlledImageCapture()
    let revocable = PreviewImages(captureAccess: { captureAllowed }, capture: gate.capture)
    let oldRequest = revocable.refresh([sample])
    await gate.waitUntilRequested()
    captureAllowed = false
    revocable.updateAvailability(hasConsumers: true, captureGranted: false)
    gate.finish(key: sample.key, image: picture)
    await oldRequest?.value
    require(revocable.cache.isEmpty, "permission revocation discards an in-flight image instead of retaining it")
    let blocked = revocable.refresh([sample])
    require(blocked == nil && revocable.cache.isEmpty, "without recording permission switching has only icon and title imagery")
    captureAllowed = true
    revocable.updateAvailability(hasConsumers: true, captureGranted: true)
    let newRequest = revocable.refresh([sample])
    await gate.waitUntilRequested()
    gate.finish(key: sample.key, image: picture)
    await newRequest?.value
    require(revocable.cache[sample.key] === picture, "granting image access again permits fresh async imagery")
    captureAllowed = false
    revocable.updateAvailability(hasConsumers: true, captureGranted: false)
    require(revocable.cache.isEmpty, "revocation clears already displayed cache immediately")
    let many = (1...80).map { index in
        AppWindow(element: sample.element, key: WindowKey(pid: getpid(), id: index), title: "Controlled", frame: sample.frame,
                  state: WindowState(id: index, minimized: false, canMinimize: true, fullScreen: false))
    }
    await images.refresh(many)?.value
    require(images.cache.count == 64 && images.cache[many.last!.key] === picture && images.cache[many.first!.key] == nil,
            "many windows keep recent images within the 64-image memory bound")
    images.updateAvailability(hasConsumers: false, captureGranted: true)
    require(images.cache.isEmpty && images.refresh([sample]) == nil, "no image consumers clears retained imagery and prevents new capture")
    func pause(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
    var clock: TimeInterval = 100
    let freshGate = ControlledImageCapture()
    let freshImages = PreviewImages(captureAccess: { true }, now: { clock }, capture: freshGate.capture)
    let olderRequest = freshImages.refresh([sample])
    await freshGate.waitUntilRequested()
    clock = 101
    let presentedAt = freshImages.currentTime
    require(!freshImages.hasFreshImages(for: [sample], since: presentedAt),
            "an in-flight screenshot requested before a presentation is not current for it")
    require(freshImages.refresh([sample]) == nil, "a presentation's request during an in-flight screenshot is queued")
    freshGate.finish(key: sample.key, image: picture)
    await olderRequest?.value
    require(freshImages.cache[sample.key] === picture && !freshImages.hasFreshImages(for: [sample], since: presentedAt),
            "the older screenshot alone does not release the newer presentation")
    await freshGate.waitUntilRequested()
    let currentPicture = NSImage(size: NSSize(width: 40, height: 30))
    freshGate.finish(key: sample.key, image: currentPicture)
    await pause(0.02)
    require(freshImages.cache[sample.key] === currentPicture && freshImages.hasFreshImages(for: [sample], since: presentedAt),
            "the queued follow-up delivers a current screenshot and releases the presentation")
    require(freshImages.hasFreshImages(for: [minimized], since: clock + 10), "minimized windows never hold a presentation")
    freshImages.setCaptureDemand(active: false)
    require(freshImages.hasFreshImages(for: [sample], since: clock + 10), "without capture demand nothing holds a presentation")
    let failingImages = PreviewImages(captureAccess: { true }, now: { clock }, capture: { _, _, _ in throw CancellationError() })
    let failedAt = failingImages.currentTime
    await failingImages.refresh([sample])?.value
    require(failingImages.hasFreshImages(for: [sample], since: failedAt), "a failed screenshot releases the presentation instead of holding it")

    let second = AppWindow(element: sample.element, key: WindowKey(pid: getpid(), id: 502), title: "Controlled second", frame: sample.frame,
                           state: WindowState(id: 502, minimized: false, canMinimize: true, fullScreen: false))
    var attempts: [[WindowKey]] = []
    let recovery = PreviewImages(captureAccess: { true }, capture: { windows, _, publish in
        attempts.append(windows.map(\.key))
        for window in windows where window.key == sample.key { publish(window.key, picture) }
    })
    await recovery.refresh([sample, second])?.value
    await pause(0.25)
    require(attempts == [[sample.key, second.key], [second.key]],
            "only a missing thumbnail is retried, once even when capture keeps failing")
    attempts.removeAll()
    await recovery.refresh([second])?.value
    recovery.setCaptureDemand(active: false)
    recovery.setCaptureDemand(active: true)
    await pause(0.15)
    require(attempts == [[second.key]], "closing and reopening cannot revive a delayed retry")
    attempts.removeAll()
    await recovery.refresh([second])?.value
    recovery.updateAvailability(hasConsumers: true, captureGranted: false)
    recovery.updateAvailability(hasConsumers: true, captureGranted: true)
    await pause(0.15)
    require(attempts == [[second.key]], "revoking access retires delayed work even if permission returns")
    let uncached = PreviewImages(captureAccess: { true }, capture: { windows, _, publish in
        for window in windows { publish(window.key, picture) }
    })
    uncached.refresh([minimized])
    uncached.refresh([sample])
    await pause(0.75)
    require(uncached.cache[sample.key] === picture, "an uncached restored window gets its image after settling without another poll")

    let switcher = NativeWindowSwitcher(controller: WindowController(), applicationFilter: { _ in false })
    switcher.setCandidatesForCheck([SwitcherCandidate(window: sample, app: .current), SwitcherCandidate(window: second, app: .current)])
    var selectionEvents: [Bool] = []
    var ready = false
    switcher.onSelectionChanged = { selectionEvents.append($0) }
    switcher.isReadyToReveal = { ready }
    func press(_ code: CGKeyCode) {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)!
        event.flags = .maskCommand
        _ = switcher.handle(type: .keyDown, event: event)
    }
    var requestedBeforeCards = false
    switcher.onSelectionChanged = { active in
        if active { requestedBeforeCards = switcher.panel.windowIDs.isEmpty }
        selectionEvents.append(active)
    }
    ready = true
    press(48)
    require(selectionEvents.isEmpty, "the shortcut's input callback itself starts no screenshot work")
    await pause(0.05)
    require(selectionEvents == [true] && requestedBeforeCards && !switcher.panel.panel.isVisible,
            "screenshots are requested before cards are built, during the quick-switch interval")
    await pause(0.1)
    require(switcher.panel.panel.isVisible, "ready screenshots add no wait beyond the quick-switch interval")
    press(53)
    require(selectionEvents == [true, false] && !switcher.panel.panel.isVisible, "ending a selection ends its screenshot demand")
    ready = false
    press(48)
    await pause(0.135)
    require(switcher.isSelecting && !switcher.panel.panel.isVisible, "the chooser briefly waits past the quick-switch interval for current screenshots")
    ready = true
    await pause(0.025)
    require(switcher.panel.panel.isVisible, "the chooser opens as soon as current screenshots are ready")
    press(53)
    ready = false
    press(48)
    await pause(0.12 + NativeWindowSwitcher.imageWaitLimit + 0.06)
    require(NativeWindowSwitcher.imageWaitLimit <= 0.05 && switcher.panel.panel.isVisible,
            "slow screenshots hold the chooser at most 50 ms beyond the quick-switch interval")
    press(53)
    press(48)
    await pause(0.05)
    press(53)
    await pause(0.4)
    require(selectionEvents.suffix(2) == [true, false] && !switcher.panel.panel.isVisible,
            "a selection ended before it opens ends its demand and never shows the chooser")
    switcher.stop()
    print("\(checks) preview/settings checks, \(failures) failures")
    return failures == 0 ? 0 : 1
}
/// A deterministic stand-in for the external screenshot operation. Only completion
/// timing is controlled; the image store, generation handling and preferences are real.
@MainActor
private final class ControlledImageCapture {
    private var publisher: (@MainActor (WindowKey, NSImage) -> Void)?
    private var completion: CheckedContinuation<Void, Never>?
    private var started: CheckedContinuation<Void, Never>?

    func capture(_ windows: [AppWindow], current: @escaping @MainActor () -> Bool,
                 publish: @escaping @MainActor (WindowKey, NSImage) -> Void) async throws {
        publisher = publish
        await withCheckedContinuation { continuation in
            completion = continuation
            started?.resume()
            started = nil
        }
    }
    func waitUntilRequested() async {
        if completion != nil { return }
        await withCheckedContinuation { started = $0 }
    }
    func finish(key: WindowKey, image: NSImage) {
        publisher?(key, image)
        publisher = nil
        completion?.resume()
        completion = nil
    }
}
#endif
