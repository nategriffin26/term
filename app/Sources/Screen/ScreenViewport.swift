import CoreGraphics

/// Where the Mac's picture sits on the Screen's stage. The Mac's space is
/// macOS global display coordinates in points (the main display's top-left
/// is the origin, y grows down); `region` is the part of it shown. Pure, so
/// tests feed it real arrangements.
struct ScreenViewport: Equatable {
  /// The part of the Mac's space shown: the union of the watched displays' frames.
  private(set) var region: CGRect
  /// Stage rectangle the region fits into at zoom 1: the stage less the toolbar.
  private(set) var fit: CGRect
  /// Stage rectangle nothing covers: `fit` less the keyboard and an open toolbar row.
  private(set) var visible: CGRect
  /// Most stage points per Mac point: two per pixel of the densest shown display.
  private(set) var maxScale: CGFloat
  /// 1 is Fit.
  private(set) var zoom: CGFloat = 1
  /// Stage position of the region's top-left corner.
  private(set) var origin: CGPoint = .zero
  /// A pinch put the picture where it is: it stays there, past its edges if
  /// the user left it so, until a pinch below Fit lets go and brings Fit back.
  private(set) var placed = false
  /// Fit fills the stage's height when the region is far wider than the
  /// stage (an ultrawide in fold mode's short half), sliding sideways with
  /// the pointer, instead of shrinking to a strip; narrower regions show whole.
  private(set) var fillsWideHeight = false
  /// Fit rests the picture on the stage's bottom edge instead of centring it
  /// there: fold mode's picture sits on the fold, against the keys.
  private(set) var restsOnBottom = false

  /// Zoom a pinch may reach below Fit before it lets go and springs back.
  static let rubberZoom: CGFloat = 0.8
  /// How much of a placed picture stays inside the visible area per axis, so it can't be lost.
  static let keptVisible: CGFloat = 96
  /// A region this much wider than the stage (in aspect) fills its height when `fillsWideHeight`.
  static let wideAspect: CGFloat = 1.25

  init(region: CGRect, fit: CGRect, visible: CGRect, maxScale: CGFloat, fillsWideHeight: Bool = false, restsOnBottom: Bool = false) {
    self.region = region
    self.fit = fit
    self.visible = visible
    self.maxScale = maxScale
    self.fillsWideHeight = fillsWideHeight
    self.restsOnBottom = restsOnBottom
    origin = clamped(.zero)
  }

  /// `displays` are the shown displays' frames in Mac points with their pixel widths.
  init(displays: [(frame: CGRect, pixelWidth: Int)], fit: CGRect, visible: CGRect,
       fillsWideHeight: Bool = false, restsOnBottom: Bool = false) {
    let region = displays.map(\.frame).reduce(CGRect.null) { $0.union($1) }
    let density = displays.map { CGFloat($0.pixelWidth) / max($0.frame.width, 1) }.max() ?? 1
    self.init(region: region.isNull ? CGRect(x: 0, y: 0, width: 1, height: 1) : region,
              fit: fit, visible: visible, maxScale: 2 * density, fillsWideHeight: fillsWideHeight, restsOnBottom: restsOnBottom)
  }

  var fitScale: CGFloat {
    guard region.width > 0, region.height > 0, fit.width > 0, fit.height > 0 else { return 1 }
    let whole = min(fit.width / region.width, fit.height / region.height)
    guard fillsWideHeight, region.width / region.height > fit.width / fit.height * Self.wideAspect else { return whole }
    return fit.height / region.height
  }

  /// All of the region shows at once: nothing to slide to.
  var showsWhole: Bool {
    let drawn = stage(region)
    return drawn.width <= visible.width + 0.5 && drawn.height <= visible.height + 0.5
  }

  /// Stage points per Mac point.
  var scale: CGFloat { fitScale * zoom }

  var maxZoom: CGFloat { max(1, maxScale / fitScale) }

  // MARK: Mapping

