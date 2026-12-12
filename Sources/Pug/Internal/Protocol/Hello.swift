/// What a send path asks before it sends.
protocol Gate: AnyObject {
  /// Whether the latest answer lets `packageName` run.
  func allows(_ packageName: String) -> Bool

  /// Asks now, or joins the ask in flight, and runs `settled` on the worker once it settles, with whether it brought a
  /// fresh answer. At once, with false, while paused or destroyed.
  func recheck(then settled: @escaping (_ fresh: Bool) -> Void)
}

/// The server's answer to Hello: which packages it serves, at which minor. A package the answer doesn't let run is
/// held: kept, not sent, and logged once. The answer lives in memory, per launch.
///
/// Confined to the worker: every call runs on `scheduler`, and the transport's answers hop back to it.
final class Hello: Gate, @unchecked Sendable {
  private static let sdkName = "sdk-ios"
  private static let sdk = "\(sdkName) \(sdkVersion)"
  private static let compat = "https://compat.pugs.dev/#"
  private static let firstRetryMillis: Int64 = 5_000
  private static let fiveMinutesMillis: Int64 = 300_000
  private static let hourMillis: Int64 = 3_600_000
  private static let jitter = 0.2

  // public.protocol.v1.PackageStatus. A status is kept as its number, so one newer than this release reads as unknown
  // rather than failing to decode.
  private static let statusServed = 1
  private static let statusDeprecated = 2
  private static let statusDisabled = 3
  private static let statusRemoved = 4

  private enum Answer {
    case packages([ProtocolPackage])
    // CheckCompatibility itself answered unimplemented: the server is older than it, and every package holds.
    case noHello
  }

  private enum Verdict {
    // No answer yet: nothing runs, and the ask logs its own failures.
    case waiting
    case runs(ProtocolPackage)
    case holds(String)
  }

  private struct Recheck {
    let answersBefore: Int
    let settled: (Bool) -> Void
  }

  private let transport: any Transport
  private let logger: SafeLogger
  private let scheduler: any Scheduler
  private let queueCap: Int
  private let requires: [String: Int]
  private let random: @Sendable () -> Double
  private let request: HelloRequest

  private var answer: Answer?
  private var answeredAt: Int64 = 0
  // Counts the answers landed, so that a recheck can tell whether the ask it waited for brought one.
  private var answers = 0
  private var failures = 0
  // The ask in flight, by number: an answer to any other ask, one close() or destroy() abandoned, is ignored.
  private var inFlight: Int?
  private var asks = 0
  // The rechecks waiting on the ask in flight.
  private var rechecks: [Recheck] = []
  private var timer: (any Cancellable)?
  // Paused until start(), so with consent denied at launch, or in dryRun, nothing asks.
  private var paused = true
  private var destroyed = false
  private var listeners: [() -> Void] = []
  // Packages an operation has consulted the gate for, in the order first asked: only those get a hold line.
  private var asked: [String] = []
  private var logged: [String: String] = [:]
  private var warned: Set<String> = []

  /// `random` returns a number in 0...1, which spreads the retry and the re-check 20 % either way.
  init(
    transport: any Transport,
    logger: SafeLogger,
    scheduler: any Scheduler,
    queueCap: Int,
    requires: [String: Int] = ProtocolVersions.requires,
    random: @escaping @Sendable () -> Double = { .random(in: 0...1) }
  ) {
    self.transport = transport
    self.logger = logger
    self.scheduler = scheduler
    self.queueCap = queueCap
    self.requires = requires
    self.random = random
    request = HelloRequest(sdk: Self.sdkName, sdkVersion: sdkVersion, requires: requires)
  }

  /// Asks at once: the first ask, or again after `pause()`. Idempotent while an ask is in flight.
  func start() {
    guard !destroyed, paused else { return }
    paused = false
    if inFlight == nil {
      ask()
    }
  }

  /// Stops asking: cancels the timer. An ask in flight still lands, and schedules nothing.
  func pause() {
    paused = true
    cancelTimer()
  }

  /// For teardown: pauses, and abandons the ask in flight, so a `recheck(then:)` waiting on it settles at once with
  /// false; its completion, whenever it arrives, records, schedules, logs and notifies nothing. The last answer still
  /// decides `allows`, for the final flush.
  func close() {
    pause()
    abandonAsk()
  }

