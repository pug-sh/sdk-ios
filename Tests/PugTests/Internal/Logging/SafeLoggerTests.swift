import Testing

@testable import Pug

struct SafeLoggerTests {
  private struct Failure: Error, Equatable {
    let reason: String
  }

  // A host logger written before info existed.
  private struct DebugOnlyLogger: Pug.Logger {
    let debugs = Locked<[String]>([])

    func debug(_ message: String) {
      debugs.withLock { $0.append(message) }
    }

    func warning(_ message: String, error: (any Error)?) {}

    func error(_ message: String, error: (any Error)?) {}
  }

  @Test("debug messages are delivered only when debug logging is on, and built only then")
  func debugGating() {
    let quiet = RecordingLogger()
    let verbose = RecordingLogger()
    let built = Locked(0)
    let message: @Sendable () -> String = {
      built.withLock { $0 += 1 }
      return "shown"
    }

    SafeLogger(quiet, isDebugEnabled: false).debug(message())
    SafeLogger(verbose, isDebugEnabled: true).debug(message())

    #expect(quiet.entries.isEmpty)
    #expect(verbose.debugs == ["shown"])
    #expect(built.withLock { $0 } == 1)
  }

  @Test("warnings and errors are always delivered with their error")
  func warningsAndErrors() throws {
    let delegate = RecordingLogger()
    let logger = SafeLogger(delegate, isDebugEnabled: false)

    logger.warning("careful")
    logger.error("broken", error: Failure(reason: "disk"))

    let entries = delegate.entries
    try #require(entries.map(\.level) == ["warning", "error"])
    #expect(entries.map(\.message) == ["careful", "broken"])
    #expect(entries[0].error == nil)
    #expect(entries[1].error as? Failure == Failure(reason: "disk"))
  }

  @Test("info reaches the delegate with debug logging off")
  func infoWithDebugOff() {
    let delegate = RecordingLogger()

    SafeLogger(delegate, isDebugEnabled: false).info("caught up")

    #expect(delegate.entries.map(\.level) == ["info"])
    #expect(delegate.infos == ["caught up"])
  }

  @Test("a logger without its own info gets it at debug")
  func infoDefaultsToDebug() {
    let delegate = DebugOnlyLogger()

    SafeLogger(delegate, isDebugEnabled: false).info("caught up")

    #expect(delegate.debugs.withLock { $0 } == ["caught up"])
  }

  @Test("the system logger takes every level, with and without an error")
  func systemLogger() {
    let logger = SafeLogger(SystemLogger(), isDebugEnabled: true)

    logger.debug("SafeLoggerTests: debug")
    logger.info("SafeLoggerTests: info")
    logger.warning("SafeLoggerTests: warning")
    logger.error("SafeLoggerTests: error", error: Failure(reason: "expected by the test"))
  }
}
