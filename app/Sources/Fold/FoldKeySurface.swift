import CoreGraphics
import Foundation

/// How touches on fold mode's lower half become typing, pointing and
/// clicks. The keys are a trackpad too: a tap types the key under it and a
/// finger that slides moves the Mac's pointer. Right after pointing, a tap
/// clicks (quick taps in one place double- and triple-click) and a finger
/// held still a moment, then moved, drags. Two fingers landing together
/// scroll when they move; tapped right after pointing they right-click, and
/// otherwise they type their two keys. Three swiped together go to Mission
/// Control and the spaces. With the keys put away (`padMode`) every touch
/// points, as on a Mac trackpad. Pure, so tests play touch sequences through it.
struct FoldKeySurface {
  /// One key's part in this: what a lift types, and how holding it behaves.
  struct Key: Equatable {
    var id: String
    /// Delete and the arrows repeat while held.
    var repeats = false
    /// The space bar held turns the keys into a trackpad until it lifts.
    var pointsWhenHeld = false
  }

  enum Direction: Equatable { case up, down, left, right }

  enum Action: Equatable {
    /// The key's pressed look on or off.
    case pressed(String, Bool)
    /// A tap's key goes to the Mac (down and up).
    case type(String)
    /// A held repeating key goes down, down again each repeat (as the Mac's own keyboard sends), and up when it lifts.
    case keyDown(String)
    case keyUp(String)
    /// Moves the pointer by a finger's travel in points.
    case point(CGVector)
    /// The keys show they are a trackpad now (dimmed), or keys again.
    case pointing(Bool)
    case click(count: Int)
    case rightClick
    /// The left button held down for a drag, or let go.
    case drag(Bool)
    /// Two fingers' travel in points.
    case scroll(CGVector)
    /// Two fingers lifted while scrolling, at this speed (points per second).
    case scrollEnded(CGVector)
    case swipe(Direction)
  }

  enum Tune {
    /// A finger moving this far stops being a tap.
    static let slop: CGFloat = 10
    /// A tap this soon after a slide, drag or scroll clicks instead of typing.
    static let clickWindow: TimeInterval = 0.6
    /// Taps this close in time and place make a double or triple click.
    static let multiClick: TimeInterval = 0.45
    static let multiClickDistance: CGFloat = 40
    /// Held still this long, a finger drags when it moves (or, on the space bar, points).
    static let hold: TimeInterval = 0.3
    /// A held repeating key starts repeating after this long, then every `repeatInterval`.
    static let repeatDelay: TimeInterval = 0.4
    static let repeatInterval: TimeInterval = 0.07
    /// Fingers landing this close together are one gesture.
    static let together: TimeInterval = 0.08
    /// A group of fingers lifting within this long of landing is a tap.
    static let tapDuration: TimeInterval = 0.3
    static let swipeDistance: CGFloat = 44
  }

  private enum Role: Equatable {
    /// On a key, a tap or a slide still.
    case key
    /// A tap right after pointing: a click, or a drag once held.
    case click
    case sliding
    case dragging
    /// A repeating key held down.
    case repeating
    /// One of the fingers that landed together.
    case group
  }

  private struct Touch {
    var role: Role
    let key: Key?
    let start: CGPoint
    var last: CGPoint
    let began: TimeInterval
    var moved = false
    /// Held still for `Tune.hold`.
    var held = false
    var nextRepeat: TimeInterval = .infinity
  }

  private enum GroupState: Equatable { case undecided, scroll, swipe, done }

  private struct Group {
    var state = GroupState.undecided
    let began: TimeInterval
    /// Formed right after pointing (or on the pad): a tap right-clicks rather than typing.
    let pointing: Bool
    var start: CGPoint
    var last: CGPoint
    var lastMove: (time: TimeInterval, delta: CGVector) = (0, .zero)
    /// The fingers' keys in the order they landed, typed if the group is a plain tap.
    var keys: [Key]
  }

  /// The keys are put away: the whole half is the trackpad.
  var padMode = false
  private var touches: [Int: Touch] = [:]
  private var group: Group?
  /// When a slide, drag or scroll last ended.
  private var lastPointing: TimeInterval = -.infinity
  private var lastClick: (time: TimeInterval, at: CGPoint, count: Int) = (-.infinity, .zero, 0)
  private var dimmed = false

