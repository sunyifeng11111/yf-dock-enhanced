import AppKit
import QuartzCore

func appKitPoint(_ quartzPoint: CGPoint) -> CGPoint {
    CGPoint(x: quartzPoint.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - quartzPoint.y)
}

func quartzPoint(_ appKitPoint: CGPoint) -> CGPoint {
    CGPoint(x: appKitPoint.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - appKitPoint.y)
}

final class PreviewCard: NSButton {
    private(set) var snapshot: AppWindow
    private let thumbnail = NSImageView()
    private let name = NSTextField(labelWithString: "")
    var selected: ((AppWindow) -> Void)?
    private var hoverTracking: NSTrackingArea?
    private var highlightedByPointer = false

    init(window: AppWindow, frame: CGRect) {
        self.snapshot = window
        super.init(frame: frame)
        title = ""
        isBordered = false
        focusRingType = .none
        wantsLayer = true
        layer?.cornerRadius = 16
        layer?.backgroundColor = NSColor.clear.cgColor
        let titleFrame = CGRect(x: 10, y: frame.height - 27, width: frame.width - 20, height: 20)
        thumbnail.frame = CGRect(x: 8, y: 7, width: frame.width - 16, height: titleFrame.minY - 13)
        thumbnail.imageScaling = .scaleProportionallyUpOrDown
        thumbnail.imageAlignment = .alignCenter
        thumbnail.wantsLayer = true
        thumbnail.layer?.cornerRadius = 6
        thumbnail.layer?.masksToBounds = true
        addSubview(thumbnail)
        name.stringValue = window.title
        name.frame = titleFrame
        name.font = .systemFont(ofSize: 13)
        name.alignment = .center
        name.lineBreakMode = .byTruncatingTail
        addSubview(name)
        target = self
        action = #selector(selectWindow)
        setAccessibilityLabel(window.title)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTracking { removeTrackingArea(hoverTracking) }
        let tracking = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(tracking)
        hoverTracking = tracking
    }

    override func mouseEntered(with event: NSEvent) { highlightedByPointer = true; updateHighlight() }
    override func mouseExited(with event: NSEvent) { highlightedByPointer = false; updateHighlight() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); updateHighlight() }

    private func updateHighlight() {
        guard let layer else { return }
        var color = NSColor.clear.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            color = highlightedByPointer ? NSColor.labelColor.withAlphaComponent(0.07).cgColor : NSColor.clear.cgColor
        }
        let animation = CABasicAnimation(keyPath: "backgroundColor")
        animation.fromValue = layer.presentation()?.backgroundColor ?? layer.backgroundColor
        animation.toValue = color
        animation.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.12
        layer.add(animation, forKey: "pointerHighlight")
        layer.backgroundColor = color
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        bounds.contains(convert(point, from: superview)) ? self : nil
    }

    func update(image: NSImage?, icon: NSImage?) {
        setThumbnail(image ?? icon, on: thumbnail)
        let help = snapshot.state.minimized ? (image == nil ? L("已最小化 · 点击恢复") : L("已最小化 · 缓存画面")) : L("点击切换窗口")
        setAccessibilityHelp(help)
    }

    func update(snapshot: AppWindow, image: NSImage?, icon: NSImage?) {
        self.snapshot = snapshot
        name.stringValue = snapshot.title
        setAccessibilityLabel(snapshot.title)
        update(image: image, icon: icon)
    }

    @objc private func selectWindow() { selected?(snapshot) }
}

final class PreviewPanel {
    let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    private var cards: [PreviewCard] = []
    private(set) var app: NSRunningApplication?
    private(set) var windowKeys: [WindowKey] = []
    private var anchor = CGRect.zero
    private var presented = false
    private var transitionGeneration = 0
    private var pendingDismissal: DispatchWorkItem?
    var onSelect: ((AppWindow, NSRunningApplication) -> Void)?
    var onVisibilityChanged: (() -> Void)?

    init() {
        panel.level = .popUpMenu
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.setAccessibilityTitle(L("Dock 窗口预览"))
    }

    var isVisible: Bool { presented }

