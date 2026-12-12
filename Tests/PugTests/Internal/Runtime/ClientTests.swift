import Foundation
import Testing

@testable import Pug

struct ClientTests {
  private static let project = "proj_1"
  private static let start: Int64 = 1_760_000_000_000
  private static let hour: Int64 = 3_600_000
  private static let holdRecheckMillis: Int64 = 300_000

  // public.protocol.v1.PackageStatus, by wire number.
  private static let served = 1
  private static let disabled = 3

  /// Reads as empty, and fails every write.
  private final class UnwritableStorage: Pug.Storage {
    private struct ReadOnly: Error {}

    func string(forKey key: String) -> String? {
      nil
    }

    func setString(_ value: String, forKey key: String) throws {
      throw ReadOnly()
    }

    func removeValue(forKey key: String) throws {
      throw ReadOnly()
    }
  }

  /// Records like its base, and runs `onWarning` after each warning.
  private struct HookLogger: Pug.Logger {
    let base: RecordingLogger
    let onWarning: @Sendable (String) -> Void

    func debug(_ message: String) {
      base.debug(message)
    }

    func warning(_ message: String, error: (any Error)?) {
      base.warning(message, error: error)
      onWarning(message)
    }

    func error(_ message: String, error: (any Error)?) {
      base.error(message, error: error)
    }
  }

  /// Records like its base, and reads a consent getter at every line, as a logger that adds it to each might.
  private struct ConsentReadingLogger: Pug.Logger {
    let base: RecordingLogger
    let client: Locked<Client?>

    func debug(_ message: String) {
      base.debug(message)
      _ = client.withLock { $0 }?.isTrackingEnabled
    }

    func warning(_ message: String, error: (any Error)?) {
      base.warning(message, error: error)
      _ = client.withLock { $0 }?.isTrackingEnabled
    }

    func error(_ message: String, error: (any Error)?) {
      base.error(message, error: error)
    }
  }

  private let scheduler: TestScheduler
  private let transport: FakeTransport
  private let logger = RecordingLogger()
  private let storage = Pug.MemoryStorage()
  private let keys = StorageKeys(projectId: ClientTests.project)
  private let ids = SequentialIds()
  private let platform = FakePlatform()

  init() {
    let scheduler = TestScheduler(startMillis: Self.start)
    self.scheduler = scheduler
    transport = FakeTransport { scheduler.currentTime }
  }

  @Test("an event carries the session, the anonymous id and the time of the call")
  func eventIdentity() throws {
    let client = try makeClient { $0.batchMaxSize = 1 }

    scheduler.advanceTime(by: 1_000)
    client.track("add_to_cart", properties: ["productId": "p1", "quantity": 2], options: nil)
    scheduler.runCurrent()

    let event = try transport.batches.single().single()
    #expect(event.kind == "add_to_cart")
    #expect(event.occurTimeMillis == Self.start + 1_000)
    #expect(event.distinctId.hasPrefix("anon-"))
    #expect(event.sessionId.isUUID)
    #expect(event.customProperties == ["productId": .string("p1"), "quantity": .int(2)])
    #expect(event.autoProperties["$projectId"] == .string(Self.project))
  }

  @Test("properties are read during the call")
  func propertiesReadDuringCall() throws {
    final class Counter: CustomStringConvertible {
      var value = 1

      var description: String {
        "\(value)"
      }
    }
    let client = try makeClient { $0.batchMaxSize = 1 }
    let counter = Counter()

    client.track("tick", properties: ["count": counter], options: nil)
    counter.value = 2
    scheduler.runCurrent()

    #expect(try transport.batches.single().single().customProperties == ["count": .string("1")])
  }

