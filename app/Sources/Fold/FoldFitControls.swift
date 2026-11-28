import UIKit

/// Over fold mode's picture while it doesn't show the whole display: a
/// map of the display with the view outlined, and, while zoomed, a Fit
/// pill. Either one goes back to Fit.
@MainActor
final class FoldFitControls: UIView {
  var onFit: (() -> Void)?

  private let pill = UIButton(type: .system)
  private let map = UIView()
  private let displaysLayer = CAShapeLayer()
  private let shade = CAShapeLayer()
  private let outline = CAShapeLayer()
  private var pillShown = false
  private var mapShown = false

  override init(frame: CGRect) {
    super.init(frame: frame)
    var config = UIButton.Configuration.plain()
    config.cornerStyle = .capsule
    config.imagePadding = 6
    config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 11, bottom: 0, trailing: 14)
    config.image = UIImage(systemName: "arrow.down.right.and.arrow.up.left",
                           withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold))
    var title = AttributedString("Fit")
    title.font = Chrome.uiFont(.body, .medium)
    config.attributedTitle = title
    pill.configuration = config
    pill.accessibilityLabel = "Fit"
    pill.addAction(UIAction { [weak self] _ in self?.onFit?() }, for: .touchUpInside)
    addSubview(pill)

    map.layer.cornerRadius = 6
    map.layer.cornerCurve = .continuous
    map.clipsToBounds = true
    map.layer.borderWidth = 1
    map.layer.addSublayer(displaysLayer)
    shade.fillRule = .evenOdd
    map.layer.addSublayer(shade)
    outline.fillColor = nil
    outline.lineWidth = 1.5
    map.layer.addSublayer(outline)
    map.isAccessibilityElement = true
    map.accessibilityLabel = "Fit"
    map.accessibilityTraits = .button
    map.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(mapTapped)))
    addSubview(map)
    pill.alpha = 0
    map.alpha = 0
    style()
    registerForTraitChanges([AppThemeTrait.self]) { (self: Self, _) in self.style() }
  }

  required init?(coder: NSCoder) { fatalError("not used") }

  @objc private func mapTapped() { onFit?() }

  private func style() {
    let resolve = { (color: UIColor) in color.resolvedColor(with: self.traitCollection).cgColor }
    var config = pill.configuration ?? .plain()
    config.background.backgroundColor = Chrome.UI.bg.withAlphaComponent(0.78)
    config.baseForegroundColor = Chrome.UI.fg
    pill.configuration = config
    map.backgroundColor = Chrome.UI.bg.withAlphaComponent(0.78)
    map.layer.borderColor = resolve(Chrome.UI.line2)
    displaysLayer.fillColor = resolve(Chrome.UI.fill3)
    shade.fillColor = resolve(UIColor.black.withAlphaComponent(0.35))
    outline.strokeColor = resolve(Chrome.UI.accent)
  }

  /// Touches pass through to the picture except on the pill and the map.
  override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
    let hit = super.hitTest(point, with: event)
    return hit === self ? nil : hit
  }

  /// The picture moved: the map follows it, and the pill and the map come or go.
  func update(viewport: ScreenViewport, displays: [CGRect]) {
    let zoomed = viewport.zoom > 1.02 || viewport.placed
    let mapWanted = zoomed || !viewport.showsWhole
    let region = viewport.region
    guard region.width > 0, region.height > 0 else { return }
    // The map: 120 pt wide, at most 72 tall.
    var size = CGSize(width: 120, height: 120 * region.height / region.width)
    if size.height > 72 { size = CGSize(width: 72 * region.width / region.height, height: 72) }
    let inset: CGFloat = 10
    map.frame = CGRect(x: bounds.maxX - inset - size.width, y: bounds.maxY - inset - size.height,
                       width: size.width.rounded(), height: size.height.rounded())
    let pillSize = pill.sizeThatFits(CGSize(width: 200, height: 34))
    pill.frame = CGRect(x: map.frame.minX - 8 - pillSize.width, y: map.frame.maxY - 34, width: pillSize.width, height: 34)

    let k = map.bounds.width / region.width
    func mapped(_ r: CGRect) -> CGRect {
      CGRect(x: (r.minX - region.minX) * k, y: (r.minY - region.minY) * k, width: r.width * k, height: r.height * k)
    }
    let path = UIBezierPath()
    for display in displays { path.append(UIBezierPath(roundedRect: mapped(display).insetBy(dx: 0.5, dy: 0.5), cornerRadius: 1.5)) }
    let a = viewport.mac(CGPoint(x: viewport.visible.minX, y: viewport.visible.minY))
    let b = viewport.mac(CGPoint(x: viewport.visible.maxX, y: viewport.visible.maxY))
    let view = mapped(CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y)).intersection(map.bounds)
    let shadePath = UIBezierPath(rect: map.bounds)
    shadePath.append(UIBezierPath(rect: view))
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    displaysLayer.path = path.cgPath
    shade.path = shadePath.cgPath
    outline.path = UIBezierPath(roundedRect: view.insetBy(dx: 0.75, dy: 0.75), cornerRadius: 2).cgPath
    CATransaction.commit()

    show(pill, zoomed, was: &pillShown)
    show(map, mapWanted, was: &mapShown)
  }

  private func show(_ view: UIView, _ on: Bool, was: inout Bool) {
    guard on != was else { return }
    was = on
    view.isUserInteractionEnabled = on
    if on { view.transform = CGAffineTransform(scaleX: 0.85, y: 0.85) }
    UIView.animate(withDuration: on ? 0.22 : 0.15, delay: 0, options: [.beginFromCurrentState, .curveEaseOut]) {
      view.alpha = on ? 1 : 0
      view.transform = .identity
    }
  }
}
