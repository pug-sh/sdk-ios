// swift-tools-version: 6.0

import PackageDescription

// The development tools, pinned by this package's Package.resolved and kept out of the SDK's
// manifest. SwiftLint runs through its command plugin (`make lint`); gen-track writes the typed track
// API from the event protos (`make typed-track`); gen-protocol writes protocol.json's minors and the
// SDK's ProtocolVersions.swift from the version table (`make protocol`); api-dump writes the public
// API that api/Pug.api records (`make api-dump`).
let package = Package(
  name: "PugTools",
  platforms: [.macOS(.v13)],
  dependencies: [
    .package(url: "https://github.com/SimplyDanny/SwiftLintPlugins.git", exact: "0.65.1"),
    // The release the SDK's tests pin, whose protoc writes the descriptor set gen-track reads.
    .package(url: "https://github.com/apple/swift-protobuf.git", exact: "1.37.0"),
  ],
  targets: [
    .executableTarget(name: "api-dump"),
    // Reads custom options from the unknown fields of a descriptor's options message.
    .target(name: "ProtoOptions"),
    // protocol.json's packages at the version table's minors, for gen-protocol.
    .target(
      name: "ProtocolTable",
      dependencies: ["ProtoOptions", .product(name: "SwiftProtobuf", package: "swift-protobuf")]
    ),
    .executableTarget(name: "gen-protocol", dependencies: ["ProtocolTable"]),
    .executableTarget(
      name: "gen-track",
      dependencies: ["ProtoOptions", .product(name: "SwiftProtobuf", package: "swift-protobuf")]
    ),
    .testTarget(
      name: "ProtocolTableTests",
      dependencies: ["ProtocolTable", .product(name: "SwiftProtobuf", package: "swift-protobuf")]
    ),
  ]
)
