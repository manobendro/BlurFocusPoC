// BlurFocusPoC — minimal replica of Monocle's "blur everything behind the focused app".
//
// Mechanism (matches Monocle's binary: NSVisualEffectView + CABackdropLayer +
// -[NSVisualEffectView setDisablesOccludedBackdropBlurs:]):
//
//   • Borderless, transparent, click-through, full-screen overlay window, restacked just BELOW the
//     focused app's frontmost window (focused app stays sharp on top; everything else is blurred).
//   • Content is an NSVisualEffectView in `.behindWindow` mode → the WindowServer composites and blurs
//     a live backdrop of everything behind the window. No screenshots / Screen-Recording prompt.
//   • We reach into its private CABackdropLayer and override the CAFilters to crank the blur heavier
//     and desaturate. A static film-grain layer on top gives the texture.
//
// ⚠️  Touching the backdrop layer / CAFilter is PRIVATE API (PoC only). The behind-window blur itself
//     is fully public.

import Cocoa
import QuartzCore

// MARK: - Tunables

enum Cfg {
    static let blurRadius: CGFloat = 60
    static let saturation: CGFloat = 0.55
    static let dimAlpha:   CGFloat = 0.22
    static let grainIntensity: Float = 0.12
    static let material: NSVisualEffectView.Material = .fullScreenUI
    static let fadeIn: TimeInterval = 0.28     // overlay show/hide fade
    static let crossfade: CFTimeInterval = 0.20 // app-switch crossfade
    static let safetyPoll: TimeInterval = 0.5  // idempotent re-check for non-activation z-order changes
}

// MARK: - Private CAFilter shim

func makeCAFilter(type: String) -> NSObject? {
    guard let cls = NSClassFromString("CAFilter") else { return nil }
    let sel = NSSelectorFromString("filterWithType:")
    let clsObj = cls as AnyObject
    guard clsObj.responds(to: sel) else { return nil }
    return clsObj.perform(sel, with: type)?.takeUnretainedValue() as? NSObject
}

func findBackdropLayer(_ layer: CALayer?) -> CALayer? {
    guard let layer = layer else { return nil }
    if let cls = NSClassFromString("CABackdropLayer"), layer.isKind(of: cls) { return layer }
    for sub in layer.sublayers ?? [] { if let hit = findBackdropLayer(sub) { return hit } }
    return nil
}

// MARK: - Blurred backdrop (NSVisualEffectView + cranked CABackdropLayer)

final class BackdropView: NSVisualEffectView {
    private var timer: Timer?
    private var didCrank = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        blendingMode = .behindWindow
        state = .active
        material = Cfg.material
        wantsLayer = true
        if responds(to: NSSelectorFromString("setDisablesOccludedBackdropBlurs:")) {
            setValue(false, forKey: "disablesOccludedBackdropBlurs")
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            self?.crankBackdrop()
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    func crankBackdrop() {
        guard let backdrop = findBackdropLayer(layer) else { return }
        var filters: [NSObject] = []
        if let blur = makeCAFilter(type: "gaussianBlur") {
            blur.setValue(Cfg.blurRadius, forKey: "inputRadius")
            blur.setValue(true, forKey: "inputNormalizeEdges")
            blur.setValue("gaussianBlur", forKey: "name")
            filters.append(blur)
        }
        if let sat = makeCAFilter(type: "colorSaturate") {
            sat.setValue(Cfg.saturation, forKey: "inputAmount")
            sat.setValue("colorSaturate", forKey: "name")
            filters.append(sat)
        }
        if !filters.isEmpty {
            backdrop.filters = filters
            if !didCrank { didCrank = true; NSLog("[PoC] cranked backdrop radius=%.0f", Cfg.blurRadius) }
        }
    }

    override func layout() { super.layout(); crankBackdrop() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); crankBackdrop() }
}

// MARK: - Static film grain

final class StaticGrainView: NSView {
    init(frame: NSRect, intensity: Float) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.opacity = intensity
        layer?.contentsGravity = .resizeAspectFill
        let w = max(1, Int(frame.width / 1.5)), h = max(1, Int(frame.height / 1.5))
        var bytes = [UInt8](repeating: 0, count: w * h)
        arc4random_buf(&bytes, bytes.count)
        if let ctx = CGContext(data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                               space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) {
            layer?.contents = ctx.makeImage()
        }
    }
    required init?(coder: NSCoder) { fatalError() }
}

