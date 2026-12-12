import Testing

@testable import Pug

private let hour: Int64 = 3_600_000
private let queueCap = 1000
private let sdk = "sdk-ios \(sdkVersion)"
private let events = Packages.events
private let profiles = Packages.profiles

// public.protocol.v1.PackageStatus, by wire number.
private let served = 1
private let deprecated = 2
private let disabled = 3
private let removed = 4

struct HelloTests {
  private struct NetworkDown: Error, Equatable {}

  private let scheduler: TestScheduler
  private let transport: FakeTransport
  private let logger = RecordingLogger()
  // Every Hello a test makes lives until the test ends: its timers and the transport's answers hold it weakly.
  private let made = Locked<[Hello]>([])

  init() {
    let scheduler = TestScheduler()
    self.scheduler = scheduler
    transport = FakeTransport { scheduler.currentTime }
  }

  @Test("asks with the SDK's name, release and requirements")
  func asksWithTheSDK() {
    makeHello().start()
    scheduler.runCurrent()

    #expect(
      transport.helloRequests == [
        HelloRequest(sdk: "sdk-ios", sdkVersion: sdkVersion, requires: ProtocolVersions.requires)
      ]
    )
  }

  @Test("runs a package served at the minor it needs")
  func runsAServedPackage() {
    let hello = makeHello(requires: [events: 2, profiles: 1])
    transport.answerNextHello(answer(entry(events, minor: 2), entry(profiles, minor: 3)))

    hello.start()
    scheduler.runCurrent()

    #expect(hello.allows(events))
    #expect(hello.allows(profiles))
    #expect(logger.entries.isEmpty)
  }

  @Test("holds a package served at a lower minor and says both minors")
  func holdsALowerMinor() {
    let hello = makeHello(requires: [events: 2, profiles: 2])
    transport.answerNextHello(answer(entry(events, minor: 1), entry(profiles, minor: 1, status: deprecated)))

    hello.start()
    scheduler.runCurrent()

    #expect(!hello.allows(events))
    #expect(!hello.allows(profiles))
    #expect(
      logger.errors == [
        "holding events: this server serves sdk.events.v1 minor 1, and \(sdk) needs minor 2 or later. "
          + "They are kept (up to 1000) and sent once the server is upgraded. https://compat.pugs.dev/#sdk-ios",
        "holding identify: this server serves sdk.profiles.v1 minor 1, and \(sdk) needs minor 2 or later. "
          + "The latest identify is kept and sent once the server is upgraded. https://compat.pugs.dev/#sdk-ios",
      ]
    )
    // A deprecation is worth a warning only for a package that runs.
    #expect(logger.warnings.isEmpty)
  }

  @Test("holds a package the answer doesn't list")
  func holdsAnUnlistedPackage() {
    let hello = makeHello()
    transport.answerNextHello(answer(entry(profiles)))

    hello.start()
    scheduler.runCurrent()

    #expect(!hello.allows(events))
    #expect(hello.allows(profiles))
    #expect(
      logger.errors == [
        "holding events: this server doesn't serve sdk.events.v1 yet, and \(sdk) needs minor 1 or later. "
          + "They are kept (up to 1000) and sent once the server is upgraded. https://compat.pugs.dev/#sdk-ios"
      ]
    )
  }

  @Test("holds a disabled package")
  func holdsADisabledPackage() {
    let hello = makeHello()
    transport.answerNextHello(answer(entry(events, status: disabled), entry(profiles)))

    hello.start()
    scheduler.runCurrent()

    #expect(!hello.allows(events))
    #expect(
      logger.errors == [
        "holding events: this server has sdk.events.v1 turned off. https://compat.pugs.dev/#sdk.events.v1"
      ]
    )
  }

  @Test("holds a removed package and asks for an upgrade")
  func holdsARemovedPackage() {
    let hello = makeHello()
    transport.answerNextHello(answer(entry(events, status: removed), entry(profiles)))

    hello.start()
    scheduler.runCurrent()

    #expect(!hello.allows(events))
    #expect(
      logger.errors == [
        "holding events: this server no longer serves sdk.events.v1; upgrade sdk-ios past \(sdkVersion). "
          + "https://compat.pugs.dev/#sdk.events.v1"
      ]
    )
  }

  @Test("holds an unspecified or unknown status and asks for an upgrade")
  func holdsAnUnknownStatus() {
    let hello = makeHello()
    transport.answerNextHello(answer(entry(events, status: 0), entry(profiles, status: 9)))

    hello.start()
    scheduler.runCurrent()

    #expect(!hello.allows(events))
    #expect(!hello.allows(profiles))
    #expect(
      logger.errors == [
        "holding events: this server marks sdk.events.v1 with a status \(sdk) doesn't know; upgrade sdk-ios. "
          + "https://compat.pugs.dev/#sdk.events.v1",
        "holding identify: this server marks sdk.profiles.v1 with a status \(sdk) doesn't know; upgrade sdk-ios. "
          + "https://compat.pugs.dev/#sdk.profiles.v1",
      ]
    )
  }

  @Test("the first of two entries for a package counts")
  func firstEntryCounts() {
    let hello = makeHello()
    transport.answerNextHello(answer(entry(events, status: disabled), entry(events), entry(profiles)))
    hello.start()
    scheduler.runCurrent()

    #expect(!hello.allows(events))

    transport.answerNextHello(answer(entry(events), entry(events, status: disabled), entry(profiles)))
    recheck(hello)

    #expect(hello.allows(events))
  }

  @Test("warns once about a deprecated package, with its sunset or without")
  func warnsOnceAboutADeprecation() {
    let hello = makeHello()
    let deprecations = answer(
      entry(events, status: deprecated, sunset: "2027-06-01"),
      entry(profiles, status: deprecated)
    )
    transport.answerNextHello(deprecations)
    hello.start()
    scheduler.runCurrent()

    #expect(hello.allows(events))
    #expect(hello.allows(profiles))
    transport.answerNextHello(deprecations)
    recheck(hello)
    #expect(hello.allows(events))

    #expect(
      logger.warnings == [
        "pug releases from 2027-06-01 may stop serving sdk.events.v1; upgrade sdk-ios. "
          + "https://compat.pugs.dev/#sdk.events.v1",
        "this server has deprecated sdk.profiles.v1; upgrade sdk-ios. https://compat.pugs.dev/#sdk.profiles.v1",
      ]
    )
  }

  @Test("holds everything when Hello answers unimplemented")
  func holdsEverythingWithoutHello() {
    let hello = makeHello()
    transport.failNextHello(.unimplemented)

    hello.start()
    scheduler.runCurrent()

    #expect(!hello.allows(events))
    #expect(!hello.allows(profiles))
    #expect(
      logger.errors == [
        "holding events: this server doesn't answer CheckCompatibility, so it is older than \(sdk) supports. "
          + "They are kept (up to 1000) and sent once the server is upgraded. https://compat.pugs.dev/#sdk-ios",
        "holding identify: this server doesn't answer CheckCompatibility, so it is older than \(sdk) supports. "
          + "The latest identify is kept and sent once the server is upgraded. https://compat.pugs.dev/#sdk-ios",
      ]
    )
    // An answer, not a failure: nothing says CheckCompatibility failed.
    #expect(logger.warnings.isEmpty)
  }

  @Test("re-asks a hold every 5 minutes, an unimplemented answer included")
  func reasksAHold() {
    let hello = makeHello(requires: [events: 2, profiles: 1])
    transport.failNextHello(.unimplemented)
    transport.answerNextHello(answer(entry(events, minor: 1), entry(profiles)))
    hello.start()
    scheduler.runCurrent()

    scheduler.advanceTime(by: 299_999)
    scheduler.runCurrent()
    #expect(transport.helloTimes == [0])

    scheduler.advanceTime(by: 1)
    scheduler.runCurrent()
    #expect(transport.helloTimes == [0, 300_000])

    // The second answer holds too; the third serves both, which leaves no timer.
    scheduler.advanceTime(by: hour)
    scheduler.runCurrent()
    #expect(transport.helloTimes == [0, 300_000, 600_000])
  }

  @Test("sends nothing before the first answer and retries a failed Hello at 5 s, doubling to 5 minutes")
  func retriesAFailedHello() {
    let hello = makeHello()
    for _ in 0..<8 {
      transport.failNextHello(.unavailable)
    }

    hello.start()
    scheduler.runCurrent()
    #expect(!hello.allows(events))
    scheduler.advanceTime(by: 615_000)
    scheduler.runCurrent()

    #expect(transport.helloTimes == [0, 5_000, 15_000, 35_000, 75_000, 155_000, 315_000, 615_000])
    #expect(!hello.allows(events))
    #expect(!hello.allows(profiles))
    #expect(logger.errors.isEmpty)
  }

  @Test("warns on the first failed Hello in a row, then logs at debug")
  func warnsOnTheFirstFailure() throws {
    let hello = makeHello()
    transport.answerNextHello(.failure(TransportError(.unavailable, "scripted", underlying: NetworkDown())))
    transport.failNextHello(.deadlineExceeded)

    hello.start()
    scheduler.runCurrent()
    scheduler.advanceTime(by: 5_000)
    scheduler.runCurrent()

    let warnings = logger.entries.filter { $0.level == "warning" }
    try #require(warnings.count == 1)
    #expect(
      warnings[0].message
        == "CheckCompatibility failed (unavailable: scripted); nothing is sent until the server answers. "
        + "Retrying in 5000 ms; until it answers, failures are logged at debug level"
    )
    // As the dispatcher's warning, it carries the system error behind the failure.
    #expect(warnings[0].error as? NetworkDown == NetworkDown())
    #expect(logger.debugs == ["CheckCompatibility failed (deadline_exceeded: scripted); retrying in 10000 ms"])
  }

  @Test("a failed refresh keeps the last answer")
  func aFailedRefreshKeepsTheAnswer() {
    let hello = makeHello()
    hello.start()
    scheduler.runCurrent()
    scheduler.advanceTime(by: hour)
    transport.failNextHello(.unavailable)

    #expect(hello.allows(events))
    scheduler.runCurrent()

    #expect(hello.allows(events))
    #expect(logger.debugs == ["CheckCompatibility failed (unavailable: scripted); retrying in 5000 ms"])
    #expect(logger.warnings.isEmpty)
    // It retries on the failure backoff.
    scheduler.advanceTime(by: 5_000)
    scheduler.runCurrent()
    #expect(transport.helloTimes == [0, hour, hour + 5_000])
  }

  @Test("refreshes an hour-old answer at the next allows, without waiting for it")
  func refreshesAnHourOldAnswer() {
    let hello = makeHello()
    hello.start()
    scheduler.runCurrent()

    scheduler.advanceTime(by: hour - 1)
    #expect(hello.allows(events))
    // No timer idles waiting for the hour: only an operation asks.
    scheduler.advanceTime(by: 2 * hour)
    scheduler.runCurrent()
    #expect(transport.helloTimes == [0])

    transport.holdHello()
    #expect(hello.allows(events))
    scheduler.runCurrent()
    #expect(hello.allows(profiles))
    scheduler.runCurrent()

    #expect(transport.helloTimes == [0, 3 * hour - 1])
    transport.releaseHello()
    scheduler.runCurrent()
  }

  @Test("concurrent rechecks share one ask")
  func rechecksShareOneAsk() {
    let hello = makeHello()
    hello.start()
    scheduler.runCurrent()
    transport.holdHello()

    let first = startRecheck(hello)
    let second = startRecheck(hello)
    scheduler.runCurrent()
    #expect(transport.helloRequests.count == 2)
    #expect(first.withLock { $0 } == nil)
    #expect(second.withLock { $0 } == nil)

    transport.releaseHello()
    scheduler.runCurrent()
    // Each caller learns that the shared ask brought a fresh answer.
    #expect(first.withLock { $0 } == true)
    #expect(second.withLock { $0 } == true)
    #expect(transport.helloRequests.count == 2)
  }

  @Test("recheck reports whether it brought a fresh answer")
  func recheckReportsAFreshAnswer() {
    let hello = makeHello()
    hello.start()
    scheduler.runCurrent()

    #expect(recheck(hello) == true)
    // A failed re-ask keeps the last answer, which it does not make fresh.
    transport.failNextHello(.unavailable)
    #expect(recheck(hello) == false)
    #expect(hello.allows(events))
    // No Hello at all is an answer.
    transport.failNextHello(.unimplemented)
    #expect(recheck(hello) == true)
    #expect(!hello.allows(events))
  }

  @Test("foreground asks at once while holding or failing, never while running")
  func foregroundAsksWhileHoldingOrFailing() {
    let hello = makeHello(requires: [events: 2, profiles: 1])
    transport.failNextHello(.unavailable)
    hello.start()
    scheduler.runCurrent()

    // Failing: asks at once rather than at the 5 s retry, whose timer goes.
    scheduler.advanceTime(by: 1_000)
    hello.foreground()
    scheduler.advanceTime(by: 10_000)
    scheduler.runCurrent()
    #expect(transport.helloTimes == [0, 1_000])

    // Running: no ask.
    hello.foreground()
    scheduler.runCurrent()
    #expect(transport.helloRequests.count == 2)

    // Holding: asks at once, and a second foreground joins the ask in flight.
    transport.answerNextHello(answer(entry(events, minor: 1), entry(profiles)))
    recheck(hello)
    transport.holdHello()
    hello.foreground()
    hello.foreground()
    scheduler.runCurrent()
    #expect(transport.helloRequests.count == 4)
    transport.releaseHello()
    scheduler.runCurrent()
  }

  @Test("pause stops every timer, and start asks again at once")
  func pauseStopsEveryTimer() {
    let hello = makeHello()
    transport.failNextHello(.unimplemented)
    hello.start()
    scheduler.runCurrent()

    // The hold's re-check.
    hello.pause()
    scheduler.advanceTime(by: hour)
    scheduler.runCurrent()
    #expect(transport.helloTimes == [0])

    // The failure backoff.
    transport.failNextHello(.unavailable)
    hello.start()
    scheduler.runCurrent()
    hello.pause()
    scheduler.advanceTime(by: hour)
    scheduler.runCurrent()
    #expect(transport.helloTimes == [0, hour])

    hello.start()
    scheduler.runCurrent()
    #expect(transport.helloTimes == [0, hour, 2 * hour])
  }

  @Test("an ask in flight at pause lands and schedules nothing")
  func anAskInFlightAtPauseLands() {
    let hello = makeHello()
    transport.holdHello()
    transport.failNextHello(.unimplemented)
    hello.start()
    scheduler.runCurrent()

    hello.pause()
    transport.releaseHello()
    scheduler.runCurrent()
    #expect(!hello.allows(events))
    scheduler.advanceTime(by: hour)
    scheduler.runCurrent()

    #expect(transport.helloRequests.count == 1)
  }

  @Test("recheck and foreground ask nothing while paused")
  func nothingAsksWhilePaused() {
    let hello = makeHello()
    // Paused until the first start.
    hello.foreground()
    #expect(recheck(hello) == false)
    #expect(transport.helloRequests.isEmpty)

    transport.failNextHello(.unimplemented)
    hello.start()
    scheduler.runCurrent()
    hello.pause()
    hello.foreground()

    #expect(recheck(hello) == false)
    #expect(transport.helloRequests.count == 1)
  }

  @Test("destroy ignores the answer in flight and schedules nothing")
  func destroyIgnoresTheAnswerInFlight() {
    let hello = makeHello()
    let changes = Locked(0)
    hello.onChange { changes.withLock { $0 += 1 } }
    transport.holdHello()
    transport.failNextHello(.unimplemented)
    hello.start()
    scheduler.runCurrent()

    hello.destroy()
    transport.releaseHello()
    scheduler.advanceTime(by: hour)
    scheduler.runCurrent()
    hello.start()
    hello.foreground()
    #expect(recheck(hello) == false)

    #expect(transport.helloRequests.count == 1)
    #expect(changes.withLock { $0 } == 0)
    #expect(!hello.allows(events))
    #expect(logger.entries.isEmpty)
  }

  @Test("close releases a recheck waiting on the ask in flight and keeps the last answer")
  func closeReleasesARecheck() {
    let hello = makeHello()
    hello.start()
    scheduler.runCurrent()
    transport.holdHello()
    let fresh = startRecheck(hello)
    scheduler.runCurrent()
    #expect(fresh.withLock { $0 } == nil)

    hello.close()
    scheduler.runCurrent()

    // Released with no fresh answer; the final flush still goes on the last answer, and nothing asks again.
    #expect(fresh.withLock { $0 } == false)
    #expect(hello.allows(events))
    scheduler.advanceTime(by: hour)
    #expect(hello.allows(events))
    scheduler.runCurrent()
    #expect(transport.helloRequests.count == 2)
  }

  @Test("close ignores the answer in flight, whenever it arrives")
  func closeIgnoresTheAnswerInFlight() {
    let hello = makeHello()
    let changes = Locked(0)
    hello.onChange { changes.withLock { $0 += 1 } }
    hello.start()
    scheduler.runCurrent()
    transport.holdHello()
    transport.failNextHello(.unimplemented)
    startRecheck(hello)

    hello.close()
    transport.releaseHello()
    scheduler.advanceTime(by: hour)
    scheduler.runCurrent()

    // Landed, the answer would hold events, log the hold and notify; abandoned, it does none of that.
    #expect(hello.allows(events))
    #expect(changes.withLock { $0 } == 1)
    #expect(logger.entries.isEmpty)
    #expect(transport.helloRequests.count == 2)
  }

  @Test("destroy releases a recheck waiting on the ask in flight")
  func destroyReleasesARecheck() {
    let hello = makeHello()
    hello.start()
    scheduler.runCurrent()
    transport.holdHello()
    let fresh = startRecheck(hello)
    scheduler.runCurrent()
    #expect(fresh.withLock { $0 } == nil)

    hello.destroy()
    scheduler.runCurrent()

    // Released with no fresh answer, and a destroyed gate lets nothing run.
    #expect(fresh.withLock { $0 } == false)
    #expect(!hello.allows(events))
  }

  @Test("logs a hold once, again when its facts change, and at info when it ends")
  func logsAHoldOnce() {
    let behind =
      "holding events: this server serves sdk.events.v1 minor 1, and \(sdk) needs minor 2 or later. They are "
      + "kept (up to 1000) and sent once the server is upgraded. https://compat.pugs.dev/#sdk-ios"
    let missing =
      "holding events: this server doesn't serve sdk.events.v1 yet, and \(sdk) needs minor 2 or later. They are "
      + "kept (up to 1000) and sent once the server is upgraded. https://compat.pugs.dev/#sdk-ios"
    let identifyMissing =
      "holding identify: this server doesn't serve sdk.profiles.v1 yet, and \(sdk) needs minor 1 or later. The "
      + "latest identify is kept and sent once the server is upgraded. https://compat.pugs.dev/#sdk-ios"
    let hello = makeHello(requires: [events: 2, profiles: 1])
    transport.answerNextHello(answer(entry(events, minor: 1)))
    hello.start()
    scheduler.runCurrent()

    #expect(!hello.allows(events))
    #expect(!hello.allows(profiles))
    #expect(!hello.allows(events))
    #expect(logger.errors == [behind, identifyMissing])

    transport.answerNextHello(answer())
    scheduler.advanceTime(by: 300_000)
    scheduler.runCurrent()
    #expect(logger.errors == [behind, identifyMissing, missing])

    transport.answerNextHello(answer(entry(events, minor: 2), entry(profiles)))
    scheduler.advanceTime(by: 300_000)
    scheduler.runCurrent()
    #expect(
      logger.infos == [
        "the server now serves sdk.events.v1 minor 2; sending held events.",
        "the server now serves sdk.profiles.v1 minor 1; sending held identify.",
      ]
    )
    #expect(hello.allows(events))

    // Once a hold has ended, the same facts make a new hold.
    transport.answerNextHello(answer(entry(events, minor: 1), entry(profiles)))
    recheck(hello)
    #expect(logger.errors == [behind, identifyMissing, missing, behind])
  }

  @Test("reports only packages an operation asked for")
  func reportsOnlyAskedPackages() {
    let hello = makeHello()
    transport.failNextHello(.unimplemented)
    hello.start()
    scheduler.runCurrent()
    #expect(logger.errors.isEmpty)

    #expect(!hello.allows(events))
    transport.answerNextHello(answer())
    scheduler.advanceTime(by: 300_000)
    scheduler.runCurrent()

    #expect(logger.errors.map { $0.prefix(15) } == ["holding events:", "holding events:"])
    #expect(!hello.allows(profiles))
    #expect(logger.errors.last?.prefix(17) == "holding identify:")
  }

  @Test("runs the change listeners after every settled ask, failures included")
  func runsTheChangeListeners() {
    let hello = makeHello()
    let seen = Locked<[String]>([])
    hello.onChange {
      let runs = hello.allows(events)
      seen.withLock { $0.append("first, events run: \(runs)") }
    }
    hello.onChange { seen.withLock { $0.append("second") } }
    transport.failNextHello(.unavailable)

    hello.start()
    scheduler.runCurrent()
    #expect(seen.withLock { $0 } == ["first, events run: false", "second"])

    scheduler.advanceTime(by: 5_000)
    scheduler.runCurrent()
    #expect(
      seen.withLock { $0 } == ["first, events run: false", "second", "first, events run: true", "second"]
    )
  }

  @Test("a recheck a change listener starts waits for an ask of its own")
  func aListenersRecheckWaitsForItsOwnAsk() {
    let hello = makeHello()
    let fresh = Locked<Bool?>(nil)
    hello.onChange {
      guard transport.helloRequests.count == 1 else { return }
      transport.holdHello()
      hello.recheck { value in fresh.withLock { $0 = value } }
    }

    hello.start()
    scheduler.runCurrent()
    #expect(transport.helloRequests.count == 2)
    #expect(fresh.withLock { $0 } == nil)

    transport.releaseHello()
    scheduler.runCurrent()
    #expect(fresh.withLock { $0 } == true)
  }

  @Test("jitters the retry and the re-check by up to 20 percent")
  func jittersTheDelays() {
    let hello = makeHello(random: { 0 })
    transport.failNextHello(.unavailable)
    transport.failNextHello(.unimplemented)

    hello.start()
    scheduler.advanceTime(by: hour)
    scheduler.runCurrent()

    #expect(transport.helloTimes == [0, 4_000, 244_000])
  }

  // Unjittered unless a test says otherwise: 0.5 puts every delay at its middle.
  private func makeHello(
    requires: [String: Int] = ProtocolVersions.requires,
    random: @escaping @Sendable () -> Double = { 0.5 }
  ) -> Hello {
    let hello = Hello(
      transport: transport,
      logger: logger.safe(),
      scheduler: scheduler,
      queueCap: queueCap,
      requires: requires,
      random: random
    )
    made.withLock { $0.append(hello) }
    return hello
  }

  // Where a recheck settles: nil until it does.
  @discardableResult
  private func startRecheck(_ hello: Hello) -> Locked<Bool?> {
    let fresh = Locked<Bool?>(nil)
    hello.recheck { value in fresh.withLock { $0 = value } }
    return fresh
  }

  // A recheck once the work due now has run: nil while it waits.
  @discardableResult
  private func recheck(_ hello: Hello) -> Bool? {
    let fresh = startRecheck(hello)
    scheduler.runCurrent()
    return fresh.withLock { $0 }
  }
}

private func answer(_ packages: ProtocolPackage...) -> Result<HelloResponse, TransportError> {
  .success(HelloResponse(packages: packages))
}

private func entry(_ name: String, minor: Int = 1, status: Int = served, sunset: String = "") -> ProtocolPackage {
  ProtocolPackage(name: name, minor: minor, status: status, sunset: sunset)
}