  func stage(_ mac: CGPoint) -> CGPoint {
    CGPoint(x: origin.x + (mac.x - region.minX) * scale, y: origin.y + (mac.y - region.minY) * scale)
  }

  func stage(_ mac: CGRect) -> CGRect {
    let o = stage(mac.origin)
    return CGRect(x: o.x, y: o.y, width: mac.width * scale, height: mac.height * scale)
  }

  func mac(_ stage: CGPoint) -> CGPoint {
    CGPoint(x: region.minX + (stage.x - origin.x) / scale, y: region.minY + (stage.y - origin.y) / scale)
  }

  /// How far the Mac's pointer goes for a finger's travel on the glass in
  /// Trackpad Mode: the distance as drawn at this zoom, times the tracking speed.
  func pointerTravel(_ finger: CGVector, speed: CGFloat) -> CGVector {
    CGVector(dx: finger.dx * speed / scale, dy: finger.dy * speed / scale)
  }

  // MARK: Changes

  /// The stage, the toolbar, the keyboard or the shown displays changed.
  /// Fit stays Fit and a zoomed view keeps its place; covering part of the
  /// stage never moves the picture, uncovering brings it back. A placed
  /// picture stays where the user left it.
  mutating func layout(fit: CGRect, visible: CGRect) {
    self.fit = fit
    self.visible = visible
    zoom = min(max(zoom, 1), maxZoom)
    origin = placed ? kept(origin) : clamped(origin)
  }

  /// Fit, centred (or resting on the bottom edge).
  mutating func fitNow() {
    zoom = 1
    placed = false
    origin = clamped(.zero)
  }

  /// A pinch step: zoom by `factor`, the Mac point that was under `anchor`
  /// lands under `location`. Pinching zooms around the fingers; moving them
  /// carries the picture, at any zoom and past its edges.
  mutating func pinch(by factor: CGFloat, anchor: CGPoint, to location: CGPoint) {
    let held = mac(anchor)
    zoom = min(max(zoom * factor, Self.rubberZoom), maxZoom)
    placed = true
    origin = kept(CGPoint(x: location.x - (held.x - region.minX) * scale, y: location.y - (held.y - region.minY) * scale))
  }

  /// The fingers lifted: below Fit springs back to Fit; otherwise the picture stays.
  mutating func endPinch() {
    if zoom < 1 { fitNow() }
  }

  /// Touch Mode's one-finger pan of a zoomed view.
  mutating func pan(by delta: CGVector) {
    origin = movable(CGPoint(x: origin.x + delta.dx, y: origin.y + delta.dy))
  }

  /// Moves the picture with the pointer when its drawn position comes
  /// closer than `margin` to an edge of the visible area: by exactly the
  /// overshoot, as far as the region reaches. A picture the user placed
  /// past its edges follows only a pointer that was in view at `previous`
  /// (the user is moving it), so the Mac's own moves and layout never undo the placement.
  mutating func follow(_ pointer: CGPoint, from previous: CGPoint? = nil, margin: CGFloat = 32) {
    if placed, clamped(origin) != origin {
      guard let previous, visible.contains(stage(previous)) else { return }
    }
    let p = stage(pointer)
    let m = min(margin, visible.width / 3, visible.height / 3)
    let inner = visible.insetBy(dx: m, dy: m)
    var shift = CGVector.zero
    if p.x < inner.minX { shift.dx = inner.minX - p.x } else if p.x > inner.maxX { shift.dx = inner.maxX - p.x }
    if p.y < inner.minY { shift.dy = inner.minY - p.y } else if p.y > inner.maxY { shift.dy = inner.maxY - p.y }
    guard shift != .zero else { return }
    pan(by: shift)
  }

  /// A pan's or a follow's reach: the natural range, widened for a placed
  /// picture to take in where the user left it (moving never pushes it further out).
  private func movable(_ value: CGPoint) -> CGPoint {
    guard placed else { return clamped(value) }
    let natural = ranges()
    func axis(_ value: CGFloat, _ range: (CGFloat, CGFloat), _ current: CGFloat) -> CGFloat {
      min(max(value, min(range.0, current)), max(range.1, current))
    }
    return kept(CGPoint(x: axis(value.x, natural.x, origin.x), y: axis(value.y, natural.y, origin.y)))
  }

