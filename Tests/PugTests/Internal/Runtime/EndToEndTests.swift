import Foundation
import SwiftProtobuf
import Testing

@testable import Pug

/// The whole pipeline on a real worker, over HTTP, with requests decoded by swift-protobuf.
final class EndToEndTests {
  private static let project = "proj_e2e"

  private let server: StubServer
  private let logger = RecordingLogger()

  init() throws {
    server = try StubServer(helloAnswer: try Self.servedHello())
  }

  deinit {
    server.close()
  }

  @Test("tracked events reach the server as one batch")
  func batch() async throws {
    try acknowledge(3)
    // Hello's answer sends whatever is queued when it lands, so it is held until all three are.
    server.holdHello()
    let storage = Pug.MemoryStorage()
    let client = try makeClient(storage: storage) { $0.batchMaxSize = 3 }

    client.track("checkout_started", properties: ["cartId": "c1", "items": 2], options: nil)
    client.track("add_to_cart", properties: ["price": 9.99], options: nil)
    client.track("purchase", properties: nil, options: nil)

    // Hello is asked first, and the events wait for its answer.
    let hello = try await poll { server.requests.first }
    #expect(hello.url?.path == HTTPTransport.helloPath)
    #expect(try Public_Protocol_V1_CheckCompatibilityRequest(serializedBytes: hello.body).sdk == "sdk-ios")
    _ = try await poll { queued(storage) == 3 ? true : nil }
    server.releaseHello()
    let request = try await request(0)
    #expect(request.url?.path == "/sdk.events.v1.EventsService/BatchCreate")
    let events = try Sdk_Events_V1_BatchCreateRequest(serializedBytes: request.body).events
    try #require(events.count == 3)
    #expect(events.map(\.kind) == ["checkout_started", "add_to_cart", "purchase"])
    #expect(Set(events.map(\.sessionID)).count == 1)
    #expect(Set(events.map(\.distinctID)).count == 1)
    #expect(events[0].distinctID.hasPrefix("anon-"))
    #expect(
      events[0].customProperties == ["cartId": .with { $0.stringValue = "c1" }, "items": .with { $0.intValue = 2 }])
    #expect(events[1].customProperties == ["price": .with { $0.doubleValue = 9.99 }])
    #expect(events[2].autoProperties["$projectId"] == .with { $0.stringValue = Self.project })
    await destroy(client)
  }

  @Test("identify reaches the server with the anonymous id")
  func identify() async throws {
    server.enqueueProtobuf([])
    try acknowledge(1)
    let storage = Pug.MemoryStorage()
    let client = try makeClient(storage: storage) { $0.batchMaxSize = 1 }

    client.identify("user-42", traits: ["plan": "pro"])
    let identify = try await request(0)
    try await linked(storage)
    client.track("after", properties: nil, options: nil)
    let batch = try await request(1)

    #expect(identify.url?.path == "/sdk.profiles.v1.ProfilesSDKService/Identify")
    let message = try Sdk_Profiles_V1_IdentifyRequest(serializedBytes: identify.body)
    #expect(message.externalID == "user-42")
    #expect(message.anonymousID.hasPrefix("anon-"))
    #expect(try Sdk_Events_V1_BatchCreateRequest(serializedBytes: batch.body).events.map(\.distinctID) == ["user-42"])
    await destroy(client)
  }

  @Test("a batch the server could not take is sent again")
  func retry() async throws {
    server.enqueue(.response(status: 503, headers: [:], body: []))
    try acknowledge(1)
    let client = try makeClient {
      $0.batchMaxSize = 1
      $0.batchMaxWait = 0
    }

    client.track("app_open", properties: nil, options: nil)
    let failed = try await request(0)
    let retried = try await request(1)

    #expect(failed.body == retried.body)
    await destroy(client)
  }

  private func makeClient(
    storage: Pug.MemoryStorage = Pug.MemoryStorage(),
    _ configure: (inout Pug.Options) -> Void
  ) throws -> Client {
    var options = Pug.Options(apiKey: "pub_test")
    options.endpoint = server.endpoint
    options.storage = storage
    options.logger = logger
    configure(&options)
    let configuration = try Configuration(projectId: Self.project, options: options)
    let scheduler = DispatchScheduler()
    let transport = HTTPTransport(
      endpoint: configuration.endpoint,
      apiKey: configuration.apiKey,
      logger: configuration.logger,
      configuration: StubServer.configuration()
    )
    let client = Client(
      configuration: configuration,
      transport: transport,
      scheduler: scheduler,
      clock: scheduler,
      platform: FakePlatform(),
      random: { 0.5 }
    )
    client.start(after: nil)
    return client
  }

  private func acknowledge(_ accepted: UInt32) throws {
    let response = ReferenceMessages.batchResponse(accepted: accepted, dropped: 0, droppedByReason: [:])
    server.enqueueProtobuf(try response.serializedBytes())
  }

  /// The `index`th request the server saw other than Hello, which it answers on its own, waiting up to ten seconds for
  /// it.
  private func request(_ index: Int) async throws -> StubServer.Request {
    try await poll { server.requests.filter { $0.url?.path != HTTPTransport.helloPath }.dropFirst(index).first }
  }

  // How many events storage's queue holds.
  private func queued(_ storage: Pug.MemoryStorage) -> Int {
    guard let json = storage.string(forKey: StorageKeys(projectId: Self.project).queue),
      let events = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [Any]
    else { return 0 }
    return events.count
  }

  // The link lands on the worker after the answer, so it can trail the server seeing the request.
  private func linked(_ storage: Pug.MemoryStorage) async throws {
    _ = try await poll { storage.string(forKey: StorageKeys(projectId: Self.project).externalId) }
  }

  // Hello's answer from a server that serves every package this release requires, at the minor it requires.
  private static func servedHello() throws -> [UInt8] {
    try ReferenceMessages.helloAnswer(
      ProtocolVersions.requires.sortedByUTF16Key().map {
        ReferenceMessages.protocolPackage($0.key, minor: Int32($0.value), status: .served)
      }
    ).serializedBytes()
  }

  private func destroy(_ client: Client) async {
    client.destroy()
    await withCheckedContinuation { continuation in
      client.teardown.whenFinished { continuation.resume() }
    }
  }
}