  /// Also logs a hold once, its end at info and a deprecation once; past an hour, refreshes in the background.
  func allows(_ packageName: String) -> Bool {
    guard !destroyed else { return false }
    if !asked.contains(packageName) {
      asked.append(packageName)
    }
    if isStale {
      ask()
    }
    return report(packageName)
  }

  func recheck(then settled: @escaping (_ fresh: Bool) -> Void) {
    guard !destroyed, !paused else {
      settled(false)
      return
    }
    rechecks.append(Recheck(answersBefore: answers, settled: settled))
    if inFlight == nil {
      ask()
    }
  }

  /// Asks at once while any package holds or no answer is known, unless paused or in flight.
  func foreground() {
    guard !destroyed, !paused, inFlight == nil else { return }
    if holdsAny() {
      ask()
    }
  }

  /// Runs `listener` on the worker after every settled ask, failures included.
  func onChange(_ listener: @escaping () -> Void) {
    listeners.append(listener)
  }

  /// Stops for good; an answer in flight is ignored.
  func destroy() {
    destroyed = true
    cancelTimer()
    listeners.removeAll()
    abandonAsk()
  }

  private func ask() {
    cancelTimer()
    asks += 1
    let ask = asks
    inFlight = ask
    transport.hello(request) { [self] result in
      scheduler.run { [self] in landed(ask, result) }
    }
  }

  // Nothing waits for Hello past close() or destroy(): the rechecks waiting on the ask in flight settle with no fresh
  // answer, and its answer will find another ask in flight, or none.
  private func abandonAsk() {
    inFlight = nil
    let abandoned = rechecks
    rechecks = []
    for recheck in abandoned {
      recheck.settled(false)
    }
  }

  private func landed(_ ask: Int, _ result: Result<HelloResponse, TransportError>) {
    guard !destroyed, ask == inFlight else { return }
    switch result {
    case .success(let response):
      land { answered(.packages(response.packages)) }
    // Only unimplemented means the server is older than Hello; anything else is a failure to retry.
    case .failure(let failure) where failure.code == .unimplemented:
      land { answered(.noHello) }
    case .failure(let failure):
      land { retryLater(failure) }
    }
  }

  // Records what an ask learned, then reports the packages asked for, runs the listeners and settles the rechecks that
  // waited on it. A recheck that starts meanwhile waits for an ask of its own.
  private func land(_ record: () -> Void) {
    inFlight = nil
    let settling = rechecks
    rechecks = []
    record()
    for packageName in asked {
      report(packageName)
    }
    for listener in listeners {
      listener()
    }
    for recheck in settling {
      recheck.settled(answers != recheck.answersBefore)
    }
  }

  private func answered(_ answer: Answer) {
    failures = 0
    answers += 1
    self.answer = answer
    answeredAt = scheduler.nowMillis
    if holdsAny() {
      schedule(after: jitter(Self.fiveMinutesMillis))
    }
  }

  // A failed refresh keeps the last answer.
  private func retryLater(_ failure: TransportError) {
    failures += 1
    let delay = retryDelayMillis()
    if answer == nil, failures == 1 {
      logger.warning(
        "CheckCompatibility failed (\(failure)); nothing is sent until the server answers. Retrying in \(delay) ms; "
          + "until it answers, failures are logged at debug level",
        error: failure.underlying
      )
    } else {
      logger.debug("CheckCompatibility failed (\(failure)); retrying in \(delay) ms")
    }
    schedule(after: delay)
  }

  // An hour-old answer is asked again by the next operation that consults it, in the background: no timer runs only to
  // refresh, and a pending timer asks anyway.
  private var isStale: Bool {
    answer != nil && !paused && inFlight == nil && timer == nil
      && scheduler.nowMillis - answeredAt >= Self.hourMillis
  }

  // With no answer yet, nothing runs either.
  private func holdsAny() -> Bool {
    requires.keys.contains { packageName in
      guard case .runs = verdict(packageName) else { return true }
      return false
    }
  }

  // Logs a hold once per line, its end at info and a deprecation once per package; returns whether the package may
  // run.
  @discardableResult
  private func report(_ packageName: String) -> Bool {
    let held = logged[packageName]
    switch verdict(packageName) {
    case .holds(let line):
      if line != held {
        logger.error(line)
        logged[packageName] = line
      }
      return false
    case .runs(let entry):
      if held != nil {
        logged[packageName] = nil
        logger.info(
          "the server now serves \(packageName) minor \(entry.minor); sending held \(operation(packageName))."
        )
      }
      if entry.status == Self.statusDeprecated, warned.insert(packageName).inserted {
        logger.warning(deprecation(entry))
      }
      return true
    case .waiting:
      return false
    }
  }

