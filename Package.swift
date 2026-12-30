// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "StrapsMessages",
    platforms: [.iOS("26.0")],
    products: [.library(name: "StrapsMessages", targets: ["StrapsMessages"])],
    targets: [
        .target(name: "StrapsMessages"),
        .testTarget(name: "StrapsMessagesTests", dependencies: ["StrapsMessages"], resources: [.copy("Fixtures")])
    ]
)
