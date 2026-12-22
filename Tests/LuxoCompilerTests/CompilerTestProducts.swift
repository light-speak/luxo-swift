import Foundation

/// Resolve the products built for this test bundle, including custom SwiftPM scratch paths.
final class CompilerTestProducts {
    private static let products = Bundle(for: CompilerTestProducts.self).bundleURL.deletingLastPathComponent()
    static let analyzer = products.appendingPathComponent("LuxoAnalyze")

    // Swift Build merges the runtime objects beside the module. Native SwiftPM keeps per-file objects.
    static var modules: URL {
        if FileManager.default.fileExists(atPath: products.appendingPathComponent("LuxoClient.swiftmodule").path) {
            return products
        }
        return products.appendingPathComponent("Modules")
    }

    static func clientObjects() throws -> [String] {
        if modules == products { return [products.appendingPathComponent("LuxoClient.o").path] }
        return try FileManager.default.contentsOfDirectory(
            at: products.appendingPathComponent("LuxoClient.build"), includingPropertiesForKeys: nil
        ).filter { $0.lastPathComponent.hasSuffix(".swift.o") }.map(\.path).sorted()
    }
}
