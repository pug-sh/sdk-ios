/// A client's state, confined to the worker: restored once the last client's teardown is over, then changed only by the
/// client's ops and the answers to its requests. Besides identity, consent, delivery and the server's Hello, it holds the
/// foreground state (`app_open`, `app_close`) and the current screen (`$url`, `$referrer`).
final class ClientCore: @unchecked Sendable {
  private let configuration: Configuration
  private let logger: SafeLogger
  private let transport: any Transport
  private let scheduler: any Scheduler
  private let propertyMapper: PropertyMapper
  private let factory: EventFactory
  private let fileStorage: FileStorage?
  private let autoProperties: any AutoProperties
  private let installs: InstallTracker
  private let identity: Identity
  private let hello: Hello
  private let dispatcher: EventDispatcher
  private let consent: TrackingConsentController
  private var isDisposed = false
  // From tearDown(then:) on: a restored identify() that settles sends nothing after it.
  private var isClosing = false
  private var identifyCalls = 0
  private var linkedIdentifyCall = 0
  // Counts the identify calls sent and not yet settled, an answer and the re-ask it may start included.
  private var identifiesInFlight = 0
  private var identifiesSettled: [() -> Void] = []
  // The latest identify() while the server can't take it yet, sent once it can, and a call restored from an earlier
  // launch, which goes before it. Their stored copy survives destroy and a killed process: the latest leaves it when
  // sent, and the restored call only once it settles.
  private var keptIdentify: PendingIdentify?
  private var restoredIdentify: PendingIdentify?
  private var isRestoredSending = false
  private let keptStore: KeptIdentifyStore
  // The app as the worker sees it: whether it is on screen, and whether this visit's app_open was captured, which
  // app_close must follow.
  private var isVisible = false
  private var isOpen = false
  // What $url and $referrer report.
  private var screen: String?
  private var screenClass: String?
  private var previousScreen: String?
  // Whether the view controller that set the screen last has disappeared, and whether another screen became current
  // while it was away. Back with none in between, it is the same screen, and a name screen() gave it stays current.
  private var isAutoScreenHidden = false
  private var isAutoScreenReplaced = false

  /// The storage `configuration` asks for: the host's, else files in the platform's directory, else memory.
  static func storage(
    configuration: Configuration,
    platform: any Platform,
    scheduler: any Scheduler
  ) -> (primary: any Pug.Storage, files: FileStorage?) {
    if let storage = configuration.storage {
      return (storage, nil)
    }
    guard let directory = platform.storageDirectory() else {
      configuration.logger.warning(
        "No storage directory is available; state is kept in memory until the app restarts")
      return (Pug.MemoryStorage(), nil)
    }
    // iOS stops an app extension without notice, so it writes each change at once.
    let files = FileStorage(
      directory: directory,
      logger: configuration.logger,
      scheduler: scheduler,
      syncDelayMillis: platform.isAppExtension ? 0 : FileStorage.syncDelayMillis
    )
    return (files, files)
  }

