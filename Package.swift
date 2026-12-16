// swift-tools-version:5.9
import PackageDescription

let frameworks: [LinkerSetting] = [.linkedFramework("IOKit"), .linkedFramework("CoreFoundation")]
let package = Package(
    name: "PrepareDisk",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "PrepareDisk", dependencies: ["USBCPorts"], path: "Sources"),
        // Ce qui est branché sur les ports USB-C (lecture seule), et le programme qui met un Mac en DFU ou le redémarre
        // (lancé en root par l'assistant).
        .target(name: "USBCPorts", path: "DFU/Ports", linkerSettings: frameworks),
        .executableTarget(name: "PrepareDiskDFU", dependencies: ["USBCPorts"], path: "DFU/Outil"),
    ]
)