  /// A tap at `point` now clicks rather than types.
  private func clicks(at point: CGPoint, time: TimeInterval) -> Bool {
    padMode || time - lastPointing < Tune.clickWindow
      || time - lastClick.time < Tune.multiClick
        && hypot(point.x - lastClick.at.x, point.y - lastClick.at.y) < Tune.multiClickDistance
  }

  // MARK: Touches

  mutating func began(_ id: Int, key: Key?, at point: CGPoint, time: TimeInterval) -> [Action] {
    var out: [Action] = []
    if var group, group.state == .undecided, touches.count < 3 {
      // Another finger joining a group still deciding.
      touches[id] = Touch(role: .group, key: key, start: point, last: point, began: time)
      group.keys += key.map { [$0] } ?? []
      let c = centroid()
      group.start = c
      group.last = c
      self.group = group
      return out
    }
    let others = touches.filter { !$0.value.moved && [.key, .click].contains($0.value.role) }
    if group == nil, others.count == 1, touches.count == 1, let (otherID, other) = others.first,
       time - other.began < Tune.together || clicks(at: point, time: time) {
      // Two fingers together: a scroll, a right-click or two keys, by what they do next.
      if other.role == .key, let k = other.key { out.append(.pressed(k.id, false)) }
      touches[otherID]?.role = .group
      touches[id] = Touch(role: .group, key: key, start: point, last: point, began: time)
      let c = centroid()
      group = Group(began: other.began, pointing: clicks(at: point, time: time), start: c, last: c,
                    keys: [other.key, key].compactMap { $0 })
      return out
    }
    var touch = Touch(role: .click, key: key, start: point, last: point, began: time)
    if let key, !clicks(at: point, time: time) {
      touch.role = .key
      out.append(.pressed(key.id, true))
      if key.repeats { touch.nextRepeat = time + Tune.repeatDelay }
    }
    touches[id] = touch
    return out
  }

  mutating func moved(_ id: Int, to point: CGPoint, time: TimeInterval) -> [Action] {
    guard var touch = touches[id] else { return [] }
    var out: [Action] = []
    let travel = CGVector(dx: point.x - touch.start.x, dy: point.y - touch.start.y)
    let delta = CGVector(dx: point.x - touch.last.x, dy: point.y - touch.last.y)
    let starts = !touch.moved && hypot(travel.dx, travel.dy) > Tune.slop
    if starts { touch.moved = true }
    touch.last = point
    switch touch.role {
    case .key where starts:
      if let key = touch.key { out.append(.pressed(key.id, false)) }
      touch.role = .sliding
      out += dim(true)
      out.append(.point(travel))
    case .click where starts:
      if touch.held {
        touch.role = .dragging
        out.append(.drag(true))
      } else {
        touch.role = .sliding
      }
      out += dim(true)
      out.append(.point(travel))
    case .sliding, .dragging:
      out.append(.point(delta))
    case .group:
      touches[id] = touch
      return groupMoved(time: time)
    default:
      break
    }
    touches[id] = touch
    return out
  }

  mutating func ended(_ id: Int, at point: CGPoint, time: TimeInterval) -> [Action] {
    guard let touch = touches.removeValue(forKey: id) else { return [] }
    var out: [Action] = []
    switch touch.role {
    case .key:
      if let key = touch.key { out += [.pressed(key.id, false), .type(key.id)] }
    case .repeating:
      if let key = touch.key { out += [.pressed(key.id, false), .keyUp(key.id)] }
    case .sliding:
      lastPointing = time
      out += dim(false)
    case .dragging:
      out.append(.drag(false))
      lastPointing = time
      out += dim(false)
    case .click:
      let again = time - lastClick.time < Tune.multiClick
        && hypot(point.x - lastClick.at.x, point.y - lastClick.at.y) < Tune.multiClickDistance
      let count = again ? min(lastClick.count + 1, 3) : 1
      lastClick = (time, point, count)
      out.append(.click(count: count))
    case .group:
      out += groupEnded(lifted: touch, time: time)
    }
    return out
  }

