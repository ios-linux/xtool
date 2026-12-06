import Crypto
import Foundation
import Testing
import X509
import XKit
import Yams
@testable import KMPBuildSupport
@testable import PackLib
@testable import XToolSupport

@Test func appleBuildDestinationDistinguishesSimulatorAndDeviceArm64() throws {
    let sim = try AppleBuildDestination.resolve(triple: "arm64-apple-ios-simulator", minimumOS: "16.0")
    #expect(sim.isSimulator)
    #expect(sim.architecture == "arm64")
    #expect(sim.platform == .iosSimulator)
    #expect(sim.clangTriple == "arm64-apple-ios16.0-simulator")
    #expect(sim.konanTarget == "ios_simulator_arm64")
    #expect(sim.gradleTarget == "iosSimulatorArm64")
    #expect(sim.sdkKey == "arm64-apple-ios-simulator")

    let device = try AppleBuildDestination.resolve(triple: "arm64-apple-ios", minimumOS: "16.0")
    #expect(!device.isSimulator)
    #expect(device.architecture == "arm64")
    #expect(device.platform == .iosDevice)
    #expect(device.clangTriple == "arm64-apple-ios16.0")
    #expect(device.konanTarget == "ios_arm64")
    #expect(device.gradleTarget == "iosArm64")
    #expect(device.sdkKey == "arm64-apple-ios")
}

@Test func packSchemaV1RemainsBackwardCompatibleAndRejectsV2Fields() throws {
    let v1YAML = """
    version: 1
    bundleID: org.ioslinuxqualification.legacy
    product: LegacyApp
    """
    let base = try YAMLDecoder().decode(PackSchemaBase.self, from: Data(v1YAML.utf8))
    let schema = try PackSchema(validating: base)
    #expect(schema.version == .v1)
    #expect(schema.idSpecifier.formBundleID(product: "LegacyApp") == "org.ioslinuxqualification.legacy")

    let invalidV1YAML = """
    version: 1
    bundleID: org.ioslinuxqualification.legacy
    host:
      sources: [App.swift]
    """
    let badBase = try YAMLDecoder().decode(PackSchemaBase.self, from: Data(invalidV1YAML.utf8))
    #expect(throws: Error.self) {
        _ = try PackSchema(validating: badBase)
    }
}

@Test func packSchemaV2ValidatesOriginalHostAndFrameworks() throws {
    let v2YAML = """
    version: 2
    product: Veyra
    bundleID: dev.veyra.app
    host:
      moduleName: VeyraHost
      deploymentTarget: "16.0"
      sources:
        - iosApp/iosApp/VeyraApp.swift
        - iosApp/iosApp/AppDelegate.swift
        - iosApp/iosApp/ContentView.swift
      infoPath: iosApp/iosApp/Info.plist
    frameworks:
      - producer: gradle
        root: .
        module: ":composeApp"
        name: Veyra
        bundleID: dev.veyra.app.shared
        linkage: static
    """
    let base = try YAMLDecoder().decode(PackSchemaBase.self, from: Data(v2YAML.utf8))
    let schema = try PackSchema(validating: base)
    #expect(schema.version == .v2)
    #expect(schema.product == "Veyra")
    #expect(schema.host?.sources?.count == 3)
    #expect(schema.frameworks?.first?.name == "Veyra")
    #expect(schema.frameworks?.first?.bundleID == "dev.veyra.app.shared")

    // Escaping resource destination must fail validation.
    let badResYAML = """
    version: 2
    product: BadApp
    bundleID: dev.bad.app
    host:
      sources: [App.swift]
    resourceMappings:
      - source: foo.txt
        destination: ../outside.txt
    """
    let badResBase = try YAMLDecoder().decode(PackSchemaBase.self, from: Data(badResYAML.utf8))
    #expect(throws: Error.self) {
        _ = try PackSchema(validating: badResBase)
    }
}

