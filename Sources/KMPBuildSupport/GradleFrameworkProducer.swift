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
                configuration: configuration,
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

    /// Expands destination and build-configuration placeholders in `xtool.yml` v2
    /// framework task names, Gradle arguments, and output/resource paths while leaving
    /// literal strings untouched.
    public static func expandTemplate(
        _ value: String,
        destination: AppleBuildDestination,
        configuration: BuildConfiguration
    ) -> String {
        let gradleTarget = destination.gradleTarget
        let capitalizedTarget = gradleTarget.prefix(1).uppercased() + gradleTarget.dropFirst()
        let configLower = configuration == .release ? "release" : "debug"
        let configTitle = configuration == .release ? "Release" : "Debug"
        return value
            .replacingOccurrences(of: "{gradleTarget}", with: gradleTarget)
            .replacingOccurrences(of: "{GradleTarget}", with: capitalizedTarget)
            .replacingOccurrences(of: "{konanTarget}", with: destination.konanTarget)
            .replacingOccurrences(of: "{configuration}", with: configLower)
            .replacingOccurrences(of: "{Configuration}", with: configTitle)
    }

    private func validatePrebuilt(
        config: PackSchema.FrameworkConfig,
        bundleID: String,
        destination: AppleBuildDestination,
        configuration: BuildConfiguration,
        workingDirectory: URL
    ) throws -> StagedFramework {
        let frameworkURL: URL
        if let path = config.xcframeworkPath {
            let expanded = Self.expandTemplate(path, destination: destination, configuration: configuration)
            frameworkURL = try XCFrameworkSlice.resolve(
                in: resolvePath(expanded, relativeTo: workingDirectory),
                name: config.name,
                destination: destination
            )
        } else if let path = config.frameworkPath, !path.isEmpty {
            let expanded = Self.expandTemplate(path, destination: destination, configuration: configuration)
            frameworkURL = resolvePath(expanded, relativeTo: workingDirectory)
        } else {
            throw StringError("Missing prebuilt framework path for '\(config.name)'.")
        }
        let detected = try verifyMaterializedFramework(
            at: frameworkURL,
            name: config.name,
            destination: destination,
            expected: config.linkage
        )
        let expandedResPath = config.composeResourcesPath.map {
            Self.expandTemplate($0, destination: destination, configuration: configuration)
        }
        let resourcesURL = try validateComposeResources(expandedResPath, relativeTo: workingDirectory)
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
        let linkTask = config.gradleTask.map {
            Self.expandTemplate($0, destination: destination, configuration: configuration)
        } ?? Self.defaultLinkTask(
            module: module,
            destination: destination,
            configuration: configuration
        )

        var args: [String] = ["--no-daemon", "--console=plain", linkTask]
        if let resTask = config.composeResourcesTask, !resTask.isEmpty {
            args.append(Self.expandTemplate(resTask, destination: destination, configuration: configuration))
        }
        if let extra = config.gradleArgs {
            args.append(contentsOf: extra.map {
                Self.expandTemplate($0, destination: destination, configuration: configuration)
            })
        }

        let defaults = Self.frameworkPropertyDefaults(configuration: configuration, arguments: args, projectRoot: projectRoot)
        args.insert(contentsOf: defaults, at: 0)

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
            let expanded = Self.expandTemplate(explicitPath, destination: destination, configuration: configuration)
            frameworkURL = resolvePath(expanded, relativeTo: projectRoot)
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
        let expandedResPath = config.composeResourcesPath.map {
            Self.expandTemplate($0, destination: destination, configuration: configuration)
        }
        let resourcesURL = try validateComposeResources(expandedResPath, relativeTo: projectRoot)
        return StagedFramework(
            name: config.name,
            frameworkURL: frameworkURL,
            bundleID: bundleID,
            linkage: detected,
            composeResourcesURL: resourcesURL
        )
    }

    static func frameworkPropertyDefaults(
        configuration: BuildConfiguration, arguments: [String], projectRoot: URL
    ) -> [String] {
        #if os(Linux)
        if configuration == .debug { return debugSteppingDefault(arguments: arguments, projectRoot: projectRoot) }
        #endif
        return []
    }

    // -P overrides gradle.properties, environment and system properties. Supply it only as a default.
    static func debugSteppingDefault(
        arguments: [String], projectRoot: URL, environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String] {
        let key = "kotlin.native.binary.enableDebugTransparentStepping"
        let systemKey = "org.gradle.project." + key
        let prefixes = [
            "-P", "-P=", "--project-prop=", "",
            "-Dorg.gradle.project.", "-D=org.gradle.project.", "--system-prop=org.gradle.project.", "org.gradle.project.",
        ]
        if arguments.contains(where: { arg in
            prefixes.contains { arg == $0 + key || arg.hasPrefix($0 + key + "=") }
        }) { return [] }
        if environment["ORG_GRADLE_PROJECT_" + key] != nil { return [] }
        let jvmOptions = ["GRADLE_OPTS", "JAVA_OPTS", "JAVA_TOOL_OPTIONS", "_JAVA_OPTIONS", "JDK_JAVA_OPTIONS"]
        if jvmOptions.contains(where: { environment[$0]?.contains(systemKey) == true }) { return [] }

        let dirs = propertyDirectories(arguments: arguments, projectRoot: projectRoot, environment: environment)
        for dir in dirs {
            for filename in ["gradle.properties", "local.properties"] {
                if declaresProperty(key, in: dir.appendingPathComponent(filename)) { return [] }
            }
        }
        return ["-P" + key + "=false"]
    }

    private static func propertyDirectories(arguments: [String], projectRoot: URL, environment: [String: String]) -> [URL] {
        var project = projectRoot
        let defaultHome = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gradle").path
        var userHome = environment["GRADLE_USER_HOME"] ?? defaultHome
        for (index, arg) in arguments.enumerated() {
            func value(short: String, long: String) -> String? {
                if arg == short || arg == long { return arguments.dropFirst(index + 1).first }
                if arg.hasPrefix(long + "=") { return String(arg.dropFirst(long.count + 1)) }
                if arg.hasPrefix(short + "=") { return String(arg.dropFirst(short.count + 1)) }
                if arg.hasPrefix(short), arg != short { return String(arg.dropFirst(short.count)) }
                return nil
            }
            if let path = value(short: "-g", long: "--gradle-user-home") { userHome = path }
            if let path = value(short: "-p", long: "--project-dir") {
                project = URL(fileURLWithPath: path, isDirectory: true, relativeTo: projectRoot).standardizedFileURL
            }
        }
        var dirs = [URL(fileURLWithPath: userHome, isDirectory: true, relativeTo: projectRoot)]
        if let installation = environment["GRADLE_HOME"] { dirs.append(URL(fileURLWithPath: installation)) }
        while true {
            dirs.append(project)
            let parent = project.deletingLastPathComponent().standardizedFileURL
            if project.path == "/" || parent.path == project.path { break }
            if ["settings.gradle", "settings.gradle.kts"].contains(where: {
                FileManager.default.fileExists(atPath: project.appendingPathComponent($0).path)
            }) { break }
            project = parent
        }
        return dirs
    }

    private static func declaresProperty(_ key: String, in file: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: file.path) else { return false }
        guard let data = try? Data(contentsOf: file) else { return true }
        let systemKey = "org.gradle.project." + key
        let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
        return lines.contains { line in
            let text = line.drop(while: { $0.isWhitespace })
            if text.hasPrefix("#") || text.hasPrefix("!") { return false }
            let name = text.prefix { !$0.isWhitespace && $0 != "=" && $0 != ":" }
            // An escaped Java property name may encode or continue the key. Leave its interpretation to Gradle.
            if name.contains("\\") { return true }
            return name == key || name == "systemProp." + systemKey || (name == "org.gradle.jvmargs" && text.contains(systemKey))
        }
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
