import Foundation
import XCTest
@testable import LuxoCompiler

final class SelectionPackageBuildTests: XCTestCase {
    private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    func testInvalidProductOrConfigurationFailsBeforeCreatingBuildFiles() {
        let directory = root.appendingPathComponent(".tmp/invalid-package-\(UUID().uuidString)")
        let manifest = directory.appendingPathComponent("LuxoSelection.json")
        let output = directory.appendingPathComponent("out")
        for (product, configuration) in [("", "debug"), ("../App", "debug"), ("--help", "release"), ("App", "other")] {
            XCTAssertThrowsError(
                try SelectionPackageBuild.run(
                    workspace: directory, manifest: manifest, product: product, output: output,
                    configuration: configuration)
            ) { error in
                guard case SelectionPackageBuild.Failure.invalidProduct = error else {
                    return XCTFail(String(describing: error))
                }
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testBuildsRejectRedirectedScratchBeforeInvokingTheCompiler() throws {
        let directory = root.appendingPathComponent(".tmp/redirected-scratch-\(UUID().uuidString)")
        let destination = directory.appendingPathComponent("other")
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: directory) }
        try fm.createSymbolicLink(at: directory.appendingPathComponent(".tmp"), withDestinationURL: destination)
        let manifest = directory.appendingPathComponent("LuxoSelection.json")
        try Data(#"{"version":1,"module":"App","client":"Client","apis":{},"fields":{}}"#.utf8).write(to: manifest)
        XCTAssertThrowsError(
            try SelectionBuild.run(workspace: directory, manifest: manifest, arguments: [], compiler: "missing-swiftc")
        ) { error in
            guard case SelectionBuild.Failure.invalidToolchain = error else {
                return XCTFail(String(describing: error))
            }
        }
        XCTAssertThrowsError(
            try SelectionPackageBuild.run(
                workspace: directory, manifest: manifest, product: "App",
                output: directory.appendingPathComponent("out"))
        ) { error in
            guard case SelectionPackageBuild.Failure.unsafeScratch = error else {
                return XCTFail(String(describing: error))
            }
        }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: destination.path), [])
    }

    func testPreflightOnlyAcceptsVerifiedCompilerBuilds() throws {
        let directory = root.appendingPathComponent(".tmp/selection-versions-\(UUID().uuidString)")
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: directory) }
        let compiler = directory.appendingPathComponent("swiftc")
        let process = SelectionCompilerProcess(workspace: directory, scratch: directory)
        let tool = CompilerTestProducts.analyzer.path
        let releases = [
            "Apple Swift version 6.3.3 (swiftlang-6.3.3.1.3 clang-2100.1.1.101)",
            "Apple Swift version 6.4.4 (swiftlang-6.4.4.3.6 clang-2100.5.3.3)",
        ]
        for version in releases {
            try writeCompiler(compiler, version: version)
            XCTAssertNoThrow(try process.run(tool, ["check-toolchain", compiler.path]))
            let untested = version.replacingOccurrences(of: "clang-", with: "clang-0")
            try writeCompiler(compiler, version: untested)
            XCTAssertThrowsError(try process.run(tool, ["check-toolchain", compiler.path])) { error in
                guard case SelectionCompilerProcess.Failure.failed(_, _, let message) = error else {
                    return XCTFail(String(describing: error))
                }
                for release in releases { XCTAssertTrue(message.contains(release), message) }
                XCTAssertTrue(message.contains(untested), message)
                XCTAssertTrue(message.contains("select:"), message)
            }
        }
    }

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
            CompilerTestProducts.analyzer.path,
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
        let fixture = root.appendingPathComponent(".tmp/selection-package-\(UUID().uuidString)")
        let directory = fixture.appendingPathComponent("Field Probe")
        let sources = directory.appendingPathComponent("Sources/Probe")
        let fm = FileManager.default
        try fm.createDirectory(at: sources, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: fixture) }
        try externalLibrary(in: fixture)
        try preparePlugin(root: root, directory: directory)
        let manifest = directory.appendingPathComponent("LuxoSelection.json")
        try Data(
            #"{"version":1,"module":"Probe","client":"Client","apis":{"user":{}},"fields":{"User":{"id":false,"name":false}}}"#
                .utf8
        ).write(to: manifest)
        let source = """
            import Foundation
            import Directory
            public struct User { public let id: Int; public let name: String }
            public struct Client {
                public func user(select: String? = nil) -> User {
                    print(select ?? "MISSING")
                    return User(id: 7, name: displayName)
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
        for (index, field) in ["id", "name", "name", "id"].enumerated() {
            let current = local.replacingOccurrences(of: "print(user.id)", with: "print(user.\(field))")
            if index != 2 { try current.write(to: file, atomically: true, encoding: .utf8) }
            let output = directory.appendingPathComponent("out-\(index)")
            let process = SelectionCompilerProcess(workspace: directory, scratch: directory)
            let executable: URL
            if index == 0 {
                executable = try SelectionPackageBuild.run(
                    workspace: directory, manifest: manifest, product: "probe", output: output)
            } else {
                if index == 1 {
                    // A preceding ordinary build must not hide a target from automatic inference.
                    _ = try process.run("swift", ["build", "--product", "probe", "-c", "release"])
                }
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

    private func externalLibrary(in fixture: URL) throws {
        let dependency = fixture.appendingPathComponent("Directory")
        let sources = dependency.appendingPathComponent("Sources/Directory")
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        let manifest = """
            // swift-tools-version:6.3
            import PackageDescription
            let package = Package(name: "Directory", products: [.library(name: "Directory", targets: ["Directory"])],
                                  targets: [.target(name: "Directory")])
            """
        try manifest.write(to: dependency.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
        try #"public let displayName = "Ada""#.write(
            to: sources.appendingPathComponent("Display Name.swift"), atomically: true, encoding: .utf8)
    }

    private func preparePlugin(root: URL, directory: URL, compiler: URL? = nil) throws {
        let dependencies = compiler == nil ? #"[.package(path: "../Directory")]"# : "[]"
        let products = compiler == nil ? #"["Directory"]"# : "[]"
        let package = """
            // swift-tools-version:6.3
            import PackageDescription
            let package = Package(name: "Probe", products: [.executable(name: "probe", targets: ["Probe"])],
                dependencies: \(dependencies), targets: [
                .executableTarget(name: "Probe", dependencies: \(products), resources: [.copy("data.txt")]),
                .executableTarget(name: "LuxoAnalyze"),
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
        let tool = CompilerTestProducts.analyzer.path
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