@Test func bundleIdentityAllocatorGeneratesUniqueNestedIDsAndRejectsCollisions() throws {
    let allocator = try BundleIdentityAllocator(appBundleID: "me.parlor.ios.debug")
    let allocated = try allocator.allocateFrameworkIDs([
        .init(name: "ComposeApp"),
        .init(name: "SharedKit", explicitBundleID: "me.parlor.ios.debug.custom"),
    ])
    #expect(allocated["ComposeApp"] == "me.parlor.ios.debug.ComposeApp")
    #expect(allocated["SharedKit"] == "me.parlor.ios.debug.custom")

    // Exact or case-folded collision with app bundle ID must be rejected.
    #expect(throws: Error.self) {
        _ = try allocator.allocateFrameworkIDs([
            .init(name: "ComposeApp", explicitBundleID: "ME.PARLOR.IOS.DEBUG"),
        ])
    }
}

@Test func linuxDebugSteppingDefaultRespectsGradleOverrides() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try Data().write(to: root.appending(path: "settings.gradle"))
    let key = "kotlin.native.binary.enableDebugTransparentStepping"
    func flags(_ args: [String] = [], _ env: [String: String] = [:]) -> [String] {
        let environment = ["GRADLE_USER_HOME": root.path].merging(env) { _, new in new }
        return GradleFrameworkProducer.debugSteppingDefault(arguments: args, projectRoot: root, environment: environment)
    }
    #expect(flags(["-P" + key + "Extra=true"]) == ["-P" + key + "=false"])
    let prop = key + "=true"
    let systemProp = "org.gradle.project." + prop
    for args in [
        ["-P" + prop], ["-P=" + prop], ["-P", prop], ["--project-prop", prop], ["--project-prop=" + prop],
        ["-D" + systemProp], ["-D=" + systemProp], ["-D", systemProp],
        ["--system-prop", systemProp], ["--system-prop=" + systemProp],
    ] {
        #expect(flags(args).isEmpty)
    }
    #expect(flags([], ["ORG_GRADLE_PROJECT_" + key: "true"]).isEmpty)
    #expect(GradleFrameworkProducer.frameworkPropertyDefaults(configuration: .release, arguments: [], projectRoot: root).isEmpty)
    #if os(macOS)
    #expect(GradleFrameworkProducer.frameworkPropertyDefaults(configuration: .debug, arguments: [], projectRoot: root).isEmpty)
    #endif
    let home = root.appending(path: "custom-home", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    try Data(prop.utf8).write(to: home.appending(path: "gradle.properties"))
    #expect(flags(["-g=" + home.path]).isEmpty)

    let props = root.appending(path: "gradle.properties")
    try Data(("# " + key + "=true\n").utf8).write(to: props)
    #expect(flags() == ["-P" + key + "=false"])
    try Data((key + " : true\n").utf8).write(to: props)
    #expect(flags().isEmpty)
}

@Test func gradleFrameworkProducerResolvesDefaultTasksAndOutputs() throws {
    let sim = try AppleBuildDestination.resolve(triple: "arm64-apple-ios-simulator", minimumOS: "16.0")
    let dev = try AppleBuildDestination.resolve(triple: "arm64-apple-ios", minimumOS: "16.0")

    #expect(
        GradleFrameworkProducer.defaultLinkTask(module: ":composeApp", destination: sim, configuration: .debug)
            == ":composeApp:linkDebugFrameworkIosSimulatorArm64"
    )
    #expect(
        GradleFrameworkProducer.defaultLinkTask(module: ":composeApp", destination: dev, configuration: .release)
            == ":composeApp:linkReleaseFrameworkIosArm64"
    )

    let root = URL(fileURLWithPath: "/tmp/example-kmp", isDirectory: true)
    let out = GradleFrameworkProducer.defaultFrameworkOutputURL(
        projectRoot: root,
        module: ":composeApp",
        name: "ComposeApp",
        destination: sim,
        configuration: .debug
    )
    #expect(out.path == "/tmp/example-kmp/composeApp/build/bin/iosSimulatorArm64/debugFramework/ComposeApp.framework")
}

