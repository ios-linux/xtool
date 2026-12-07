import ArgumentParser
import Foundation
import PackLib
import Subprocess
import SystemPackage
import XCLIUtils
import XKit
import XUtils

/// Standalone cross-platform code signing command (`xtool sign <path>`).
/// Supports ad-hoc signing, PEM/DER cert+key signing via embedded `RCodesignSigner`,
/// and `.p12`, hardened runtime, timestamping, verification, and `.dmg` signing via
/// the `rcodesign` CLI when installed.
struct SignCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "sign",
        abstract: "Codesign an Apple .app, .dmg, .framework, or Mach-O binary"
    )

    @Argument(help: "Path to the .app, .dmg, .framework, or Mach-O binary to sign")
    var target: String

    @Flag(name: .long, help: "Apply an ad-hoc code signature")
    var adhoc = false

    @Option(name: .long, help: "DER or PEM signing certificate")
    var signingCert: String?

    @Option(name: .long, help: "PEM private key for signing")
    var signingKey: String?

    @Option(name: .long, help: "PKCS#12 (.p12) identity file (requires rcodesign CLI)")
    var p12: String?

    @Option(name: .long, help: "Password for the PKCS#12 file")
    var p12Password: String?

    @Option(name: .long, help: "Environment variable containing the PKCS#12 password")
    var p12PasswordEnv: String?

    @Option(name: .long, help: "Optional XML entitlements plist")
    var entitlements: String?

    @Option(name: .long, help: "Optional provisioning profile (.mobileprovision) to embed")
    var provisioningProfile: String?

    @Flag(name: .long, help: "Enable macOS Hardened Runtime (CS_RUNTIME)")
    var hardenedRuntime = false

    @Flag(name: .long, help: "Request a secure timestamp from Apple's TSA")
    var timestamp = false

    @Option(name: .long, help: "Custom RFC 3161 timestamp server URL")
    var timestampURL: String?

    @Flag(name: .long, help: "Sign only the top-level target instead of signing nested code deeply")
    var shallow = false

    @Flag(name: .long, help: "Verify the code signature after signing")
    var verify = false

    func run() async throws {
        let workingDir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let targetURL = Self.resolvePath(target, relativeTo: workingDir)
        guard FileManager.default.fileExists(atPath: targetURL.path) else {
            throw Console.Error("Target path does not exist: '\(target)'")
        }

        let isDMG = targetURL.pathExtension.lowercased() == "dmg"
        let needsExternalCLI = isDMG || p12 != nil || hardenedRuntime || timestamp || timestampURL != nil

        if needsExternalCLI {
            try await signWithExternalRCodesign(targetURL: targetURL, workingDir: workingDir)
        } else {
            try await signWithEmbeddedSigner(targetURL: targetURL, workingDir: workingDir)
        }

        if verify {
            try await verifySignature(targetURL: targetURL)
        }
        d.out.print("Signed \(targetURL.path)")
    }

    private func signWithEmbeddedSigner(targetURL: URL, workingDir: URL) async throws {
        if let offline = try OfflineSigningOptions.resolve(
            sign: false,
            certPath: signingCert,
            keyPath: signingKey,
            provisioningProfilePath: provisioningProfile,
            entitlementsPath: entitlements
        ) {
            try await offline.sign(app: targetURL, workingDir: workingDir)
            return
        }

        guard adhoc || (signingCert == nil && signingKey == nil) else {
            throw Console.Error("Provide `--adhoc`, `--signing-cert`/`--signing-key`, or `--p12`.")
        }
        var mapping: [URL: Data] = [:]
        if let entitlements {
            let entURL = Self.resolvePath(entitlements, relativeTo: workingDir)
            mapping[targetURL] = try Data(contentsOf: entURL)
        }
        try await d.signer.sign(
            app: targetURL,
            identity: .adhoc,
            entitlementMapping: mapping,
            deep: !shallow,
            progress: { _ in }
        )
    }

    private func signWithExternalRCodesign(targetURL: URL, workingDir: URL) async throws {
        guard let binary = Self.resolveRCodesignBinary() else {
            throw Console.Error(
                "This signing mode requires the `rcodesign` CLI in PATH or XTOOL_RCODESIGN."
            )
        }
        let resolvedPassword = p12Password
            ?? p12PasswordEnv.flatMap { ProcessInfo.processInfo.environment[$0] }
        let args = Self.buildExternalRCodesignArguments(
            targetURL: targetURL,
            workingDir: workingDir,
            p12Path: p12,
            p12Password: resolvedPassword,
            certPath: signingCert,
            keyPath: signingKey,
            entitlementsPath: entitlements,
            hardenedRuntime: hardenedRuntime,
            timestamp: timestamp,
            timestampURL: timestampURL
        )
        try await Subprocess.run(
            .path(FilePath(binary)),
            arguments: .init(args),
            output: .currentStandardOutput,
            error: .currentStandardError
        ).checkSuccess()
    }

    private func verifySignature(targetURL: URL) async throws {
        let verifyTarget = Self.resolveVerificationTarget(for: targetURL)
        if let binary = Self.resolveRCodesignBinary() {
            try await Subprocess.run(
                .path(FilePath(binary)),
                arguments: ["verify", verifyTarget.path],
                output: .currentStandardOutput,
                error: .currentStandardError
            ).checkSuccess()
            return
        }
        _ = try await d.signer.analyze(executable: verifyTarget)
    }

    /// Resolves the main Mach-O executable for `.app`/`.framework` bundle directories because
    /// `rcodesign verify` only accepts Mach-O binaries or `.dmg` files, not bundle directories.
    package static func resolveVerificationTarget(for targetURL: URL) -> URL {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: targetURL.path, isDirectory: &isDir),
              isDir.boolValue else {
            return targetURL
        }
        let macOSInfo = targetURL.appendingPathComponent("Contents/Info.plist")
        if let execName = bundleExecutableName(fromInfoPlist: macOSInfo) {
            let macOSExec = targetURL.appendingPathComponent("Contents/MacOS/\(execName)")
            if FileManager.default.fileExists(atPath: macOSExec.path) {
                return macOSExec
            }
        }
        let iosInfo = targetURL.appendingPathComponent("Info.plist")
        if let execName = bundleExecutableName(fromInfoPlist: iosInfo) {
            let iosExec = targetURL.appendingPathComponent(execName)
            if FileManager.default.fileExists(atPath: iosExec.path) {
                return iosExec
            }
        }
        return targetURL
    }

    private static func bundleExecutableName(fromInfoPlist plistURL: URL) -> String? {
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let name = plist["CFBundleExecutable"] as? String,
              !name.isEmpty else {
            return nil
        }
        return name
    }

    // swiftlint:disable:next function_parameter_count
    package static func buildExternalRCodesignArguments(
        targetURL: URL,
        workingDir: URL,
        p12Path: String?,
        p12Password: String?,
        certPath: String?,
        keyPath: String?,
        entitlementsPath: String?,
        hardenedRuntime: Bool,
        timestamp: Bool,
        timestampURL: String?
    ) -> [String] {
        var args = ["sign"]
        if let p12Path, !p12Path.isEmpty {
            args += ["--p12-file", resolvePath(p12Path, relativeTo: workingDir).path]
            if let p12Password {
                args += ["--p12-password", p12Password]
            }
        } else if let certPath, let keyPath {
            args += ["--pem-file", resolvePath(certPath, relativeTo: workingDir).path]
            args += ["--pem-file", resolvePath(keyPath, relativeTo: workingDir).path]
        }
        if let entitlementsPath, !entitlementsPath.isEmpty {
            args += ["--entitlements-xml-file", resolvePath(entitlementsPath, relativeTo: workingDir).path]
        }
        if hardenedRuntime {
            args += ["--code-signature-flags", "runtime"]
        }
        if let timestampURL, !timestampURL.isEmpty {
            args += ["--timestamp-url", timestampURL]
        } else if timestamp {
            args += ["--timestamp-url", "http://timestamp.apple.com/ts01"]
        }
        args.append(targetURL.path)
        return args
    }

    private static func resolveRCodesignBinary(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        let fm = FileManager.default
        if let explicit = environment["XTOOL_RCODESIGN"], !explicit.isEmpty,
           fm.isExecutableFile(atPath: explicit) {
            return explicit
        }
        var dirs = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        if let home = environment["HOME"], !home.isEmpty {
            dirs.append("\(home)/.local/bin")
        }
        dirs.append(contentsOf: ["/usr/local/bin", "/usr/bin"])
        for dir in dirs where !dir.isEmpty {
            let candidate = "\(dir)/rcodesign"
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    private static func resolvePath(_ raw: String, relativeTo base: URL) -> URL {
        if raw.hasPrefix("/") {
            return URL(fileURLWithPath: raw).standardizedFileURL
        }
        return base.appendingPathComponent(raw).standardizedFileURL
    }
}

/// Standalone zero-root `.dmg` packager command (`xtool dmg <app-path>`).
struct DMGCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "dmg",
        abstract: "Package a macOS .app bundle into a .dmg disk image without root privileges"
    )

    @Argument(help: "Path to the .app bundle to package")
    var appPath: String

    @Option(name: .shortAndLong, help: "Output .dmg file path (defaults beside the .app)")
    var output: String?

    @Option(name: .long, help: "Volume name for the disk image")
    var volumeName: String?

    @Flag(name: .long, help: "Omit the /Applications convenience symlink")
    var noApplicationsSymlink = false

    func run() async throws {
        let workingDir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let sourceURL = appPath.hasPrefix("/")
            ? URL(fileURLWithPath: appPath).standardizedFileURL
            : workingDir.appendingPathComponent(appPath).standardizedFileURL
        let outputURL: URL
        if let output {
            outputURL = output.hasPrefix("/")
                ? URL(fileURLWithPath: output).standardizedFileURL
                : workingDir.appendingPathComponent(output).standardizedFileURL
        } else {
            outputURL = sourceURL.deletingPathExtension().appendingPathExtension("dmg")
        }
        let resolvedName = volumeName ?? sourceURL.deletingPathExtension().lastPathComponent
        let result = try await DMGPackager().package(
            sourceBundleURL: sourceURL,
            outputDMGURL: outputURL,
            options: .init(volumeName: resolvedName, includeApplicationsSymlink: !noApplicationsSymlink)
        )
        d.out.print("Wrote to \(result.path)")
    }
}
