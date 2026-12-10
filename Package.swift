// swift-tools-version:5.9
import PackageDescription

let package = Package(
  name: "DellDockUpdater",
  platforms: [.macOS(.v13)],
  products: [
    .library(name: "DockKit", targets: ["DockKit"]),
    .executable(name: "delldock", targets: ["delldock"]),
  ],
  targets: [
    .target(
      name: "DockKit",
      linkerSettings: [
        .linkedFramework("IOKit"),
        .linkedFramework("Security"),
      ]
    ),
    .executableTarget(name: "delldock", dependencies: ["DockKit"]),
    .testTarget(name: "DockKitTests", dependencies: ["DockKit"]),
  ]
)