@Test func bundleAssemblerStagesDynamicFrameworkWithUniqueIDAndExpandsHostPlist() throws {
    let fm = FileManager.default
    let tmp = fm.temporaryDirectory.appendingPathComponent("xtool-assembler-test-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmp) }

    // Construct valid 32-byte 64-bit little-endian Mach-O MH_DYLIB header (magic=0xFEEDFACF, filetype=6).
    var machOHeader = Data(count: 32)
    machOHeader[0] = 0xCF; machOHeader[1] = 0xFA; machOHeader[2] = 0xED; machOHeader[3] = 0xFE
    machOHeader[4] = 0x0C; machOHeader[7] = 0x01 // CPU_TYPE_ARM64
    machOHeader[12] = 0x06 // MH_DYLIB
    let exeURL = tmp.appendingPathComponent("Parlor")
    try machOHeader.write(to: exeURL)

    let fwURL = tmp.appendingPathComponent("ComposeApp.framework", isDirectory: true)
    try fm.createDirectory(at: fwURL.appendingPathComponent("Headers", isDirectory: true), withIntermediateDirectories: true)
    try machOHeader.write(to: fwURL.appendingPathComponent("ComposeApp"))
    try Data("// header\n".utf8).write(to: fwURL.appendingPathComponent("Headers/ComposeApp.h"))

    let detected = try BundleAssembler.detectFrameworkLinkage(at: fwURL, name: "ComposeApp")
    #expect(detected == .dynamic)

    let resSrc = tmp.appendingPathComponent("compose-res", isDirectory: true)
    try fm.createDirectory(at: resSrc, withIntermediateDirectories: true)
    try Data("font-bytes".utf8).write(to: resSrc.appendingPathComponent("font.ttf"))

    let hostPlistURL = tmp.appendingPathComponent("HostInfo.plist")
    let hostPlist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0"><dict>
      <key>CFBundleName</key><string>$(PRODUCT_NAME)</string>
      <key>NSLocalNetworkUsageDescription</key><string>Discover peers</string>
    </dict></plist>
    """
    try Data(hostPlist.utf8).write(to: hostPlistURL)

    let destination = try AppleBuildDestination.resolve(triple: "arm64-apple-ios-simulator", minimumOS: "16.0")
    let stagedFW = StagedFramework(
        name: "ComposeApp",
        frameworkURL: fwURL,
        bundleID: "me.parlor.ios.debug.ComposeApp",
        linkage: .dynamic,
        composeResourcesURL: resSrc
    )

    let assembler = BundleAssembler()
    let (appURL, receipt) = try assembler.assemble(.init(
        product: "Parlor",
        executableName: "Parlor",
        bundleID: "me.parlor.ios.debug",
        destination: destination,
        executableURL: exeURL,
        hostInfoPlistURL: hostPlistURL,
        hostSourcePaths: ["iosApp/iOSApp.swift"],
        frameworks: [stagedFW],
        resources: [.init(source: resSrc, relativeDestination: "compose-resources")],
        outputParentDir: tmp.appendingPathComponent("out", isDirectory: true)
    ))

    var detailed = receipt
    try detailed.recordUUIDs(in: appURL, executable: appURL.appendingPathComponent("Parlor"))
    #expect(detailed.hostMachOUUIDs?.first?.cpuType == 0x0100000c)
    #expect(detailed.frameworks.first?.machOUUIDs == detailed.hostMachOUUIDs)
    let encoded = try JSONEncoder().encode(detailed)
    let decoded = try JSONDecoder().decode(BuildReceipt.self, from: encoded)
    #expect(decoded == detailed)
    #expect(receipt.bundleID == "me.parlor.ios.debug")
    #expect(receipt.frameworks.count == 1)
    #expect(receipt.frameworks.first?.embedded == true)
    #expect(receipt.stagedResourceCount == 1)

    let appPlistData = try Data(contentsOf: appURL.appendingPathComponent("Info.plist"))
    let appPlist = try #require(
        PropertyListSerialization.propertyList(from: appPlistData, format: nil) as? [String: Any]
    )
    #expect(appPlist["CFBundleIdentifier"] as? String == "me.parlor.ios.debug")
    #expect(appPlist["CFBundleName"] as? String == "Parlor")
    #expect(appPlist["NSLocalNetworkUsageDescription"] as? String == "Discover peers")
    #expect(appPlist["CFBundleSupportedPlatforms"] as? [String] == ["iPhoneSimulator"])

    let fwPlistURL = appURL.appendingPathComponent("Frameworks/ComposeApp.framework/Info.plist")
    let fwPlistData = try Data(contentsOf: fwPlistURL)
    let fwPlist = try #require(
        PropertyListSerialization.propertyList(from: fwPlistData, format: nil) as? [String: Any]
    )
    #expect(fwPlist["CFBundleIdentifier"] as? String == "me.parlor.ios.debug.ComposeApp")
    #expect(fwPlist["CFBundlePackageType"] as? String == "FMWK")
    #expect(fm.fileExists(atPath: appURL.appendingPathComponent("compose-resources/font.ttf").path))
}

@Test func bundleAssemblerDetectsStaticArchiveFramework() throws {
    let fm = FileManager.default
    let tmp = fm.temporaryDirectory.appendingPathComponent("xtool-static-test-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmp) }

    let fwURL = tmp.appendingPathComponent("Veyra.framework", isDirectory: true)
    try fm.createDirectory(at: fwURL, withIntermediateDirectories: true)
    try Data("!<arch>\nfake-static-archive".utf8).write(to: fwURL.appendingPathComponent("Veyra"))

    let detected = try BundleAssembler.detectFrameworkLinkage(at: fwURL, name: "Veyra")
    #expect(detected == .static)
}

@Test func bundleAssemblerDetectsUniversalFatStaticArchiveFramework() throws {
    let fm = FileManager.default
    let tmp = fm.temporaryDirectory.appendingPathComponent("xtool-fat-static-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmp) }

    let fwURL = tmp.appendingPathComponent("UniversalStatic.framework", isDirectory: true)
    try fm.createDirectory(at: fwURL, withIntermediateDirectories: true)
    // FAT_MAGIC (0xCAFEBABE), 1 slice (arm64 = 0x0100000C) at offset 64, size 16 containing "!<arch>\n".
    var fat = Data(count: 80)
    fat[0] = 0xCA; fat[1] = 0xFE; fat[2] = 0xBA; fat[3] = 0xBE
    fat[7] = 0x01 // nfat_arch = 1
    fat[8] = 0x01; fat[11] = 0x0C // CPU_TYPE_ARM64
    fat[19] = 64 // offset = 64
    fat[23] = 16 // size = 16
    fat.replaceSubrange(64..<72, with: Data("!<arch>\n".utf8))
    try fat.write(to: fwURL.appendingPathComponent("UniversalStatic"))

    let detected = try BundleAssembler.detectFrameworkLinkage(at: fwURL, name: "UniversalStatic", architecture: "arm64")
    #expect(detected == .static)

    // Requesting an absent x86_64 slice must fail rather than falling back to arm64.
    #expect(throws: Error.self) {
        _ = try BundleAssembler.detectFrameworkLinkage(at: fwURL, name: "UniversalStatic", architecture: "x86_64")
    }

    // A truncated FAT table claiming 3 slices in an 80-byte file must throw cleanly, never crash.
    var truncated = Data(count: 40)
    truncated[0] = 0xCA; truncated[1] = 0xFE; truncated[2] = 0xBA; truncated[3] = 0xBE
    truncated[7] = 0x03 // claims 3 * 20 = 60 bytes of table > 32 bytes remaining
    try truncated.write(to: fwURL.appendingPathComponent("Truncated"))
    #expect(throws: Error.self) {
        _ = try BundleAssembler.detectFrameworkLinkage(at: fwURL, name: "Truncated", architecture: "arm64")
    }
}

@Test func processedResourcesStayInsideTheirSourceRoots() throws {
    let fm = FileManager.default
    let sandbox = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: sandbox) }
    let work = sandbox.appendingPathComponent("work")
    let resources = work.appendingPathComponent("generated")
    let nested = resources.appendingPathComponent("nested")
    let outside = sandbox.appendingPathComponent("work-other")
    for dir in [nested, outside] {
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    func entries(_ path: String) throws -> [URL] {
        try BundleAssembler.processedResourceEntries(path, workingDir: work)
    }
    #expect(try entries("generated").map(\.lastPathComponent) == ["nested"])
    for invalid in [resources.path, "../work-other", ".", ""] {
        #expect(throws: Error.self) { try entries(invalid) }
    }
    try fm.createSymbolicLink(at: work.appendingPathComponent("alias"), withDestinationURL: outside)
    #expect(throws: Error.self) { try entries("alias") }
    try fm.createSymbolicLink(at: nested.appendingPathComponent("alias"), withDestinationURL: outside)
    #expect(throws: Error.self) { try entries("generated") }
}

@Test func gradleFrameworkProducerExpandsDestinationAndConfigurationTemplates() throws {
    let sim = try AppleBuildDestination.resolve(triple: "arm64-apple-ios-simulator", minimumOS: "16.0")
    let dev = try AppleBuildDestination.resolve(triple: "arm64-apple-ios", minimumOS: "16.0")

    let taskTemplate = ":composeApp:{gradleTarget}AggregateResources"
    let pathTemplate = "composeApp/build/kotlin-multiplatform-resources/aggregated-resources/{gradleTarget}"
    let customTemplate = ":shared:link{Configuration}Framework{GradleTarget}:{konanTarget}:{configuration}"

    #expect(
        GradleFrameworkProducer.expandTemplate(taskTemplate, destination: sim, configuration: .debug)
            == ":composeApp:iosSimulatorArm64AggregateResources"
    )
    #expect(
        GradleFrameworkProducer.expandTemplate(taskTemplate, destination: dev, configuration: .release)
            == ":composeApp:iosArm64AggregateResources"
    )
    #expect(
        GradleFrameworkProducer.expandTemplate(pathTemplate, destination: dev, configuration: .release)
            == "composeApp/build/kotlin-multiplatform-resources/aggregated-resources/iosArm64"
    )
    #expect(
        GradleFrameworkProducer.expandTemplate(customTemplate, destination: dev, configuration: .release)
            == ":shared:linkReleaseFrameworkIosArm64:ios_arm64:release"
    )
    #expect(
        GradleFrameworkProducer.expandTemplate("literal/path/unchanged", destination: dev, configuration: .release)
            == "literal/path/unchanged"
    )
}

@Test func originalHostEffectiveSwiftDefinesScopeByConfiguration() throws {
    let yaml = """
    version: 2
    product: DualConfigApp
    bundleID: org.ioslinuxqualification.dual
    host:
      sources: [App.swift]
      swiftDefines: [SHARED_FLAG]
      debugSwiftDefines: [DEBUG, SHARED_FLAG]
      releaseSwiftDefines: [RELEASE_BUILD]
    """
    let base = try YAMLDecoder().decode(PackSchemaBase.self, from: Data(yaml.utf8))
    let schema = try PackSchema(validating: base)
    let host = try #require(schema.host)
    #expect(host.effectiveSwiftDefines(for: .debug) == ["SHARED_FLAG", "DEBUG"])
    #expect(host.effectiveSwiftDefines(for: .release) == ["SHARED_FLAG", "RELEASE_BUILD"])
}

@Test func bundleAssemblerMergesComposeResourceDirectoriesAndRejectsFileCollisions() throws {
    let fm = FileManager.default
    let tmp = fm.temporaryDirectory.appendingPathComponent("xtool-merge-res-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmp) }

    var machOHeader = Data(count: 32)
    machOHeader[0] = 0xCF; machOHeader[1] = 0xFA; machOHeader[2] = 0xED; machOHeader[3] = 0xFE
    machOHeader[4] = 0x0C; machOHeader[7] = 0x01
    machOHeader[12] = 0x02
    let exeURL = tmp.appendingPathComponent("MultiFW")
    try machOHeader.write(to: exeURL)

    let resA = tmp.appendingPathComponent("resA/composeResources/modA", isDirectory: true)
    let resB = tmp.appendingPathComponent("resB/composeResources/modB", isDirectory: true)
    try fm.createDirectory(at: resA, withIntermediateDirectories: true)
    try fm.createDirectory(at: resB, withIntermediateDirectories: true)
    try Data("a".utf8).write(to: resA.appendingPathComponent("strings.xml"))
    try Data("b".utf8).write(to: resB.appendingPathComponent("icons.bin"))

    let destination = try AppleBuildDestination.resolve(triple: "arm64-apple-ios-simulator", minimumOS: "16.0")
    let assembler = BundleAssembler()
    let (appURL, receipt) = try assembler.assemble(.init(
        product: "MultiFW",
        executableName: "MultiFW",
        bundleID: "org.ioslinuxqualification.multifw",
        destination: destination,
        executableURL: exeURL,
        hostSourcePaths: ["App.swift"],
        frameworks: [],
        resources: [
            .init(
                source: tmp.appendingPathComponent("resA", isDirectory: true),
                relativeDestination: "compose-resources",
                mergeDirectory: true
            ),
            .init(
                source: tmp.appendingPathComponent("resB", isDirectory: true),
                relativeDestination: "compose-resources",
                mergeDirectory: true
            ),
        ],
        outputParentDir: tmp.appendingPathComponent("out", isDirectory: true)
    ))
    #expect(receipt.stagedResourceCount == 2)
    #expect(fm.fileExists(atPath: appURL.appendingPathComponent("compose-resources/composeResources/modA/strings.xml").path))
    #expect(fm.fileExists(atPath: appURL.appendingPathComponent("compose-resources/composeResources/modB/icons.bin").path))

    // Duplicate file across two merged directories must still fail closed.
    let dupDir = tmp.appendingPathComponent("resC/composeResources/modA", isDirectory: true)
    try fm.createDirectory(at: dupDir, withIntermediateDirectories: true)
    try Data("dup".utf8).write(to: dupDir.appendingPathComponent("strings.xml"))
    #expect(throws: Error.self) {
        _ = try assembler.assemble(.init(
            product: "MultiFW",
            executableName: "MultiFW",
            bundleID: "org.ioslinuxqualification.multifw",
            destination: destination,
            executableURL: exeURL,
            hostSourcePaths: ["App.swift"],
            frameworks: [],
            resources: [
                .init(
                    source: tmp.appendingPathComponent("resA", isDirectory: true),
                    relativeDestination: "compose-resources",
                    mergeDirectory: true
                ),
                .init(
                    source: tmp.appendingPathComponent("resC", isDirectory: true),
                    relativeDestination: "compose-resources",
                    mergeDirectory: true
                ),
            ],
            outputParentDir: tmp.appendingPathComponent("out-dup", isDirectory: true)
        ))
    }
}

@Test func originalHostEmitDSYMHonorsExplicitFlagInDebugAndRelease() {
    #expect(OriginalHostBuildOperation.shouldEmitDSYM(emitDSYM: true, configuration: .debug))
    #expect(OriginalHostBuildOperation.shouldEmitDSYM(emitDSYM: true, configuration: .release))
    #expect(!OriginalHostBuildOperation.shouldEmitDSYM(emitDSYM: false, configuration: .release))
    #expect(!OriginalHostBuildOperation.shouldEmitDSYM(emitDSYM: nil, configuration: .release))
}

@Test func offlineSigningValidatesOptionsAndParsesPEMCertificate() throws {
    #expect(
        try OfflineSigningOptions.resolve(
            sign: false,
            certPath: nil,
            keyPath: nil,
            provisioningProfilePath: nil,
            entitlementsPath: nil
        ) == nil
    )
    #expect(throws: Error.self) {
        _ = try OfflineSigningOptions.resolve(
            sign: true,
            certPath: "cert.pem",
            keyPath: "key.pem",
            provisioningProfilePath: nil,
            entitlementsPath: nil
        )
    }
    #expect(throws: Error.self) {
        _ = try OfflineSigningOptions.resolve(
            sign: false,
            certPath: "cert.pem",
            keyPath: nil,
            provisioningProfilePath: nil,
            entitlementsPath: nil
        )
    }
    let resolved = try #require(
        try OfflineSigningOptions.resolve(
            sign: false,
            certPath: "cert.pem",
            keyPath: "key.pem",
            provisioningProfilePath: "app.mobileprovision",
            entitlementsPath: nil
        )
    )
    #expect(resolved.certPath == "cert.pem")
    #expect(resolved.keyPath == "key.pem")
    #expect(resolved.provisioningProfilePath == "app.mobileprovision")

    let key = P256.Signing.PrivateKey()
    let name = try DistinguishedName { CommonName("xtool offline signing test") }
    let now = Date()
    let rawCert = try X509.Certificate(
        version: .v3,
        serialNumber: .init(bytes: [0x01, 0x02, 0x03]),
        publicKey: .init(key.publicKey),
        notValidBefore: now,
        notValidAfter: now + 3600,
        issuer: name,
        subject: name,
        signatureAlgorithm: .ecdsaWithSHA256,
        extensions: .init(),
        issuerPrivateKey: .init(key)
    )
    let der = try XKit.Certificate(raw: rawCert).data()
    let pem = "-----BEGIN CERTIFICATE-----\n\(der.base64EncodedString())\n-----END CERTIFICATE-----\n"
    let parsedFromPEM = try XKit.Certificate(pemOrDER: Data(pem.utf8))
    let parsedFromDER = try XKit.Certificate(pemOrDER: der)
    #expect(try parsedFromPEM.data() == der)
    #expect(try parsedFromDER.data() == der)
}

@Test func originalHostSupportsObjCOnlySchemaAndClangLinkPlan() throws {
    let yaml = """
    version: 2
    product: LegacyObjCApp
    bundleID: org.ioslinuxqualification.objc
    host:
      sources: [main.m, AppDelegate.m]
      linkedFrameworks: [UIKit, Foundation]
      linkedLibraries: [z]
    """
    let base = try YAMLDecoder().decode(PackSchemaBase.self, from: Data(yaml.utf8))
    let schema = try PackSchema(validating: base)
    #expect(schema.version == .v2)
    #expect(schema.host?.sources == ["main.m", "AppDelegate.m"])

    let dest = try AppleBuildDestination.resolve(triple: "arm64-apple-ios-simulator", minimumOS: "16.0")
    let out = URL(fileURLWithPath: "/tmp/LegacyObjCApp")
    let obj0 = URL(fileURLWithPath: "/tmp/host-0.o")
    let req = OriginalHostCompiler.Request(
        moduleName: "LegacyObjCApp",
        executableName: "LegacyObjCApp",
        destination: dest,
        configuration: .release,
        swiftSources: [],
        objcSources: [URL(fileURLWithPath: "/tmp/main.m")],
        linkedFrameworks: ["UIKit", "Foundation"],
        linkedLibraries: ["z"],
        extraLinkerFlags: ["-dead_strip"],
        outputExecutableURL: out
    )
    let args = OriginalHostCompiler.buildClangLinkArguments(
        for: req,
        sdkRoot: "/sdk/iPhoneSimulator.sdk",
        objcObjects: [obj0]
    )
    #expect(args.contains("-target"))
    #expect(args.contains(dest.clangTriple))
    #expect(args.contains("-isysroot"))
    #expect(args.contains("/sdk/iPhoneSimulator.sdk"))
    #expect(args.contains("-fobjc-arc"))
    #expect(args.contains("-framework"))
    #expect(args.contains("UIKit"))
    #expect(args.contains("-lz"))
    #expect(args.contains("-Wl,-rpath,@executable_path/Frameworks"))
    #expect(args.contains("-Wl,-dead_strip"))
    #expect(args.contains("/tmp/host-0.o"))
}
