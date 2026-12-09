extension Pug {
  /// Receives the SDK's diagnostics in place of the system log. Calls may arrive on any thread, and
  /// debug messages only while debug logging is on. Messages never contain event properties or
  /// traits.
  public protocol Logger: Sendable {
    func debug(_ message: String)

    /// Something worth knowing that needs no action, such as the server catching up. Unless a logger
    /// implements it, it goes to `debug(_:)`.
    func info(_ message: String)

    func warning(_ message: String, error: (any Error)?)

    func error(_ message: String, error: (any Error)?)
  }
}

extension Pug.Logger {
  /// Sends the message to `debug(_:)`, for a logger written before `info(_:)` existed.
  public func info(_ message: String) {
    debug(message)
  }
}