  @Test("an untyped well-known event without a required property gets a debug hint")
  func missingRequiredHint() throws {
    let client = try makeClient()

    client.track("add_to_cart", properties: ["price": 10], options: nil)
    client.track("add_to_cart", properties: ["productId": "p1"], options: nil)
    client.track("checkout", properties: nil, options: nil)

    #expect(
      logger.debugs.filter { $0.contains("missing") } == ["Event \"add_to_cart\" is missing its required \"productId\""]
    )
  }

  @available(macOS 13, iOS 16, tvOS 16, watchOS 9, *)
  @Test("a number for an untyped well-known duration property is sent as it is, with a warning")
  func numericDurations() throws {
    let client = try makeClient { $0.batchMaxSize = 3 }

    client.track("video_play", properties: ["videoId": "v1", "position": 1_500], options: nil)
    client.track("video_play", properties: ["videoId": "v1", "position": 1.5], options: nil)
    client.track("video_play", properties: ["videoId": "v1", "position": Duration.milliseconds(1_500)], options: nil)
    scheduler.runCurrent()

    #expect(
      try transport.batches.single().map { $0.customProperties["position"] } == [
        .int(1_500), .double(1.5), .duration(seconds: 1, nanos: 500_000_000),
      ]
    )
    let warning = "Property \"position\" on event \"video_play\" takes a Duration; the number given is sent as it is"
    #expect(logger.warnings == [warning, warning])
  }

  @Test("an event tracked on the main thread reads the device anew, as after a rotation")
  func refreshesDevice() throws {
    let client = try makeClient()

    client.track("a", properties: nil, options: nil)
    client.screen("Home")

    #expect(platform.deviceRefreshes == 2)
  }

  @Test("a screen name that differs from the current one only in its Unicode normalization is a new screen")
  func screenNormalization() throws {
    let client = try makeClient { $0.batchMaxSize = 2 }

    client.screen("Caf\u{E9}")
    client.screen("Cafe\u{301}")
    scheduler.runCurrent()

    #expect(transport.kinds == [["screen_view", "screen_view"]])
  }

  @Test("a timestamp option sets when the event happened")
  func timestamp() throws {
    let client = try makeClient { $0.batchMaxSize = 1 }

    client.track("imported", properties: nil, options: Pug.TrackOptions(timestamp: Date(timeIntervalSince1970: 0.042)))
    scheduler.runCurrent()

    #expect(try transport.batches.single().single().occurTimeMillis == 42)
  }

  @Test("an invalid kind is dropped")
  func invalidKind() throws {
    let client = try makeClient()

    client.track("add to cart", properties: nil, options: nil)
    client.track(" ", properties: nil, options: nil)
    client.flush()
    scheduler.advanceUntilIdle()

    #expect(transport.batches.isEmpty)
    #expect(logger.warnings.count == 2)
  }

  @Test("an immediate event is sent on its own")
  func immediate() throws {
    let client = try makeClient()
    // Hello answers first.
    scheduler.runCurrent()

    client.track("queued", properties: nil, options: nil)
    client.track("urgent", properties: nil, options: Pug.TrackOptions(immediate: true))
    scheduler.runCurrent()

    #expect(transport.kinds == [["urgent"]])
  }

  @Test("typed events are mapped from their schema")
  func typed() throws {
    let client = try makeClient { $0.batchMaxSize = 1 }

    client.trackTyped(WellKnownEvents.videoPlay, ["v1", 1.5], extras: ["quality": "hd"], options: nil)
    scheduler.runCurrent()

    let event = try transport.batches.single().single()
    #expect(event.kind == "video_play")
    #expect(
      event.customProperties == [
        "videoId": .string("v1"), "position": .duration(seconds: 1, nanos: 500_000_000), "quality": .string("hd"),
      ]
    )
  }

  @Test("nothing is tracked or identified while consent is denied")
  func deniedTracksNothing() throws {
    let client = try makeClient { $0.defaultTrackingConsent = .denied }

    client.track("a", properties: nil, options: nil)
    client.identify("user-1", traits: nil)
    client.rotateSession()
    client.flush()
    scheduler.advanceUntilIdle()

    #expect(transport.batches.isEmpty)
    #expect(transport.identifies.isEmpty)
    #expect(keys.all.allSatisfy { storage.string(forKey: $0) == nil })
    #expect(logger.debugs.contains("Event \"a\" was dropped: tracking consent is denied"))
    #expect(logger.debugs.contains("identify() was dropped: tracking consent is denied"))
  }

  @Test("dryRun logs events and identify without sending them")
  func dryRun() throws {
    let client = try makeClient { $0.dryRun = true }

    client.track("a", properties: nil, options: Pug.TrackOptions(immediate: true))
    client.identify("user-1", traits: nil)
    client.flush()
    scheduler.advanceUntilIdle()

    #expect(transport.batches.isEmpty)
    #expect(transport.identifies.isEmpty)
    #expect(logger.debugs.contains("dryRun: event \"a\" was not sent"))
    #expect(logger.debugs.contains("dryRun: identify() was not sent"))
    #expect(logger.warnings == ["dryRun is on: events and identify() are logged, never sent"])
  }

  @Test("the first identify links the anonymous id, and later events carry the external id")
  func identifyLinks() throws {
    let client = try makeClient { $0.batchMaxSize = 1 }

    client.track("before", properties: nil, options: nil)
    client.identify("user-1", traits: ["plan": "pro"])
    scheduler.runCurrent()
    let anonymousId = try transport.batches.single().single().distinctId
    client.track("after", properties: nil, options: nil)
    client.identify("user-1", traits: nil)
    scheduler.runCurrent()

    #expect(
      transport.identifies == [
        IdentifyRequest(externalId: "user-1", traits: ["plan": .string("pro")], anonymousId: anonymousId),
        IdentifyRequest(externalId: "user-1", traits: [:], anonymousId: nil),
      ]
    )
    #expect(try transport.batches.last?.single().distinctId == "user-1")
    #expect(storage.string(forKey: keys.externalId) == "user-1")
  }

  @Test("a failed identify is logged and leaves the user anonymous")
  func failedIdentify() throws {
    transport.failNextIdentify(.invalidArgument)
    let client = try makeClient()

    client.identify("user-1", traits: nil)
    scheduler.runCurrent()

    #expect(logger.errors == ["identify() failed (invalid_argument: scripted)"])
    #expect(storage.string(forKey: keys.externalId) == nil)
    // Only unimplemented asks Hello again.
    #expect(transport.helloRequests.count == 1)
  }

  @Test("identify drops blank and reserved ids")
  func identifyDropsInvalidIds() throws {
    let client = try makeClient()

    client.identify(" ", traits: nil)
    client.identify("cookieless-abc", traits: nil)
    client.identify("crawler-abc", traits: nil)
    scheduler.runCurrent()

    #expect(transport.identifies.isEmpty)
    #expect(
      logger.errors == [
        "identify() was dropped: externalId is blank",
        "identify() was dropped: externalId may not start with \"cookieless-\"",
        "identify() was dropped: externalId may not start with \"crawler-\"",
      ]
    )
  }

  @Test("a reset during identify wins")
  func resetDuringIdentify() throws {
    let client = try makeClient()
    transport.hold()

    client.identify("user-1", traits: nil)
    scheduler.runCurrent()
    client.reset()
    scheduler.runCurrent()
    transport.releaseAll()
    scheduler.runCurrent()

    #expect(storage.string(forKey: keys.externalId) == nil)
    #expect(logger.debugs.contains("identify() finished after the identity was reset; it was not applied"))
  }

  @Test("an opt-out during identify wins")
  func optOutDuringIdentify() throws {
    let client = try makeClient()
    transport.hold()

    client.identify("user-1", traits: nil)
    scheduler.runCurrent()
    client.optOutTracking()
    client.optInTracking()
    scheduler.runCurrent()
    transport.releaseAll()
    scheduler.runCurrent()

    #expect(storage.string(forKey: keys.externalId) == nil)
    #expect(storage.string(forKey: keys.profile) == nil)
  }

  @Test("the last identify called wins, whichever finishes last")
  func lastIdentifyWins() throws {
    let client = try makeClient()
    // Hello answers first.
    scheduler.runCurrent()
    transport.hold()

    client.identify("user-1", traits: nil)
    client.identify("user-2", traits: nil)
    scheduler.runCurrent()
    transport.release(1)
    scheduler.runCurrent()
    transport.release(0)
    scheduler.runCurrent()

    #expect(storage.string(forKey: keys.externalId) == "user-2")
    #expect(logger.debugs.contains("identify() finished after a later identify(); the later one stands"))
  }

  @Test("reset starts a new identity and sends what the last user queued")
  func reset() throws {
    let client = try makeClient()
    client.identify("user-1", traits: nil)
    scheduler.runCurrent()
    client.track("before", properties: nil, options: nil)
    scheduler.runCurrent()

    client.reset()
    scheduler.runCurrent()
    client.track("after", properties: nil, options: nil)
    client.flush()
    scheduler.runCurrent()

    let events = try transport.batches.map { try $0.single() }
    try #require(events.count == 2)
    #expect(events[0].kind == "before")
    #expect(events[0].distinctId == "user-1")
    #expect(events[1].distinctId.hasPrefix("anon-"))
    #expect(events[0].sessionId != events[1].sessionId)
    #expect(storage.string(forKey: keys.externalId) == nil)
  }

  @Test("reset while consent is denied clears an identity kept from before")
  func resetWhileDenied() throws {
    storage.setString(#"{"anonymousId":"anon-1","externalId":"user-1"}"#, forKey: keys.profile)
    storage.setString("user-1", forKey: keys.externalId)
    let client = try makeClient { $0.defaultTrackingConsent = .denied }

    client.reset()
    scheduler.runCurrent()

    #expect(storage.string(forKey: keys.profile) == nil)
    #expect(storage.string(forKey: keys.externalId) == nil)
  }

  @Test("rotateSession starts a new session for the same user")
  func rotateSession() throws {
    let client = try makeClient { $0.batchMaxSize = 1 }

    client.track("a", properties: nil, options: nil)
    client.rotateSession()
    client.track("b", properties: nil, options: nil)
    scheduler.runCurrent()

    let events = try transport.batches.map { try $0.single() }
    try #require(events.count == 2)
    #expect(events[0].sessionId != events[1].sessionId)
    #expect(events[0].distinctId == events[1].distinctId)
  }

  @Test("opting out drops queued events unsent and forgets the identity")
  func optOut() throws {
    let client = try makeClient()
    // Hello answers first.
    scheduler.runCurrent()
    client.identify("user-1", traits: nil)
    client.track("a", properties: nil, options: nil)
    scheduler.runCurrent()

    client.optOutTracking()
    client.flush()
    scheduler.advanceUntilIdle()

    #expect(transport.batches.isEmpty)
    #expect(keys.all.filter { $0 != keys.consent }.allSatisfy { storage.string(forKey: $0) == nil })
    #expect(storage.string(forKey: keys.consent) == "denied")
    #expect(logger.debugs.contains("Dropped 1 event unsent: tracking consent is denied"))
  }

  @Test("opting back in starts a fresh identity")
  func optBackIn() throws {
    let client = try makeClient { $0.batchMaxSize = 1 }
    client.track("a", properties: nil, options: nil)
    scheduler.runCurrent()

    client.optOutTracking()
    client.optInTracking()
    client.track("b", properties: nil, options: nil)
    scheduler.runCurrent()

    let events = try transport.batches.map { try $0.single() }
    try #require(events.count == 2)
    #expect(events[0].distinctId != events[1].distinctId)
    #expect(events[0].sessionId != events[1].sessionId)
  }

  @Test("a stored opt-out purges the stored identity and queue at start")
  func storedOptOut() throws {
    storage.setString("denied", forKey: keys.consent)
    storage.setString(#"{"anonymousId":"anon-1"}"#, forKey: keys.profile)
    storage.setString("[\(EventJSON.encode(event("a")))]", forKey: keys.queue)
    let client = try makeClient()

    scheduler.runCurrent()

    #expect(storage.string(forKey: keys.profile) == nil)
    #expect(storage.string(forKey: keys.queue) == nil)
    #expect(storage.string(forKey: keys.consent) == "denied")
    #expect(client.trackingConsent == .denied)
    #expect(!client.isConsentPending)
    #expect(!client.isTrackingEnabled)
  }

  @Test("the consent getters answer with the latest choice at once")
  func gettersAnswerAtOnce() throws {
    let client = try makeClient()

    client.optOutTracking()

    #expect(client.trackingConsent == .denied)
    #expect(!client.isConsentPending)
    #expect(!client.isTrackingEnabled)
    #expect(logger.warnings.isEmpty)
  }

  @Test("the consent getters report the restored choice once started")
  func gettersReportRestored() throws {
    storage.setString("granted", forKey: keys.consent)
    let client = try makeClient { $0.defaultTrackingConsent = .denied }

    scheduler.runCurrent()

    #expect(client.trackingConsent == .granted)
    #expect(!client.isConsentPending)
    #expect(client.isTrackingEnabled)
  }

  @Test("the consent getters report the default as pending")
  func gettersReportDefault() throws {
    let client = try makeClient()

    scheduler.runCurrent()

    #expect(client.trackingConsent == .granted)
    #expect(client.isConsentPending)
  }

  @Test("the consent getters answer unknown at once before start-up has read consent")
  func gettersBeforeStartUp() throws {
    let client = try makeClient(after: Teardown())

    scheduler.runCurrent()

    #expect(client.trackingConsent == nil)
    #expect(client.isConsentPending)
    #expect(!client.isTrackingEnabled)
    #expect(
      logger.warnings == [
        "Tracking consent was asked for before Pug read it from storage; it is reported as unknown. Ask from "
          + "Pug.whenConsentReady() instead"
      ]
    )
  }

  @Test("a logger that reads consent hears once that it is unknown, rather than without end")
  func consentReadingLogger() throws {
    let running = Locked<Client?>(nil)
    let client = try makeClient(after: Teardown()) { $0.logger = ConsentReadingLogger(base: logger, client: running) }
    running.withLock { $0 = client }

    #expect(!client.isTrackingEnabled)
    #expect(!client.isTrackingEnabled)

    #expect(logger.entries.filter { $0.message.contains("reported as unknown") }.count == 1)
  }

  @Test("an opt-out queued behind the call that filled a batch drops that batch unsent")
  func optOutBeforeSend() throws {
    let previous = Teardown()
    let client = try makeClient(after: previous) { $0.batchMaxSize = 1 }

    client.track("a", properties: nil, options: nil)
    client.optOutTracking()
    previous.finish()
    scheduler.advanceUntilIdle()

    #expect(transport.batches.isEmpty)
  }

  @Test("a choice made before start-up has read consent wins over the stored one")
  func choiceBeforeStartUp() throws {
    storage.setString("granted", forKey: keys.consent)
    let previous = Teardown()
    let client = try makeClient(after: previous)

    client.optOutTracking()
    previous.finish()
    scheduler.runCurrent()

    #expect(client.trackingConsent == .denied)
    #expect(!client.isConsentPending)
    #expect(storage.string(forKey: keys.consent) == "denied")
  }

  @Test("a consent getter answers for one moment while consent changes on other threads")
  func getterMoment() throws {
    storage.setString("denied", forKey: keys.consent)
    let previous = Teardown()
    let running = Locked<Client?>(nil)
    let isInterleaved = Locked(false)
    // The warning that consent is unknown runs host code inside the getter. There the user opts in, then start-up
    // reads the stored opt-out, which that earlier opt-in overrides.
    let interleaving = HookLogger(base: logger) { [scheduler] message in
      guard message.contains("reported as unknown"), !isInterleaved.withLock({ $0 }) else { return }
      isInterleaved.withLock { $0 = true }
      running.withLock { $0 }?.optInTracking()
      previous.finish()
      scheduler.runCurrent()
    }
    let client = try makeClient(after: previous) { $0.logger = interleaving }
    running.withLock { $0 = client }

    #expect(client.trackingConsent == nil)
    #expect(client.trackingConsent == .granted)
    #expect(storage.string(forKey: keys.consent) == "granted")
  }

  @Test("whenConsentReady runs on the main thread once start-up has read the stored choice")
  @MainActor
  func whenConsentReadyWaits() throws {
    storage.setString("granted", forKey: keys.consent)
    let previous = Teardown()
    let client = try makeClient(after: previous) { $0.defaultTrackingConsent = .denied }
    let seen = Locked<[ConsentAnswer]>([])

    client.whenConsentReady {
      seen.withLock { $0.append(ConsentAnswer(consent: client.trackingConsent, isPending: client.isConsentPending)) }
    }
    scheduler.runCurrent()
    platform.runMainThread()
    #expect(seen.withLock { $0 }.isEmpty)

    previous.finish()
    scheduler.runCurrent()
    #expect(seen.withLock { $0 }.isEmpty)
    platform.runMainThread()

    #expect(seen.withLock { $0 } == [ConsentAnswer(consent: .granted, isPending: false)])
    #expect(logger.warnings.isEmpty)
  }

  @Test("whenConsentReady after start-up runs on the main thread's next turn, once")
  @MainActor
  func whenConsentReadyAfterStartUp() throws {
    let client = try makeClient()
    scheduler.runCurrent()
    let runs = Locked(0)

    client.whenConsentReady { runs.withLock { $0 += 1 } }
    #expect(runs.withLock { $0 } == 0)
    platform.runMainThread()
    platform.runMainThread()

    #expect(runs.withLock { $0 } == 1)
  }

  @Test("whenConsentReady callbacks see what start-up read, even when run at once")
  @MainActor
  func whenConsentReadyAtOnce() throws {
    storage.setString("granted", forKey: keys.consent)
    let client = try makeClient(platform: FakePlatform(runsMainAtOnce: true)) { $0.defaultTrackingConsent = .denied }
    let seen = Locked<[ConsentAnswer]>([])

    client.whenConsentReady {
      seen.withLock { $0.append(ConsentAnswer(consent: client.trackingConsent, isPending: client.isConsentPending)) }
    }
    scheduler.runCurrent()

    #expect(seen.withLock { $0 } == [ConsentAnswer(consent: .granted, isPending: false)])
    #expect(logger.warnings.isEmpty)
  }

  @Test("nothing runs until the previous client's teardown is over, then calls run in order")
  func waitsForPreviousTeardown() throws {
    let previous = Teardown()
    let client = try makeClient(after: previous)

    client.track("a", properties: nil, options: nil)
    client.optOutTracking()
    client.optInTracking()
    client.track("b", properties: nil, options: nil)
    client.flush()
    scheduler.advanceUntilIdle()
    #expect(keys.all.allSatisfy { storage.string(forKey: $0) == nil })
    #expect(transport.batches.isEmpty)
    previous.finish()
    scheduler.runCurrent()

    #expect(transport.kinds == [["b"]])
  }

  @Test("flush sends now, even while a retry is pending")
  func flushDuringRetry() throws {
    transport.failNextBatch(.unavailable)
    let client = try makeClient {
      $0.batchMaxSize = 1
      $0.batchMaxWait = 60
    }

    client.track("a", properties: nil, options: nil)
    scheduler.runCurrent()
    client.flush()
    scheduler.runCurrent()

    #expect(transport.kinds == [["a"], ["a"]])
    #expect(storage.string(forKey: keys.queue) == nil)
  }

  @Test("destroy sends what is queued and keeps the identity")
  func destroySends() throws {
    let client = try makeClient()
    // Hello answers first: destroy ends an ask still in flight and sends nothing on it.
    scheduler.runCurrent()
    client.identify("user-1", traits: nil)
    client.track("a", properties: nil, options: nil)

    client.destroy()
    scheduler.runCurrent()

    #expect(client.teardown.isFinished)
    #expect(transport.kinds == [["a"]])
    #expect(storage.string(forKey: keys.queue) == nil)
    #expect(storage.string(forKey: keys.externalId) == "user-1")
    #expect(storage.string(forKey: keys.session) != nil)
  }

  @Test("destroy waits for a batch in flight before letting go of storage")
  func destroyWaitsForBatch() throws {
    let client = try makeClient { $0.batchMaxSize = 2 }
    transport.hold()
    client.track("a", properties: nil, options: nil)
    client.track("b", properties: nil, options: nil)
    scheduler.runCurrent()

    client.track("c", properties: nil, options: nil)
    client.destroy()
    scheduler.advanceTime(by: 5_000)
    #expect(!client.teardown.isFinished)
    transport.releaseAll()
    scheduler.runCurrent()

    #expect(client.teardown.isFinished)
    #expect(transport.kinds == [["a", "b"], ["c"]])
    #expect(storage.string(forKey: keys.queue) == nil)
  }

  @Test("destroy waits for an identify and an immediate event in flight")
  func destroyWaitsForIdentify() throws {
    let client = try makeClient()
    transport.hold()
    client.identify("user-1", traits: nil)
    client.track("x", properties: nil, options: Pug.TrackOptions(immediate: true))
    scheduler.runCurrent()

    client.destroy()
    scheduler.advanceTime(by: 5_000)
    #expect(!client.teardown.isFinished)
    transport.releaseAll()
    scheduler.runCurrent()

    #expect(client.teardown.isFinished)
    #expect(storage.string(forKey: keys.externalId) == "user-1")
    #expect(transport.kinds == [["x"]])
    #expect(storage.string(forKey: keys.queue) == nil)
  }

  @Test("destroy cancels the calls still in flight once it lets go of storage")
  func destroyCancels() throws {
    let client = try makeClient()
    // Hello answers first.
    scheduler.runCurrent()
    transport.hold()
    client.identify("user-1", traits: nil)

    client.destroy()
    scheduler.advanceTime(by: Client.teardownTimeoutMillis - 1)
    #expect(transport.cancels == 0)
    scheduler.advanceTime(by: 1)
    scheduler.runCurrent()

    #expect(transport.cancels == 1)
  }

  @Test("an immediate event that destroy stops waiting for is kept")
  func destroyKeepsImmediate() throws {
    let client = try makeClient()
    // Hello answers first.
    scheduler.runCurrent()
    transport.hold()
    client.track("x", properties: nil, options: Pug.TrackOptions(immediate: true))

    client.destroy()
    scheduler.advanceTime(by: Client.teardownTimeoutMillis)
    scheduler.runCurrent()

    #expect(try stored().map(\.kind) == ["x"])
  }

  @Test("destroy stops waiting for the network after ten seconds and keeps the events")
  func destroyTimesOut() throws {
    let client = try makeClient()
    // Hello answers first.
    scheduler.runCurrent()
    transport.hold()
    client.track("a", properties: nil, options: nil)

    client.destroy()
    scheduler.advanceTime(by: Client.teardownTimeoutMillis - 1)
    #expect(!client.teardown.isFinished)
    scheduler.advanceTime(by: 1)
    scheduler.runCurrent()
    #expect(client.teardown.isFinished)
    transport.releaseAll()
    scheduler.advanceUntilIdle()

    #expect(try stored().map(\.kind) == ["a"])
    #expect(logger.warnings == ["Pug.destroy() stopped waiting for the network after 10000 ms"])
  }

  @Test("a send failing during destroy is not retried")
  func destroyDoesNotRetry() throws {
    transport.batchFailure = .unavailable
    let client = try makeClient()
    // Hello answers first.
    scheduler.runCurrent()
    client.track("a", properties: nil, options: nil)

    client.destroy()
    scheduler.advanceUntilIdle()

    #expect(client.teardown.isFinished)
    #expect(transport.batches.count == 1)
    #expect(try stored().map(\.kind) == ["a"])
  }

  @Test("events a destroyed client could not send go out with the next one")
  func nextClientSends() throws {
    transport.batchFailure = .unavailable
    let first = try makeClient()
    // Hello answers first.
    scheduler.runCurrent()
    first.track("a", properties: nil, options: nil)
    first.destroy()
    scheduler.advanceUntilIdle()
    transport.batchFailure = nil

    let second = try makeClient(after: first.teardown)
    second.flush()
    scheduler.runCurrent()

    #expect(transport.kinds == [["a"], ["a"]])
    #expect(storage.string(forKey: keys.queue) == nil)
  }

  @Test("calls after destroy are ignored")
  func callsAfterDestroy() throws {
    let client = try makeClient()

    client.destroy()
    client.track("late", properties: nil, options: nil)
    scheduler.advanceUntilIdle()

    #expect(transport.batches.isEmpty)
    #expect(logger.debugs.contains("Pug.track() was ignored: Pug was destroyed"))
  }

  @Test("a storage that fails to write falls back to memory and tracking goes on")
  func failingStorage() throws {
    let client = try makeClient {
      $0.storage = UnwritableStorage()
      $0.batchMaxSize = 1
    }

    client.track("a", properties: nil, options: nil)
    scheduler.runCurrent()

    #expect(transport.kinds == [["a"]])
    #expect(logger.warnings == ["Storage failed; state is kept in memory only until the app restarts"])
  }

  @Test("a stored choice that cannot be read keeps tracking off until the user chooses")
  func unreadableConsent() throws {
    struct Unreadable: Error {}
    let client = try makeClient {
      $0.storage = ThrowingStorage(Unreadable())
      $0.batchMaxSize = 1
    }

    client.track("a", properties: nil, options: nil)
    client.identify("user-1", traits: nil)
    scheduler.runCurrent()
    #expect(transport.batches.isEmpty)
    #expect(transport.identifies.isEmpty)
    #expect(client.trackingConsent == .denied)
    #expect(client.isConsentPending)
    client.optInTracking()
    client.track("b", properties: nil, options: nil)
    scheduler.runCurrent()

    #expect(transport.kinds == [["b"]])
    #expect(
      logger.warnings == [
        "Storage failed; state is kept in memory only until the app restarts",
        "The stored tracking consent could not be read, so it is denied until the user chooses: it may be an opt-out",
      ]
    )
  }

  @Test("asks Hello once state is restored, without blocking calls")
  func asksHello() throws {
    transport.holdHello()
    let client = try makeClient { $0.batchMaxSize = 1 }

    client.track("a", properties: nil, options: nil)
    scheduler.runCurrent()

    #expect(transport.helloRequests.count == 1)
    // The call returned while Hello was in flight, and its event waits in the queue.
    #expect(transport.batches.isEmpty)
    #expect(try stored().map(\.kind) == ["a"])
  }

  @Test("events wait for Hello's first answer, then go")
  func eventsWaitForHello() throws {
    transport.holdHello()
    let client = try makeClient()

    client.track("a", properties: nil, options: nil)
    client.track("b", properties: nil, options: Pug.TrackOptions(immediate: true))
    scheduler.advanceTime(by: Self.hour)
    scheduler.runCurrent()
    #expect(transport.batches.isEmpty)
    transport.releaseHello()
    scheduler.runCurrent()

    #expect(transport.kinds == [["a", "b"]])
  }

  @Test("consent denied at launch sends no Hello, and opting in asks at once")
  func noHelloWhileDenied() throws {
    let client = try makeClient { $0.defaultTrackingConsent = .denied }

    platform.foreground()
    scheduler.advanceTime(by: Self.hour)
    scheduler.runCurrent()
    #expect(transport.helloRequests.isEmpty)
    client.optInTracking()
    scheduler.runCurrent()

    #expect(transport.helloRequests.count == 1)
  }

  @Test("opting out pauses Hello, with no re-check and no foreground ask")
  func optOutPausesHello() throws {
    transport.answerNextHello(Self.eventsHold())
    let client = try makeClient()
    scheduler.runCurrent()

    client.optOutTracking()
    scheduler.runCurrent()
    scheduler.advanceTime(by: Self.hour)
    platform.foreground()
    scheduler.runCurrent()

    #expect(transport.helloRequests.count == 1)
  }

  @Test("dryRun sends no Hello")
  func dryRunSendsNoHello() throws {
    let client = try makeClient { $0.dryRun = true }

    client.track("a", properties: nil, options: nil)
    client.identify("user-1", traits: nil)
    client.optOutTracking()
    client.optInTracking()
    platform.foreground()
    scheduler.advanceUntilIdle()

    #expect(transport.helloRequests.isEmpty)
  }

  @Test("keeps the latest identify while identify holds, and sends it when the hold ends")
  func keepsLatestIdentify() throws {
    transport.answerNextHello(Self.identifyHolds())
    let client = try makeClient()

    client.identify("user-1", traits: nil)
    client.identify("user-2", traits: ["plan": "pro"])
    scheduler.runCurrent()
    #expect(transport.identifies.isEmpty)
    // The hold's re-check finds identify served.
    scheduler.advanceTime(by: Self.holdRecheckMillis)
    scheduler.runCurrent()

    let sent = try transport.identifies.single()
    #expect(sent.externalId == "user-2")
    #expect(sent.traits == ["plan": .string("pro")])
    #expect(sent.anonymousId != nil)
    #expect(storage.string(forKey: keys.externalId) == "user-2")
  }

  @Test("a kept identify goes once, however often Hello settles after")
  func keptIdentifyGoesOnce() throws {
    transport.answerNextHello(Self.identifyHolds())
    let client = try makeClient()
    client.identify("user-1", traits: nil)
    scheduler.runCurrent()
    scheduler.advanceTime(by: Self.holdRecheckMillis)
    scheduler.runCurrent()
    #expect(transport.identifies.count == 1)

    // An hour on, the next event refreshes the answer, and Hello settles again.
    scheduler.advanceTime(by: Self.hour)
    client.track("a", properties: nil, options: nil)
    scheduler.runCurrent()

    #expect(transport.helloRequests.count == 3)
    #expect(transport.identifies.count == 1)
  }

  @Test("reset drops a kept identify")
  func resetDropsKeptIdentify() throws {
    transport.answerNextHello(Self.identifyHolds())
    let client = try makeClient()

    client.identify("user-1", traits: nil)
    scheduler.runCurrent()
    client.reset()
    scheduler.advanceTime(by: Self.holdRecheckMillis)
    scheduler.runCurrent()

    #expect(transport.identifies.isEmpty)
    #expect(logger.debugs.contains("identify() was dropped: reset() ran while it waited for the server"))
  }

  @Test("opting out drops a kept identify")
  func optOutDropsKeptIdentify() throws {
    transport.answerNextHello(Self.identifyHolds())
    let client = try makeClient()

    client.identify("user-1", traits: nil)
    scheduler.runCurrent()
    client.optOutTracking()
    client.optInTracking()
    scheduler.advanceTime(by: Self.holdRecheckMillis)
    scheduler.runCurrent()

    #expect(transport.identifies.isEmpty)
    #expect(
      logger.debugs.contains("identify() was dropped: tracking consent was denied while it waited for the server"))
  }

  @Test("an identify answered unimplemented while identify still runs fails, as before")
  func unimplementedIdentifyStillRuns() throws {
    let client = try makeClient()
    scheduler.runCurrent()
    transport.failNextIdentify(.unimplemented)

    client.identify("user-1", traits: nil)
    scheduler.runCurrent()

    // The re-ask finds identify still served: the server refused this call.
    #expect(transport.helloRequests.count == 2)
    #expect(logger.errors == ["identify() failed (unimplemented: scripted)"])
    #expect(storage.string(forKey: keys.externalId) == nil)
  }

  @Test("an identify answered unimplemented is kept when the re-ask holds")
  func unimplementedIdentifyKept() throws {
    let client = try makeClient()
    scheduler.runCurrent()
    transport.failNextIdentify(.unimplemented)
    transport.answerNextHello(Self.identifyHolds())

    client.identify("user-1", traits: nil)
    scheduler.runCurrent()
    #expect(transport.identifies.count == 1)
    #expect(logger.errors.filter { $0.hasPrefix("identify() failed") }.isEmpty)
    scheduler.advanceTime(by: Self.holdRecheckMillis)
    scheduler.runCurrent()

    #expect(transport.identifies.count == 2)
    #expect(storage.string(forKey: keys.externalId) == "user-1")
  }

  @Test("an identify answered unimplemented whose re-ask fails is kept")
  func unimplementedIdentifyReaskFails() throws {
    let client = try makeClient()
    scheduler.runCurrent()
    transport.failNextIdentify(.unimplemented)
    transport.failNextHello(.unavailable)

    client.identify("user-1", traits: nil)
    scheduler.runCurrent()
    #expect(transport.identifies.count == 1)
    #expect(logger.errors.isEmpty)
    // No fresh answer decides nothing: it goes again once Hello next settles, on its failure backoff.
    scheduler.advanceTime(by: 5_000)
    scheduler.runCurrent()

    #expect(transport.identifies.count == 2)
    #expect(storage.string(forKey: keys.externalId) == "user-1")
  }

  @Test("an identify answered unimplemented gives way to a newer identify")
  func unimplementedIdentifyGivesWay() throws {
    let client = try makeClient()
    scheduler.runCurrent()
    transport.failNextIdentify(.unimplemented)
    transport.holdHello()

    client.identify("user-1", traits: nil)
    scheduler.runCurrent()
    // The re-ask is in flight, on an answer that still lets identify run: the newer call goes out.
    client.identify("user-2", traits: nil)
    scheduler.runCurrent()
    transport.answerNextHello(Self.identifyHolds())
    transport.releaseHello()
    scheduler.runCurrent()
    scheduler.advanceTime(by: Self.holdRecheckMillis)
    scheduler.runCurrent()

    // The older call is never sent after the newer one, and giving way is no failure.
    #expect(transport.identifies.map(\.externalId) == ["user-1", "user-2"])
    #expect(storage.string(forKey: keys.externalId) == "user-2")
    #expect(logger.errors.filter { $0.hasPrefix("identify() failed") }.isEmpty)
  }

  @Test("a kept identify gives way to a newer one that goes out")
  func keptIdentifyGivesWay() throws {
    let client = try makeClient()
    scheduler.runCurrent()
    transport.failNextIdentify(.unimplemented)
    transport.failNextHello(.unavailable)

    client.identify("user-1", traits: nil)
    scheduler.runCurrent()
    // Kept with no fresh answer; the last answer still lets identify run, so the next call goes out.
    client.identify("user-2", traits: nil)
    scheduler.runCurrent()
    scheduler.advanceTime(by: 5_000)
    scheduler.runCurrent()

    #expect(transport.identifies.map(\.externalId) == ["user-1", "user-2"])
    #expect(storage.string(forKey: keys.externalId) == "user-2")
    // Kept, then given way: neither is a failure.
    #expect(logger.errors.isEmpty)
  }

  @Test("a reset during the re-ask of an identify answered unimplemented drops it")
  func resetDuringReask() throws {
    let client = try makeClient()
    scheduler.runCurrent()
    transport.failNextIdentify(.unimplemented)
    transport.holdHello()

    client.identify("user-1", traits: nil)
    scheduler.runCurrent()
    client.reset()
    scheduler.runCurrent()
    transport.answerNextHello(Self.identifyHolds())
    transport.releaseHello()
    scheduler.runCurrent()
    scheduler.advanceTime(by: Self.holdRecheckMillis)
    scheduler.runCurrent()

    #expect(transport.identifies.count == 1)
    #expect(logger.debugs.contains("identify() finished after the identity was reset; it was not applied"))
  }

  @Test("an opt-out during the re-ask of an identify answered unimplemented drops it")
  func optOutDuringReask() throws {
    let client = try makeClient()
    scheduler.runCurrent()
    transport.failNextIdentify(.unimplemented)
    transport.holdHello()

    client.identify("user-1", traits: nil)
    scheduler.runCurrent()
    // Consent leaves, and comes back, while the server is asked again.
    client.optOutTracking()
    client.optInTracking()
    scheduler.runCurrent()
    transport.answerNextHello(Self.identifyHolds())
    transport.releaseHello()
    scheduler.runCurrent()
    scheduler.advanceTime(by: Self.holdRecheckMillis)
    scheduler.runCurrent()

    // Opting out forgets the identity, so the call no longer belongs to anyone and is not kept.
    #expect(transport.identifies.count == 1)
    #expect(logger.debugs.contains("identify() finished after the identity was reset; it was not applied"))
  }

  @Test("a kept identify survives destroy")
  func keptIdentifySurvivesDestroy() throws {
    storage.setString(#"{"anonymousId":"anon-1"}"#, forKey: keys.profile)
    transport.answerNextHello(Self.identifyHolds())
    let client = try makeClient()
    client.identify("user-1", traits: nil)
    scheduler.runCurrent()

    client.destroy()
    scheduler.runCurrent()

    #expect(client.teardown.isFinished)
    #expect(transport.identifies.isEmpty)
    #expect(keptCalls() == [StoredIdentify(externalId: "user-1", traits: [:], anonymousId: "anon-1")])
    #expect(logger.debugs.contains("Keeping identify() for the next Pug.initialize()"))

    // The next launch, on a server that now takes identify.
    _ = try makeClient(after: client.teardown)
    scheduler.runCurrent()

    #expect(transport.identifies == [IdentifyRequest(externalId: "user-1", traits: [:], anonymousId: "anon-1")])
    #expect(logger.debugs.contains("identify() from an earlier launch waits for the server"))
    #expect(storage.string(forKey: keys.externalId) == "user-1")
    #expect(storage.string(forKey: keys.keptIdentify) == nil)
  }

  @Test("a kept identify survives a killed process")
  func keptIdentifySurvivesKill() throws {
    transport.answerNextHello(Self.identifyHolds())
    let killed = TestScheduler(startMillis: Self.start)
    let client = try makeClient(scheduler: killed)
    client.identify("user-1", traits: nil)
    killed.runCurrent()
    #expect(transport.helloRequests.count == 1)

    // The process dies holding the call: no destroy, and its worker never runs again.
    _ = try makeClient()
    scheduler.runCurrent()

    #expect(transport.identifies.map(\.externalId) == ["user-1"])
    #expect(storage.string(forKey: keys.keptIdentify) == nil)
  }

  @Test("an unreadable stored identify is dropped")
  func unreadableKeptIdentify() throws {
    storage.setString("not json", forKey: keys.keptIdentify)

    _ = try makeClient()
    scheduler.runCurrent()

    #expect(storage.string(forKey: keys.keptIdentify) == nil)
    #expect(logger.debugs.contains("A stored identify() could not be read; it was dropped"))
    #expect(transport.identifies.isEmpty)
  }

  @Test("a restored identify made under another anonymous id links nothing")
  func restoredUnderAnotherAnonymousId() throws {
    storeKeptIdentify(anonymousId: "anon-0")

    _ = try makeClient()
    scheduler.runCurrent()

    // The server links that history; the client, now on anon-1, applies nothing.
    #expect(transport.identifies == [IdentifyRequest(externalId: "user-1", traits: [:], anonymousId: "anon-0")])
    #expect(logger.debugs.contains("identify() finished after the identity was reset; it was not applied"))
    #expect(storage.string(forKey: keys.externalId) == nil)
    #expect(storage.string(forKey: keys.keptIdentify) == nil)
  }

  @Test("dryRun leaves a stored identify alone")
  func dryRunLeavesKeptIdentify() throws {
    storeKeptIdentify()
    let stored = storage.string(forKey: keys.keptIdentify)
    let client = try makeClient { $0.dryRun = true }
    scheduler.runCurrent()

    client.destroy()
    scheduler.runCurrent()

    #expect(client.teardown.isFinished)
    #expect(storage.string(forKey: keys.keptIdentify) == stored)
    #expect(!logger.debugs.contains("identify() from an earlier launch waits for the server"))
  }

  @Test("reset() removes the stored identify")
  func resetRemovesKeptIdentify() throws {
    transport.answerNextHello(Self.identifyHolds())
    let client = try makeClient()
    client.identify("user-1", traits: nil)
    scheduler.runCurrent()

    client.reset()
    scheduler.runCurrent()

    #expect(storage.string(forKey: keys.keptIdentify) == nil)
    // The next launch, on a server that now takes identify, has nothing to send.
    client.destroy()
    scheduler.runCurrent()
    _ = try makeClient(after: client.teardown)
    scheduler.runCurrent()
    #expect(transport.identifies.isEmpty)
  }

  @Test("reset() in a dryRun launch removes the stored identify")
  func dryRunResetRemovesKeptIdentify() throws {
    storeKeptIdentify()
    let client = try makeClient { $0.dryRun = true }
    scheduler.runCurrent()

    client.reset()
    scheduler.runCurrent()

    #expect(storage.string(forKey: keys.keptIdentify) == nil)
  }

  @Test("an opt-out removes the stored identify")
  func optOutRemovesKeptIdentify() throws {
    transport.answerNextHello(Self.identifyHolds())
    let client = try makeClient()
    client.identify("user-1", traits: nil)
    scheduler.runCurrent()
    #expect(keptCalls().map(\.externalId) == ["user-1"])

    client.optOutTracking()
    scheduler.runCurrent()

    #expect(storage.string(forKey: keys.keptIdentify) == nil)
  }

  @Test("a recorded denial at start drops the stored identify")
  func recordedDenialDropsKeptIdentify() throws {
    storage.setString("denied", forKey: keys.consent)
    storeKeptIdentify()

    _ = try makeClient()
    scheduler.runCurrent()

    #expect(storage.string(forKey: keys.keptIdentify) == nil)
    #expect(transport.identifies.isEmpty)
  }

  @Test("a denial by default at start drops the stored identify")
  func defaultDenialDropsKeptIdentify() throws {
    storeKeptIdentify()

    _ = try makeClient { $0.defaultTrackingConsent = .denied }
    scheduler.runCurrent()

    #expect(storage.string(forKey: keys.keptIdentify) == nil)
    #expect(transport.identifies.isEmpty)
  }

  @Test("a newer identify replaces the stored one")
  func newerIdentifyReplacesStored() throws {
    transport.answerNextHello(Self.identifyHolds())
    let client = try makeClient()
    client.identify("user-1", traits: nil)
    client.identify("user-2", traits: nil)
    scheduler.runCurrent()
    #expect(keptCalls().map(\.externalId) == ["user-2"])

    // Hello's next ask lets identify run: user-2 goes, is answered unimplemented, and its re-ask fails, so it is kept.
    transport.hold()
    scheduler.advanceTime(by: Self.holdRecheckMillis)
    scheduler.runCurrent()
    #expect(transport.identifies.map(\.externalId) == ["user-2"])
    transport.failNextIdentify(.unimplemented)
    transport.failNextHello(.unavailable)
    transport.releaseAll()
    scheduler.runCurrent()
    #expect(keptCalls().map(\.externalId) == ["user-2"])

    // The last answer still lets identify run, so the newer call goes out in its place.
    client.identify("user-3", traits: nil)
    scheduler.runCurrent()

    #expect(storage.string(forKey: keys.keptIdentify) == nil)
    #expect(transport.identifies.map(\.externalId) == ["user-2", "user-3"])
  }

  @Test("a restored identify goes before a newer one")
  func restoredIdentifyGoesFirst() throws {
    storeKeptIdentify()
    transport.holdHello()
    transport.hold()
    let client = try makeClient()
    client.identify("user-2", traits: nil)
    scheduler.runCurrent()
    // Stored in the order they go out.
    #expect(keptCalls().map(\.externalId) == ["user-1", "user-2"])

    // Hello lets identify run: the restored call goes alone.
    transport.releaseHello()
    scheduler.runCurrent()
    #expect(transport.identifies == [IdentifyRequest(externalId: "user-1", traits: [:], anonymousId: "anon-1")])

    transport.releaseAll()
    scheduler.runCurrent()

    // user-1 linked anon-1, so user-2, made under it, goes without it.
    #expect(transport.identifies.last == IdentifyRequest(externalId: "user-2", traits: [:], anonymousId: nil))
    #expect(transport.identifies.count == 2)
    #expect(storage.string(forKey: keys.externalId) == "user-2")
    #expect(storage.string(forKey: keys.keptIdentify) == nil)
  }

  @Test("a restored identify answered unimplemented stays first")
  func restoredIdentifyStaysFirst() throws {
    storeKeptIdentify()
    transport.hold()
    let client = try makeClient()
    client.identify("user-2", traits: nil)
    scheduler.runCurrent()
    #expect(transport.identifies.map(\.externalId) == ["user-1"])

    transport.failNextIdentify(.unimplemented)
    transport.failNextHello(.unavailable)
    transport.releaseAll()
    scheduler.runCurrent()

    // The re-ask brought no answer: the restored call stays first, and the newer one waits behind it.
    #expect(keptCalls().map(\.externalId) == ["user-1", "user-2"])
    #expect(logger.errors.isEmpty)
    // Hello next settles on its failure backoff, and both go, in order.
    scheduler.advanceTime(by: 5_000)
    scheduler.runCurrent()

    #expect(transport.identifies.map(\.externalId) == ["user-1", "user-1", "user-2"])
    #expect(storage.string(forKey: keys.keptIdentify) == nil)
  }

  @Test("a restored identify cut off by destroy goes again next launch")
  func restoredIdentifyCutOffByDestroy() throws {
    storeKeptIdentify()
    transport.hold()
    let client = try makeClient()
    scheduler.runCurrent()
    #expect(transport.identifies.map(\.externalId) == ["user-1"])

    client.destroy()
    scheduler.advanceTime(by: Client.teardownTimeoutMillis)
    scheduler.runCurrent()
    #expect(client.teardown.isFinished)
    #expect(keptCalls().map(\.externalId) == ["user-1"])

    // The server took it, but the answer reaches the worker after dispose, which records nothing.
    transport.releaseAll()
    scheduler.runCurrent()
    #expect(keptCalls().map(\.externalId) == ["user-1"])
    #expect(storage.string(forKey: keys.externalId) == nil)

    // The next launch sends it again, which the server takes as the same link.
    _ = try makeClient(after: client.teardown)
    scheduler.runCurrent()

    #expect(transport.identifies.map(\.externalId) == ["user-1", "user-1"])
    #expect(storage.string(forKey: keys.externalId) == "user-1")
    #expect(storage.string(forKey: keys.keptIdentify) == nil)
  }

  @Test("destroy while the restored identify is in flight sends nothing more")
  func destroyWhileRestoredInFlight() throws {
    storeKeptIdentify()
    transport.hold()
    let client = try makeClient()
    scheduler.runCurrent()
    client.identify("user-2", traits: nil)
    scheduler.runCurrent()

    client.destroy()
    scheduler.advanceTime(by: Client.teardownTimeoutMillis - 1)
    #expect(!client.teardown.isFinished)
    transport.releaseAll()
    scheduler.runCurrent()

    // user-1 landed before the deadline; user-2 waits for the next launch.
    #expect(client.teardown.isFinished)
    #expect(transport.identifies.map(\.externalId) == ["user-1"])
    #expect(storage.string(forKey: keys.externalId) == "user-1")
    #expect(keptCalls().map(\.externalId) == ["user-2"])
    #expect(logger.debugs.contains("Keeping identify() for the next Pug.initialize()"))
  }

  @Test("a restored identify that destroy cancels stays stored when URLSession reports the cancel")
  func restoredIdentifyCancelledByDestroy() throws {
    storeKeptIdentify()
    transport.hold()
    let client = try makeClient()
    scheduler.runCurrent()
    client.identify("user-2", traits: nil)
    scheduler.runCurrent()

    client.destroy()
    scheduler.advanceTime(by: Client.teardownTimeoutMillis)
    scheduler.runCurrent()
    #expect(client.teardown.isFinished)
    #expect(transport.cancels == 1)
    // URLSession still completes the task dispose cancelled, and the failure reaches the worker after dispose.
    transport.failNextIdentify(with: TransportError(.unavailable, "network request failed (NSURLErrorDomain -999)"))
    transport.releaseAll()
    scheduler.runCurrent()

    #expect(logger.errors.isEmpty)
    #expect(transport.identifies.map(\.externalId) == ["user-1"])
    #expect(keptCalls().map(\.externalId) == ["user-1", "user-2"])

    // The next launch sends both, in order: user-1 links anon-1, so user-2 goes without it.
    _ = try makeClient(after: client.teardown)
    scheduler.runCurrent()

    #expect(
      Array(transport.identifies.dropFirst()) == [
        IdentifyRequest(externalId: "user-1", traits: [:], anonymousId: "anon-1"),
        IdentifyRequest(externalId: "user-2", traits: [:], anonymousId: nil),
      ])
    #expect(storage.string(forKey: keys.keptIdentify) == nil)
  }

  @Test("reset() drops a restored identify")
  func resetDropsRestoredIdentify() throws {
    storeKeptIdentify()
    transport.answerNextHello(Self.identifyHolds())
    let client = try makeClient()
    scheduler.runCurrent()

    client.reset()
    scheduler.advanceTime(by: Self.holdRecheckMillis)
    scheduler.runCurrent()

    #expect(transport.identifies.isEmpty)
    #expect(storage.string(forKey: keys.keptIdentify) == nil)
    #expect(logger.debugs.contains("identify() was dropped: reset() ran while it waited for the server"))
  }

  @Test("an opt-out drops a restored identify")
  func optOutDropsRestoredIdentify() throws {
    storeKeptIdentify()
    transport.answerNextHello(Self.identifyHolds())
    let client = try makeClient()
    scheduler.runCurrent()

    // Opting back in asks Hello again, on a server that now takes identify.
    client.optOutTracking()
    client.optInTracking()
    scheduler.advanceTime(by: Self.holdRecheckMillis)
    scheduler.runCurrent()

    #expect(transport.identifies.isEmpty)
    #expect(storage.string(forKey: keys.keptIdentify) == nil)
    #expect(
      logger.debugs.contains("identify() was dropped: tracking consent was denied while it waited for the server"))
  }

  @Test("a restored identify whose send fails is dropped, and the newer call goes")
  func restoredIdentifyFailsNewerGoes() throws {
    storeKeptIdentify()
    transport.holdHello()
    let client = try makeClient()
    client.identify("user-2", traits: nil)
    scheduler.runCurrent()
    transport.failNextIdentify(.unavailable)

    // Hello lets identify run: user-1 goes and fails, which settles it.
    transport.releaseHello()
    scheduler.runCurrent()

    #expect(logger.errors.contains { $0.hasPrefix("identify() failed") })
    // Nothing linked anon-1, so user-2 carries it.
    #expect(transport.identifies.map(\.externalId) == ["user-1", "user-2"])
    #expect(transport.identifies.last == IdentifyRequest(externalId: "user-2", traits: [:], anonymousId: "anon-1"))
    #expect(storage.string(forKey: keys.externalId) == "user-2")
    #expect(storage.string(forKey: keys.keptIdentify) == nil)
  }

  @Test("a restored identify answered unimplemented whose re-ask lets it run is dropped, and the newer call goes")
  func restoredIdentifyUnimplementedNewerGoes() throws {
    storeKeptIdentify()
    transport.holdHello()
    let client = try makeClient()
    client.identify("user-2", traits: nil)
    scheduler.runCurrent()
    transport.failNextIdentify(.unimplemented)

    // Hello lets identify run: user-1 goes, is answered unimplemented, and the re-ask's fresh answer still lets
    // identify run.
    transport.releaseHello()
    scheduler.runCurrent()

    #expect(transport.helloRequests.count == 2)
    #expect(logger.errors.contains { $0.hasPrefix("identify() failed") })
    #expect(transport.identifies.map(\.externalId) == ["user-1", "user-2"])
    #expect(storage.string(forKey: keys.externalId) == "user-2")
    #expect(storage.string(forKey: keys.keptIdentify) == nil)
  }

  @Test("a newer identify replaces the second call an earlier launch kept")
  func newerIdentifyReplacesSecondStored() throws {
    storeKeptIdentify(externalIds: ["user-1", "user-k"])
    transport.holdHello()
    let client = try makeClient()
    client.identify("user-2", traits: nil)
    scheduler.runCurrent()
    // The newest call takes the second place; the first stays first.
    #expect(keptCalls().map(\.externalId) == ["user-1", "user-2"])

    transport.releaseHello()
    scheduler.runCurrent()

    #expect(transport.identifies.map(\.externalId) == ["user-1", "user-2"])
    #expect(storage.string(forKey: keys.externalId) == "user-2")
    #expect(storage.string(forKey: keys.keptIdentify) == nil)
  }

  @Test("destroy during the re-ask of an identify answered unimplemented does not wait for it")
  func destroyDuringIdentifyReask() throws {
    let client = try makeClient()
    scheduler.runCurrent()
    transport.failNextIdentify(.unimplemented)
    transport.holdHello()
    client.identify("user-1", traits: nil)
    scheduler.runCurrent()
    #expect(transport.helloRequests.count == 2)

    client.destroy()
    scheduler.runCurrent()

    // Destroy ends the hanging ask: the call settles with no fresh answer, is kept, and waits for the next launch.
    #expect(client.teardown.isFinished)
    #expect(logger.debugs.contains("Keeping identify() for the next Pug.initialize()"))
    #expect(keptCalls().map(\.externalId) == ["user-1"])
    #expect(logger.errors.isEmpty)
  }

  @Test("a batch answered unimplemented whose re-ask fails is kept")
  func unimplementedBatchReaskFails() throws {
    let client = try makeClient { $0.batchMaxSize = 1 }
    scheduler.runCurrent()
    transport.batchFailure = .unimplemented
    for _ in 0..<7 {
      transport.failNextHello(.unavailable)
    }

    client.track("a", properties: nil, options: nil)
    scheduler.advanceTime(by: 105_000)
    scheduler.runCurrent()

    // The batch goes again each time Hello settles, never at once. Each round counts two failed asks, the scheduled one
    // and the immediate re-ask, so the gaps grow fourfold: 5 s, 20 s, 80 s.
    #expect(transport.batchTimes == [0, 5_000, 25_000, 105_000])
    #expect(try stored().map(\.kind) == ["a"])
    #expect(logger.errors.isEmpty)
    #expect(
      logger.warnings == [
        "Sending 1 event failed (unimplemented: scripted); retrying once CheckCompatibility is asked again. "
          + "Until a send succeeds, failures are logged at debug level"
      ]
    )
  }

  @Test("flush() leaves a parked batch parked")
  func flushLeavesAParkedBatch() throws {
    let client = try makeClient()
    scheduler.runCurrent()
    transport.failNextBatch(.unimplemented)
    transport.failNextHello(.unavailable)
    client.track("a", properties: nil, options: nil)
    client.flush()
    scheduler.runCurrent()
    // Sent, answered unimplemented, and re-asked with no answer: parked.
    #expect(transport.batchTimes == [0])

    // However often the app flushes, the batch waits for the gate.
    client.flush()
    client.flush()
    scheduler.runCurrent()
    #expect(transport.batchTimes == [0])
    // The gate's next settle, its 5 s retry, sends it.
    scheduler.advanceTime(by: 5_000)
    scheduler.runCurrent()

    #expect(transport.batchTimes == [0, 5_000])
    #expect(storage.string(forKey: keys.queue) == nil)
  }

  @Test("a batch answered unimplemented while destroy drains is kept for the next launch")
  func unimplementedDuringDestroy() throws {
    let client = try makeClient()
    scheduler.runCurrent()
    transport.failNextBatch(.unimplemented)
    client.track("a", properties: nil, options: nil)
    scheduler.runCurrent()

    client.destroy()
    scheduler.runCurrent()

    // Destroy asks Hello nothing more, so the re-ask brings no answer and the batch stays.
    #expect(client.teardown.isFinished)
    #expect(transport.helloRequests.count == 1)
    #expect(try stored().map(\.kind) == ["a"])
  }

  @Test("destroy before the first answer keeps events on disk")
  func destroyBeforeFirstAnswer() throws {
    let client = try makeClient()
    client.track("a", properties: nil, options: nil)

    client.destroy()
    scheduler.runCurrent()

    // destroy ignores the answer in flight, so nothing decides the final flush: the events wait.
    #expect(client.teardown.isFinished)
    #expect(transport.batches.isEmpty)
    #expect(try stored().map(\.kind) == ["a"])
  }

  @Test("destroy during a re-ask whose Hello hangs does not wait for it")
  func destroyDuringHangingReask() throws {
    let client = try makeClient()
    scheduler.runCurrent()
    transport.failNextBatch(.unimplemented)
    transport.holdHello()
    client.track("a", properties: nil, options: nil)
    client.flush()
    scheduler.runCurrent()
    #expect(transport.helloRequests.count == 2)

    client.destroy()
    scheduler.runCurrent()

    // Destroy ends the hanging ask: the re-ask brings no answer, and the batch stays for the next launch.
    #expect(client.teardown.isFinished)
    #expect(try stored().map(\.kind) == ["a"])
    #expect(logger.warnings == ["Sending 1 event failed (unimplemented: scripted); kept in the queue"])
  }

  @Test("destroy while events hold keeps them stored and does not wait for Hello")
  func destroyWhileHeld() throws {
    transport.holdHello()
    let client = try makeClient()
    client.track("a", properties: nil, options: nil)
    scheduler.runCurrent()

    client.destroy()
    scheduler.runCurrent()
    #expect(client.teardown.isFinished)
    #expect(try stored().map(\.kind) == ["a"])
    #expect(transport.batches.isEmpty)
    transport.releaseHello()
    _ = try makeClient(after: client.teardown)
    scheduler.runCurrent()

    #expect(transport.kinds == [["a"]])
  }

  @Test("after destroy, nothing is asked or sent, however long time runs")
  func nothingAfterDestroy() throws {
    let client = try makeClient()
    // Hello answers first, so events run: one batch goes, and stays in flight.
    scheduler.runCurrent()
    transport.hold()
    client.track("a", properties: nil, options: nil)
    client.flush()
    scheduler.runCurrent()
    // An hour on, the next event refreshes the answer, which now holds events: the re-check falls due 5 minutes on.
    scheduler.advanceTime(by: Self.hour)
    transport.answerNextHello(Self.eventsHold())
    client.track("b", properties: nil, options: nil)
    scheduler.runCurrent()
    #expect(transport.helloRequests.count == 2)
    #expect(transport.batches.count == 1)

    // Destroyed 5 s before the re-check, so it falls due while teardown waits its ten seconds for the batch in
    // flight, which destroy then cancels; the cancelled call still finishes.
    scheduler.advanceTime(by: Self.holdRecheckMillis - 5_000)
    client.destroy()
    scheduler.advanceTime(by: Client.teardownTimeoutMillis)
    scheduler.runCurrent()
    #expect(client.teardown.isFinished)
    #expect(transport.cancels == 1)
    transport.failNextBatch(with: TransportError(.unavailable, "network request failed (NSURLErrorDomain -999)"))
    transport.releaseAll()
    // Past the hourly refresh and the longest backoff.
    scheduler.advanceTime(by: 2 * Self.hour)

    #expect(transport.helloRequests.count == 2)
    #expect(transport.batches.count == 1)
    #expect(transport.identifies.isEmpty)
  }

  private func makeClient(
    after previous: Teardown? = nil,
    platform: FakePlatform? = nil,
    scheduler: TestScheduler? = nil,
    _ configure: (inout Pug.Options) -> Void = { _ in }
  ) throws -> Client {
    var options = Pug.Options(apiKey: "pub_key")
    options.logger = logger
    options.storage = storage
    options.debug = true
    configure(&options)
    let worker = scheduler ?? self.scheduler
    let client = Client(
      configuration: try Configuration(projectId: Self.project, options: options),
      transport: transport,
      scheduler: worker,
      clock: worker,
      platform: platform ?? self.platform,
      ids: ids,
      random: { 0.5 }
    )
    client.start(after: previous)
    return client
  }

  private func stored() throws -> [Event] {
    let raw = try #require(storage.string(forKey: keys.queue))
    let array = try #require(StoredJSON.parse(raw) as? [Any])
    return try array.map { try #require(EventJSON.decode($0)) }
  }

  private func keptCalls() -> [StoredIdentify] {
    KeptIdentifyStore(
      storage: SafeStorage(storage, logger: logger.safe()), key: keys.keptIdentify, logger: logger.safe()
    ).load()
  }

  // identify() calls with no traits, user-1 alone by default, kept by an earlier launch under `anonymousId`, on a
  // device on anon-1.
  private func storeKeptIdentify(anonymousId: String = "anon-1", externalIds: [String] = ["user-1"]) {
    storage.setString(#"{"anonymousId":"anon-1"}"#, forKey: keys.profile)
    let calls = externalIds.map { #"{"externalId":"\#($0)","traits":{},"anonymousId":"\#(anonymousId)"}"# }
    storage.setString(#"{"format":1,"calls":[\#(calls.joined(separator: ","))]}"#, forKey: keys.keptIdentify)
  }

  private func event(_ kind: String) -> Event {
    Event(
      eventId: "00000000-0000-7000-8000-0000000000ff",
      kind: kind,
      distinctId: "anon-1",
      sessionId: "00000000-0000-7000-8000-0000000000aa",
      occurTimeMillis: Self.start,
      autoProperties: [:],
      customProperties: [:]
    )
  }

  // Hello's answer from a server that serves events but not yet profiles, so identify holds.
  private static func identifyHolds() -> Result<HelloResponse, TransportError> {
    .success(HelloResponse(packages: [ProtocolPackage(name: Packages.events, minor: 1, status: served, sunset: "")]))
  }

  // ... and from one that disabled events, so they hold.
  private static func eventsHold() -> Result<HelloResponse, TransportError> {
    .success(
      HelloResponse(packages: [
        ProtocolPackage(name: Packages.events, minor: 1, status: disabled, sunset: ""),
        ProtocolPackage(name: Packages.profiles, minor: 1, status: served, sunset: ""),
      ])
    )
  }
}
