/// The proto packages the transport calls, each read from its RPC path, so the two cannot disagree.
enum Packages {
  /// The package of an RPC path: `/sdk.events.v1.EventsService/BatchCreate` is in `sdk.events.v1`.
  static func of(_ path: String) -> String {
    let service = (path.hasPrefix("/") ? path.dropFirst() : Substring(path)).prefix { $0 != "/" }
    guard let dot = service.lastIndex(of: ".") else { return String(service) }
    return String(service[..<dot])
  }

  static let events = of(HTTPTransport.batchCreatePath)
  static let profiles = of(HTTPTransport.identifyPath)
}