  /// `primary` and `fileStorage` come from `storage(configuration:platform:scheduler:)`.
  init(
    configuration: Configuration,
    transport: any Transport,
    scheduler: any Scheduler,
    platform: any Platform,
    primary: any Pug.Storage,
    fileStorage: FileStorage?,
    ids: any IdGenerator,
    random: @escaping @Sendable () -> Double,
    propertyMapper: PropertyMapper,
    factory: EventFactory
  ) {
    assert(scheduler.isOnWorker)
    let logger = configuration.logger
    let keys = StorageKeys(projectId: configuration.projectId)
    let storage = SafeStorage(primary, logger: logger)
    // Read first, while a failed read can only mean a stored choice that cannot be read: the controller denies it,
    // as it may be an opt-out, and install detection is skipped.
    consent = TrackingConsentController(
      storage: storage,
      key: keys.consent,
      logger: logger,
      defaultConsent: configuration.defaultTrackingConsent,
      persists: configuration.persistTrackingConsent
    )
    let autoProperties = platform.autoProperties(logger: logger)
    let installs = InstallTracker(storage: storage, keys: keys, logger: logger)
    // Before anything this launch writes, so the probe for earlier launches sees only theirs. An extension has a
    // container of its own, where each would look like a new install.
    if configuration.autoInstallEvents, platform.isAppExtension {
      logger.debug("app_install and app_update are not tracked in an app extension")
    } else if configuration.autoInstallEvents {
      installs.check(appVersion: autoProperties.appVersion, installSource: platform.installSource)
    }
    let identity = Identity(
      storage: storage,
      keys: keys,
      logger: logger,
      ids: ids,
      idleTimeoutMillis: configuration.sessionIdleTimeoutMillis,
      maxDurationMillis: configuration.sessionMaxDurationMillis
    )
    let hello = Hello(
      transport: transport,
      logger: logger,
      scheduler: scheduler,
      queueCap: configuration.batchMaxQueueSize,
      random: random
    )
    let queue = EventQueue(
      storage: storage, key: keys.queue, logger: logger, maxQueueSize: configuration.batchMaxQueueSize)
    let dispatcher = EventDispatcher(
      queue: queue,
      transport: transport,
      logger: logger,
      scheduler: scheduler,
      maxSize: configuration.batchMaxSize,
      maxWaitMillis: configuration.batchMaxWaitMillis,
      random: random,
      gate: hello
    )
    self.configuration = configuration
    self.logger = logger
    self.transport = transport
    self.scheduler = scheduler
    self.propertyMapper = propertyMapper
    self.factory = factory
    self.fileStorage = fileStorage
    self.autoProperties = autoProperties
    self.installs = installs
    self.identity = identity
    self.hello = hello
    self.dispatcher = dispatcher
    keptStore = KeptIdentifyStore(storage: storage, key: keys.keptIdentify, logger: logger)
    hello.onChange { [weak self] in self?.helloChanged() }
  }

  var trackingConsent: Pug.TrackingConsent {
    consent.consent
  }

  var isConsentPending: Bool {
    consent.isPending
  }

  // Built for each call, so its closure lives only as long as the purge.
  private var purge: Purge {
    Purge(identity: identity, dispatcher: dispatcher, logger: logger) { [self] in
      dropKeptIdentify("tracking consent was denied")
    }
  }

  /// Brings the device in line with consent, tracks this launch's install or update, dated `startTime`, and starts
  /// delivering what earlier launches left.
  func start(at startTime: Int64) {
    assert(scheduler.isOnWorker)
    consent.enforceAtInit(purging: purge)
    // Dated at initialize: the launch's app_open was dated on the main thread, and may precede this.
    installs.emit { kind, properties in captureInstall(kind, properties, at: startTime) }
    dispatcher.start()
    restoreKeptIdentify()
    // Asked once state is restored; no call waits for the answer, and what may not run yet waits.
    if consent.isGranted, !configuration.dryRun {
      hello.start()
    }
    if configuration.dryRun {
      logger.warning("dryRun is on: events and identify() are logged, never sent")
    }
    logger.debug("Pug started for project \"\(configuration.projectId)\"")
  }

  /// Returns whether consent let the event through, which the lifecycle and install state follow.
  @discardableResult
  func capture(
    _ kind: String,
    _ custom: [String: PropertyValue],
    at callTime: Int64,
    occurTime: Int64? = nil,
    immediate: Bool = false
  ) -> Bool {
    assert(scheduler.isOnWorker)
    guard consent.isGranted else {
      logger.debug("Event \"\(kind)\" was dropped: tracking consent is denied")
      return false
    }
    let sessionId = identity.sessionId(at: callTime)
    guard
      let event = factory.create(
        kind: kind,
        customProperties: custom,
        autoProperties: currentAutoProperties(),
        distinctId: identity.distinctId,
        sessionId: sessionId,
        occurTimeMillis: occurTime ?? callTime
      )
    else { return false }
    if configuration.dryRun {
      logger.debug("dryRun: event \"\(kind)\" was not sent")
      return true
    }
    if immediate {
      dispatcher.sendNow(event)
    } else {
      dispatcher.enqueue(event)
    }
    logger.debug("Tracked \"\(kind)\"")
    return true
  }