  private func verdict(_ packageName: String) -> Verdict {
    let packages: [ProtocolPackage]
    switch answer {
    case nil:
      return .waiting
    case .noHello:
      return olderServer(
        packageName,
        "this server doesn't answer CheckCompatibility, so it is older than \(Self.sdk) supports"
      )
    case .packages(let answered):
      packages = answered
    }
    // Every package starts at minor 1, and the transport calls none that requires leaves out (PackagesTests).
    let need = requires[packageName] ?? 1
    let needs = "\(Self.sdk) needs minor \(need) or later"
    // A package listed twice: the first entry counts.
    guard let entry = packages.first(where: { $0.name == packageName }) else {
      return olderServer(packageName, "this server doesn't serve \(packageName) yet, and \(needs)")
    }
    switch entry.status {
    case Self.statusServed, Self.statusDeprecated:
      guard entry.minor >= need else {
        return olderServer(packageName, "this server serves \(packageName) minor \(entry.minor), and \(needs)")
      }
      return .runs(entry)
    case Self.statusDisabled:
      return unavailable(packageName, "this server has \(packageName) turned off")
    case Self.statusRemoved:
      return unavailable(
        packageName,
        "this server no longer serves \(packageName); upgrade \(Self.sdkName) past \(sdkVersion)"
      )
    default:
      // A status newer than this release, or none: holding loses nothing, running might.
      return unavailable(
        packageName,
        "this server marks \(packageName) with a status \(Self.sdk) doesn't know; upgrade \(Self.sdkName)"
      )
    }
  }

  // Behind, missing or older than Hello: what is held waits for a server upgrade. Links the SDK's anchor.
  private func olderServer(_ packageName: String, _ facts: String) -> Verdict {
    .holds("holding \(operation(packageName)): \(facts). \(kept(packageName)) \(Self.compat)\(Self.sdkName)")
  }

  // Disabled, removed or a status this release doesn't know. Links the package's anchor.
  private func unavailable(_ packageName: String, _ facts: String) -> Verdict {
    .holds("holding \(operation(packageName)): \(facts). \(Self.compat)\(packageName)")
  }

  // requires names exactly the events and profiles packages (PackagesTests), so any other is identify's.
  private func operation(_ packageName: String) -> String {
    packageName == Packages.events ? "events" : "identify"
  }

  private func kept(_ packageName: String) -> String {
    guard packageName == Packages.events else {
      return "The latest identify is kept and sent once the server is upgraded."
    }
    return "They are kept (up to \(queueCap)) and sent once the server is upgraded."
  }

  private func deprecation(_ entry: ProtocolPackage) -> String {
    let notice =
      entry.sunset.isEmpty
      ? "this server has deprecated \(entry.name)"
      : "pug releases from \(entry.sunset) may stop serving \(entry.name)"
    return "\(notice); upgrade \(Self.sdkName). \(Self.compat)\(entry.name)"
  }

  private func schedule(after delay: Int64) {
    guard !paused else { return }
    cancelTimer()
    timer = scheduler.runAfter(milliseconds: delay) { [weak self] in
      guard let self else { return }
      timer = nil
      ask()
    }
  }

  private func cancelTimer() {
    timer?.cancel()
    timer = nil
  }

  // 5 s, doubling, capped at 5 minutes, as the dispatcher's retry grows.
  private func retryDelayMillis() -> Int64 {
    var delay = Self.firstRetryMillis
    for _ in 0..<min(failures - 1, 32) where delay < Self.fiveMinutesMillis {
      delay = min(delay * 2, Self.fiveMinutesMillis)
    }
    return jitter(delay)
  }

  // Plus or minus 20 %, the dispatcher's formula, so the devices a deploy restarted don't all ask again in step.
  private func jitter(_ millis: Int64) -> Int64 {
    let jittered = (Double(millis) * (1 + Self.jitter * (2 * random() - 1))).rounded(.towardZero)
    return Int64(exactly: jittered) ?? millis
  }
}
