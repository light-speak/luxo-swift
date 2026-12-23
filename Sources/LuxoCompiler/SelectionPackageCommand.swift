import Foundation

/// The native SwiftPM description and Swift Build driver logs feed the same overlay preparation.
struct SelectionPackageCommand {
    let compiler: String
    let invocation: SelectionCompilerInvocation
    let workingDirectory: URL

    static func swiftBuild(
        _ log: String, compiler: String, workspace: URL, scratch: URL, targets: Set<String>, plugin: Bool
    ) throws -> [Self] {
        var commands: [Self] = []
        for driver in try SelectionXcodeInvocation.drivers(log) {
            var args = Array(driver.dropFirst())
            guard let module = SelectionXcodeInvocation.value("-module-name", in: args) else {
                throw SelectionPackageBuild.Failure.missingBuildDescription
            }
            if !targets.contains(module) { continue }
            // Never execute a path from a build log. Match it against the selected Xcode tool.
            guard let executable = driver.first, executable.hasPrefix("/"),
                URL(fileURLWithPath: executable).resolvingSymlinksInPath().path
                    == URL(fileURLWithPath: compiler).resolvingSymlinksInPath().path
            else { throw SelectionBuild.Failure.invalidToolchain }
            if plugin { try removeAnalysisOverlay(&args, scratch: scratch) }
            commands.append(
                try localCommand(args, module: module, compiler: compiler, workspace: workspace, scratch: scratch))
        }
        return try validated(commands, targets: targets)
    }

    static func validated(_ commands: [Self], targets: Set<String>?) throws -> [Self] {
        let modules = Set(commands.map(\.invocation.module))
        guard modules.count == commands.count, targets == nil || modules == targets else {
            throw SelectionPackageBuild.Failure.missingBuildDescription
        }
        return commands.sorted { $0.invocation.module < $1.invocation.module }
    }

    static func removeAnalysisOverlay(_ arguments: inout [String], scratch: URL) throws {
        let expected = scratch.appendingPathComponent("analysis.json").path
        guard let index = arguments.firstIndex(of: "-vfsoverlay"),
            SelectionXcodeInvocation.value("-vfsoverlay", in: arguments) == expected
        else { throw SelectionPackageBuild.Failure.missingBuildDescription }
        arguments.removeSubrange(index...(index + 1))
    }

    private static func localCommand(
        _ args: [String], module: String, compiler: String, workspace: URL, scratch: URL
    ) throws -> Self {
        guard let output = SelectionXcodeInvocation.value("-emit-module-path", in: args),
            SelectionXcodeInvocation.value("-target", in: args) != nil
        else { throw SelectionPackageBuild.Failure.missingBuildDescription }
        let moduleFile = URL(fileURLWithPath: output).standardizedFileURL
        guard moduleFile.path.hasPrefix(workspace.path + "/"),
            moduleFile.lastPathComponent == module + ".swiftmodule",
            moduleFile.resolvingSymlinksInPath().path == output, FileManager.default.fileExists(atPath: output)
        else { throw SelectionPackageBuild.Failure.missingBuildDescription }
        // Swift Build runs the driver from the directory containing the package.
        let workingDirectory = try driverDirectory(args, workspace: workspace)
        var arguments = try SelectionXcodeInvocation.analysis(
            args, workspace: workspace, workingDirectory: workingDirectory)
        // Executable modules live next to their object files and are not copied to Products.
        arguments += ["-I", moduleFile.deletingLastPathComponent().path]
        let invocation = try SelectionCompilerInvocation(
            arguments: arguments, workspace: workspace, defaultModule: module)
        guard invocation.sources.contains(where: { !$0.path.hasPrefix(scratch.path + "/") }) else {
            throw SelectionPackageBuild.Failure.missingBuildDescription
        }
        return Self(compiler: compiler, invocation: invocation, workingDirectory: workingDirectory)
    }

    private static func driverDirectory(_ args: [String], workspace: URL) throws -> URL {
        guard let path = SelectionXcodeInvocation.value("-working-directory", in: args) else {
            throw SelectionPackageBuild.Failure.missingBuildDescription
        }
        let parent = workspace.deletingLastPathComponent()
        if path == workspace.path { return workspace }
        if path == parent.path { return parent }
        throw SelectionXcodeInvocation.Failure.unsupported("-working-directory " + path)
    }
}