  func identify(_ externalId: String, traits: [String: JSONValue]) {
    assert(scheduler.isOnWorker)
    guard consent.isGranted else {
      logger.debug("identify() was dropped: tracking consent is denied")
      return
    }
    guard !configuration.dryRun else {
      logger.debug("dryRun: identify() was not sent")
      return
    }
    identifyCalls &+= 1
    let identify = PendingIdentify(
      externalId: externalId,
      traits: traits,
      anonymousId: identity.anonymousId,
      call: identifyCalls,
      restored: false
    )
    // The latest call stands: it replaces a kept one, and is kept itself while identify holds or a restored call goes
    // first.
    guard hello.allows(Packages.profiles), restoredIdentify == nil else {
      keep(identify)
      return
    }
    if keptIdentify != nil {
      keep(nil)
    }
    send(identify)
  }

  func reset(at now: Int64) {
    assert(scheduler.isOnWorker)
    dropKeptIdentify("reset() ran")
    if consent.isGranted {
      identity.reset(at: now)
      // Queued events keep the outgoing user's distinct id: send them rather than hold them.
      dispatcher.flush()
    } else {
      identity.clear()
    }
    logger.debug("reset() cleared the identity; the next event starts a new one")
  }

  func rotateSession(at now: Int64) {
    assert(scheduler.isOnWorker)
    guard consent.isGranted else {
      logger.debug("rotateSession() was ignored: tracking consent is denied")
      return
    }
    identity.rotateSession(at: now)
  }

  func showScreen(_ name: String, screenClass: String?, at callTime: Int64) {
    assert(scheduler.isOnWorker)
    let shown = name.truncatedUTF8(maxBytes: Limits.maxStringBytes)
    if shown.utf8.count != name.utf8.count {
      logger.warning("A screen name was truncated to \(Limits.maxStringBytes) bytes")
    }
    guard !shown.isUTF8Equal(screen) else {
      logger.debug("A screen view was not tracked: the screen is the current one")
      return
    }
    if isAutoScreenHidden {
      isAutoScreenReplaced = true
    }
    previousScreen = screen
    screen = shown
    self.screenClass = screenClass
    captureScreenView(shown, screenClass: screenClass, at: callTime)
  }

  func showAutoScreen(_ name: String, screenClass: String?, isReturning: Bool, at callTime: Int64) {
    assert(scheduler.isOnWorker)
    defer {
      isAutoScreenHidden = false
      isAutoScreenReplaced = false
    }
    if isReturning, !isAutoScreenReplaced {
      logger.debug("A screen view was not tracked: its view controller is back on the current screen")
      return
    }
    showScreen(name, screenClass: screenClass, at: callTime)
  }

  func hideAutoScreen() {
    assert(scheduler.isOnWorker)
    isAutoScreenHidden = true
  }

  func flush() {
    assert(scheduler.isOnWorker)
    // A parked batch waits for the gate's next settle, however often the app flushes.
    drainAndPersist(unpark: false)
  }

  func setConsent(_ value: Pug.TrackingConsent, at now: Int64) {
    assert(scheduler.isOnWorker)
    let wasGranted = consent.isGranted
    consent.set(value, purging: purge)
    // An opt-out and its purge must survive a process killed before the write-behind.
    fileStorage?.sync()
    logger.debug("Tracking consent is now \(value)")
    if value == .denied {
      // The identity that saw this visit's app_open is gone; the next visit opens afresh.
      isOpen = false
      hello.pause()
    } else if !wasGranted {
      if !configuration.dryRun {
        hello.start()
      }
      // What a launch would have tracked, had consent allowed it then.
      installs.emit { kind, properties in captureInstall(kind, properties, at: now) }
      if isVisible {
        open(at: now)
        if let screen {
          captureScreenView(screen, screenClass: screenClass, at: now)
        }
      }
    }
  }

