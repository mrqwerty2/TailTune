// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "TailTuneBLE",
    platforms: [.iOS(.v17)],
    products: [.library(name: "TailTuneBLE", targets: ["TailTuneBLE"])],
    dependencies: [
        .package(url: "https://github.com/adam-fowler/swift-srp.git", exact: "2.4.0"),
    ],
    targets: [
        .target(name: "TailTuneBLE", dependencies: [.product(name: "SRP", package: "swift-srp")], path: "Sources/TailTuneBLE")
    ],
    swiftLanguageModes: [.v5]
)
