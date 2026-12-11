/// Delivers queued events: a batch goes out once `maxSize` are pending, `maxWaitMillis` after the first of them, or on
/// request, one at a time. A transient failure puts the batch back and retries it with exponential backoff, which size
/// triggers wait out; a permanent one drops it. While `gate` holds events, nothing is sent and no timer starts: they
/// stay queued until a flush finds them allowed. A batch answered unimplemented whose re-ask brings no fresh answer
/// parks the same way, ahead of the events behind it, until `gateChanged()` or a drain. Confined to the worker, which
/// the transport's answers hop back to.
final class EventDispatcher: @unchecked Sendable {
  static let retryFloorMillis: Int64 = 1_000
  static let retryCapMillis: Int64 = 5 * 60 * 1_000
  private static let retryJitter = 0.2
  private static let maxInvalidReported = 3

  private struct ImmediateSend {
    let id: Int
    let event: Event
    let generation: Int
  }

  // What became of a send: settled (delivered, dropped, or purged meanwhile), held by the gate, to retry, or parked
  // until the gate settles again.
  private enum Outcome {
    case settled
    case held
    case retry(TransportError)
    case parked(TransportError)
  }

  private let queue: EventQueue
  private let transport: any Transport
  private let logger: SafeLogger
  private let scheduler: any Scheduler
  private let maxSize: Int
  private let maxWaitMillis: Int64
  private let random: @Sendable () -> Double
  private let gate: any Gate
  private var sending = false
  private var draining = false
  private var drainCompletions: [@Sendable () -> Void] = []
  private var timer: (any Cancellable)?
  private var failures = 0
  // Set when a re-ask brings no fresh answer: nothing is sent and no timer starts until the gate settles again or a
  // drain. A purge clears it, leaving nothing to wait for.
  private var parked = false
  // Set by the first failed send in a row, whose warning says the rest go to debug; cleared once the server answers.
  private var warned = false
  // Immediate events awaiting their answer, a re-ask included, which dispose() puts back in the queue.
  private var immediateSends: [ImmediateSend] = []
  private var nextImmediateId = 0
  // Bumped by clear(), so that a send answered after a purge does not refill the queue.
  private var generation = 0
  private var closed = false
  private var disposed = false

  /// `random` returns a number in 0...1, which spreads retries 20 % either way.
  init(
    queue: EventQueue,
    transport: any Transport,
    logger: SafeLogger,
    scheduler: any Scheduler,
    maxSize: Int,
    maxWaitMillis: Int64,
    random: @escaping @Sendable () -> Double = { .random(in: 0...1) },
    gate: any Gate
  ) {
    self.queue = queue
    self.transport = transport
    self.logger = logger
    self.scheduler = scheduler
    self.maxSize = max(maxSize, 1)
    self.maxWaitMillis = max(maxWaitMillis, 0)
    self.random = random
    self.gate = gate
  }

  /// Events not yet delivered, a batch in flight included.
  var undelivered: Int {
    queue.totalCount
  }

  /// Events restored from storage go out `maxWaitMillis` after start, like new ones, unless events hold.
  func start() {
    assert(scheduler.isOnWorker)
    if queue.pendingCount > 0, gate.allows(Packages.events) {
      schedule(after: maxWaitMillis)
    }
  }

  func enqueue(_ event: Event) {
    assert(scheduler.isOnWorker)
    queue.push(event)
    guard !parked, gate.allows(Packages.events) else { return }
    if queue.pendingCount >= maxSize, failures == 0 {
      send()
    } else {
      schedule(after: maxWaitMillis)
    }
  }

  /// Sends `event` on its own right away. It joins the queue if events hold or a batch is parked, or if the send fails
  /// transiently.
  func sendNow(_ event: Event) {
    assert(scheduler.isOnWorker)
    guard !parked, gate.allows(Packages.events) else {
      queue.push(event)
      return
    }
    let immediate = ImmediateSend(id: nextImmediateId, event: event, generation: generation)
    nextImmediateId &+= 1
    immediateSends.append(immediate)
    transport.sendBatch([event]) { [self] result in
      scheduler.run { [self] in sent(immediate, result) }
    }
  }

  /// Sends the pending events now, unless a retry is being waited out.
  func flush() {
    assert(scheduler.isOnWorker)
    if failures == 0 {
      send()
    }
  }

  /// The gate settled, answered or not. A parked batch goes again now, whatever failures are counted, and so do events
  /// whose retry came due while they held, since no timer is left to send them.
  func gateChanged() {
    assert(scheduler.isOnWorker)
    if parked || timer == nil {
      parked = false
      send()
    } else {
      flush()
    }
  }

  /// Sends every pending event, through a backoff, and through a parked batch when `unpark` is set, as going to the
  /// background and destroy do; the app's own flush() leaves a parked batch to the gate, so an app that flushes often
  /// can't resend a batch the server refused. `completion` runs on the worker once nothing is in flight: the queue is
  /// empty, a send failed or events hold, and every immediate event has its answer. Disposing runs it too.
  func drain(unpark: Bool = true, then completion: @escaping @Sendable () -> Void) {
    assert(scheduler.isOnWorker)
    drainCompletions.append(completion)
    draining = true
    if unpark {
      parked = false
    }
    send()
  }

