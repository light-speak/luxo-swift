import Foundation
import PackagePlugin

@main
struct LuxoBuildPlugin: CommandPlugin {
    enum Failure: Error {
        case commandFailed(Int32), invalidArguments, buildFailed(String), missingArtifact, outputExists
    }

    private struct ToolDiagnostic: Error, CustomStringConvertible {
        let description: String
    }

    func performCommand(context: PluginContext, arguments: [String]) async throws {
        let options = try parse(arguments)
        guard let manifest = options["--manifest"], let product = options["--product"],
            let destination = options["--output"],
            let configuration = PackageManager.BuildConfiguration(rawValue: options["--configuration"] ?? "debug")
        else {
            throw Failure.invalidArguments
        }
        let workspace = context.package.directoryURL.standardizedFileURL.resolvingSymlinksInPath()
        let output = URL(fileURLWithPath: destination, relativeTo: workspace).standardizedFileURL
        guard !FileManager.default.fileExists(atPath: output.path) else { throw Failure.outputExists }
        let compiler = try context.tool(named: "swiftc")
        _ = try runTool(context: context, arguments: ["check-toolchain", compiler.url.path], diagnosticsOnly: true)
        let scratch = workspace.appendingPathComponent(".tmp/luxo-plugin-\(UUID().uuidString)")
        guard
            scratch.deletingLastPathComponent().resolvingSymlinksInPath().path
                == workspace.appendingPathComponent(".tmp").path
        else {
            throw Failure.invalidArguments
        }
        let fm = FileManager.default
        try fm.createDirectory(at: scratch.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: scratch) }
        let input = try buildInput(product: product, configuration: configuration, scratch: scratch)
        let overlay = try runTool(
            context: context,
            arguments: [
                "prepare-package", "--workspace", workspace.path,
                "--manifest", manifest, input.flag, input.path,
                "--scratch", scratch.path, "--targets",
                try modules(context: context, product: product).joined(separator: ","),
            ])
        var parameters = PackageManager.BuildParameters(configuration: configuration)
        parameters.otherSwiftcFlags = ["-vfsoverlay", overlay]
        let final = try executable(packageManager.build(.product(product), parameters: parameters), product: product)
        print(
            try runTool(
                context: context,
                arguments: [
                    "export-package", "--workspace", workspace.path,
                    "--bin", final.deletingLastPathComponent().path, "--product", product, "--output", output.path,
                ]))
    }

    private func buildInput(product: String, configuration: PackageManager.BuildConfiguration, scratch: URL) throws
        -> (flag: String, path: String)
    {
        var parameters = PackageManager.BuildParameters(configuration: configuration)
        #if compiler(>=6.4)
            // Swift Build omits the driver command for cached targets. A fresh, empty VFS overlay
            // binds every analysis command to this invocation without changing source semantics.
            let analysis = scratch.appendingPathComponent("analysis.json")
            try Data(#"{"version":0,"roots":[]}"#.utf8).write(to: analysis)
            parameters.logging = .verbose
            parameters.otherSwiftcFlags = ["-vfsoverlay", analysis.path]
        #endif
        let initial = try packageManager.build(.product(product), parameters: parameters)
        let artifact = try executable(initial, product: product)
        let description = artifact.deletingLastPathComponent().appendingPathComponent("description.json")
        if FileManager.default.fileExists(atPath: description.path) { return ("--description", description.path) }
        let log = scratch.appendingPathComponent("build.log")
        try initial.logText.write(to: log, atomically: true, encoding: .utf8)
        return ("--build-log", log.path)
    }

    private func runTool(context: PluginContext, arguments: [String], diagnosticsOnly: Bool = false) throws -> String {
        let tool = try context.tool(named: "LuxoAnalyze")
        let process = Process()
        let output = Pipe()
        process.executableURL = tool.url
        process.currentDirectoryURL = context.package.directoryURL
        process.arguments = arguments
        process.standardOutput = output
        // Other commands return a path on stdout, so keep their diagnostics separate.
        if diagnosticsOnly { process.standardError = output }
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0 else {
            if diagnosticsOnly && !text.isEmpty { throw ToolDiagnostic(description: text) }
            throw Failure.commandFailed(process.terminationStatus)
        }
        if diagnosticsOnly && !text.isEmpty { Diagnostics.warning(text) }
        return text
    }

    private func modules(context: PluginContext, product: String) throws -> [String] {
        guard let product = context.package.products.first(where: { $0.name == product }) else {
            throw Failure.invalidArguments
        }
        let local = Set(context.package.targets.map(\.id))
        var pending = product.targets
        var seen: Set<String> = []
        var modules: Set<String> = []
        while let target = pending.popLast() {
            guard seen.insert(target.id).inserted else { continue }
            if local.contains(target.id), let source = target as? SwiftSourceModuleTarget {
                modules.insert(source.moduleName)
            }
            for dependency in target.dependencies {
                switch dependency {
                case .target(let target): pending.append(target)
                case .product(let product): pending += product.targets
                @unknown default: throw Failure.invalidArguments
                }
            }
        }
        return modules.sorted()
    }

    private func executable(_ result: PackageManager.BuildResult, product: String) throws -> URL {
        guard result.succeeded else { throw Failure.buildFailed(result.logText) }
        guard
            let artifact = result.builtArtifacts.first(where: {
                $0.kind == .executable && $0.url.lastPathComponent == product
            })
        else {
            throw Failure.missingArtifact
        }
        return artifact.url
    }

    private func parse(_ arguments: [String]) throws -> [String: String] {
        var options: [String: String] = [:]
        let allowed: Set<String> = ["--manifest", "--product", "--output", "--configuration"]
        var index = 0
        while index < arguments.count {
            let key = arguments[index]
            guard allowed.contains(key), options[key] == nil, index + 1 < arguments.count else {
                throw Failure.invalidArguments
            }
            options[key] = arguments[index + 1]
            index += 2
        }
        return options
    }
}
