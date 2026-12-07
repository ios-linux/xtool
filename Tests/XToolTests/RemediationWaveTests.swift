import Foundation
import Testing
@testable import KMPBuildSupport
@testable import PackLib
@testable import XToolSupport

struct RemediationWaveTests {
    @Test func sdkBuilderPreservesVersionPlistAgentsWatchOSAndMetalShims() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "xtool-remediation-\(UUID().uuidString)", directoryHint: .isDirectory)
        let app = root.appending(path: "Xcode.app", directoryHint: .isDirectory)
        let output = root.appending(path: "darwin.artifactbundle", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Root Xcode metadata (#27)
        let contentsDir = app.appending(path: "Contents", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: contentsDir, withIntermediateDirectories: true)
        let versionPlist = Data("<?xml version=\"1.0\"?><plist version=\"1.0\"><dict/></plist>".utf8)
        try versionPlist.write(to: contentsDir.appending(path: "version.plist"))

        // Swift resources required by SDKBuilder
        let swiftClangInc = app.appending(
            path: "Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/clang/include",
            directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: swiftClangInc, withIntermediateDirectories: true)

        // Stage iPhoneOS, iPhoneSimulator (with Agents/xctest #46), and optional WatchOS/WatchSimulator
        for (platform, version) in [
            ("iPhoneOS", "27.2"),
            ("iPhoneSimulator", "27.2"),
            ("WatchOS", "12.2"),
            ("WatchSimulator", "12.2"),
        ] {
            let platformDir = app.appending(path: "Contents/Developer/Platforms/\(platform).platform", directoryHint: .isDirectory)
            let sdkDir = platformDir.appending(path: "Developer/SDKs/\(platform)\(version).sdk", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(
                at: sdkDir.appending(path: "System/Library/Frameworks", directoryHint: .isDirectory),
                withIntermediateDirectories: true
            )
            try FileManager.default.createDirectory(
                at: sdkDir.appending(path: "usr/lib", directoryHint: .isDirectory),
                withIntermediateDirectories: true
            )
            try Data("{\"CanonicalName\":\"\(platform.lowercased())\"}\n".utf8)
                .write(to: sdkDir.appending(path: "SDKSettings.json"))
            try Data("--- !tapi-tbd\n".utf8).write(to: sdkDir.appending(path: "usr/lib/libSystem.tbd"))
            try FileManager.default.createDirectory(
                at: platformDir.appending(path: "Developer/usr/lib", directoryHint: .isDirectory),
                withIntermediateDirectories: true
            )
            if platform == "iPhoneSimulator" {
                let agents = platformDir.appending(path: "Developer/Library/Xcode/Agents", directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
                try Data("stub".utf8).write(to: agents.appending(path: "xctest"))
            }
        }

        let builder = SDKBuilder(input: .app(app.path), output: output, arch: .x86_64, mode: .buildSlim)
        let definition = try await builder.installDeveloper(in: output)

        // #27: version.plist preserved at SDK root
        #expect(try Data(contentsOf: output.appending(path: "version.plist")) == versionPlist)
        // #46: Xcode/Agents/xctest preserved in slim SDK
        let xctestAgent = output.appending(
            path: "Developer/Platforms/iPhoneSimulator.platform/Developer/Library/Xcode/Agents/xctest"
        )
        #expect(FileManager.default.fileExists(atPath: xctestAgent.path))
        // Optional WatchOS / WatchSimulator triples registered
        #expect(definition.targetTriples["arm64_32-apple-watchos"] != nil)
        #expect(definition.targetTriples["arm64-apple-watchos-simulator"] != nil)
        // #15: metal and metallib forwarding shims installed
        let simBin = output.appending(path: "Developer/Platforms/iPhoneSimulator.platform/Developer/usr/bin")
        #expect(FileManager.default.isExecutableFile(atPath: simBin.appending(path: "metal").path))
        #expect(FileManager.default.isExecutableFile(atPath: simBin.appending(path: "metallib").path))
    }

    @Test func swiftExportSchemaDiscoveryOrderingAndCompilerFlags() throws {
        let yaml = """
        version: 2
        product: PeopleInSpace
        bundleID: com.surrus.peopleinspace
        host:
          sources: [iosApp/App.swift]
        frameworks:
          - producer: gradle
            artifactKind: swiftExport
            module: ":ios-export"
            name: Shared
            staticLibraryPath: ios-export/build/bin/{gradleTarget}/SwiftExportBinary{Configuration}Static/libSwiftExportBinary.a
            swiftModulesDir: ios-export/build/SwiftExport/{gradleTarget}/{Configuration}/files
        """
        let schema = try PackSchema(yamlData: Data(yaml.utf8))
        #expect(schema.frameworks?.first?.artifactKind == .swiftExport)

        let root = FileManager.default.temporaryDirectory
            .appending(path: "xtool-swiftexport-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let runtimeDir = root.appending(path: "KotlinRuntime", directoryHint: .isDirectory)
        let commonDir = root.appending(path: "Common", directoryHint: .isDirectory)
        let bridgeDir = root.appending(path: "Bridge", directoryHint: .isDirectory)
        for dir in [runtimeDir, commonDir, bridgeDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try Data("public struct KotlinBase {}\n".utf8).write(to: runtimeDir.appending(path: "Runtime.swift"))
        try Data("import KotlinRuntime\npublic struct Person {}\n".utf8).write(to: commonDir.appending(path: "Common.swift"))
        try Data("module Bridge { header \"bridge.h\" export * }\n".utf8)
            .write(to: bridgeDir.appending(path: "module.modulemap"))
        try Data("void kt_bridge(void);\n".utf8).write(to: bridgeDir.appending(path: "bridge.h"))

        let discovered = try SwiftExportPackager.discoverModules(in: root)
        #expect(discovered.modules.map(\.name) == ["KotlinRuntime", "Common"])
        #expect(discovered.moduleMaps.count == 1)

        let destination = try AppleBuildDestination.resolve(triple: "arm64-apple-ios-simulator", minimumOS: "18.0")
        let libA = root.appending(path: "libSwiftExportBinary.a")
        let staged = StagedFramework(
            name: "Shared",
            frameworkURL: libA,
            bundleID: "com.surrus.peopleinspace.Shared",
            linkage: .static,
            swiftExport: SwiftExportArtifacts(
                staticLibraries: [libA],
                moduleSearchPaths: [root],
                moduleMapPaths: discovered.moduleMaps,
                headerSearchPaths: discovered.headerDirs
            )
        )
        let request = OriginalHostCompiler.Request(
            moduleName: "PeopleInSpace",
            executableName: "PeopleInSpace",
            destination: destination,
            configuration: .debug,
            swiftSources: [root.appending(path: "App.swift")],
            frameworks: [staged],
            outputExecutableURL: root.appending(path: "PeopleInSpace")
        )
        let args = OriginalHostCompiler.buildSwiftcArguments(for: request, sdkRoot: "/sdk", objcObjects: [])
        #expect(args.contains("-I"))
        #expect(args.contains(root.path))
        #expect(args.contains("-fmodule-map-file=\(bridgeDir.appending(path: "module.modulemap").path)"))
        #expect(args.contains(libA.path))
        #expect(!args.contains("-framework"))
    }

    @Test func dmgPackagerWrapsRawImageWithValidUDIFKolyTrailer() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "xtool-dmg-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let rawURL = root.appending(path: "raw.img")
        let dmgURL = root.appending(path: "App.dmg")
        let payload = Data(repeating: 0xAB, count: 1000)
        try payload.write(to: rawURL)

        try DMGPackager.wrapRawImageAsUDIF(rawImageURL: rawURL, outputDMGURL: dmgURL)
        let dmgData = try Data(contentsOf: dmgURL)
        #expect(dmgData.count > 1024 + 512)
        let trailer = dmgData.suffix(512)
        #expect(String(data: trailer.prefix(4), encoding: .utf8) == "koly")
        let paddedPayload = payload + Data(repeating: 0, count: 24)
        #expect(DMGPackager.crc32(paddedPayload) != 0)
    }

    @Test func signCommandBuildsExternalRCodesignArguments() {
        let work = URL(fileURLWithPath: "/tmp/work", isDirectory: true)
        let target = URL(fileURLWithPath: "/tmp/work/App.dmg")
        let args = SignCommand.buildExternalRCodesignArguments(
            targetURL: target,
            workingDir: work,
            p12Path: "cert.p12",
            p12Password: "secret",
            certPath: nil,
            keyPath: nil,
            entitlementsPath: "ent.plist",
            hardenedRuntime: true,
            timestamp: true,
            timestampURL: nil
        )
        #expect(args == [
            "sign",
            "--p12-file", "/tmp/work/cert.p12",
            "--p12-password", "secret",
            "--entitlements-xml-file", "/tmp/work/ent.plist",
            "--code-signature-flags", "runtime",
            "--timestamp-url", "http://timestamp.apple.com/ts01",
            "/tmp/work/App.dmg",
        ])
    }

    @Test func signCommandResolvesBundleExecutableForVerification() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "xtool-sign-verify-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let macApp = root.appending(path: "Probe.app", directoryHint: .isDirectory)
        let macExecDir = macApp.appending(path: "Contents/MacOS", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: macExecDir, withIntermediateDirectories: true)
        let macExec = macExecDir.appending(path: "Probe")
        try Data([0xCF, 0xFA, 0xED, 0xFE]).write(to: macExec)
        let plist = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleExecutable": "Probe"],
            format: .xml,
            options: 0
        )
        try plist.write(to: macApp.appending(path: "Contents/Info.plist"))
        #expect(SignCommand.resolveVerificationTarget(for: macApp) == macExec)

        let iosApp = root.appending(path: "Mobile.app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: iosApp, withIntermediateDirectories: true)
        let iosExec = iosApp.appending(path: "Mobile")
        try Data([0xCF, 0xFA, 0xED, 0xFE]).write(to: iosExec)
        let iosPlist = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleExecutable": "Mobile"],
            format: .xml,
            options: 0
        )
        try iosPlist.write(to: iosApp.appending(path: "Info.plist"))
        #expect(SignCommand.resolveVerificationTarget(for: iosApp) == iosExec)
    }

    @Test func sdkBuilderPinsForkedOpenAppleMacrosVersion() {
        #expect(SDKBuilder.oamVersion == "1.5.0-x86sim.1")
    }
}
