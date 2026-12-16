// swift-tools-version: 5.9
import PackageDescription

#if os(macOS)
let platformProducts: [Product] = [
    .executable(name: "PingScope", targets: ["PingScope"]),
]
let platformTargets: [Target] = [
    .target(
        name: "PingScopeProbes",
        dependencies: ["PingScopeCore"]
    ),
    .executableTarget(
        name: "PingScope",
        dependencies: ["PingScopeCore", "PingScopeProbes"]
    ),
]
#else
let platformProducts: [Product] = [
    .library(name: "PingScopeProbes", targets: ["PingScopeProbes"]),
]
let platformTargets: [Target] = [
    .target(
        name: "PingScopeProbes",
        dependencies: ["PingScopeCore"]
    ),
]
#endif

let package = Package(
    name: "PingScope",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(name: "PingScopeCore", targets: ["PingScopeCore"]),
    ] + platformProducts,
    targets: [
        .target(name: "PingScopeCore"),
        .testTarget(
            name: "PingScopeCoreTests",
            dependencies: ["PingScopeCore"]
        ),
    ] + platformTargets
)
