/// When fold mode comes up and goes. Folding the Duo like a laptop brings
/// it up: the fold runs side to side across the window (SpaceLayout's
/// tabletop, from the division region the system reports once the hinge
/// settles) and the hinge is folded to `enterDegrees` or less. Once up it
/// stays, opened flat or folded again, until its close button or until the
/// window leaves the inner display (the Duo shut). After the close button it
/// comes up again only once the Duo has opened past `leaveDegrees` (or shut)
/// and folded again, so a Duo held near the edge, or turned, never brings it straight back.
struct FoldPosture: Equatable {
  static let enterDegrees = 150.0
  static let leaveDegrees = 165.0

  private(set) var isUp = false
  /// The Duo has been open since fold mode last came up or was closed.
  private var armed = true

  /// - Parameters:
  ///   - tabletop: the window's layout has the fold running across it.
  ///   - hingeDegrees: the hinge's last reported angle, 180 flat; nil before
  ///     any report, when the fold region alone decides.
  ///   - innerDisplay: the window is on the inner display.
  mutating func update(tabletop: Bool, hingeDegrees: Double?, innerDisplay: Bool) {
    let laptop = tabletop && (hingeDegrees.map { $0 <= Self.enterDegrees } ?? true)
    // Before any hinge report, the fold leaving the window stands in for opening.
    let opened = hingeDegrees.map { $0 > Self.leaveDegrees } ?? !tabletop
    if opened || !innerDisplay { armed = true }
    if isUp {
      if !innerDisplay { isUp = false }
    } else if armed, laptop, innerDisplay {
      isUp = true
      armed = false
    }
  }

  /// The close button: down until the Duo opens and folds again.
  mutating func close() {
    isUp = false
    armed = false
  }
}
