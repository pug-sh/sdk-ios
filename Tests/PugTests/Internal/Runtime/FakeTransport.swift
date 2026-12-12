import Testing

@testable import Pug

/// Records every call and answers from a script, accepting everything by default. After `hold()`, calls wait until
/// released, which opens the window between a request and its answer; the answer is decided on release. `Hello` has a
/// hold of its own, `holdHello()`, which the others leave alone.
final class FakeTransport: Transport {
  private struct HeldHello: Sendable {
    let request: HelloRequest
    let completion: @Sendable (Result<HelloResponse, TransportError>) -> Void
  }

  private struct State: Sendable {
    var batches: [[Event]] = []
    var batchTimes: [Int64] = []
    var identifies: [IdentifyRequest] = []
    var batchFailure: RPCCode?
    var batchAnswers: [BatchResult] = []
    var identifyAnswers: [Result<Void, TransportError>] = []
    var holding = false
    var held: [PendingWork] = []
    var cancels = 0
    var helloRequests: [HelloRequest] = []
    var helloTimes: [Int64] = []
    var helloAnswers: [Result<HelloResponse, TransportError>] = []
    var holdingHello = false
    var heldHellos: [HeldHello] = []
  }

  private let state = Locked(State())
  private let now: @Sendable () -> Int64

  init(now: @escaping @Sendable () -> Int64 = { 0 }) {
    self.now = now
  }

  var batches: [[Event]] {
    state.withLock { $0.batches }
  }

  /// When each batch was sent, by `now`.
  var batchTimes: [Int64] {
    state.withLock { $0.batchTimes }
  }

  var identifies: [IdentifyRequest] {
    state.withLock { $0.identifies }
  }

  var kinds: [[String]] {
    batches.map { $0.map(\.kind) }
  }

  var helloRequests: [HelloRequest] {
    state.withLock { $0.helloRequests }
  }

  /// When each `Hello` was asked, by `now`.
  var helloTimes: [Int64] {
    state.withLock { $0.helloTimes }
  }

  /// How many times the calls in flight were cancelled.
  var cancels: Int {
    state.withLock { $0.cancels }
  }

  /// While set, every batch fails with this code.
  var batchFailure: RPCCode? {
    get { state.withLock { $0.batchFailure } }
    set { state.withLock { $0.batchFailure = newValue } }
  }

  func failNextBatch(_ code: RPCCode) {
    failNextBatch(with: Self.failure(code))
  }

  func failNextBatch(with failure: TransportError) {
    state.withLock { $0.batchAnswers.append(.failure(failure)) }
  }

  func answerNextBatch(_ response: BatchCreateResponse?) {
    state.withLock { $0.batchAnswers.append(.success(response)) }
  }

  func failNextIdentify(_ code: RPCCode) {
    failNextIdentify(with: Self.failure(code))
  }

  func failNextIdentify(with failure: TransportError) {
    state.withLock { $0.identifyAnswers.append(.failure(failure)) }
  }

  func answerNextHello(_ answer: Result<HelloResponse, TransportError>) {
    state.withLock { $0.helloAnswers.append(answer) }
  }

  func failNextHello(_ code: RPCCode) {
    answerNextHello(.failure(Self.failure(code)))
  }

  func hold() {
    state.withLock { $0.holding = true }
  }

  /// Holds every `Hello` until `releaseHello()`; the answer is decided on release.
  func holdHello() {
    state.withLock { $0.holdingHello = true }
  }

  func releaseHello() {
    let held = state.withLock { state in
      state.holdingHello = false
      let held = state.heldHellos
      state.heldHellos = []
      return held
    }
    for call in held {
      call.completion(nextHelloAnswer(for: call.request))
    }
  }

  /// Lets the `index`th held call, in call order, finish.
  func release(_ index: Int, sourceLocation: SourceLocation = #_sourceLocation) {
    guard let call = state.withLock({ $0.held.indices.contains(index) ? $0.held[index] : nil }) else {
      Issue.record("no call \(index) is held", sourceLocation: sourceLocation)
      return
    }
    call.run()
  }

  func releaseAll() {
    let held = state.withLock { state in
      state.holding = false
      return state.held
    }
    for call in held {
      call.run()
    }
  }

  func sendBatch(_ events: [Event], completion: @escaping @Sendable (BatchResult) -> Void) {
    let time = now()
    state.withLock { state in
      state.batches.append(events)
      state.batchTimes.append(time)
    }
    answer { [self] in completion(nextBatchAnswer(for: events)) }
  }

  func identify(_ request: IdentifyRequest, completion: @escaping @Sendable (Result<Void, TransportError>) -> Void) {
    state.withLock { $0.identifies.append(request) }
    answer { [self] in
      completion(state.withLock { $0.identifyAnswers.isEmpty ? .success(()) : $0.identifyAnswers.removeFirst() })
    }
  }

  func hello(_ request: HelloRequest, completion: @escaping @Sendable (Result<HelloResponse, TransportError>) -> Void) {
    let time = now()
    let holding = state.withLock { state in
      state.helloRequests.append(request)
      state.helloTimes.append(time)
      if state.holdingHello {
        state.heldHellos.append(HeldHello(request: request, completion: completion))
      }
      return state.holdingHello
    }
    if !holding {
      completion(nextHelloAnswer(for: request))
    }
  }

  // A held Hello completes as HTTPTransport's cancelled request does, as a network failure.
  func cancelAll() {
    let held = state.withLock { state in
      state.cancels += 1
      let held = state.heldHellos
      state.heldHellos = []
      return held
    }
    for call in held {
      call.completion(.failure(TransportError(.unavailable, "network request failed (NSURLErrorDomain -999)")))
    }
  }

  // At once, or on release while holding.
  private func answer(_ reply: @escaping @Sendable () -> Void) {
    let call = PendingWork(reply)
    let holding = state.withLock { state in
      if state.holding {
        state.held.append(call)
      }
      return state.holding
    }
    if !holding {
      call.run()
    }
  }

  private func nextBatchAnswer(for events: [Event]) -> BatchResult {
    state.withLock { state in
      if let code = state.batchFailure {
        return .failure(Self.failure(code))
      }
      guard !state.batchAnswers.isEmpty else {
        return .success(BatchCreateResponse(accepted: Int64(events.count), droppedByReason: [:]))
      }
      return state.batchAnswers.removeFirst()
    }
  }

  // Unscripted, the server serves every package the request names, at the minor it names.
  private func nextHelloAnswer(for request: HelloRequest) -> Result<HelloResponse, TransportError> {
    state.withLock { state in
      guard !state.helloAnswers.isEmpty else {
        let packages = request.requires.sortedByUTF16Key().map {
          ProtocolPackage(name: $0.key, minor: $0.value, status: 1, sunset: "")
        }
        return .success(HelloResponse(packages: packages))
      }
      return state.helloAnswers.removeFirst()
    }
  }

  private static func failure(_ code: RPCCode) -> TransportError {
    TransportError(code, "scripted")
  }
}
