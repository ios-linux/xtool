import Testing
@testable import PackLib

@Test func cfBundleSupportedPlatformsFollowsBuildTriple() {
    #expect(Packer.cfBundleSupportedPlatforms(for: "arm64-apple-ios") == ["iPhoneOS"])
    #expect(Packer.cfBundleSupportedPlatforms(for: "arm64-apple-ios-simulator") == ["iPhoneSimulator"])

    #expect(Packer.cfBundleSupportedPlatforms(for: "arm64-apple-ios17.0") == ["iPhoneOS"])
    #expect(Packer.cfBundleSupportedPlatforms(for: "arm64-apple-ios17.0-simulator") == ["iPhoneSimulator"])
    #expect(Packer.cfBundleSupportedPlatforms(for: "x86_64-apple-ios-simulator") == ["iPhoneSimulator"])
    #expect(Packer.cfBundleSupportedPlatforms(for: "arm64-apple-macosx") == ["MacOSX"])
    #expect(Packer.cfBundleSupportedPlatforms(for: "x86_64-apple-macosx") == ["MacOSX"])

    #expect(Packer.cfBundleSupportedPlatforms(for: "unknown-triple") == ["iPhoneOS"])
}

@Test func swiftBuildProductsPathFollowsBuildTriple() {
    #expect(Packer.swiftBuildProductsPath(configuration: "Debug", triple: "arm64-apple-ios") == "out/Products/Debug-iphoneos")
    #expect(Packer.swiftBuildProductsPath(configuration: "Debug", triple: "arm64-apple-ios-simulator") == "out/Products/Debug-iphonesimulator")
    #expect(Packer.swiftBuildProductsPath(configuration: "Release", triple: "arm64-apple-ios17.0") == "out/Products/Release-iphoneos")
    #expect(Packer.swiftBuildProductsPath(configuration: "Debug", triple: "arm64-apple-macosx") == "out/Products/Debug")
    #expect(Packer.swiftBuildProductsPath(configuration: "Release", triple: "arm64-apple-macos15.0") == "out/Products/Release")
    #expect(Packer.swiftBuildProductsPath(configuration: "Debug", triple: "x86_64-apple-macosx") == "out/Products/Debug")
    #expect(Packer.swiftBuildProductsPath(configuration: "Debug", triple: "arm64-apple-tvos-simulator") == "out/Products/Debug-appletvsimulator")
    #expect(Packer.swiftBuildProductsPath(configuration: "Debug", triple: "arm64-apple-watchos") == "out/Products/Debug-watchos")
}
