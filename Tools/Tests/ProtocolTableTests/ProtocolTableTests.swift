import Foundation
import ProtocolTable
import SwiftProtobuf
import Testing

struct ProtocolTableTests {
  @Test("readTable reads the entries of table.proto's option alone")
  func readsTheTableAlone() throws {
    let set = try descriptorSet([
      ("public/protocol/v1/protocol.proto", [entry("other.v1", minor: 9)]),
      (table, [entry("sdk.events.v1", minor: 1), entry("sdk.profiles.v1", minor: 2)]),
    ])

    #expect(try readTable(descriptorSet: set).map(\.name) == ["sdk.events.v1", "sdk.profiles.v1"])
  }

  @Test("readTable keeps each entry of a repeated option apart")
  func keepsEntriesApart() throws {
    // Joined, the two would parse as one entry holding the second's fields.
    let set = try descriptorSet([
      (table, [entry("sdk.events.v1", minor: 1), entry("sdk.profiles.v1", minor: 2, status: 4)])
    ])

    #expect(
      try readTable(descriptorSet: set) == [
        TableEntry(name: "sdk.events.v1", minor: 1, status: 1),
        TableEntry(name: "sdk.profiles.v1", minor: 2, status: 4),
      ]
    )
  }

  @Test("readTable refuses a descriptor set without the table option")
  func refusesAMissingTable() throws {
    let message = "the descriptor set has no [public.protocol.v1.packages] option in \(table)"
    let withoutOption = try descriptorSet([(table, [])])
    let withoutTable = try descriptorSet([("public/protocol/v1/protocol.proto", [entry("x.v1", minor: 1)])])

    #expect(throws: ProtocolTableError(message)) { try readTable(descriptorSet: withoutOption) }
    #expect(throws: ProtocolTableError(message)) { try readTable(descriptorSet: withoutTable) }
  }

  @Test("resolveProtocol copies each named package's minor from the table")
  func copiesMinors() throws {
    let table = [
      TableEntry(name: "b.v1", minor: 3, status: 1), TableEntry(name: "d.v1", minor: 4, status: 1),
      TableEntry(name: "a.v1", minor: 2, status: 1), TableEntry(name: "e.v1", minor: 5, status: 1),
      TableEntry(name: "c.v1", minor: 7, status: 1),
    ]
    let protocolJSON = #"{"format":1,"requires":{"e.v1":0,"b.v1":0,"d.v1":9,"a.v1":0},"optional":{"c.v1":0}}"#

    let resolved = try resolveProtocol(table: table, protocolJSON: Data(protocolJSON.utf8))

    #expect(
      resolved == ResolvedProtocol(requires: ["a.v1": 2, "b.v1": 3, "d.v1": 4, "e.v1": 5], optional: ["c.v1": 7]))
  }

  @Test("resolveProtocol writes optional as an empty object when protocol.json leaves it out")
  func optionalDefaultsToEmpty() throws {
    let protocolJSON = #"{"format": 1, "requires": {"sdk.events.v1": 0}}"#

    let resolved = try resolveProtocol(table: [served("sdk.events.v1")], protocolJSON: Data(protocolJSON.utf8))

    #expect(resolved.optional.isEmpty)
    #expect(renderProtocolJSON(resolved).hasSuffix("  \"optional\": {}\n}\n"))
  }

  @Test("resolveProtocol refuses a format other than the number 1", arguments: ["2", "true", #""1""#])
  func refusesOtherFormats(format: String) throws {
    let protocolJSON = #"{"format": \#(format), "requires": {"sdk.events.v1": 0}}"#
    let shown = format == #""1""# ? "1" : format

    #expect(throws: ProtocolTableError("protocol.json has format \(shown); this script reads format 1")) {
      try resolveProtocol(table: [served("sdk.events.v1")], protocolJSON: Data(protocolJSON.utf8))
    }
  }

  @Test("resolveProtocol refuses a package the table doesn't list")
  func refusesAnUnknownPackage() throws {
    let protocolJSON = #"{"format": 1, "requires": {"sdk.devices.v1": 0}}"#

    #expect(throws: ProtocolTableError("sdk.devices.v1 is not in \(table)")) {
      try resolveProtocol(table: [served("sdk.events.v1")], protocolJSON: Data(protocolJSON.utf8))
    }
  }

  @Test("resolveProtocol refuses a removed package")
  func refusesARemovedPackage() throws {
    let protocolJSON = #"{"format": 1, "requires": {}, "optional": {"sdk.events.v1": 0}}"#
    let removed = TableEntry(name: "sdk.events.v1", minor: 1, status: 4)

    #expect(
      throws: ProtocolTableError(
        "sdk.events.v1 is removed in \(table): stop using it, then drop it from protocol.json"
      )
    ) {
      try resolveProtocol(table: [removed], protocolJSON: Data(protocolJSON.utf8))
    }
  }

  @Test("resolveProtocol refuses a package with no minor or minor 0")
  func refusesAMissingMinor() throws {
    let protocolJSON = Data(#"{"format": 1, "requires": {"sdk.events.v1": 0}}"#.utf8)
    let noMinor = TableEntry(name: "sdk.events.v1", minor: nil, status: 1)
    let minorZero = TableEntry(name: "sdk.events.v1", minor: 0, status: 1)

    #expect(throws: ProtocolTableError("sdk.events.v1 has no minor in \(table); every package starts at minor 1")) {
      try resolveProtocol(table: [noMinor], protocolJSON: protocolJSON)
    }
    #expect(throws: ProtocolTableError("sdk.events.v1 has minor 0 in \(table); every package starts at minor 1")) {
      try resolveProtocol(table: [minorZero], protocolJSON: protocolJSON)
    }
  }

  @Test("renderProtocolJSON writes protocol.json byte for byte as sdk-browser does, names sorted")
  func rendersProtocolJSON() {
    let shipped = ResolvedProtocol(requires: ["sdk.profiles.v1": 1, "sdk.events.v1": 1], optional: [:])
    let withOptional = ResolvedProtocol(
      requires: ["e.v1": 5, "b.v1": 3, "d.v1": 4, "a.v1": 2],
      optional: ["sdk.devices.v1": 2]
    )

    #expect(
      renderProtocolJSON(shipped) == """
        {
          "format": 1,
          "requires": {
            "sdk.events.v1": 1,
            "sdk.profiles.v1": 1
          },
          "optional": {}
        }

        """
    )
    #expect(
      renderProtocolJSON(withOptional) == """
        {
          "format": 1,
          "requires": {
            "a.v1": 2,
            "b.v1": 3,
            "d.v1": 4,
            "e.v1": 5
          },
          "optional": {
            "sdk.devices.v1": 2
          }
        }

        """
    )
  }

  @Test("renderProtocolVersions writes optional only when protocol.json names an optional package")
  func rendersProtocolVersions() {
    let bare = ResolvedProtocol(requires: ["sdk.profiles.v1": 1, "sdk.events.v1": 1], optional: [:])
    let withOptional = ResolvedProtocol(requires: ["sdk.events.v1": 1], optional: ["sdk.devices.v1": 2])

    #expect(
      renderProtocolVersions(bare) == """
        \(header)
        /// The packages every send needs, each at the minor this release was built against.
        enum ProtocolVersions {
          static let requires: [String: Int] = ["sdk.events.v1": 1, "sdk.profiles.v1": 1]
        }

        """
    )
    #expect(
      renderProtocolVersions(withOptional) == """
        \(header)
        /// The packages every send needs, each at the minor this release was built against.
        enum ProtocolVersions {
          static let requires: [String: Int] = ["sdk.events.v1": 1]

          /// The packages an opt-in feature needs; Hello asks for one only while its feature is on.
          static let optional: [String: Int] = ["sdk.devices.v1": 2]
        }

        """
    )
  }

  @Test("renderProtocolVersions puts each package on a line of its own when they don't fit on one")
  func breaksALongLiteral() {
    let names = [
      "sdk.events.v1", "sdk.profiles.v1", "shared.activity.v1", "shared.dashboards.v1", "shared.insights.v1",
    ]
    let resolved = ResolvedProtocol(requires: Dictionary(uniqueKeysWithValues: names.map { ($0, 1) }), optional: [:])

    #expect(
      renderProtocolVersions(resolved) == """
        \(header)
        /// The packages every send needs, each at the minor this release was built against.
        enum ProtocolVersions {
          static let requires: [String: Int] = [
            "sdk.events.v1": 1,
            "sdk.profiles.v1": 1,
            "shared.activity.v1": 1,
            "shared.dashboards.v1": 1,
            "shared.insights.v1": 1,
          ]
        }

        """
    )
  }

  @Test("renderProtocolVersions keeps a line of exactly 120 columns whole, as swift-format does")
  func keepsAFullLineWhole() {
    let name = "sdk." + String(repeating: "x", count: 67) + ".v1"
    let line = "  static let requires: [String: Int] = [\"\(name)\": 1]"

    #expect(line.count == 120)
    #expect(renderProtocolVersions(ResolvedProtocol(requires: [name: 1], optional: [:])).contains(line + "\n"))
  }

  private let table = "public/protocol/v1/table.proto"

  private let header = """
    // Generated by Tools/gen-protocol from protocol.json, with each minor copied from
    // proto/public/protocol/v1/table.proto. Do not edit: name the packages in protocol.json, then run `make protos`.

    """

  private func served(_ name: String) -> TableEntry {
    TableEntry(name: name, minor: 1, status: 1)
  }

  // A TableEntry as protoc writes it into the option: name 1, minor 2, status 3.
  private func entry(_ name: String, minor: UInt64? = nil, status: UInt64 = 1) -> [UInt8] {
    var bytes: [UInt8] = [0x0A] + varint(UInt64(name.utf8.count)) + Array(name.utf8)
    if let minor {
      bytes += [0x10] + varint(minor)
    }
    return bytes + [0x18] + varint(status)
  }

  // Each file with its FileOptions holding the given entries as field 52001, one occurrence each, as protoc
  // writes a repeated message option.
  private func descriptorSet(_ files: [(name: String, entries: [[UInt8]])]) throws -> Data {
    var set = Google_Protobuf_FileDescriptorSet()
    for (name, entries) in files {
      var options: [UInt8] = []
      for entry in entries {
        options += varint(52001 << 3 | 2) + varint(UInt64(entry.count)) + entry
      }
      var file = Google_Protobuf_FileDescriptorProto()
      file.name = name
      file.options = try Google_Protobuf_FileOptions(serializedBytes: options)
      set.file.append(file)
    }
    return try set.serializedData()
  }

  private func varint(_ value: UInt64) -> [UInt8] {
    var value = value
    var bytes: [UInt8] = []
    while value >= 0x80 {
      bytes.append(UInt8(value & 0x7F) | 0x80)
      value >>= 7
    }
    return bytes + [UInt8(value)]
  }
}
