import Foundation
import PackLib
import Subprocess
import SystemPackage
import XUtils

/// Produces Kotlin Multiplatform / Compose Multiplatform Apple frameworks and
/// Compose resource bundles via Gradle (or validates prebuilt framework artifacts)
/// for Option A original-host builds.
public struct GradleFrameworkProducer: Sendable {
    public init() {}

    public func produce(
        config: PackSchema.FrameworkConfig,
        bundleID: String,
        destination: AppleBuildDestination,
        configuration: BuildConfiguration,
        workingDirectory: URL
    ) async throws -> StagedFramework {
        switch config.producer {
        case .prebuilt:
            return try validatePrebuilt(
                config: config,
                bundleID: bundleID,
                destination: destination,
                workingDirectory: workingDirectory
            )
        case .gradle:
            return try await produceWithGradle(
                config: config,
                bundleID: bundleID,
                destination: destination,
                configuration: configuration,
                workingDirectory: workingDirectory
            )
        }
    }

    public static func defaultLinkTask(
        module: String,
        destination: AppleBuildDestination,
        configuration: BuildConfiguration
    ) -> String {
        let configTitle = configuration == .release ? "Release" : "Debug"
        let targetTitle = destination.gradleTarget.prefix(1).uppercased()
            + destination.gradleTarget.dropFirst()
        let prefix = module.hasPrefix(":") ? module : ":\(module)"
        return "\(prefix):link\(configTitle)Framework\(targetTitle)"
    }

    public static func defaultFrameworkOutputURL(
        projectRoot: URL,
        module: String,
        name: String,
        destination: AppleBuildDestination,
        configuration: BuildConfiguration
    ) -> URL {
        let moduleRelPath = module
            .trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            .replacingOccurrences(of: ":", with: "/")
        let configDir = configuration == .release ? "releaseFramework" : "debugFramework"
        return projectRoot
            .appendingPathComponent(moduleRelPath, isDirectory: true)
            .appendingPathComponent("build/bin/\(destination.gradleTarget)/\(configDir)/\(name).framework", isDirectory: true)
    }

    private func validatePrebuilt(
        config: PackSchema.FrameworkConfig,
        bundleID: String,
        destination: AppleBuildDestination,
        workingDirectory: URL
    ) throws -> StagedFramework {
        let frameworkURL: URL
        if let path = config.xcframeworkPath {
            frameworkURL = try XCFrameworkSlice.resolve(
                in: resolvePath(path, relativeTo: workingDirectory),
                name: config.name,
                destination: destination
            )
        } else if let path = config.frameworkPath, !path.isEmpty {
            frameworkURL = resolvePath(path, relativeTo: workingDirectory)
        } else {
            throw StringError("Missing prebuilt framework path for '\(config.name)'.")
        }
        let detected = try verifyMaterializedFramework(
            at: frameworkURL,
            name: config.name,
            destination: destination,
            expected: config.linkage
        )
        let resourcesURL = try validateComposeResources(config.composeResourcesPath, relativeTo: workingDirectory)
        return StagedFramework(
            name: config.name,
            frameworkURL: frameworkURL,
            bundleID: bundleID,
            linkage: detected,
            composeResourcesURL: resourcesURL
        )
    }

    private func validateComposeResources(_ rawPath: String?, relativeTo base: URL) throws -> URL? {
        guard let rawPath, !rawPath.isEmpty else { return nil }
        let url = resolvePath(rawPath, relativeTo: base)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw StringError("Declared Compose resources path is missing at '\(url.path)'.")
        }
        return url
    }

    private func produceWithGradle(
        config: PackSchema.FrameworkConfig,
        bundleID: String,
        destination: AppleBuildDestination,
        configuration: BuildConfiguration,
        workingDirectory: URL
    ) async throws -> StagedFramework {
        let projectRoot = resolvePath(config.root ?? ".", relativeTo: workingDirectory)
        let wrapperName = config.wrapper ?? "gradlew"
        let wrapperURL = resolvePath(wrapperName, relativeTo: projectRoot)
        guard FileManager.default.isExecutableFile(atPath: wrapperURL.path) else {
            throw StringError("Gradle wrapper is missing or not executable at '\(wrapperURL.path)'.")
        }

        let module = config.module ?? ""
        let linkTask = config.gradleTask ?? Self.defaultLinkTask(
            module: module,
            destination: destination,
            configuration: configuration
        )

        var args: [String] = ["--no-daemon", "--console=plain", linkTask]
        if let resTask = config.composeResourcesTask, !resTask.isEmpty {
            args.append(resTask)
        }
        if let extra = config.gradleArgs {
            args.append(contentsOf: extra)
        }

        try await Subprocess.run(
            .path(FilePath(wrapperURL.path)),
            arguments: .init(args),
            environment: HostToolEnvironment.child(),
            workingDirectory: FilePath(projectRoot.path),
            output: .currentStandardOutput,
            error: .currentStandardError
        )
        .checkSuccess()

        let frameworkURL: URL
        if let explicitPath = config.frameworkPath, !explicitPath.isEmpty {
            frameworkURL = resolvePath(explicitPath, relativeTo: projectRoot)
        } else {
            frameworkURL = Self.defaultFrameworkOutputURL(
                projectRoot: projectRoot,
                module: module,
                name: config.name,
                destination: destination,
                configuration: configuration
            )
        }

        // Validate materialized output even when Gradle exited 0 (catches silently skipped targets).
        let detected = try verifyMaterializedFramework(
            at: frameworkURL,
            name: config.name,
            destination: destination,
            expected: config.linkage
        )
        let resourcesURL = try validateComposeResources(config.composeResourcesPath, relativeTo: projectRoot)
        return StagedFramework(
            name: config.name,
            frameworkURL: frameworkURL,
            bundleID: bundleID,
            linkage: detected,
            composeResourcesURL: resourcesURL
        )
    }

    private func verifyMaterializedFramework(
        at frameworkURL: URL,
        name: String,
        destination: AppleBuildDestination,
        expected: PackSchemaBase.FrameworkLinkageMode?
    ) throws -> DetectedFrameworkLinkage {
        let fm = FileManager.default
        guard frameworkURL.dirExists else {
            throw StringError(
                "Expected framework '\(name).framework' was not produced at '\(frameworkURL.path)'. " +
                "Gradle may have skipped the target on this host."
            )
        }
        let detected = try BundleAssembler.detectFrameworkLinkage(
            at: frameworkURL,
            name: name,
            architecture: destination.architecture,
            expectedIsSimulator: destination.isSimulator
        )
        if let expected {
            switch (expected, detected) {
            case (.static, .dynamic):
                throw StringError("Framework '\(name)' declared static linkage but produced a dynamic Mach-O binary.")
            case (.dynamic, .static):
                throw StringError("Framework '\(name)' declared dynamic linkage but produced a static archive.")
            default:
                break
            }
        }
        let header = frameworkURL.appendingPathComponent("Headers/\(name).h")
        let modulemap = frameworkURL.appendingPathComponent("Modules/module.modulemap")
        guard fm.fileExists(atPath: header.path) || fm.fileExists(atPath: modulemap.path) else {
            throw StringError("Framework '\(name)' at '\(frameworkURL.path)' lacks Headers/\(name).h and Modules/module.modulemap.")
        }
        return detected
    }

    private func resolvePath(_ raw: String, relativeTo base: URL) -> URL {
        if (raw as NSString).isAbsolutePath {
            return URL(fileURLWithPath: raw).standardizedFileURL
        }
        return URL(fileURLWithPath: raw, relativeTo: base).standardizedFileURL
    }
}
