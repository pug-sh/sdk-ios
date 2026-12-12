import Testing

@testable import Pug

struct PackagesTests {
  @Test("of(_:) reads the package from an RPC path")
  func readsThePackage() {
    #expect(Packages.of("/sdk.events.v1.EventsService/BatchCreate") == "sdk.events.v1")
    #expect(Packages.of("/public.protocol.v1.ProtocolService/CheckCompatibility") == "public.protocol.v1")
  }

  @Test("the requirements name exactly the packages the transport calls")
  func requirementsMatchTheTransport() {
    #expect(Set(ProtocolVersions.requires.keys) == [Packages.events, Packages.profiles])
  }
}
