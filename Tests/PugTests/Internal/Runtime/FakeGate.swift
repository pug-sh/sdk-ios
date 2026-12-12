@testable import Pug

/// A gate the test opens and closes, recording what it is asked. After `holdRechecks()`, a recheck waits until
/// `releaseRechecks()` or `destroy()`, which opens the window between a re-ask and its answer.
final class FakeGate: Gate {
  var open: Bool

  /// The package of every `allows(_:)` call, in order.
  private(set) var asked: [String] = []

  private(set) var rechecks = 0

  /// When set, every recheck that brings a fresh answer sets `open` to it.
  var openAfterRecheck: Bool?

  /// While set, a recheck brings no fresh answer, as when the re-ask fails, and leaves `open` as it is.
  var recheckFails = false

  private var holding = false
  private var waiting: [(Bool) -> Void] = []
  private var destroyed = false

  init(open: Bool = true) {
    self.open = open
  }

  func allows(_ packageName: String) -> Bool {
    asked.append(packageName)
    return open
  }

  // Settles at once unless held, as Android's suspends only while held.
  func recheck(then settled: @escaping (_ fresh: Bool) -> Void) {
    rechecks += 1
    guard holding else {
      settled(answer())
      return
    }
    waiting.append(settled)
  }

  func holdRechecks() {
    holding = true
  }

  func releaseRechecks() {
    holding = false
    let released = waiting
    waiting = []
    for settled in released {
      settled(answer())
    }
  }

  /// As `Hello.destroy()`: a recheck waiting settles with no fresh answer, and from here on nothing runs.
  func destroy() {
    destroyed = true
    open = false
    releaseRechecks()
  }

  private func answer() -> Bool {
    guard !destroyed, !recheckFails else { return false }
    if let openAfterRecheck {
      open = openAfterRecheck
    }
    return true
  }
}
