// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "TailTuneProtocol",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "TailTuneProtocol", targets: ["TailTuneProtocol"])
    ],
    dependencies: [
        .package(url: "https://github.com/adam-fowler/swift-srp.git", exact: "2.4.0"),
    ],
    targets: [
        .target(name: "TailTuneProtocol", dependencies: [.product(name: "SRP", package: "swift-srp")]),
        .testTarget(name: "TailTuneProtocolTests", dependencies: ["TailTuneProtocol"])
    ]
)