    #if DEBUG
    func cardCenterForCheck(at index: Int) -> CGPoint? {
        guard presented, cards.indices.contains(index) else { return nil }
        let card = cards[index]
        card.scrollToVisible(card.bounds)
        let center = CGPoint(x: card.bounds.midX, y: card.bounds.midY)
        return quartzPoint(panel.convertPoint(toScreen: card.convert(center, to: nil)))
    }
    #endif

    func show(item: DockItem, windows: [AppWindow], images: PreviewImages) {
        panel.setAccessibilityTitle(L("Dock 窗口预览"))
        guard !windows.isEmpty else { hide(); return }
        cancelDismissal()
        let wasPresented = presented
        transitionGeneration += 1
        presented = true
        app = item.app
        windowKeys = windows.map(\.key)
        let origin = appKitPoint(CGPoint(x: item.frame.minX, y: item.frame.maxY))
        anchor = CGRect(origin: origin, size: item.frame.size)
        let screen = NSScreen.screens.first(where: { $0.frame.contains(CGPoint(x: anchor.midX, y: anchor.midY)) }) ?? NSScreen.main
        let available = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1200, height: 800)
        let cardWidth: CGFloat = 202
        let cardHeight: CGFloat = 148
        let gap: CGFloat = 8
        let padding: CGFloat = 10
        let documentWidth = CGFloat(windows.count) * cardWidth + CGFloat(windows.count - 1) * gap
        let width = min(documentWidth + 2 * padding, available.width - 24)
        let size = CGSize(width: max(180, width), height: cardHeight + 44)
        var position = CGPoint(x: anchor.midX - size.width / 2, y: anchor.maxY + 10)
        let full = screen?.frame ?? available
        if anchor.midX - full.minX < 100 {
            position = CGPoint(x: anchor.maxX + 10, y: anchor.midY - size.height / 2)
        } else if full.maxX - anchor.midX < 100 {
            position = CGPoint(x: anchor.minX - size.width - 10, y: anchor.midY - size.height / 2)
        }
        position.x = min(max(position.x, available.minX + 8), available.maxX - size.width - 8)
        position.y = min(max(position.y, available.minY + 8), available.maxY - size.height - 8)
        // The window never moves during the reveal: a window frame animation
        // steps in whole points. A transparent strip below the surface leaves
        // room for its layer to slide up without being clipped.
        let slide: CGFloat = 6
        panel.setFrame(CGRect(x: position.x, y: position.y - slide, width: size.width, height: size.height + slide), display: false)
        let content = NSView(frame: CGRect(origin: .zero, size: size))
        let header = NSTextField(labelWithString: item.app.localizedName ?? L("应用"))
        header.font = .systemFont(ofSize: 14, weight: .medium)
        header.alignment = .center
        header.frame = CGRect(x: 20, y: size.height - padding - 20, width: size.width - 40, height: 20)
        content.addSubview(header)
        let scroll = NSScrollView(frame: CGRect(x: padding, y: 8, width: size.width - 2 * padding, height: cardHeight))
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = documentWidth > scroll.frame.width
        scroll.autohidesScrollers = true
        let document = NSView(frame: CGRect(x: 0, y: 0, width: documentWidth, height: cardHeight))
        cards = windows.enumerated().map { index, window in
            let card = PreviewCard(window: window, frame: CGRect(x: CGFloat(index) * (cardWidth + gap), y: 0, width: cardWidth, height: cardHeight))
            card.selected = { [weak self] selectedWindow in
                self?.onSelect?(selectedWindow, item.app)
                self?.hide()
            }
            card.update(image: images.cache[window.key], icon: item.app.icon)
            document.addSubview(card)
            return card
        }
        scroll.documentView = document
        content.addSubview(scroll)
        let surface = makeWindowPreviewBackground(content: content)
        surface.frame.origin = CGPoint(x: 0, y: slide)
        let container = NSView(frame: CGRect(x: 0, y: 0, width: size.width, height: size.height + slide))
        container.wantsLayer = true
        container.addSubview(surface)
        panel.contentView = container
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !wasPresented { panel.alphaValue = 0 }
        panel.orderFrontRegardless()
        if !wasPresented { onVisibilityChanged?() }
        if !wasPresented, !reduceMotion, let layer = surface.layer {
            let rise = CABasicAnimation(keyPath: "transform.translation.y")
            rise.fromValue = -slide
            rise.toValue = 0
            rise.duration = 0.18
            rise.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(rise, forKey: "reveal")
        }
        let generation = transitionGeneration
        NSAnimationContext.runAnimationGroup { context in
            context.duration = reduceMotion ? 0.08 : 0.18
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        } completionHandler: { [weak self] in
            guard let self, self.transitionGeneration == generation, self.presented else { return }
            self.panel.invalidateShadow()
        }
    }


    func updateImages(_ images: PreviewImages) {
        for card in cards { card.update(image: images.cache[card.snapshot.key], icon: app?.icon) }
    }

    func updateWindows(_ windows: [AppWindow], images: PreviewImages) {
        let current = Dictionary(uniqueKeysWithValues: windows.map { ($0.key, $0) })
        for card in cards {
            guard let snapshot = current[card.snapshot.key] else { continue }
            card.update(snapshot: snapshot, image: images.cache[snapshot.key], icon: app?.icon)
        }
    }

    func containsPointer(_ point: CGPoint) -> Bool {
        presented && panel.frame.union(anchor).insetBy(dx: -8, dy: -8).contains(appKitPoint(point))
    }

    // Use the first exit event. Continuing to move outside must not keep
    // extending the grace period. Recheck before hiding in case an event was lost.
    func trackPointer(_ point: CGPoint, shouldDismiss: @escaping () -> Bool) {
        guard presented else { return }
        if containsPointer(point) { cancelDismissal(); return }
        guard pendingDismissal == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingDismissal = nil
            if self.presented && shouldDismiss() { self.hide() }
        }
        pendingDismissal = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
    }

    func cancelDismissal() {
        pendingDismissal?.cancel()
        pendingDismissal = nil
    }

    func hide(animated: Bool = true) {
        cancelDismissal()
        guard presented || !animated else { return }
        let wasPresented = presented
        presented = false
        if wasPresented { onVisibilityChanged?() }
        transitionGeneration += 1
        let generation = transitionGeneration
        windowKeys = []
        app = nil
        if !animated {
            panel.orderOut(nil)
            panel.alphaValue = 0
            discardContent()
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.06
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            guard let self, self.transitionGeneration == generation, !self.presented else { return }
            self.panel.orderOut(nil)
            self.discardContent()
        }
    }

    private func discardContent() {
        cards.removeAll()
        panel.contentView = nil
    }
}