  func enterForeground(at now: Int64) {
    assert(scheduler.isOnWorker)
    isVisible = true
    hello.foreground()
    open(at: now)
  }

  func enterBackground(at now: Int64, then settled: @escaping @Sendable () -> Void) {
    assert(scheduler.isOnWorker)
    isVisible = false
    if configuration.autoOpenCloseEvents, isOpen, capture(Pug.Events.appClose, [:], at: now, immediate: true) {
      isOpen = false
    }
    // The app may be suspended or killed from here on: whatever is queued gets its send now.
    drainAndPersist(then: settled)
  }

  /// Sends what is queued and waits for the network, for at most `Client.teardownTimeoutMillis`, then lets go of
  /// storage and runs `finished`. What stays undelivered stays stored.
  func tearDown(then finished: @escaping @Sendable () -> Void) {
    assert(scheduler.isOnWorker)
    isClosing = true
    dispatcher.close()
    let deadline = scheduler.runAfter(milliseconds: Client.teardownTimeoutMillis) { [self] in
      logger.warning("Pug.destroy() stopped waiting for the network after \(Client.teardownTimeoutMillis) ms")
      dispose(then: finished)
    }
    dispatcher.drain { [self] in
      whenIdentifiesSettle { [self] in
        deadline.cancel()
        dispose(then: finished)
      }
    }
    // Nothing is asked from here on, and the ask in flight ends, so destroy never waits for Hello: a send or identify
    // waiting on its re-ask settles now, with no fresh answer, and is kept for the next launch, while the last answer
    // decides the final flush, whose sends run on a later turn. Closed only once the drain has started, which would
    // otherwise send again the batch this parks.
    hello.close()
  }

  // Runs once, whichever of the network and the deadline comes first: disposing completes the drain as well.
  private func dispose(then finished: @Sendable () -> Void) {
    guard !isDisposed else { return }
    isDisposed = true
    hello.destroy()
    dispatcher.dispose()
    // Answers from here on are ignored, so an identify the server applied later would go unrecorded.
    transport.cancelAll()
    fileStorage?.sync()
    let undelivered = dispatcher.undelivered
    if undelivered > 0 {
      logger.debug("Keeping \(eventCount(undelivered)) for the next Pug.initialize()")
    }
    if restoredIdentify != nil || keptIdentify != nil {
      logger.debug("Keeping identify() for the next Pug.initialize()")
    }
    logger.debug("Pug was destroyed")
    finished()
  }

  private func send(_ identify: PendingIdentify) {
    identifiesInFlight += 1
    transport.identify(requestFor(identify)) { [self] result in
      scheduler.run { [self] in identified(identify, result) }
    }
  }

  // Only the first identify() links the anonymous history to the user, so a call made under the current anonymous id
  // leaves it out once one has linked it. Decided as the call is sent, since a kept or restored call can wait behind
  // the call that links it.
  private func requestFor(_ identify: PendingIdentify) -> IdentifyRequest {
    let isLinked = identity.isCurrentAnonymousId(identify.anonymousId) && identity.externalId != nil
    return IdentifyRequest(
      externalId: identify.externalId,
      traits: identify.traits,
      anonymousId: isLinked ? nil : identify.anonymousId
    )
  }

