import Foundation

/// An identify() call kept while the server can't take it, as the next launch restores it.
struct StoredIdentify: Equatable, Sendable {
  let externalId: String
  let traits: [String: JSONValue]
  let anonymousId: String
}

/// The kept identify() calls, under one key, so that destroy and a killed process don't lose them:
/// `{"format":1,"calls":[{"externalId":"...","traits":{...},"anonymousId":"..."}]}`, at most two calls, in the order
/// they go out. It writes through the client's storage, with the queue's write-behind.
struct KeptIdentifyStore {
  private static let format: Int64 = 1
  private static let maxCalls = 2

  private let storage: SafeStorage
  private let key: String
  private let logger: SafeLogger

  init(storage: SafeStorage, key: String, logger: SafeLogger) {
    self.storage = storage
    self.key = key
    self.logger = logger
  }

  /// The stored calls, or none. A value that can't be read is removed.
  func load() -> [StoredIdentify] {
    guard let text = storage.string(forKey: key) else { return [] }
    guard let calls = Self.calls(in: text) else {
      storage.removeValue(forKey: key)
      logger.debug("A stored identify() could not be read; it was dropped")
      return []
    }
    return calls
  }

  /// Stores `calls`, or removes the key when there are none.
  func save(_ calls: [StoredIdentify]) {
    guard !calls.isEmpty else {
      storage.removeValue(forKey: key)
      return
    }
    let document = JSONValue.object([
      "format": .number(Double(Self.format)),
      "calls": .array(
        calls.map { call in
          .object([
            "externalId": .string(call.externalId),
            "traits": .object(call.traits),
            "anonymousId": .string(call.anonymousId),
          ])
        }),
    ])
    storage.setString(document.text, forKey: key)
  }

  // Nil for a value outside the format.
  private static func calls(in text: String) -> [StoredIdentify]? {
    guard let root = StoredJSON.parse(text) as? [String: Any], StoredJSON.int64(root["format"]) == format,
      let entries = root["calls"] as? [Any], entries.count <= maxCalls
    else { return nil }
    var calls: [StoredIdentify] = []
    for entry in entries {
      guard let fields = entry as? [String: Any],
        case .text(let externalId)? = HostValue(fields["externalId"]),
        case .text(let anonymousId)? = HostValue(fields["anonymousId"]),
        case .object(let traits)? = json(fields["traits"])
      else { return nil }
      calls.append(StoredIdentify(externalId: externalId, traits: traits, anonymousId: anonymousId))
    }
    return calls
  }

  // JSON as JSONSerialization reads it back. Every number goes through StoredJSON.double, never HostJSON, which makes a
  // string of an NSDecimalNumber's digits and of an integer past 2^53.
  private static func json(_ value: Any?) -> JSONValue? {
    guard let value else { return nil }
    if value is NSNull {
      return .null
    }
    switch HostValue(value) {
    case .text(let text)?:
      return .string(text)
    case .bool(let bool)?:
      return .bool(bool)
    case .integer?, .decimal?, .digits?:
      return StoredJSON.double(value).map(JSONValue.number)
    case .array(let elements)?:
      var array: [JSONValue] = []
      for element in elements {
        guard let converted = json(element) else { return nil }
        array.append(converted)
      }
      return .array(array)
    case .object(let entries)?:
      var object: [String: JSONValue] = [:]
      for (name, element) in entries {
        guard let name = name.base as? String, let converted = json(element) else { return nil }
        object[name] = converted
      }
      return .object(object)
    default:
      return nil
    }
  }
}
