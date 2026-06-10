# BlurFocusPoC

A minimal macOS proof-of-concept that blurs everything **behind the currently focused app** — a
"focus mode" backdrop. It reproduces the core mechanism used by [Monocle](https://heyiam.dk),
reconstructed by decompiling that app.

![status: PoC](https://img.shields.io/badge/status-proof--of--concept-orange)

## How it works

It does **not** screenshot the screen and blur the image (no ScreenCaptureKit, no
`CGWindowListCreateImage`, no Screen-Recording permission). Instead:

1. A borderless, transparent, click-through, full-screen overlay window is restacked just **below the
   focused app's frontmost window** on every app activation — so the focused window stays sharp on top
   and everything else falls behind the overlay.
2. The overlay's content view is an **`NSVisualEffectView`** in `.behindWindow` mode. This is what makes
   the WindowServer composite and blur a *live* backdrop of whatever is behind the window (other apps
   included). The app never touches pixels.
3. We reach into that view's private **`CABackdropLayer`** and override its **`CAFilter`** chain to crank
   the gaussian blur far past the stock material radius and desaturate it.
4. A static random-noise film-grain layer + a dark tint sit on top for the texture/dim.

App switching is **event-driven, idempotent, and crossfaded** so it glides instead of snapping.

### Why both NSVisualEffectView *and* CABackdropLayer?

A standalone `CABackdropLayer` — even with `windowServerAware = true` — renders transparent, because the
WindowServer only allocates a backdrop texture for a window once an `NSVisualEffectView` registers it.
Monocle's binary references both classes plus the private
`-[NSVisualEffectView setDisablesOccludedBackdropBlurs:]`, confirming the same approach.

## Build & run

```sh
./build.sh && open BlurFocusPoC.app
```

Requires Xcode command-line tools (`swiftc`). Look for a **◉ in the menu bar**; click between apps to see
the blur follow focus. Toggle or quit from that menu.

## Tunables

Edit the `Cfg` block at the top of [`Sources/main.swift`](Sources/main.swift):

```swift
static let blurRadius: CGFloat = 60      // blur strength
static let saturation: CGFloat = 0.55    // 0 = grayscale, 1 = full color
static let dimAlpha:   CGFloat = 0.22    // dark focus tint
static let grainIntensity: Float = 0.12  // film-grain strength
static let material = NSVisualEffectView.Material.fullScreenUI
```

## Limitations

- **Private API**: `CABackdropLayer` / `CAFilter` / `setDisablesOccludedBackdropBlurs:` are private. Fine
  for a PoC, **not App-Store safe**, and may break across macOS releases.
- Only the focused app's **frontmost** window is kept sharp; its other windows get blurred.
- Windows at an elevated window level (floating panels, Picture-in-Picture) sit above a `.normal`-level
  overlay and won't be blurred.
- Single display (uses `NSScreen.main`).

## License

MIT — see [LICENSE](LICENSE). Educational reverse-engineering PoC; not affiliated with Monocle/heyiam.