/// Newer screenshots dissolve into place instead of replacing visible content
/// with a hard cut.
func setThumbnail(_ image: NSImage?, on view: NSImageView) {
    guard view.image !== image else { return }
    if view.image != nil, image != nil, view.window?.isVisible == true, let layer = view.layer {
        let transition = CATransition()
        transition.type = .fade
        transition.duration = 0.18
        transition.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(transition, forKey: "thumbnail")
    }
    view.image = image
}

/// Keep the glass background separate from thumbnails so the material does not
/// apply its content treatment to preview images.
func makeWindowPreviewBackground(content: NSView) -> NSView {
    let surface = NSView(frame: content.frame)
    surface.wantsLayer = true
    surface.layer?.cornerRadius = 26
    surface.layer?.cornerCurve = .continuous
    surface.layer?.masksToBounds = true
    let background: NSView
    if #available(macOS 26.0, *) {
        let glass = NSGlassEffectView(frame: surface.bounds)
        glass.style = .regular
        glass.cornerRadius = 26
        background = glass
    } else {
        let blur = NSVisualEffectView(frame: surface.bounds)
        blur.material = .popover
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.wantsLayer = true
        blur.layer?.cornerRadius = 26
        blur.layer?.masksToBounds = true
        background = blur
    }
    background.autoresizingMask = [.width, .height]
    surface.addSubview(background)
    content.frame = surface.bounds
    content.autoresizingMask = [.width, .height]
    surface.addSubview(content)
    return surface
}
