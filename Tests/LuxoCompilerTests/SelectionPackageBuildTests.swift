import Foundation
import XCTest
@testable import LuxoCompiler

final class SelectionPackageBuildTests: XCTestCase {
    private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    private func writeCompiler(_ compiler: URL, version: String) throws {
        let script = """
            #!/bin/sh
            test "$1" = "-print-target-info" || exit 2
            echo '{"compilerVersion":"\(version)","target":{"triple":"arm64-apple-macosx"}}'
            """
        try script.write(to: compiler, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: compiler.path)
    }

    func testOverlayRechecksActualCompilerAfterSuccessfulPreflight() throws {
        let directory = root.appendingPathComponent(".tmp/selection-recheck-\(UUID().uuidString)")
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: directory) }
        let compiler = directory.appendingPathComponent("swiftc")
        let process = SelectionCompilerProcess(workspace: directory, scratch: directory)
        try writeCompiler(compiler, version: SelectionBuild.compilerVersion)
        _ = try process.run(
            root.appendingPathComponent(".build/debug/LuxoAnalyze").path,
            [
                "check-toolchain", compiler.path,
            ])
        let changed = "Apple Swift version 6.4"
        try writeCompiler(compiler, version: changed)
        let manifest = directory.appendingPathComponent("LuxoSelection.json")
        try Data(#"{"version":1,"module":"Probe","client":"Client","apis":{},"fields":{}}"#.utf8).write(to: manifest)
        let source = directory.appendingPathComponent("Probe.swift")
        try Data("struct Probe {}".utf8).write(to: source)
        let scratch = directory.appendingPathComponent(".tmp/overlay")
        XCTAssertThrowsError(
            try SelectionBuild.prepareOverlay(
                workspace: directory, manifest: manifest, scratch: scratch, arguments: ["-sdk", "/", source.path],
                compiler: compiler.path)
        ) { error in
            guard case SelectionBuild.Failure.incompatibleCompiler(let actual) = error else {
                return XCTFail(String(describing: error))
            }
            XCTAssertEqual(actual, changed)
        }
        XCTAssertFalse(fm.fileExists(atPath: scratch.path))
    }

    func testPluginChecksExactCompilerBeforeBuildingProduct() throws {
        let directory = root.appendingPathComponent(".tmp/selection-preflight-\(UUID().uuidString)")
        let sources = directory.appendingPathComponent("Sources/Probe")
        let fm = FileManager.default
        try fm.createDirectory(at: sources, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: directory) }
        let version = "Apple Swift version 6.3.3 (different build)"
        let compiler = directory.appendingPathComponent("swiftc")
        try writeCompiler(compiler, version: version)
        try preparePlugin(root: root, directory: directory, compiler: compiler)
        try "#error(\"unexpected product compilation\")".write(
            to: sources.appendingPathComponent("main.swift"), atomically: true, encoding: .utf8)
        let output = directory.appendingPathComponent("out")
        let process = SelectionCompilerProcess(workspace: directory, scratch: directory)
        XCTAssertThrowsError(
            try process.run(
                "swift",
                [
                    "package", "--package-path", directory.path, "--allow-writing-to-package-directory",
                    "luxo-build", "--manifest", "LuxoSelection.json", "--product", "probe", "--output", output.path,
                ])
        ) { error in
            guard case SelectionCompilerProcess.Failure.failed(_, _, let message) = error else {
                return XCTFail(String(describing: error))
            }
            XCTAssertTrue(message.contains(version), message)
            XCTAssertTrue(message.contains(SelectionBuild.compilerVersion), message)
            XCTAssertTrue(message.contains("select:"), message)
            XCTAssertFalse(message.contains("commandFailed("), message)
            XCTAssertFalse(message.contains("unexpected product compilation"), message)
        }
        XCTAssertFalse(fm.fileExists(atPath: output.path))
    }

    func testSwiftPackageBuildUsesCurrentCallSiteProjection() throws {
        let directory = root.appendingPathComponent(".tmp/selection-package-\(UUID().uuidString)")
        let sources = directory.appendingPathComponent("Sources/Probe")
        let fm = FileManager.default
        try fm.createDirectory(at: sources, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: directory) }
        try preparePlugin(root: root, directory: directory)
        let manifest = directory.appendingPathComponent("LuxoSelection.json")
        try Data(
            #"{"version":1,"module":"Probe","client":"Client","apis":{"user":{}},"fields":{"User":{"id":false,"name":false}}}"#
                .utf8
        ).write(to: manifest)
        let source = """
            import Foundation
            public struct User { public let id: Int; public let name: String }
            public struct Client {
                public func user(select: String? = nil) -> User {
                    print(select ?? "MISSING")
                    return User(id: 7, name: "Ada")
                }
            }
            let user = Client().user()
            print(user.id)
            precondition(try! String(contentsOf: Bundle.module.url(forResource: "data", withExtension: "txt")!, encoding: .utf8) == "resource")
            """
        // A function-local binding has a stable lexical lifetime for automatic inference.
        let local = source.replacingOccurrences(
            of: "let user = Client().user()\nprint(user.id)",
            with: "func run() { let user = Client().user(); print(user.id) }; run()")
        let file = sources.appendingPathComponent("main.swift")
        for (index, field) in ["id", "name"].enumerated() {
            let current = local.replacingOccurrences(of: "print(user.id)", with: "print(user.\(field))")
            try current.write(to: file, atomically: true, encoding: .utf8)
            let output = directory.appendingPathComponent("out-\(index)")
            let process = SelectionCompilerProcess(workspace: directory, scratch: directory)
            let executable: URL
            if index == 0 {
                executable = try SelectionPackageBuild.run(
                    workspace: directory, manifest: manifest, product: "probe", output: output)
            } else {
                _ = try process.run(
                    "swift",
                    [
                        "package", "--package-path", directory.path, "--allow-writing-to-package-directory",
                        "luxo-build", "--manifest", manifest.path, "--product", "probe", "--output", output.path,
                        "--configuration", "release",
                    ])
                executable = output.appendingPathComponent("probe")
            }
            XCTAssertEqual(
                String(decoding: try process.run(executable.path, []), as: UTF8.self),
                field == "id" ? "id\n7\n" : "name\nAda\n")
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), current)
        }
    }

    private func preparePlugin(root: URL, directory: URL, compiler: URL? = nil) throws {
        let package = """
            // swift-tools-version:6.3
            import PackageDescription
            let package = Package(name: "Probe", products: [.executable(name: "probe", targets: ["Probe"])], targets: [
                .executableTarget(name: "Probe", resources: [.copy("data.txt")]), .executableTarget(name: "LuxoAnalyze"),
                .plugin(name: "LuxoBuild", capability: .command(intent: .custom(verb: "luxo-build", description: "Build selections"),
                    permissions: [.writeToPackageDirectory(reason: "Build output")]), dependencies: ["LuxoAnalyze"])
            ])
            """
        try package.write(to: directory.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
        try "resource".write(
            to: directory.appendingPathComponent("Sources/Probe/data.txt"), atomically: true, encoding: .utf8)
        let fm = FileManager.default
        let plugin = directory.appendingPathComponent("Plugins/LuxoBuild")
        let shim = directory.appendingPathComponent("Sources/LuxoAnalyze")
        try fm.createDirectory(at: plugin, withIntermediateDirectories: true)
        try fm.createDirectory(at: shim, withIntermediateDirectories: true)
        try fm.copyItem(
            at: root.appendingPathComponent("Plugins/LuxoBuild/plugin.swift"),
            to: plugin.appendingPathComponent("plugin.swift"))
        let tool = root.appendingPathComponent(".build/debug/LuxoAnalyze").path
        let source = """
            import Foundation
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "\(tool)")
            var arguments = Array(CommandLine.arguments.dropFirst())
            let compiler = "\(compiler?.path ?? "")"
            if !compiler.isEmpty, arguments.first == "check-toolchain" {
                guard arguments.count == 2, arguments[1].hasSuffix("/swiftc") else { exit(2) }
                arguments[1] = compiler
            }
            process.arguments = arguments
            try process.run()
            process.waitUntilExit()
            exit(process.terminationStatus)
            """
        try source.write(to: shim.appendingPathComponent("main.swift"), atomically: true, encoding: .utf8)
    }
}
