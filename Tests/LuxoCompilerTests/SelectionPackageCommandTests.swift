import Foundation
import XCTest
@testable import LuxoCompiler

final class SelectionPackageCommandTests: XCTestCase {
    private let workspace = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent(".tmp/Package Driver \(UUID().uuidString)")
    private var scratch: URL { workspace.appendingPathComponent(".tmp/analysis") }
    private var marker: String { "-vfsoverlay '\(scratch.path)/analysis.json'" }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        try Data().write(to: workspace.appendingPathComponent("App.swiftmodule"))
        try Data().write(to: workspace.appendingPathComponent("Other.swiftmodule"))
        try Data("'\(workspace.path)/Order List.swift'".utf8).write(
            to: workspace.appendingPathComponent("App.SwiftFileList"))
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: workspace)
    }

    private var driver: String {
        "builtin-SwiftDriver -- /tools/swiftc -module-name App -target arm64-apple-macos13.0 "
            + "-emit-module-path '\(workspace.path)/App.swiftmodule' -working-directory '\(workspace.path)' "
            + "@'\(workspace.path)/App.SwiftFileList'"
    }

    private func parse(_ log: String, targets: Set<String> = ["App"], plugin: Bool = false) throws
        -> [SelectionPackageCommand]
    {
        try SelectionPackageCommand.swiftBuild(
            log, compiler: "/tools/swiftc", workspace: workspace, scratch: scratch,
            targets: targets, plugin: plugin)
    }

    func testOnlyCurrentProductCommandsAreAnalyzed() throws {
        let dependency = "builtin-SwiftDriver -- /other/swiftc -module-name SDK /other/External.swift"
        let app = try XCTUnwrap(parse(dependency + "\n" + driver).first)
        XCTAssertEqual(app.invocation.sources.map(\.lastPathComponent), ["Order List.swift"])
        XCTAssertEqual(app.workingDirectory.path, workspace.path)
        XCTAssertEqual(app.invocation.semantic.suffix(4), ["-I", workspace.path, "-module-name", "App"])
        let parent = workspace.deletingLastPathComponent()
        let command = driver.replacingOccurrences(
            of: "-working-directory '\(workspace.path)'", with: "-working-directory '\(parent.path)'")
        XCTAssertEqual(try parse(command).first?.workingDirectory.path, parent.path)
    }

    func testPluginRequiresItsOwnSingleMarker() throws {
        let marked = driver + " " + marker
        let app = try XCTUnwrap(parse(marked, plugin: true).first)
        XCTAssertFalse(app.invocation.original.contains("-vfsoverlay"))
        XCTAssertThrowsError(try parse(marked))
        for invalid in [driver, marked + " " + marker, driver + " -vfsoverlay /other", driver + " -vfsoverlay"] {
            XCTAssertThrowsError(try parse(invalid, plugin: true))
        }
    }

    func testIncompleteOrAmbiguousBuildIsRejected() throws {
        for log in [
            "", driver + "\n" + driver, driver + " -module-name App", driver + " -target x86_64-apple-macos13.0",
            driver.replacingOccurrences(of: "/tools/swiftc", with: "/tools/swift"),
            driver.replacingOccurrences(of: "/tools/swiftc", with: "/other/swiftc"),
            driver.replacingOccurrences(of: "App.swiftmodule", with: "Other.swiftmodule"),
            driver.replacingOccurrences(of: "App.swiftmodule", with: "../App.swiftmodule"),
            driver.replacingOccurrences(of: "-working-directory", with: "-other"),
            driver.replacingOccurrences(of: "-working-directory '\(workspace.path)'", with: "-working-directory '/'"),
            driver + " /outside/Other.swift", driver + " -unknown",
        ] {
            XCTAssertThrowsError(try parse(log), log)
        }
        XCTAssertThrowsError(try parse(driver, targets: ["App", "Missing"]))
        try Data("'\(scratch.path)/Generated.swift'".utf8).write(
            to: workspace.appendingPathComponent("App.SwiftFileList"))
        XCTAssertThrowsError(try parse(driver))
    }

    func testNativeAndSwiftBuildAgreeOnTheSamePackage() throws {
        let source = workspace.appendingPathComponent("Order List.swift")
        let contents = """
            public struct Order { public let name: String }
            public struct Client { public func orders(select: String? = nil) -> [Order] { [] } }
            public func read(_ client: Client) {
                for order in client.orders() { print(order.name) }
            }
            """
        try Data(contents.utf8).write(to: source)
        let manifest = workspace.appendingPathComponent("LuxoSelection.json")
        try JSONSerialization.data(withJSONObject: [
            "version": 1, "module": "App", "client": "Client", "apis": ["orders": [:]],
            "fields": ["Order": ["name": false]],
        ]).write(to: manifest)
        let process = SelectionCompilerProcess(workspace: workspace, scratch: scratch)
        func xcrun(_ arguments: [String]) throws -> String {
            String(decoding: try process.run("/usr/bin/xcrun", arguments), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let compiler = try xcrun(["--find", "swiftc"])
        let sdk = try xcrun(["--sdk", "macosx", "--show-sdk-path"])
        let modules = workspace.appendingPathComponent("Modules")
        try FileManager.default.createDirectory(at: modules, withIntermediateDirectories: true)
        let output = modules.appendingPathComponent("App.swiftmodule")
        let options = ["-sdk", sdk, "-target", "arm64-apple-macos13.0", "-parse-as-library"]
        _ = try process.run(
            compiler, options + ["-module-name", "App", "-emit-module", "-emit-module-path", output.path, source.path])
        let description = workspace.appendingPathComponent("description.json")
        let command: [String: Any] = [
            "executable": compiler, "moduleName": "App", "moduleOutputPath": output.path,
            "sources": [source.path], "importPath": modules.path,
            "otherArguments": options + [
                "-v", "-incremental", "-enable-batch-mode", "-serialize-diagnostics", "-j2",
                "-emit-objc-header", "-emit-objc-header-path", workspace.appendingPathComponent("App-Swift.h").path,
                "-vfsoverlay", scratch.appendingPathComponent("analysis.json").path,
            ],
        ]
        try JSONSerialization.data(withJSONObject: ["swiftCommands": ["App": command]]).write(to: description)
        let native = try SelectionPackageBuild.prepare(
            workspace: workspace, manifest: manifest, description: description, scratch: scratch, targets: ["App"])
        let expected = try rewrittenSource(native)
        XCTAssertTrue(expected.contains("orders(select: \"name\")"), expected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.appendingPathComponent("App-Swift.h").path))
        XCTAssertThrowsError(
            try SelectionPackageBuild.prepare(
                workspace: workspace, manifest: manifest, description: description, scratch: scratch,
                targets: ["App", "Missing"]))

        let log = scratch.appendingPathComponent("build.log")
        let invocation = driver.replacingOccurrences(of: "/tools/swiftc", with: "'\(compiler)'")
            .replacingOccurrences(of: "\(workspace.path)/App.swiftmodule", with: output.path)
        try Data("\(invocation) -sdk '\(sdk)' -parse-as-library \(marker)".utf8).write(to: log)
        let modern = try SelectionPackageBuild.prepareSwiftBuild(
            workspace: workspace, manifest: manifest, buildLog: log, scratch: scratch, targets: ["App"])
        XCTAssertEqual(try rewrittenSource(modern), expected)
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), contents)
        XCTAssertThrowsError(
            try SelectionPackageBuild.prepareSwiftBuild(
                workspace: workspace, manifest: manifest, buildLog: description, scratch: scratch, targets: ["App"]))
    }

    private func rewrittenSource(_ overlay: URL) throws -> String {
        let files = try JSONDecoder().decode(SelectionBuild.Overlay.self, from: Data(contentsOf: overlay)).roots
        XCTAssertEqual(files.count, 1)
        return try String(contentsOfFile: XCTUnwrap(files.first?.contents), encoding: .utf8)
    }
}