  private func identified(_ identify: PendingIdentify, _ result: Result<Void, TransportError>) {
    // An answer after dispose, for a call it cancelled or not, changes nothing: what waits stays as dispose stored it,
    // for the next launch.
    guard !isDisposed else {
      identifySettled()
      return
    }
    switch result {
    // Answered unimplemented, the server may have changed under the app: Hello is asked again before anything is
    // dropped.
    case .failure(let failure) where failure.code == .unimplemented:
      hello.recheck { [self] fresh in
        if !keptAfterUnimplemented(identify, fresh: fresh) {
          logger.error("identify() failed (\(failure))", error: failure.underlying)
          settled(identify)
        }
        identifySettled()
      }
      return
    case .failure(let failure):
      logger.error("identify() failed (\(failure))", error: failure.underlying)
    // A reset() or an opt-out during the request: linking now would bring back the identity the host just cleared.
    case .success where !identity.isCurrentAnonymousId(identify.anonymousId):
      logger.debug("identify() finished after the identity was reset; it was not applied")
    case .success where identify.call < linkedIdentifyCall:
      logger.debug("identify() finished after a later identify(); the later one stands")
    case .success:
      identity.link(identify.externalId)
      linkedIdentifyCall = identify.call
      logger.debug("identify() succeeded")
    }
    settled(identify)
    identifySettled()
  }

  // Returns false when a fresh answer lets identify run, so the call failed. Otherwise the call is kept: identify now
  // holds, or the re-ask brought no answer, which leaves only the one the unimplemented contradicted. A reset(), an
  // opt-out or, for a call this launch made, a later identify() meanwhile settles it instead.
  private func keptAfterUnimplemented(_ identify: PendingIdentify, fresh: Bool) -> Bool {
    if fresh, hello.allows(Packages.profiles) {
      return false
    }
    if identify.restored {
      // A restored call stays first, and stored, for the next answer that lets identify run, unless a reset() or an
      // opt-out dropped it meanwhile.
      if restoredIdentify?.call == identify.call {
        isRestoredSending = false
      }
    } else if !identity.isCurrentAnonymousId(identify.anonymousId) {
      logger.debug("identify() finished after the identity was reset; it was not applied")
    } else if identify.call != identifyCalls {
      logger.debug("identify() finished after a later identify(); the later one stands")
    } else {
      // The ask that settled the re-ask already ran the change listener, so the call waits for the next one.
      keep(identify)
    }
    return true
  }

  private func identifySettled() {
    identifiesInFlight -= 1
    guard identifiesInFlight == 0 else { return }
    let settled = identifiesSettled
    identifiesSettled.removeAll()
    for work in settled {
      work()
    }
  }

  // Hello settled, answered or not: queued events go if they may, a parked batch with them, and so does a kept
  // identify, a restored one first.
  private func helloChanged() {
    dispatcher.gateChanged()
    sendWaiting()
  }

  // Sends the identify() that waits, once identify may run: a restored call, then the latest once the restored one
  // settles. Nothing new goes once teardown has begun.
  private func sendWaiting() {
    guard !isClosing, !isRestoredSending, let next = restoredIdentify ?? keptIdentify else { return }
    guard hello.allows(Packages.profiles) else { return }
    if next.restored {
      isRestoredSending = true
    } else {
      keep(nil)
    }
    send(next)
  }

  // A restored call that settled, sent or failed, leaves the store, and the latest call may follow it. Matched by its
  // call number, which no longer matches once a reset() or an opt-out dropped it.
  private func settled(_ identify: PendingIdentify) {
    guard restoredIdentify?.call == identify.call else { return }
    restoredIdentify = nil
    isRestoredSending = false
    saveKept()
    sendWaiting()
  }

  // The kept identify() changed, and so does the copy the next launch restores.
  private func keep(_ identify: PendingIdentify?) {
    keptIdentify = identify
    saveKept()
  }

  // In the order the calls go: a restored one, then the latest.
  private func saveKept() {
    keptStore.save([restoredIdentify, keptIdentify].compactMap { $0?.stored })
  }