  /// Drops every event, a batch in flight included, and returns how many there were.
  @discardableResult
  func clear() -> Int {
    assert(scheduler.isOnWorker)
    generation &+= 1
    parked = false
    cancelTimer()
    return queue.clear()
  }

  /// Stops timed sends and retries. Sends in flight still settle, and what stays queued stays stored.
  func close() {
    assert(scheduler.isOnWorker)
    closed = true
    cancelTimer()
  }

  /// From here on nothing touches the queue, whose storage may then belong to the next client. Immediate events still
  /// in flight are queued first, so they are kept for the next launch.
  func dispose() {
    close()
    for immediate in immediateSends where immediate.generation == generation {
      queue.push(immediate.event)
    }
    immediateSends.removeAll()
    disposed = true
    completeDrains()
  }

  // On the worker's next turn, as Android's launch: an opt-out queued behind the call that filled a batch purges it
  // before it goes.
  private func send() {
    guard !sending else { return }
    cancelTimer()
    sending = true
    scheduler.run { [self] in
      guard !disposed else { return }
      sendNextBatch()
    }
  }

  private func sendNextBatch() {
    // Held or parked, nothing is sent and no timer starts. The gate is consulted only with events to send, so an app
    // that sends nothing never logs a hold.
    if queue.pendingCount > 0, parked || !gate.allows(Packages.events) {
      finishSending(held: true)
      return
    }
    guard let batch = queue.lock(maxCount: maxSize, maxBytes: Limits.maxBatchBytes) else {
      finishSending()
      return
    }
    sending = true
    let generation = self.generation
    transport.sendBatch(batch.events) { [self] result in
      scheduler.run { [self] in sent(batch, generation: generation, result) }
    }
  }

  private func sent(_ batch: EventQueue.Batch, generation: Int, _ result: BatchResult) {
    settle(result, events: batch.events, generation: generation) { [self] outcome in
      guard !disposed else { return }
      // Purged while in flight: there is nothing to put back or to back off for.
      guard generation == self.generation else {
        sendNextBatch()
        return
      }
      switch outcome {
      case .settled:
        queue.commit(batch)
        if draining || queue.pendingCount >= maxSize {
          sendNextBatch()
        } else {
          finishSending()
        }
      case .held:
        queue.rollback(batch)
        finishSending(held: true)
      case .retry(let failure):
        queue.rollback(batch)
        retryLater(failure, events: batch.events.count)
        finishSending()
      case .parked(let failure):
        queue.rollback(batch)
        park(failure, events: batch.events.count)
        finishSending(held: true)
      }
    }
  }

  // The event stays among the immediate sends until its outcome is known, re-ask included, so that a dispose meanwhile
  // keeps it and a drain waits for it.
  private func sent(_ immediate: ImmediateSend, _ result: BatchResult) {
    settle(result, events: [immediate.event], generation: immediate.generation) { [self] outcome in
      guard !disposed else { return }
      immediateSends.removeAll { $0.id == immediate.id }
      if immediate.generation == generation {
        switch outcome {
        case .settled:
          break
        case .held:
          queue.push(immediate.event)
        case .retry(let failure):
          queue.push(immediate.event)
          retryLater(failure, events: 1)
        case .parked(let failure):
          queue.push(immediate.event)
          park(failure, events: 1)
        }
      }
      completeDrainsIfSettled()
    }
  }

  // What is left goes `maxWaitMillis` later, unless it is held or parked: then no timer starts, and only the gate's next
  // settle, a flush or a drain sends it.
  private func finishSending(held: Bool = false) {
    sending = false
    draining = false
    if !held, queue.pendingCount > 0 {
      schedule(after: maxWaitMillis)
    }
    completeDrainsIfSettled()
  }

  /// Logs how a send went, then passes on what became of its events. A send answered unimplemented asks the gate again
  /// first, so that events a server stopped serving are held rather than dropped; its outcome waits for the gate to
  /// settle.
  private func settle(
    _ result: BatchResult,
    events: [Event],
    generation: Int,
    then decided: @escaping (Outcome) -> Void
  ) {
    switch result {
    case .failure(let failure) where !failure.isPermanent:
      decided(.retry(failure))
    case .failure(let failure) where failure.code == .unimplemented:
      gate.recheck { [self] fresh in
        // Purged or disposed during the re-ask: nothing is left to keep, or to report dropped.
        guard !disposed, generation == self.generation else {
          decided(.settled)
          return
        }
        // With no fresh answer, the last one is what this call just contradicted, so it decides nothing: the events
        // wait for the gate to settle again, on its failure backoff, never going at once.
        guard fresh else {
          decided(.parked(failure))
          return
        }
        recovered()
        guard gate.allows(Packages.events) else {
          decided(.held)
          return
        }
        dropped(events, failure)
        decided(.settled)
      }
    case .failure(let failure):
      recovered()
      dropped(events, failure)
      decided(.settled)
    case .success(nil):
      recovered()
      logger.warning(
        "Sent \(eventCount(events.count)), but the server's answer could not be read: "
          + "any events it dropped are not reported")
      decided(.settled)
    case .success(let response?):
      recovered()
      if response.accepted < Int64(events.count) {
        warnPartiallyAccepted(response, sent: events)
      }
      logger.debug("Sent \(eventCount(events.count))")
      decided(.settled)
    }
  }

