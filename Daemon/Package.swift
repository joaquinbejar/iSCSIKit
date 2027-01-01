// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "iSCSIKitDaemon",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "iscsikitd", targets: ["iscsikitd"]),
        .library(name: "ISCSIKitCore", targets: ["ISCSIKitCore"]),
    ],
    targets: [
        // libiscsi 1.20.3 with one change; see Sources/CLibISCSI/README.md.
        .target(
            name: "CLibISCSI",
            exclude: ["README.md", "LICENCE-LGPL-2.1.txt"],
            cSettings: [
                .define("HAVE_CONFIG_H"), .define("_U_", to: "__attribute__((unused))"),
                .headerSearchPath("private"), .headerSearchPath("include/iscsi"),
            ]
        ),
        // Wire protocol shared with the dext (Dext target includes the same
        // header via HEADER_SEARCH_PATHS in project.yml).
        .target(name: "CISCSIKitShared"),
        .target(
            name: "ISCSIKitCore",
            dependencies: ["CLibISCSI"]
        ),
        .executableTarget(
            name: "iscsikitd",
            dependencies: ["ISCSIKitCore", "CISCSIKitShared"],
            linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("DiskArbitration")]
        ),
        .testTarget(
            name: "ISCSIKitCoreTests",
            dependencies: ["ISCSIKitCore"]
        ),
        .testTarget(
            name: "DaemonTests",
            dependencies: ["iscsikitd"]
        ),
    ]
)