  // The calls an earlier launch kept, once consent's start-up purge has run, take this launch's first call numbers: the
  // first goes before any other, and a second waits behind it as the latest. A dryRun launch neither restores them nor
  // removes them.
  private func restoreKeptIdentify() {
    guard !configuration.dryRun else { return }
    let calls = keptStore.load()
    guard let first = calls.first else { return }
    restoredIdentify = nextCall(first, restored: true)
    keptIdentify = calls.dropFirst().first.map { nextCall($0, restored: false) }
    logger.debug("identify() from an earlier launch waits for the server")
  }

  // A stored call, numbered as this launch's next.
  private func nextCall(_ stored: StoredIdentify, restored: Bool) -> PendingIdentify {
    identifyCalls &+= 1
    return PendingIdentify(
      externalId: stored.externalId,
      traits: stored.traits,
      anonymousId: stored.anonymousId,
      call: identifyCalls,
      restored: restored
    )
  }

  // Storage may hold a call that memory doesn't, in a dryRun launch or at the start-up purge before the restore, so the
  // stored copy goes either way.
  private func dropKeptIdentify(_ reason: String) {
    keptStore.save([])
    guard restoredIdentify != nil || keptIdentify != nil else { return }
    restoredIdentify = nil
    isRestoredSending = false
    keptIdentify = nil
    logger.debug("identify() was dropped: \(reason) while it waited for the server")
  }

  private func whenIdentifiesSettle(_ work: @escaping () -> Void) {
    if identifiesInFlight == 0 {
      work()
    } else {
      identifiesSettled.append(work)
    }
  }

  private func currentAutoProperties() -> [String: Any] {
    var properties = autoProperties.current()
    if let screen {
      properties["$url"] = screen
    }
    if let previousScreen {
      properties["$referrer"] = previousScreen
    }
    return properties
  }

  private func captureInstall(_ kind: String, _ properties: [String: String], at time: Int64) -> Bool {
    capture(kind, propertyMapper.mapCustom(kind: kind, properties), at: time)
  }

  private func captureScreenView(_ name: String, screenClass: String?, at callTime: Int64) {
    var properties = ["screenName": name]
    properties["screenClass"] = screenClass
    capture(Pug.Events.screenView, propertyMapper.mapCustom(kind: Pug.Events.screenView, properties), at: callTime)
  }

  private func open(at now: Int64) {
    guard configuration.autoOpenCloseEvents, !isOpen else { return }
    isOpen = capture(Pug.Events.appOpen, [:], at: now)
  }

  /// Sends every queued event, backoff or not, a parked batch too when `unpark` is set, and writes storage now and again
  /// once the sends and identify calls settle, when `settled` runs.
  private func drainAndPersist(unpark: Bool = true, then settled: (@Sendable () -> Void)? = nil) {
    dispatcher.drain(unpark: unpark) { [self] in
      whenIdentifiesSettle { [self] in
        if !isDisposed {
          fileStorage?.sync()
        }
        settled?()
      }
    }
    fileStorage?.sync()
  }
}

/// One identify() call: what it sends, the anonymous id it was made under, its place among the calls, and whether an
/// earlier launch made it.
private struct PendingIdentify: Sendable {
  let externalId: String
  let traits: [String: JSONValue]
  let anonymousId: String
  let call: Int
  let restored: Bool

  // As the next launch restores it.
  var stored: StoredIdentify {
    StoredIdentify(externalId: externalId, traits: traits, anonymousId: anonymousId)
  }
}

/// What opting out purges.
private struct Purge: ConsentPurge {
  let identity: Identity
  let dispatcher: EventDispatcher
  let logger: SafeLogger
  // The kept identify() is pending outbound data too: it goes wherever the queue goes.
  let dropKeptIdentify: () -> Void

  var isIdentified: Bool {
    identity.externalId != nil
  }

  func dropQueue() {
    let dropped = dispatcher.clear()
    if dropped > 0 {
      logger.debug("Dropped \(eventCount(dropped)) unsent: tracking consent is denied")
    }
    dropKeptIdentify()
  }

  func forgetIdentity() {
    identity.clear()
  }
}