// MARK: - Overlay window

final class OverlayWindow: NSWindow {
    init(screen: NSScreen) {
        let size = screen.frame.size
        let container = NSView(frame: NSRect(origin: .zero, size: size))
        super.init(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)

        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        level = .normal
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        alphaValue = 0                                   // start hidden; controller fades in

        container.wantsLayer = true

        let backdrop = BackdropView(frame: container.bounds)
        backdrop.autoresizingMask = [.width, .height]
        container.addSubview(backdrop)

        let tint = NSView(frame: container.bounds)
        tint.wantsLayer = true
        tint.layer?.backgroundColor = NSColor.black.withAlphaComponent(Cfg.dimAlpha).cgColor
        tint.autoresizingMask = [.width, .height]
        container.addSubview(tint)

        let grain = StaticGrainView(frame: container.bounds, intensity: Cfg.grainIntensity)
        grain.autoresizingMask = [.width, .height]
        container.addSubview(grain)

        contentView = container
        setFrame(screen.frame, display: true)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - Controller — smooth, event-driven restacking

final class Controller: NSObject, NSApplicationDelegate {
    private var overlay: OverlayWindow!
    private var statusItem: NSStatusItem!
    private var pollTimer: Timer?
    private var enabled = true
    private var shown = false
    private var lastTarget: Int?           // window number we're currently ordered below (nil = hidden)

    func applicationDidFinishLaunching(_ note: Notification) {
        guard let screen = NSScreen.main else { return }
        overlay = OverlayWindow(screen: screen)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "◉"
        let menu = NSMenu()
        let toggleItem = NSMenuItem(title: "Toggle blur", action: #selector(toggleBlur), keyEquivalent: "t")
        toggleItem.target = self
        menu.addItem(toggleItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu

        // Smooth = react the instant the app changes (no lag), then a slow idempotent safety poll
        // catches z-order changes that don't post an activation (new window, panel, in-app focus).
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(restack),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
        pollTimer = Timer.scheduledTimer(withTimeInterval: Cfg.safetyPoll, repeats: true) { [weak self] _ in
            self?.restack()
        }
        restack()
    }

    @objc private func toggleBlur() {
        enabled.toggle()
        statusItem.button?.title = enabled ? "◉" : "○"
        lastTarget = nil                   // force a fresh evaluation
        restack()
    }

    @objc private func restack() {
        guard enabled else { hide(); return }
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != getpid() else { return }   // ignore our own menu interactions
        let target = frontmostWindowNumber(pid: front.processIdentifier)
        guard target != lastTarget else { return }                  // idempotent: no churn, no flicker
        lastTarget = target
        if let win = target { show(below: win) } else { hide() }
    }

    /// Position the overlay just below `win`. Fade in on first appearance; crossfade on app switches.
    private func show(below win: Int) {
        if shown {
            // Already visible → glide the z-order change with a short content crossfade (no transparency dip).
            let t = CATransition()
            t.type = .fade
            t.duration = Cfg.crossfade
            t.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            overlay.contentView?.layer?.add(t, forKey: "appswitch")
            overlay.order(.below, relativeTo: win)
        } else {
            shown = true
            overlay.alphaValue = 0
            overlay.order(.below, relativeTo: win)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = Cfg.fadeIn
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                overlay.animator().alphaValue = 1
            }
        }
    }

    private func hide() {
        guard shown else { overlay.orderOut(nil); return }
        shown = false
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = Cfg.fadeIn
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            overlay.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            if self?.shown == false { self?.overlay.orderOut(nil) }
        })
    }

    private func frontmostWindowNumber(pid: pid_t) -> Int? {
        let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let infos = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else { return nil }
        for info in infos {                                          // front-to-back: first match is topmost
            guard let owner = info[kCGWindowOwnerPID as String] as? pid_t, owner == pid else { continue }
            guard (info[kCGWindowLayer as String] as? Int ?? 0) == 0 else { continue }
            return info[kCGWindowNumber as String] as? Int
        }
        return nil
    }
}

// MARK: - Bootstrap

let app = NSApplication.shared
let controller = Controller()
app.delegate = controller
app.setActivationPolicy(.accessory)
app.run()