  /// A touch the system took away: nothing it began finishes as a tap,
  /// and the fingers that landed with it no longer make one.
  mutating func cancelled(_ id: Int) -> [Action] {
    guard let touch = touches.removeValue(forKey: id) else { return [] }
    var out = letGo(touch)
    if touch.role == .group, var group {
      if group.state == .scroll { out.append(.scrollEnded(.zero)) }
      group.state = .done
      self.group = touches.values.contains { $0.role == .group } ? group : nil
    }
    if touches.isEmpty {
      group = nil
      out += dim(false)
    }
    return out
  }

  /// Time passing with fingers down: a held key repeats, a held finger is ready to drag.
  mutating func tick(time: TimeInterval) -> [Action] {
    var out: [Action] = []
    for (id, var touch) in touches {
      if !touch.held, !touch.moved, time - touch.began >= Tune.hold {
        touch.held = true
        if touch.role == .key, let key = touch.key, key.pointsWhenHeld {
          out.append(.pressed(key.id, false))
          touch.role = .sliding
          out += dim(true)
        }
      }
      if let key = touch.key, !touch.moved, time >= touch.nextRepeat {
        if touch.role == .key {
          touch.role = .repeating
          out.append(.keyDown(key.id))
        } else if touch.role == .repeating {
          out.append(.keyDown(key.id))
        }
        touch.nextRepeat = time + Tune.repeatInterval
      }
      touches[id] = touch
    }
    return out
  }

  /// The half switched or fold mode went: everything held lets go.
  mutating func reset() -> [Action] {
    var out = touches.values.flatMap(letGo)
    touches = [:]
    group = nil
    out += dim(false)
    return out
  }

  private func letGo(_ touch: Touch) -> [Action] {
    switch touch.role {
    case .key: touch.key.map { [.pressed($0.id, false)] } ?? []
    case .repeating: touch.key.map { [.pressed($0.id, false), .keyUp($0.id)] } ?? []
    case .dragging: [.drag(false)]
    default: []
    }
  }

  // MARK: Fingers together

  private func centroid() -> CGPoint {
    let fingers = touches.values.filter { $0.role == .group }
    guard !fingers.isEmpty else { return .zero }
    let n = CGFloat(fingers.count)
    return CGPoint(x: fingers.map(\.last.x).reduce(0, +) / n, y: fingers.map(\.last.y).reduce(0, +) / n)
  }

  private mutating func groupMoved(time: TimeInterval) -> [Action] {
    guard var group else { return [] }
    defer { self.group = group }
    let fingers = touches.values.filter { $0.role == .group }.count
    let c = centroid()
    let travel = CGVector(dx: c.x - group.start.x, dy: c.y - group.start.y)
    let delta = CGVector(dx: c.x - group.last.x, dy: c.y - group.last.y)
    group.last = c
    switch group.state {
    case .undecided where fingers == 2 && hypot(travel.dx, travel.dy) > Tune.slop:
      group.state = .scroll
      group.lastMove = (time, travel)
      return [.scroll(travel)]
    case .undecided where fingers >= 3 && max(abs(travel.dx), abs(travel.dy)) > Tune.swipeDistance:
      group.state = .swipe
      let direction: Direction = abs(travel.dy) >= abs(travel.dx)
        ? (travel.dy < 0 ? .up : .down) : (travel.dx < 0 ? .left : .right)
      return [.swipe(direction)]
    case .scroll:
      group.lastMove = (time, delta)
      return [.scroll(delta)]
    default:
      return []
    }
  }

  private mutating func groupEnded(lifted: Touch, time: TimeInterval) -> [Action] {
    guard var group else { return [] }
    let last = !touches.values.contains { $0.role == .group }
    defer { self.group = last ? nil : group }
    switch group.state {
    case .scroll:
      group.state = .done
      lastPointing = time
      let dt = max(time - group.lastMove.time, 1.0 / 120)
      // A lift long after the last move is a scroll that stopped first.
      let still = time - group.lastMove.time > 0.1
      return [.scrollEnded(still ? .zero : CGVector(dx: group.lastMove.delta.dx / dt, dy: group.lastMove.delta.dy / dt))]
    case .undecided where last && time - group.began < Tune.tapDuration:
      if group.pointing { return [.rightClick] }
      return group.keys.map { .type($0.id) }
    default:
      return []
    }
  }

  private mutating func dim(_ on: Bool) -> [Action] {
    guard dimmed != on else { return [] }
    dimmed = on
    return [.pointing(on)]
  }
}