  private func dropped(_ events: [Event], _ failure: TransportError) {
    logger.error("\(eventCount(events.count)) dropped: rejected by the server (\(failure))", error: failure.underlying)
  }

  // The server checks each event on its own and keeps the rest, so a send that succeeded can still lose events,
  // and once the batch is committed this warning is all that is left of them.
  private func warnPartiallyAccepted(_ response: BatchCreateResponse, sent events: [Event]) {
    let reasons = response.droppedByReason.sortedByUTF16Key().map { "\($0.key): \($0.value)" }
    var detail = reasons.isEmpty ? "" : " (dropped: \(reasons.joined(separator: ", ")))"
    var invalid = response.invalidEvents.prefix(Self.maxInvalidReported).map { entry in
      let event = Int(exactly: entry.index).flatMap { events.indices.contains($0) ? events[$0] : nil }
      let name = event.map { "\"\($0.kind)\"" } ?? "event \(entry.index)"
      return "\(name): \(entry.violations.joined(separator: "; "))"
    }
    if response.invalidEvents.count > Self.maxInvalidReported {
      invalid.append("and \(response.invalidEvents.count - Self.maxInvalidReported) more")
    }
    if !invalid.isEmpty {
      detail += ". Invalid events: \(invalid.joined(separator: " | "))"
    }
    logger.warning("The server accepted \(response.accepted) of \(eventCount(events.count))\(detail)")
  }

  private func retryLater(_ failure: TransportError, events: Int) {
    failures += 1
    cancelTimer()
    guard !closed else {
      keptInQueue(failure, events: events)
      return
    }
    let delay = retryDelayMillis()
    reportFailure(failure, events: events, next: "retrying in \(delay) ms")
    schedule(after: delay)
  }

  // Hello's retry, not the dispatcher's backoff, decides when a parked batch goes: `failures` stays as it is, neither
  // counting the park nor cleared by it.
  private func park(_ failure: TransportError, events: Int) {
    parked = true
    cancelTimer()
    guard !closed else {
      keptInQueue(failure, events: events)
      return
    }
    reportFailure(failure, events: events, next: "retrying once CheckCompatibility is asked again")
  }

  private func keptInQueue(_ failure: TransportError, events: Int) {
    logger.warning("Sending \(eventCount(events)) failed (\(failure)); kept in the queue", error: failure.underlying)
  }

  // Only the first failure in a row is a warning, so that an outage logs one, whether its sends retry or park.
  private func reportFailure(_ failure: TransportError, events: Int, next: String) {
    let reason = "Sending \(eventCount(events)) failed (\(failure)); \(next)"
    guard !warned else {
      logger.debug(reason)
      return
    }
    warned = true
    logger.warning("\(reason). Until a send succeeds, failures are logged at debug level", error: failure.underlying)
  }

  // The server answered, so a retry timer waiting out a failing server has nothing left to wait for.
  private func recovered() {
    warned = false
    guard failures > 0 else { return }
    failures = 0
    if timer != nil {
      cancelTimer()
      schedule(after: maxWaitMillis)
    }
  }

  private func retryDelayMillis() -> Int64 {
    let base = max(maxWaitMillis, Self.retryFloorMillis)
    let cap = max(base, Self.retryCapMillis)
    var delay = base
    var doublings = failures - 1
    while doublings > 0, delay < cap {
      delay = delay > cap / 2 ? cap : delay * 2
      doublings -= 1
    }
    let jittered = (Double(delay) * (1 + Self.retryJitter * (2 * random() - 1))).rounded(.towardZero)
    return Int64(exactly: jittered) ?? delay
  }

  private func schedule(after delay: Int64) {
    guard !closed, timer == nil else { return }
    timer = scheduler.runAfter(milliseconds: delay) { [weak self] in
      guard let self else { return }
      timer = nil
      send()
    }
  }

  private func cancelTimer() {
    timer?.cancel()
    timer = nil
  }

  private func completeDrainsIfSettled() {
    if !sending, immediateSends.isEmpty {
      completeDrains()
    }
  }

  private func completeDrains() {
    guard !drainCompletions.isEmpty else { return }
    let completions = drainCompletions
    drainCompletions.removeAll()
    scheduler.run {
      for completion in completions {
        completion()
      }
    }
  }
}

/// "1 event", "2 events".
func eventCount(_ count: Int) -> String {
  count == 1 ? "1 event" : "\(count) events"
}
