import Foundation
import ProtocolTable

// `gen-protocol <descriptor set> <protocol.json> <ProtocolVersions.swift>` copies the minor of each package
// protocol.json names from the version table in a protoc descriptor set of public/protocol/v1/table.proto, then
// rewrites protocol.json and the SDK's ProtocolVersions.swift. `make protocol` runs it.
let arguments = CommandLine.arguments
let usage = "usage: gen-protocol <descriptor set> <protocol.json> <ProtocolVersions.swift>\n"
guard arguments.count == 4 else {
  FileHandle.standardError.write(Data(usage.utf8))
  exit(2)
}

do {
  let protocolJSON = URL(fileURLWithPath: arguments[2])
  let versions = URL(fileURLWithPath: arguments[3])
  // Both outputs are rendered before either is written, so a refusal leaves the two as they were.
  let resolved = try resolveProtocol(
    table: readTable(descriptorSet: Data(contentsOf: URL(fileURLWithPath: arguments[1]))),
    protocolJSON: Data(contentsOf: protocolJSON)
  )
  try FileManager.default.createDirectory(
    at: versions.deletingLastPathComponent(),
    withIntermediateDirectories: true
  )
  try Data(renderProtocolJSON(resolved).utf8).write(to: protocolJSON)
  try Data(renderProtocolVersions(resolved).utf8).write(to: versions)
  print("Wrote \(protocolJSON.path) and \(versions.path)")
} catch {
  FileHandle.standardError.write(Data("gen-protocol: \(error)\n".utf8))
  exit(1)
}
