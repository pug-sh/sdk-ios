import Testing

@testable import Pug

struct KeptIdentifyStoreTests {
  private let memory = Pug.MemoryStorage()
  private let keys = StorageKeys(projectId: "proj_1")
  private let logger = RecordingLogger()

  @Test("kept calls round trip through storage")
  func roundTrip() throws {
    // Foundation reads 0 and 1 as booleans and a decimal as NSDecimalNumber: each must come back as written.
    let traits: [String: JSONValue] = [
      "none": .null,
      "yes": .bool(true),
      "no": .bool(false),
      "one": .number(1),
      "zero": .number(0),
      "negative": .number(-3),
      "half": .number(1.5),
      "tenth": .number(0.1),
      // 2^53 + 2: past the integers a double holds one by one, so it is written as a double.
      "large": .number(9_007_199_254_740_994),
      "name": .string("Ren\u{E9}e"),
      "address": .object(["city": .string("Lyon"), "floor": .number(2)]),
      "tags": .array([.string("a"), .number(1), .bool(true), .null]),
    ]
    let calls = [
      StoredIdentify(externalId: "user-1", traits: traits, anonymousId: "anon-1"),
      StoredIdentify(externalId: "user-2", traits: [:], anonymousId: "anon-1"),
    ]
    let store = makeStore()

    store.save(calls)

    #expect(store.load() == calls)
    let text = try #require(memory.string(forKey: keys.keptIdentify))
    let root = try #require(StoredJSON.parse(text) as? [String: Any])
    #expect(StoredJSON.int64(root["format"]) == 1)

    // Whole numbers past 2^53 written as digits, as another writer could, still read as numbers.
    memory.setString(
      #"{"format":1,"calls":[{"externalId":"user-1","traits":{"large":9007199254740994},"anonymousId":"anon-1"}]}"#,
      forKey: keys.keptIdentify)
    #expect(
      store.load() == [
        StoredIdentify(externalId: "user-1", traits: ["large": .number(9_007_199_254_740_994)], anonymousId: "anon-1")
      ])
  }

  @Test("no kept call removes the key")
  func noneRemovesTheKey() {
    let store = makeStore()
    store.save([StoredIdentify(externalId: "user-1", traits: [:], anonymousId: "anon-1")])

    store.save([])

    #expect(memory.string(forKey: keys.keptIdentify) == nil)
  }

  @Test(
    "a stored value outside the format is unreadable",
    arguments: [
      "not json",
      #"{"format":2,"calls":[]}"#,
      #"{"format":1,"calls":[{"externalId":"a","traits":{},"anonymousId":"anon-1"},"#
        + #"{"externalId":"b","traits":{},"anonymousId":"anon-1"},"#
        + #"{"externalId":"c","traits":{},"anonymousId":"anon-1"}]}"#,
      #"{"format":1,"calls":[{"externalId":"user-1","traits":{}}]}"#,
      #"{"format":1,"calls":[{"externalId":7,"traits":{},"anonymousId":"anon-1"}]}"#,
      #"{"format":1,"calls":[{"externalId":"user-1","traits":"x","anonymousId":"anon-1"}]}"#,
    ]
  )
  func unreadable(text: String) {
    memory.setString(text, forKey: keys.keptIdentify)

    #expect(makeStore().load().isEmpty)
    #expect(memory.string(forKey: keys.keptIdentify) == nil)
    #expect(logger.debugs == ["A stored identify() could not be read; it was dropped"])
  }

  private func makeStore() -> KeptIdentifyStore {
    KeptIdentifyStore(
      storage: SafeStorage(memory, logger: logger.safe()), key: keys.keptIdentify, logger: logger.safe())
  }
}