  /// Anywhere that leaves `keptVisible` of the picture inside the visible area on each axis.
  private func kept(_ value: CGPoint) -> CGPoint {
    func axis(_ value: CGFloat, size: CGFloat, visible: (CGFloat, CGFloat)) -> CGFloat {
      let keep = min(Self.keptVisible, size, visible.1 - visible.0)
      return min(max(value, visible.0 + keep - size), visible.1 - keep)
    }
    let s = scale
    return CGPoint(x: axis(value.x, size: region.width * s, visible: (visible.minX, visible.maxX)),
                   y: axis(value.y, size: region.height * s, visible: (visible.minY, visible.maxY)))
  }

  /// Where the picture may sit unplaced, per axis. Narrower than `fit`:
  /// centred in it (or on its bottom edge), free only to move up from under
  /// the keyboard (or right from an open side row). Wider: its edges stop at
  /// the visible area's edges.
  private func clamped(_ value: CGPoint) -> CGPoint {
    let r = ranges()
    return CGPoint(x: min(max(value.x, r.x.0), r.x.1), y: min(max(value.y, r.y.0), r.y.1))
  }

  private func ranges() -> (x: (CGFloat, CGFloat), y: (CGFloat, CGFloat)) {
    func axis(size: CGFloat, fit: (CGFloat, CGFloat), visible: (CGFloat, CGFloat), atEnd: Bool) -> (CGFloat, CGFloat) {
      let rest = atEnd ? fit.1 - size : fit.0 + (fit.1 - fit.0 - size) / 2
      let low: CGFloat, high: CGFloat
      if size <= fit.1 - fit.0 + 0.5 {
        low = min(rest, visible.1 - size)
        high = max(rest, visible.0)
      } else {
        low = visible.1 - size
        high = visible.0
      }
      return (low, max(low, high))
    }
    let s = scale
    return (axis(size: region.width * s, fit: (fit.minX, fit.maxX), visible: (visible.minX, visible.maxX), atEnd: false),
            axis(size: region.height * s, fit: (fit.minY, fit.maxY), visible: (visible.minY, visible.maxY), atEnd: restsOnBottom))
  }
}

/// The Mac's displays as the pointer meets them.
enum ScreenArrangement {
  /// `point` kept on a display: unchanged on one, else the nearest point of
  /// the nearest display. The last row and column are a display's edge (the
  /// pointer stops at x = width - 1).
  static func clamp(_ point: CGPoint, to frames: [CGRect]) -> CGPoint {
    var best = point
    var bestDistance = CGFloat.infinity
    for f in frames where f.width > 0 && f.height > 0 {
      let p = CGPoint(x: min(max(point.x, f.minX), f.maxX - 1), y: min(max(point.y, f.minY), f.maxY - 1))
      let d = hypot(p.x - point.x, p.y - point.y)
      if d == 0 { return p }
      if d < bestDistance { best = p; bestDistance = d }
    }
    return best
  }

  /// The middle of an edge, or a corner, of the display the pointer is on:
  /// where an edge swipe sends it (the Dock, a full-screen app's menu bar, a Hot Corner).
  static func edgePoint(_ edges: Edges, on frame: CGRect) -> CGPoint {
    let x = edges.contains(.left) ? frame.minX : edges.contains(.right) ? frame.maxX - 1 : frame.midX
    let y = edges.contains(.top) ? frame.minY : edges.contains(.bottom) ? frame.maxY - 1 : frame.midY
    return CGPoint(x: x, y: y)
  }

  struct Edges: OptionSet, Hashable {
    let rawValue: Int
    static let top = Edges(rawValue: 1)
    static let left = Edges(rawValue: 2)
    static let bottom = Edges(rawValue: 4)
    static let right = Edges(rawValue: 8)
  }
}
