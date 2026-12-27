import XCTest
@testable import LuxoClient

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

final class CodegenTests: XCTestCase {
    func testSwiftStringLiteralPreservesUnicodeAndEscapesSwiftSyntax() {
        XCTAssertEqual(SwiftEnumCodegen.literal(""), #""""#)
        XCTAssertEqual(SwiftEnumCodegen.literal("目录.📚"), #""目录.📚""#)
        XCTAssertEqual(SwiftEnumCodegen.literal("a\"\\b\n\u{0}\u{7f}"), #""a\"\\b\u{a}\u{0}\u{7f}""#)
    }

    #if os(macOS) || os(Linux)
        // Swift Build places the module and a single object beside the test bundle.
        // Native SwiftPM keeps the module and per-source objects in separate directories.
        private var products: URL {
            Bundle(for: CodegenTests.self).bundleURL.deletingLastPathComponent()
        }

        private var modules: URL {
            if FileManager.default.fileExists(atPath: products.appendingPathComponent("LuxoClient.swiftmodule").path) {
                return products
            }
            return products.appendingPathComponent("Modules")
        }

        private func clientObjects() throws -> [String] {
            if modules == products {
                return [products.appendingPathComponent("LuxoClient.o").path]
            }
            return try FileManager.default.contentsOfDirectory(
                at: products.appendingPathComponent("LuxoClient.build"), includingPropertiesForKeys: nil
            ).filter { $0.lastPathComponent.hasSuffix(".swift.o") }.map(\.path)
        }

        func testGeneratedRequestsExposeOnlySupportedQueryControls() throws {
            let pages: [(String, LuxoQueryCapabilities?)] = [
                ("listScoped", nil),
                ("listEmpty", .init(filters: [], sorters: [])),
                ("listFiltered", .init(filters: [.init(field: "id", type: "Int", operators: ["eq"])], sorters: [])),
                ("listSorted", .init(sorters: ["id"])),
                (
                    "listControlled",
                    .init(filters: [.init(field: "id", type: "Int", operators: ["eq"])], sorters: ["id"])
                ),
            ]
            let paging = [
                LuxoParam(
                    id: 2, name: "page", type: "Int", typeName: nil, nullable: false, hasDefault: false, isList: false),
                LuxoParam(
                    id: 3, name: "pageSize", type: "Int", typeName: nil, nullable: false, hasDefault: false,
                    isList: false),
            ]
            var apis = Dictionary(
                uniqueKeysWithValues: pages.enumerated().map { index, page in
                    (
                        page.0,
                        LuxoAPI(
                            id: index + 1, name: page.0, module: "ship", returnType: "Parcel",
                            returnList: true, paginated: true, params: paging, query: page.1)
                    )
                })
            apis["updateParcel"] = LuxoAPI(
                id: 6, name: "updateParcel", module: "ship", returnType: "Parcel",
                params: [
                    .init(
                        id: 1, name: "id", type: "Int", typeName: nil, nullable: false, hasDefault: false, isList: false
                    ),
                    .init(
                        id: 4, name: "sorters", type: "String", typeName: nil, nullable: false, hasDefault: false,
                        isList: false),
                ])
            let parcel = LuxoModel(
                name: "Parcel",
                fields: [
                    .init(
                        id: 1, name: "id", type: "Int", typeName: nil, nullable: false, isList: false, relation: false)
                ])
            let schema = LuxoSchema(models: ["Parcel": parcel], apis: apis, enums: nil, types: nil)
            let generator = try makeCodegen()
            let requests = """

                extension LuxoGeneratedClient {
                    static func checkSignatures(_ client: LuxoGeneratedClient) {
                        typealias PageCall = (Int?, Int?, String?, PreparedSelection?) async throws -> Page<Parcel>
                        let _: PageCall = client.listScoped
                        let _: PageCall = client.listEmpty
                        let _: (Int?, Int?, String?, PreparedSelection?, [LuxoFilter]?) async throws -> Page<Parcel> = client.listFiltered
                        let _: (Int?, Int?, String?, PreparedSelection?, [LuxoSorter]?) async throws -> Page<Parcel> = client.listSorted
                        let _: (Int?, Int?, String?, PreparedSelection?, [LuxoFilter]?, [LuxoSorter]?) async throws -> Page<Parcel> = client.listControlled
                        let _: (Int, String, String?, PreparedSelection?) async throws -> Parcel = client.updateParcel
                    }

                    static func requests() -> [(String, any GeneratedRequest, [String: LuxoValue])] {
                        let filter = LuxoQuery_listFiltered.id_eq(9_007_199_254_740_993)
                        let sorter = LuxoQuery_listSorted.id_desc()
                        return [
                            ("listScoped", _listScopedRequest(values: .init(page: 2, pageSize: 5, select: "id", selectionPlan: nil)),
                                ["page": .int(2), "pageSize": .int(5), "$select": .string("id")]),
                            ("listEmpty", _listEmptyRequest(values: .init(page: nil, pageSize: nil, select: "id", selectionPlan: nil)),
                                ["$select": .string("id")]),
                            ("listFiltered", _listFilteredRequest(values: .init(page: nil, pageSize: nil, select: "id", selectionPlan: nil, filters: [filter])),
                                ["$select": .string("id"), "$filters": .array([filter.transportValue])]),
                            ("listSorted", _listSortedRequest(values: .init(page: nil, pageSize: nil, select: "id", selectionPlan: nil, sorters: [sorter])),
                                ["$select": .string("id"), "$sorters": .array([sorter.transportValue])]),
                            ("listControlled", _listControlledRequest(values: .init(page: nil, pageSize: nil, select: "id", selectionPlan: nil, filters: [filter], sorters: [sorter])),
                                ["$select": .string("id"), "$filters": .array([filter.transportValue]), "$sorters": .array([sorter.transportValue])]),
                            ("updateParcel", _updateParcelRequest(values: .init(id: 7, sorters: "manual", select: "id", selectionPlan: nil)),
                                ["id": .int(7), "sorters": .string("manual"), "$select": .string("id")]),
                        ]
                    }
                }
                """
            try runGeneratedConsumer([
                "Models.swift": generator.generateModels(schema), "Decoders.swift": generator.generateDecoders(schema),
                "Schema.swift": generator.generateSchema(schema),
                "Client.swift": generator.generateClient(schema) + requests,
                "Queries.swift": try SwiftQueryCodegen.generate(schema),
                "Main.swift": """
                @testable import LuxoClient
                @main struct Main {
                    static func main() throws {
                        for (name, request, expected) in LuxoGeneratedClient.requests() {
                            let schema = LUXO_SCHEMA[name]!
                            let actualJSON = try request.toJSONParameters()
                            precondition(actualJSON == expected, name)
                            let actualBinary = try LuxoBinaryProtocol.encodeRequest(schema: schema, request: request)
                            let expectedBinary = try LuxoBinaryProtocol.encodeRequest(schema: schema, params: expected)
                            precondition(actualBinary == expectedBinary, name)
                        }
                    }
                }
                """,
            ])
        }

        func testGeneratedTypeMetadataIsValidSwiftSource() throws {
            let document = #"""
                {"models":{"Item":{"name":"Item","fields":[{"id":1,"name":"label","type":"String","typeName":"writer's \"edition\".txt"}]}},
                 "apis":{"read":{"id":1,"name":"read","module":"catalogue","returnType":"Item","params":[{"id":1,"name":"label","type":"String","typeName":"writer's \"edition\".txt"}]}}}
                """#
            let schema = try JSONDecoder().decode(LuxoSchema.self, from: Data(document.utf8))
            try schema.validateIDs()
            try SwiftEnumCodegen.validate(schema)
            let generator = try makeCodegen()
            try runGeneratedConsumer([
                "Schema.swift": generator.generateSchema(schema),
                "Main.swift": """
                import LuxoClient
                @main struct Main {
                    static func main() {
                        let expected = #"writer's "edition".txt"#
                        let api = LUXO_SCHEMA["read"]!
                        precondition(api.fields["label"]?.typeName == expected)
                        precondition(api.params?.first?.typeName == expected)
                    }
                }
                """,
            ])
        }

        func testNullableJSONGeneratedWireNormalizesLegacyNull() throws {
            let raw = #"""
                {"models":{},"types":{"Packet":{"name":"Packet","usage":"inputOutput","fields":[
                {"id":1,"name":"required","type":"JSON"},{"id":2,"name":"optional","type":"JSON","nullable":true},
                {"id":3,"name":"items","type":"JSON","isList":true}]}},"apis":{"read":{"id":1,"name":"read","module":"test",
                "returnType":"JSON","returnNullable":true,"params":[{"id":1,"name":"value","type":"JSON","nullable":true},
                {"id":2,"name":"fallback","type":"JSON","nullable":true,"hasDefault":true}]}}}
                """#
            let schema = try JSONDecoder().decode(LuxoSchema.self, from: Data(raw.utf8))
            let generator = try makeCodegen()
            let client =
                generator.generateClient(schema) + """

                    extension LuxoGeneratedClient {
                        static func testNullableRoot(_ data: Data) throws -> JSONValue? {
                            try decode_read(TransportPayload(data: data, mode: .binary))
                        }
                        static func testNullableParameters() throws -> Data {
                            let request = _readRequest(values: .init(value: JSONValue.null, fallback: .present(JSONValue.null)))
                            var encoder = Encoder(); try request.writeParameters(to: &encoder); return encoder.data
                        }
                    }
                    """
            try runGeneratedConsumer([
                "Models.swift": generator.generateModels(schema), "Decoders.swift": generator.generateDecoders(schema),
                "Schema.swift": generator.generateSchema(schema), "Client.swift": client,
                "Main.swift": """
                import Foundation
                import LuxoClient
                func check(_ condition: Bool) { precondition(condition) }
                @main struct Main {
                    static func main() throws {
                        let null = Data("null".utf8)
                        var encoded = Encoder()
                        try PacketInput(required: .null, optional: .null, items: [.null]).writeLuxo(to: &encoded)
                        var expected = Encoder(); expected.writeVarint(0); expected.writeVarint(1); expected.writeBytes(null)
                        expected.writeVarint(2); expected.writeBool(false); expected.writeVarint(3)
                        try expected.writeArrayHeader(1); expected.writeBytes(null); expected.writeEnd()
                        precondition(encoded.data == expected.data)
                        check(try LuxoGeneratedClient.testNullableParameters() == Data([1,0,2,0]))
                        for text in ["null", " \\t\\r\\nnull "] {
                            var row = Encoder(); row.writeVarint(0); row.writeVarint(2); row.writeBool(true)
                            row.writeBytes(Data(text.utf8)); row.writeEnd()
                            let value = try decodeLuxoResponse(row.data) { try decodePacket(&$0) }
                            check(try value.optional.requireValue() == nil)
                            var column = Encoder(); column.writeVarint(1); column.writeVarint(0); column.writeVarint(2)
                            column.writeBool(true); column.writeBytes(Data(text.utf8)); column.writeEnd()
                            let values = try decodeColumnarPacket(column.data)
                            precondition(values.count == 1)
                            check(try values[0].optional.requireValue() == nil)
                            var root = Encoder(); root.writeBool(true); root.writeBytes(Data(text.utf8))
                            check(try LuxoGeneratedClient.testNullableRoot(root.data) == nil)
                        }
                        let value = try decodeLuxoResponse(encoded.data) { try decodePacket(&$0) }
                        check(try value.required.requireValue() == .null)
                        check(try value.items.requireValue() == [.null])
                        check(try LuxoGeneratedClient.testNullableRoot(Data([0])) == nil)
                        do { _ = try LuxoGeneratedClient.testNullableRoot(Data()); fatalError("missing body accepted") }
                        catch let error as LuxoError { precondition(error.name == "ParseError" || error.name == "DecodeError") }
                        var invalid = Encoder(); invalid.writeBool(true); invalid.writeBytes(Data("null false".utf8))
                        do { _ = try LuxoGeneratedClient.testNullableRoot(invalid.data); fatalError("invalid JSON accepted") }
                        catch let error as LuxoError { precondition(error.name == "DecodeError") }
                    }
                }
                """,
            ])
        }

        func testStructuredInputPreservesDefaultsAcrossRequestEncoders() throws {
            let raw = #"""
                {"models":{},"enums":{"FixtureState":{"name":"FixtureState","values":["OPEN","CLOSED"]}},"types":{
                "Input":{"name":"Input","usage":"inputOutput","fields":[
                {"id":1,"name":"encoder","type":"Int","nullable":true},{"id":2,"name":"value","type":"Int","hasDefault":true},
                {"id":3,"name":"states","type":"Enum","typeName":"FixtureState","nullable":true,"isList":true,"hasDefault":true},
                {"id":4,"name":"kind","type":"Enum","typeName":"FixtureState","hasDefault":true},
                {"id":5,"name":"count","type":"Int","nullable":true,"hasDefault":true}]},
                "Batch":{"name":"Batch","usage":"input","fields":[{"id":1,"name":"items","type":"Model","typeName":"Input","isList":true},
                {"id":2,"name":"arena","type":"String"},{"id":3,"name":"presentValue","type":"String","hasDefault":true}]}},
                "apis":{"echo":{"id":1,"name":"echo","module":"fixture","returnType":"Input",
                "params":[{"id":1,"name":"input","type":"Model","typeName":"Input"}]},"batch":{"id":2,"name":"batch",
                "module":"fixture","returnType":"Boolean","params":[{"id":1,"name":"input","type":"Model","typeName":"Batch"}]}}}
                """#
            let schema = try JSONDecoder().decode(LuxoSchema.self, from: Data(raw.utf8))
            let generator = try makeCodegen()
            let client =
                generator.generateClient(schema) + """

                    @testable import LuxoClient
                    extension LuxoGeneratedClient {
                        static func echoWire(_ input: InputInput) throws -> (JSONValue, Data) {
                            let request = _echoRequest(values: .init(input: input, select: nil, selectionPlan: nil))
                            var encoder = Encoder()
                            try request.writeParameters(to: &encoder)
                            let json = try LuxoValue.object(request.toJSONParameters()).jsonData()
                            return (try JSONValue.parse(json), encoder.data)
                        }
                    }
                    """
            try runGeneratedConsumer([
                "Models.swift": generator.generateModels(schema), "Decoders.swift": generator.generateDecoders(schema),
                "Schema.swift": generator.generateSchema(schema), "Client.swift": client,
                "Main.swift": structuredDefaultInputAssertions,
            ])
        }

        private var structuredDefaultInputAssertions: String {
            #"""
            import Foundation
            @testable import LuxoClient

            @main struct Main {
                static func main() throws {
                    let cases: [(LuxoOptional<Int>, String, [UInt8])] = [
                        (.absent, #"{"encoder":null}"#, []),
                        (.present(nil), #"{"encoder":null,"count":null}"#, [5, 0]),
                        (.present(0), #"{"encoder":null,"count":0}"#, [5, 1, 0]),
                    ]
                    for (count, json, tail) in cases {
                        let input = InputInput(encoder: nil, count: count)
                        let bytes = Data(json.utf8)
                        let expectedJSON = try JSONValue.parse(bytes)
                        let expectedRow = Data([0, 1, 0] + tail + [0])
                        let decoded = try JSONDecoder().decode(InputInput.self, from: bytes)
                        for value in [input, decoded] {
                            let raw = try JSONEncoder().encode(value)
                            let encoded = try JSONValue.parse(raw)
                            precondition(encoded == expectedJSON)
                            let request = try LuxoGeneratedClient.echoWire(value)
                            precondition(request.0 == .object(["input": expectedJSON]))
                            var expected = Encoder(); expected.writeVarint(1); expected.writeBytes(expectedRow)
                            precondition(request.1 == expected.data)
                        }
                    }
                    let values = InputInput(encoder: 0, value: 0, states: .present([.open]), kind: .closed)
                    let empty = InputInput(encoder: nil, states: .present(nil))
                    let batch = Batch(items: [values, empty], arena: "a", presentValue: "b")
                    let projected = try JSONValue.parse(batch.luxoJSONValue().jsonData())
                    let expected = try JSONValue.parse(Data(#"{"items":[{"encoder":0,"value":0,"states":["OPEN"],"kind":"CLOSED"},{"encoder":null,"states":null}],"arena":"a","presentValue":"b"}"#.utf8))
                    precondition(projected == expected)
                    var nested = Encoder()
                    try batch.writeLuxo(to: &nested)
                    let expectedBinary = try expectedBatch()
                    precondition(nested.data == expectedBinary)
                    precondition((try? JSONDecoder().decode(InputInput.self, from: Data("{}".utf8))) == nil)
                    precondition((try? JSONDecoder().decode(InputInput.self, from: Data(#"{"encoder":null,"value":null}"#.utf8))) == nil)
                    let output = try JSONDecoder().decode(Input.self, from: Data(#"{"count":null}"#.utf8))
                    guard case .unselected = output.value, case .value(nil) = output.count else { fatalError() }
                }

                static func expectedBatch() throws -> Data {
                    var expected = Encoder()
                    expected.writeVarint(2); expected.writeVarint(1); try expected.writeArrayHeader(2)
                    expected.writeVarint(6)
                    expected.writeVarint(1); expected.writeBool(true); expected.writeSvarint(0)
                    expected.writeVarint(2); expected.writeSvarint(0)
                    expected.writeVarint(3); expected.writeBool(true); try expected.writeArrayHeader(1)
                    expected.writeString("OPEN")
                    expected.writeVarint(4); expected.writeString("CLOSED"); expected.writeEnd()
                    expected.writeVarint(0)
                    expected.writeVarint(1); expected.writeBool(false)
                    expected.writeVarint(3); expected.writeBool(false); expected.writeEnd()
                    expected.writeVarint(2); expected.writeString("a")
                    expected.writeVarint(3); expected.writeString("b")
                    expected.writeEnd()
                    return expected.data
                }
            }
            """#
        }

        func testModelsKeepNullableInputOmissionWhileTypesAndSealedRequirePresence() throws {
            let raw = #"""
                {"models":{"Row":{"name":"Row","usage":"input","fields":[
                {"id":1,"name":"number","type":"Int"},{"id":2,"name":"note","type":"String","nullable":true},
                {"id":3,"name":"patch","type":"String","nullable":true,"hasDefault":true},
                {"id":4,"name":"document","type":"JSON","nullable":true}]},
                "LegacyRow":{"name":"LegacyRow","usage":"input","fields":[
                {"id":1,"name":"number","type":"Int"},{"id":2,"name":"note","type":"String","nullable":true}]}},
                "types":{"Payload":{"name":"Payload","usage":"input","fields":[
                {"id":1,"name":"number","type":"Int"},{"id":2,"name":"note","type":"String","nullable":true}]}},
                "sealeds":{"Outcome":{"name":"Outcome","usage":"input","variants":[{"id":1,"name":"Ready","fields":[
                {"id":1,"name":"number","type":"Int"},{"id":2,"name":"note","type":"String","nullable":true}]}]}},
                "apis":{}}
                """#
            let schema = try JSONDecoder().decode(LuxoSchema.self, from: Data(raw.utf8))
            let generator = try makeCodegen()
            try runGeneratedConsumer([
                "Models.swift": generator.generateModels(schema), "Schema.swift": generator.generateSchema(schema),
                "Main.swift": modelPresenceAssertions,
            ])
        }

        private var modelPresenceAssertions: String {
            #"""
            import Foundation
            @testable import LuxoClient

            @main struct Main {
                static func main() throws {
                    let decoder = JSONDecoder()
                    let absent = Data(#"{"number":7}"#.utf8)
                    let explicitNull = Data(#"{"number":7,"note":null}"#.utf8)
                    let legacy = try decoder.decode(LegacyRow.self, from: explicitNull)
                    try checkModel(LegacyRow(number: 7), json: absent, bytes: [0, 1, 14, 0])
                    try checkModel(legacy, json: absent, bytes: [0, 1, 14, 0])
                    try checkModel(Row(number: 7, note: nil, patch: .absent), json: absent, bytes: [0, 1, 14, 0])
                    let samples: [(Row, Data, [UInt8])] = [
                        (Row(number: 7), absent, [0, 1, 14, 0]),
                        (Row(number: 7, patch: .present(nil)), Data(#"{"number":7,"patch":null}"#.utf8),
                         [0, 1, 14, 3, 0, 0]),
                        (Row(number: 7, note: "a", patch: .present("x")),
                         Data(#"{"number":7,"note":"a","patch":"x"}"#.utf8),
                         [2, 1, 14, 2, 1, 1, 97, 3, 1, 1, 120, 0]),
                    ]
                    for (value, json, bytes) in samples {
                        try checkModel(value, json: json, bytes: bytes)
                        let decoded = try decoder.decode(Row.self, from: json)
                        try checkModel(decoded, json: json, bytes: bytes)
                    }
                    try checkModel(Row(number: 7, document: .null),
                                   json: Data(#"{"number":7,"document":null}"#.utf8), bytes: [0, 1, 14, 4, 0, 0])

                    precondition((try? decoder.decode(Payload.self, from: absent)) == nil)
                    let payload = try decoder.decode(Payload.self, from: explicitNull)
                    let typeJSON = try JSONValue.parse(JSONEncoder().encode(payload))
                    let typeProjection = try payload.luxoJSONValue()
                    let typeBinary = try binary(payload)
                    precondition(typeJSON == .object(["number": .integer(7), "note": .null]))
                    precondition(typeProjection == .object(["number": .int(7), "note": .null]))
                    precondition(typeBinary == Data([0, 1, 14, 2, 0, 0]))

                    let sealedMissing = Data(#"{"Ready":{"number":7}}"#.utf8)
                    let sealedNull = Data(#"{"Ready":{"number":7,"note":null}}"#.utf8)
                    precondition((try? decoder.decode(Outcome.self, from: sealedMissing)) == nil)
                    let outcome = try decoder.decode(Outcome.self, from: sealedNull)
                    let sealedBinary = try binary(outcome)
                    let sealedJSON = try JSONValue.parse(JSONEncoder().encode(outcome))
                    let expected = try JSONValue.parse(sealedNull)
                    precondition(sealedJSON == expected)
                    precondition(sealedBinary == Data([1, 6, 0, 1, 14, 2, 0, 0]))
                }

                static func checkModel(_ value: any LuxoBinaryEncodable, json: Data, bytes: [UInt8]) throws {
                    let expected = try JSONValue.parse(json)
                    let codable = try JSONValue.parse(JSONEncoder().encode(value))
                    let projection = try JSONValue.parse(value.luxoJSONValue().jsonData())
                    let encoded = try binary(value)
                    precondition(codable == expected && projection == expected)
                    precondition(encoded == Data(bytes))
                }

                static func binary(_ value: any LuxoBinaryEncodable) throws -> Data {
                    var encoder = Encoder()
                    try value.writeLuxo(to: &encoder)
                    return encoder.data
                }
            }
            """#
        }

        private func runGeneratedConsumer(_ sources: [String: String]) throws {
            let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".tmp")
            let directory = root.appendingPathComponent("generated-consumer-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer {
                if directory.deletingLastPathComponent() == root { try? FileManager.default.removeItem(at: directory) }
            }
            for (name, source) in sources {
                try source.write(to: directory.appendingPathComponent(name), atomically: false, encoding: .utf8)
            }
            let objects = try clientObjects()
            XCTAssertFalse(objects.isEmpty)
            let executable = directory.appendingPathComponent("consumer")
            let log = directory.appendingPathComponent("consumer.log")
            try Data().write(to: log)
            let output = try FileHandle(forWritingTo: log)
            defer { try? output.close() }
            let command = Process(); command.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            command.arguments =
                [
                    "swiftc", "-profile-generate", "-parse-as-library", "-swift-version", "6", "-warnings-as-errors",
                    "-I", modules.path,
                ]
                + sources.keys.sorted().map { directory.appendingPathComponent($0).path } + objects + [
                    "-o", executable.path,
                ]
            command.standardOutput = output; command.standardError = output
            try command.run(); command.waitUntilExit()
            guard command.terminationStatus == 0 else {
                return XCTFail(try String(contentsOf: log, encoding: .utf8))
            }
            let consumer = Process(); consumer.executableURL = executable
            consumer.standardOutput = output; consumer.standardError = output
            consumer.environment = ProcessInfo.processInfo.environment.merging([
                "LLVM_PROFILE_FILE": directory.appendingPathComponent("consumer.profraw").path
            ]) { _, value in value }
            try consumer.run(); consumer.waitUntilExit()
            let diagnostics = try String(contentsOf: log, encoding: .utf8)
            XCTAssertEqual(consumer.terminationStatus, 0, diagnostics)
        }
    #endif

    #if os(macOS) || os(Linux)
        func testUnicodeSchemaNamesCompileWithStaticWireTypes() throws {
            let data = Data(
                #"{"models":{"Café":{"name":"Café","usage":"inputOutput","fields":[{"id":1,"name":"café","type":"String"},{"id":2,"name":"状态","type":"Enum","typeName":"État"}]}},"enums":{"État":{"name":"État","values":["PRÊT"]}},"apis":{"café":{"id":1,"name":"café","module":"test","returnType":"Café","params":[{"id":1,"name":"entrée","type":"Model","typeName":"Café"}]},"listé":{"id":2,"name":"listé","module":"test","returnType":"Café","paginated":true,"query":{"filters":[{"field":"𐐀_name","type":"String","operators":["eq"]}],"sorters":["中文2"]}}}}"#
                    .utf8)
            let schema = try JSONDecoder().decode(LuxoSchema.self, from: data)
            let generator = try makeCodegen()
            let sources = [
                "Models.swift": generator.generateModels(schema), "Decoders.swift": generator.generateDecoders(schema),
                "Schema.swift": generator.generateSchema(schema), "Client.swift": generator.generateClient(schema),
                "Queries.swift": try SwiftQueryCodegen.generate(schema),
                "Consumer.swift": """
                import LuxoClient
                func consumeUnicode(_ client: LuxoGeneratedClient) async throws {
                    let input = CaféInput(café: "coffee", 状态: État(rawValue: "PRÊT"))
                    let row = try await client.café(entrée: input, select: "café,状态")
                    let coffee = try row.café.requireValue()
                    precondition(coffee == "coffee")
                    precondition(LuxoQuery_listé.𐐀_name_eq("letter").field == "𐐀_name")
                    precondition(LuxoQuery_listé.中文2_desc().field == "中文2")
                }
                """,
            ]
            let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".tmp")
            let directory = root.appendingPathComponent("unicode-names-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            for (name, source) in sources {
                try source.write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
            }
            let log = directory.appendingPathComponent("typecheck.log")
            XCTAssertTrue(FileManager.default.createFile(atPath: log.path, contents: nil))
            let output = try FileHandle(forWritingTo: log)
            defer { try? output.close() }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments =
                ["swiftc", "-typecheck", "-swift-version", "6", "-warnings-as-errors", "-I", modules.path]
                + sources.keys.sorted().map { directory.appendingPathComponent($0).path }
            process.standardOutput = output
            process.standardError = output
            try process.run()
            process.waitUntilExit()
            let diagnostics = try String(contentsOf: log, encoding: .utf8)
            XCTAssertEqual(process.terminationStatus, 0, diagnostics)
        }
    #endif

    #if os(macOS) || os(Linux)
        func testColumnarBusinessFieldsCannotShadowDecoderLocals() throws {
            let names = [
                "items", "i", "_items", "decoder", "initial", "total", "page", "pageSize", "depth", "depth_", "_i",
            ]
            let fields = names.enumerated().map { index, name in
                LuxoField(
                    id: index + 1, name: name, type: "Int", typeName: nil,
                    nullable: true, isList: name == "items", relation: nil)
            }
            let schema = LuxoSchema(
                models: [
                    "ColumnarCollision": LuxoModel(
                        name: "ColumnarCollision", usage: .output, fields: fields)
                ], apis: [:], enums: nil, types: nil)
            let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".tmp")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let directory = root.appendingPathComponent("columnar-fields-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer {
                if directory.deletingLastPathComponent() == root { try? FileManager.default.removeItem(at: directory) }
            }
            let generator = try makeCodegen()
            let sources = [
                "Models.swift": generator.generateModels(schema),
                "Decoders.swift": generator.generateDecoders(schema),
                "Schema.swift": generator.generateSchema(schema),
            ]
            for (name, source) in sources {
                try source.write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
            }
            let log = directory.appendingPathComponent("typecheck.log")
            XCTAssertTrue(FileManager.default.createFile(atPath: log.path, contents: nil))
            let output = try FileHandle(forWritingTo: log)
            defer { try? output.close() }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments =
                ["swiftc", "-typecheck", "-swift-version", "6", "-warnings-as-errors", "-I", modules.path]
                + sources.keys.sorted().map { directory.appendingPathComponent($0).path }
            process.standardOutput = output
            process.standardError = output
            try process.run()
            process.waitUntilExit()
            let diagnostics = try String(contentsOf: log, encoding: .utf8)
            XCTAssertEqual(process.terminationStatus, 0, diagnostics)
        }
    #endif

    func testBinaryModelDepthPreservesBusinessFieldNamesAndEmptyLists() throws {
        for (names, depth) in [
            ([String](), "depth"), (["depth"], "depth_"),
            (["depth", "_depth", "depth_", "_depth_"], "depth__"),
        ] {
            var fields = names.enumerated().map { index, name in
                LuxoField(
                    id: index + 1, name: name, type: "String", typeName: nil, nullable: true, isList: false,
                    relation: nil)
            }
            fields.append(
                LuxoField(
                    id: 9, name: "child", type: "Model", typeName: "DepthModel", nullable: true, isList: false,
                    relation: nil))
            let schema = LuxoSchema(
                models: ["DepthModel": LuxoModel(name: "DepthModel", usage: .output, fields: fields)],
                apis: [:], enums: nil, types: nil)
            let source = try makeCodegen().generateDecoders(schema)
            XCTAssertTrue(source.contains("guard \(depth) < 64 else"))
            XCTAssertTrue(source.contains("guard decoder.count == 0 || \(depth) < 64 else"))
            XCTAssertTrue(source.contains("try decodeDepthModel(&decoder, depth: \(depth) + 1)"))
            XCTAssertTrue(source.contains("model nesting exceeds 64 levels"))
            for name in names { XCTAssertTrue(source.contains("            \(name): _\(name)")) }
        }
    }

    func testInputHelperAliasesPreserveBusinessTypes() throws {
        let schema = try JSONDecoder().decode(
            LuxoSchema.self,
            from: Data(
                #"{"models":{"User":{"name":"User","usage":"inputOutput","fields":[{"id":1,"name":"id","type":"Int"},{"id":2,"name":"parent","type":"Model","typeName":"User","nullable":true}]},"LuxoUser":{"name":"LuxoUser","usage":"inputOutput","fields":[{"id":1,"name":"id","type":"Int"}]}},"types":{"UserInput":{"name":"UserInput","usage":"output","fields":[{"id":1,"name":"label","type":"String"}]},"LuxoUserInput2":{"name":"LuxoUserInput2","usage":"output","fields":[{"id":1,"name":"label","type":"String"}]}},"apis":{"readUser":{"id":1,"name":"readUser","module":"test","returnType":"User"},"writeUser":{"id":2,"name":"writeUser","module":"test","returnType":"Int","params":[{"id":1,"name":"input","type":"Model","typeName":"User"}]}}}"#
                    .utf8))
        let generator = try makeCodegen()
        let source = generator.generateModels(schema)
        if let directory = ProcessInfo.processInfo.environment["LUXO_INPUT_ALIAS_EVIDENCE"] {
            try source.write(toFile: directory + "/Models.swift", atomically: true, encoding: .utf8)
            try generator.generateClient(schema).write(
                toFile: directory + "/Client.swift", atomically: true, encoding: .utf8)
            try generator.generateDecoders(schema).write(
                toFile: directory + "/Decoders.swift", atomically: true, encoding: .utf8)
            try generator.generateSchema(schema).write(
                toFile: directory + "/Schema.swift", atomically: true, encoding: .utf8)
        }
        XCTAssertTrue(source.contains("public final class LuxoUserInput3:"))
        XCTAssertTrue(source.contains("public struct UserInput:"))
        XCTAssertTrue(source.contains("public struct LuxoUserInput:"))
        XCTAssertTrue(source.contains("public struct LuxoUserInput2:"))
        XCTAssertTrue(source.contains("public let parent: LuxoUserInput3?"))
        XCTAssertTrue(generator.generateClient(schema).contains("input: LuxoUserInput3"))
    }

    func testIntrospectionRedirectPolicyRejectsAllLocations() throws {
        let origin = try XCTUnwrap(URL(string: "https://example.com/schema"))
        let task = URLSession.shared.dataTask(with: origin)
        defer { task.cancel() }
        for status in [301, 302, 303, 307, 308] {
            for location in ["https://example.com/other", "https://other.example/schema"] {
                let request = URLRequest(url: try XCTUnwrap(URL(string: location)))
                let response = try XCTUnwrap(
                    HTTPURLResponse(
                        url: origin, statusCode: status, httpVersion: nil, headerFields: ["Location": location]))
                let completed = expectation(description: "redirect rejected")
                IntrospectionRedirectPolicy.shared.urlSession(
                    .shared, task: task, willPerformHTTPRedirection: response, newRequest: request
                ) { next in
                    XCTAssertNil(next)
                    completed.fulfill()
                }
                wait(for: [completed], timeout: 1)
            }
        }
    }

    func testRealIntrospectionRejectsRedirect() async throws {
        guard let base = ProcessInfo.processInfo.environment["LUXO_CODEGEN_REDIRECT_URL"] else {
            throw XCTSkip("requires isolated introspection redirect fixture")
        }
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".tmp/codegen-redirect-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let generator = try LuxoCodegen(endpoint: base + "/redirect", introspectionKey: "test-secret")
        var failure: Error?
        do { try await generator.generate(outputDir: root.path) } catch { failure = error }
        let (captured, _) = try await URLSession.shared.data(from: XCTUnwrap(URL(string: base + "/captured")))
        XCTAssertEqual(String(decoding: captured, as: UTF8.self), "[]", "key reached redirect target")
        XCTAssertEqual((failure as? LuxoError)?.code, 302)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        let direct = try LuxoCodegen(endpoint: base + "/schema", introspectionKey: "test-secret")
        try await direct.generate(outputDir: root.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("Models.swift").path))
    }

    func testInputEncoderFieldUsesExplicitReceiver() throws {
        let names = ["ScalarInput", "OptionalInput", "SequenceInput"]
        let models = Dictionary(
            uniqueKeysWithValues: names.map { name in
                (
                    name,
                    LuxoModel(
                        name: name, usage: .input,
                        fields: [
                            LuxoField(
                                id: 1, name: "encoder", type: "String", typeName: nil,
                                nullable: name == "OptionalInput", isList: name == "SequenceInput", relation: nil)
                        ])
                )
            })
        let schema = LuxoSchema(models: models, apis: [:], enums: nil, types: nil)
        let source = try makeCodegen().generateModels(schema)
        if let directory = ProcessInfo.processInfo.environment["LUXO_CODEGEN_ENCODER_EVIDENCE"] {
            try source.write(toFile: directory + "/Models.swift", atomically: true, encoding: .utf8)
        }
        XCTAssertTrue(source.contains("self.encoder.utf8.count"))
        XCTAssertTrue(source.contains("self.encoder.map"))
        XCTAssertTrue(source.contains("encoder.writeString(self.encoder)"))
        XCTAssertTrue(source.contains("if let value = self.encoder"))
        XCTAssertTrue(source.contains("for item in self.encoder"))
    }

    func testGeneratedSelectionPlanPreservesTextAndManualOverride() throws {
        let schema = try JSONDecoder().decode(
            LuxoSchema.self,
            from: Data(
                """
                {"models":{},"types":{"Snapshot":{"name":"Snapshot","usage":"output",
                "fields":[{"id":1,"name":"id","type":"Int"}]}},
                "apis":{"read":{"id":1,"name":"read","module":"test","returnType":"Snapshot"}}}
                """.utf8))
        let source = try makeCodegen().generateClient(schema)
        XCTAssertTrue(source.contains("selectionPlan: PreparedSelection? = nil"))
        XCTAssertTrue(source.contains("var selection: String? { values.select ?? values.selectionPlan?.text }"))
        XCTAssertTrue(source.contains("var selectionPlan: PreparedSelection? { values.selectionPlan }"))
        XCTAssertTrue(source.contains("let select = selection"))
        XCTAssertFalse(source.contains("callParams[\"selectionPlan\"]"))
    }

    func testOnlyInlineRecursiveComponentsUseReferenceStorage() throws {
        let payload = Data(
            #"""
            {"models":{},"apis":{},"types":{
              "Leaf":{"name":"Leaf","usage":"inputOutput","fields":[{"id":1,"name":"id","type":"Int"}]},
              "Tree":{"name":"Tree","usage":"inputOutput","fields":[{"id":1,"name":"children","type":"Model","typeName":"Tree","isList":true}]},
              "Node":{"name":"Node","usage":"inputOutput","fields":[{"id":1,"name":"next","type":"Model","typeName":"Node","nullable":true}]},
              "Left":{"name":"Left","usage":"inputOutput","fields":[{"id":1,"name":"right","type":"Model","typeName":"Right","nullable":true}]},
              "Right":{"name":"Right","usage":"inputOutput","fields":[{"id":1,"name":"left","type":"Model","typeName":"Left","nullable":true}]},
              "Owner":{"name":"Owner","usage":"inputOutput","fields":[{"id":1,"name":"node","type":"Model","typeName":"Node"}]},
              "Branch":{"name":"Branch","usage":"inputOutput","fields":[{"id":1,"name":"twig","type":"Model","typeName":"Twig","nullable":true}]},
              "Twig":{"name":"Twig","usage":"inputOutput","fields":[{"id":1,"name":"branches","type":"Model","typeName":"Branch","isList":true}]}
            }}
            """#.utf8)
        let schema = try JSONDecoder().decode(LuxoSchema.self, from: payload)
        let source = try makeCodegen().generateModels(schema)
        for name in ["Node", "Left", "Right"] {
            for suffix in ["", "Input"] {
                XCTAssertTrue(source.contains("public final class \(name)\(suffix):"), name + suffix)
            }
        }
        for name in ["Leaf", "Tree", "Owner", "Branch", "Twig"] {
            for suffix in ["", "Input"] {
                XCTAssertTrue(source.contains("public struct \(name)\(suffix):"), name + suffix)
            }
        }
        if let directory = ProcessInfo.processInfo.environment["LUXO_CODEGEN_RECURSIVE_EVIDENCE"] {
            try source.write(toFile: directory + "/GraphModels.swift", atomically: true, encoding: .utf8)
        }
    }

    func testNullableRootResponsesPreserveSchemaAndGeneratedTypes() throws {
        let generator = try makeCodegen()
        for (name, type) in [("Int", "Int"), ("DateTime", "String"), ("Snapshot", "Snapshot")] {
            for list in [false, true] {
                for stream in [false, true] {
                    let payload = Data(
                        """
                        {"models":{},"types":{"Snapshot":{"name":"Snapshot","usage":"output","fields":[
                        {"id":1,"name":"value","type":"Int"}]}},"apis":{"read":{"id":1,"name":"read",
                        "module":"test","returnType":"\(name)","returnNullable":true,
                        "returnList":\(list),"stream":\(stream)}}}
                        """.utf8)
                    let schema = try JSONDecoder().decode(LuxoSchema.self, from: payload)
                    let encoded = String(decoding: try JSONEncoder().encode(schema), as: UTF8.self)
                    XCTAssertTrue(encoded.contains("\"returnNullable\":true"))
                    let source = generator.generateClient(schema)
                    let result = (list ? "[\(type)]" : type) + "?"
                    XCTAssertTrue(source.contains("throws -> \(result) {"), source)
                    XCTAssertTrue(source.contains("if try isNullRoot(result.data) { return nil }"))
                    XCTAssertTrue(source.contains("offset: 1"))
                    XCTAssertFalse(source.contains("dropFirst"))
                    if stream { XCTAssertTrue(source.contains("LuxoClient.SubscriptionHandler<\(result)>")) }
                }
            }
        }
    }

    func testInternalScopeDoesNotDependOnAPIPrefix() throws {
        let payload = Data(
            #"{"models":{},"apis":{"ping":{"id":1,"name":"ping","module":"test","returnType":"Int","internal":false},"privateOperation":{"id":2,"name":"privateOperation","module":"test","returnType":"Int","internal":true}}}"#
                .utf8)
        let schema = try JSONDecoder().decode(LuxoSchema.self, from: payload)
        let generator = try makeCodegen()
        for source in [generator.generateClient(schema), generator.generateSchema(schema)] {
            XCTAssertTrue(source.contains("ping"))
            XCTAssertFalse(source.contains("privateOperation"))
        }
    }
    func testInternalRPCsAreExcludedFromClientAndTransportSchema() throws {
        let publicAPI = LuxoAPI(
            id: 1, name: "listItems", module: "test", returnType: "Int", returnList: true,
            paginated: false, stream: false, params: [])
        let internalAPI = LuxoAPI(
            id: 2, name: "svc:batchLoad:Item", module: "test", returnType: "Int", returnList: true,
            paginated: false, stream: false, params: [], isInternal: true)
        let schema = LuxoSchema(
            models: [:], apis: [publicAPI.name: publicAPI, internalAPI.name: internalAPI],
            enums: nil, types: nil)
        let generator = try makeCodegen()
        let client = generator.generateClient(schema)
        let transport = generator.generateSchema(schema)
        XCTAssertTrue(client.contains("func listItems("))
        XCTAssertTrue(transport.contains("listItems"))
        XCTAssertFalse(client.contains(internalAPI.name))
        XCTAssertFalse(transport.contains(internalAPI.name))
    }

    func testOutputModelsValidateSelectedStateWithoutRescanningJSONKeys() throws {
        let schema = LuxoSchema(
            models: [
                "Item": LuxoModel(
                    name: "Item", usage: .output,
                    fields: [
                        field(1, "decoder", "Int"), field(2, "container", "String", nullable: true),
                        LuxoField(
                            id: 3, name: "implicit", type: "Boolean", typeName: nil, nullable: nil, isList: nil,
                            relation: nil),
                    ])
            ], apis: [:], enums: nil, types: nil)
        let source = try makeCodegen().generateModels(schema)
        XCTAssertTrue(source.contains("public init(from decoder: Swift.Decoder) throws"))
        XCTAssertTrue(
            source.contains(
                "self.decoder = try container.decode(Selected<Int>.self, forKey: .decoder, selected: &hasSelectedField)"
            ))
        XCTAssertTrue(source.contains("if hasSelectedField { return }"))
        XCTAssertTrue(source.contains("Selected<Bool>.self, forKey: .implicit"))
        XCTAssertTrue(source.contains("LuxoClient.LuxoJSONDecoder.validateEmptyModelProjection(from: decoder)"))
        XCTAssertFalse(source.contains("allKeys"))
        XCTAssertFalse(source.contains(".isSelected"))
        XCTAssertFalse(source.contains("JSONSerialization"))
    }

    func testEmptyOutputStillRequiresAnObjectAndRejectsListItems() throws {
        let schema = LuxoSchema(
            models: ["Empty": LuxoModel(name: "Empty", usage: .output, fields: [])],
            apis: [:], enums: nil, types: nil)
        let source = try makeCodegen().generateModels(schema)
        XCTAssertTrue(source.contains("private enum CodingKeys: CodingKey {}"))
        XCTAssertTrue(source.contains("_ = try decoder.container(keyedBy: CodingKeys.self)"))
        XCTAssertTrue(source.contains("LuxoClient.LuxoJSONDecoder.validateEmptyModelProjection(from: decoder)"))
        XCTAssertTrue(
            try makeCodegen().generateSchema(schema).contains(
                "LUXO_SELECTION_FIELDS_Empty: [String: APISchema.SelectionFieldSchema] = [:]"))
        XCTAssertTrue(try makeCodegen().generateDecoders(schema).contains("for _ in 0..<decoder.count"))
    }

    func testClientDecodesEachPayloadUsingItsTransportMode() throws {
        let call = LuxoAPI(
            id: 1, name: "read", module: "test", returnType: "Int", returnList: false,
            paginated: false, stream: false, params: [])
        let stream = LuxoAPI(
            id: 2, name: "watch", module: "test", returnType: "Int", returnList: false,
            paginated: false, stream: true, params: [])
        let source = try makeCodegen().generateClient(
            LuxoSchema(models: [:], apis: ["read": call, "watch": stream], enums: nil, types: nil))
        XCTAssertFalse(source.contains("binaryEnabled"))
        XCTAssertFalse(source.contains("modeLock"))
        XCTAssertFalse(source.contains("@unchecked Sendable"))
        XCTAssertFalse(source.contains("[weak self]"))
        XCTAssertTrue(source.contains("result.mode == .binary"))
        XCTAssertTrue(source.contains("decoder: Self.decode_watch"))
        XCTAssertTrue(source.contains("decodeLuxoResponse(result.data)"))
        XCTAssertEqual(source.components(separatedBy: "result.mode == .binary").count - 1, 2)
    }

    func testClientRegistersSchemaAtInitializationForBothModes() throws {
        let schema = LuxoSchema(models: [:], apis: [:], enums: nil, types: nil)
        let source = try makeCodegen().generateClient(schema)
        let start = try XCTUnwrap(source.range(of: "public init(transport: Transport) throws {"))
        let end = try XCTUnwrap(source.range(of: "    }", range: start.upperBound..<source.endIndex))
        XCTAssertTrue(source[start.upperBound..<end.lowerBound].contains("try transport.setSchema(LUXO_SCHEMA)"))
        XCTAssertEqual(source.components(separatedBy: "transport.setSchema(LUXO_SCHEMA)").count - 1, 1)
    }

    func testScalarListsOnlyUseTryForThrowingReaders() throws {
        for type in ["Int", "Duration", "Float", "String", "Boolean", "DateTime", "UUID", "Decimal", "Bytes", "JSON"] {
            let api = LuxoAPI(
                id: 1, name: "values", module: "test", returnType: type, returnList: true,
                paginated: false, stream: false, params: [])
            let schema = LuxoSchema(models: [:], apis: ["values": api], enums: nil, types: nil)
            let source = try makeCodegen().generateClient(schema)
            let prefix =
                type == "JSON"
                ? "decoder in try decoder.readArray"
                : type == "DateTime" ? "decoder in decoder.readDateTimeArray" : "decoder in decoder.readArray"
            XCTAssertTrue(source.contains(prefix), "unexpected generated array read for \(type)")
        }
    }

    func testScalarRepliesShareCheckedDecodingAcrossCallsAndStreams() throws {
        for type in [
            "Int", "Duration", "Float", "String", "Boolean", "DateTime", "UUID", "Decimal", "Bytes", "JSON", "Status",
        ] {
            for list in [false, true] {
                for stream in [false, true] {
                    let api = LuxoAPI(
                        id: 1, name: "values", module: "test", returnType: type, returnList: list,
                        paginated: false, stream: stream, params: [])
                    let schema = LuxoSchema(
                        models: [:], apis: ["values": api],
                        enums: ["Status": LuxoEnum(name: "Status", values: ["OPEN", "CLOSED"])], types: nil)
                    let source = try makeCodegen().generateClient(schema)
                    if !stream {
                        XCTAssertTrue(
                            source.contains("transport.call(\"values\", request: _valuesRequest(values: .init()))"))
                    }
                    XCTAssertTrue(source.contains("try decodeLuxoResponse(result"))
                    XCTAssertFalse(source.contains("try? decodeLuxoResponse"))
                    if type == "Status" {
                        XCTAssertTrue(
                            source.contains("Status(rawValue: decoder.readString())")
                        )
                    }
                    if stream {
                        XCTAssertTrue(
                            source.contains(
                                "decoder: Self.decode_values, request: _valuesRequest(values: .init()), observer: observer, handler: handler"
                            ))
                    }
                }
            }
        }
    }

    func testGeneratedResponseBoundaryRejectsDecoderErrorsAndTrailingData() throws {
        let source = try makeCodegen().generateDecoders(LuxoSchema(models: [:], apis: [:], enums: nil, types: nil))
        XCTAssertTrue(source.contains("func decodeLuxoResponse<Value>"))
        XCTAssertTrue(source.contains("if let error = decoder.error"))
        XCTAssertTrue(source.contains("guard decoder.isAtEnd else"))
        XCTAssertTrue(source.contains("if error.name == \"DecodeError\" { throw error }"))
        XCTAssertTrue(source.contains("message: decoder.error ?? error.message, name: \"DecodeError\""))
    }

    func testNestedPayloadsAndScalarArrayCellsUseCompleteBoundaries() throws {
        let child = LuxoTypeDecl(name: "Child", fields: [field(1, "id", "Int")])
        let parent = LuxoModel(
            name: "Parent", usage: .output,
            fields: [
                field(1, "child", "Model", typeName: "Child"),
                field(2, "children", "Model", typeName: "Child", isList: true),
                field(3, "values", "Int", isList: true),
                field(4, "optional", "Model", typeName: "Child", nullable: true),
            ])
        let schema = LuxoSchema(models: ["Parent": parent], apis: [:], enums: nil, types: ["Child": child])
        let source = try makeCodegen().generateDecoders(schema)
        XCTAssertTrue(source.contains("decodeLuxoResponse(decoder.readBytes())"))
        XCTAssertTrue(source.contains("decodeColumnarChild(decoder.readBytes(), depth: depth + 1)"))
        XCTAssertTrue(source.contains("decodeLuxoResponse(d.readBytes())"))
        XCTAssertTrue(source.contains("decodeLuxoResponse(data[i])"))
        XCTAssertTrue(source.contains("guard decoder.isAtEnd else"))
        XCTAssertFalse(source.contains("var d = Decoder(data[i]); return .value"))
    }

    func testClientConstructsTypedScalarAndListParametersDirectly() throws {
        let cases = [
            ("Int", "LuxoValue(value)"), ("Duration", "LuxoValue(value)"),
            ("String", "LuxoValue(value)"), ("Boolean", "LuxoValue(value)"),
            ("DateTime", "LuxoValue(value)"), ("UUID", "LuxoValue(value)"),
            ("Decimal", "LuxoValue(value)"), ("Bytes", "LuxoValue(value)"),
            ("JSON", "try LuxoValue.checkedJSON(value)"), ("Float", "try LuxoValue(finiteFloat: value)"),
            ("Enum", ".string(value.rawValue)"),
        ]
        for (type, expression) in cases {
            for list in [false, true] {
                let param = LuxoParam(
                    id: 1, name: "value", type: type, typeName: type == "Enum" ? "Status" : nil,
                    nullable: false, hasDefault: false, isList: list)
                let api = LuxoAPI(
                    id: 1, name: "echo", module: "test", returnType: "Int", returnList: false,
                    paginated: false, stream: false, params: [param])
                let schema = LuxoSchema(
                    models: [:], apis: ["echo": api],
                    enums: ["Status": LuxoEnum(name: "Status", values: ["OPEN"])], types: nil)
                let source = try makeCodegen().generateClient(schema)
                let expected =
                    list
                    ? ".array(value.map { \(expression.replacingOccurrences(of: "value", with: "$0")) })"
                    : expression
                XCTAssertFalse(source.contains("LuxoValue.encode("), type)
                XCTAssertTrue(source.contains(expected), type)
            }
        }
    }

    func testInputJSONProjectionPreservesNestedAndNullableShape() throws {
        let child = LuxoTypeDecl(
            name: "Child", usage: .input,
            fields: [
                LuxoField(id: 1, name: "id", type: "Int", typeName: nil, nullable: nil, isList: nil, relation: nil)
            ])
        let input = LuxoTypeDecl(
            name: "Input", usage: .input,
            fields: [
                field(1, "child", "Model", typeName: "Child"),
                field(2, "children", "Model", typeName: "Child", isList: true),
                field(3, "note", "String", nullable: true),
            ])
        let schema = LuxoSchema(models: [:], apis: [:], enums: nil, types: ["Input": input, "Child": child])
        let source = try makeCodegen().generateModels(schema)
        for expected in [
            "public func luxoJSONValue() throws -> LuxoValue",
            "values[\"child\"] = .structured(self.child)",
            "values[\"children\"] = .array(self.children.map { .structured($0) })",
            "if let value = self.note { values[\"note\"] = LuxoValue(value) }",
        ] {
            XCTAssertTrue(source.contains(expected), expected)
        }
        XCTAssertFalse(source.contains("JSONEncoder"))
    }

    func testInputProjectionResolvesNamedTypesAndEmptyInputs() throws {
        let role = LuxoEnum(name: "Role", values: ["OPEN"])
        let model = LuxoModel(name: "ModelInput", usage: .input, fields: [])
        let empty = LuxoTypeDecl(name: "EmptyInput", usage: .input, fields: [])
        let outer = LuxoTypeDecl(
            name: "Outer", usage: .input,
            fields: [
                field(1, "role", "Role"), field(2, "model", "ModelInput"),
                field(3, "values", "EmptyInput", isList: true),
            ])
        let schema = LuxoSchema(
            models: ["ModelInput": model], apis: [:], enums: ["Role": role],
            types: ["EmptyInput": empty, "Outer": outer])
        let source = try makeCodegen().generateModels(schema)
        for expected in [
            "return .object([:])", "values[\"role\"] = .string(self.role.rawValue)",
            "values[\"model\"] = .structured(self.model)",
            "values[\"values\"] = .array(self.values.map { .structured($0) })",
        ] {
            XCTAssertTrue(source.contains(expected), expected)
        }
    }

    func testSchemaUsesIntrospectionIDsAndReturnFields() throws {
        let payload = LuxoModel(
            name: "Payload",
            fields: [
                LuxoField(
                    id: 4,
                    name: "data",
                    type: "Bytes",
                    typeName: nil,
                    nullable: false,
                    isList: false,
                    relation: false
                )
            ]
        )
        let api = LuxoAPI(
            id: 7,
            name: "upload",
            module: "file",
            returnType: "Payload",
            returnList: false,
            paginated: false,
            stream: false,
            params: [
                LuxoParam(
                    id: 9, name: "blob", type: "Bytes", typeName: nil, nullable: false, hasDefault: false, isList: false
                )
            ]
        )
        let schema = LuxoSchema(
            models: ["Payload": payload],
            apis: ["upload": api],
            enums: nil,
            types: nil
        )

        let codegen = try makeCodegen()
        let source = codegen.generateSchema(schema)

        XCTAssertTrue(source.contains("fieldID: 9"))
        XCTAssertTrue(
            source.contains("\"data\": .init(fieldID: 4, type: \"Bytes\", isList: false, nullable: false)")
        )
        XCTAssertTrue(source.contains("fields: LUXO_SELECTION_FIELDS_Payload"))
        XCTAssertFalse(source.contains("LUXO_SELECTION_TYPES[\"Payload\"]!"))
    }

    func testClientDecodesRawScalarWithoutTLVFieldPrefix() throws {
        let api = LuxoAPI(
            id: 1,
            name: "countUsers",
            module: "user",
            returnType: "Int",
            returnList: false,
            paginated: false,
            stream: false,
            params: nil
        )
        let schema = LuxoSchema(
            models: [:],
            apis: ["countUsers": api],
            enums: nil,
            types: nil
        )

        let codegen = try makeCodegen()
        let source = codegen.generateClient(schema)

        XCTAssertTrue(source.contains("decodeLuxoResponse(result.data) { decoder in Int(decoder.readSvarint()) }"))
        XCTAssertFalse(source.contains("decoder.nextField()"))
    }

    func testClientUsesColumnarAndPaginatedStructuredDecoders() throws {
        let payload = LuxoModel(
            name: "Payload",
            fields: [
                LuxoField(
                    id: 1, name: "id", type: "Int", typeName: nil, nullable: false, isList: false, relation: false),
                LuxoField(
                    id: 2, name: "metadata", type: "JSON", typeName: nil, nullable: false, isList: false,
                    relation: false),
            ]
        )
        let list = LuxoAPI(
            id: 2, name: "listPayloads", module: "file", returnType: "Payload", returnList: true, paginated: false,
            stream: false, params: nil)
        let page = LuxoAPI(
            id: 3, name: "listPayloadPage", module: "file", returnType: "Payload", returnList: true, paginated: true,
            stream: false,
            params: [
                LuxoParam(
                    id: 7, name: "page", type: "Int", typeName: nil, nullable: false, hasDefault: true, isList: false),
                LuxoParam(
                    id: 9, name: "pageSize", type: "Int", typeName: nil, nullable: false, hasDefault: true,
                    isList: false),
            ], query: .init(filters: [.init(field: "id", type: "Int", operators: ["eq"])], sorters: ["id"]))
        let schema = LuxoSchema(
            models: ["Payload": payload], apis: ["listPayloads": list, "listPayloadPage": page], enums: nil, types: nil)
        let codegen = try makeCodegen()

        let decoders = codegen.generateDecoders(schema)
        let client = codegen.generateClient(schema)

        XCTAssertTrue(decoders.contains("decodeColumnarPayload(_ data: Data) throws -> [Payload]"))
        XCTAssertTrue(decoders.contains("decodePaginatedPayload(_ data: Data) throws -> Page<Payload>"))
        XCTAssertTrue(decoders.contains("readColumnBytes()"))
        XCTAssertTrue(client.contains("return try decodeColumnarPayload(result.data)"))
        XCTAssertTrue(client.contains("return try decodePaginatedPayload(result.data)"))
        XCTAssertTrue(client.contains("async throws -> Page<Payload>"))
        XCTAssertTrue(client.contains("filters: [LuxoFilter]? = nil, sorters: [LuxoSorter]? = nil"))
        XCTAssertTrue(client.contains("callParams[\"$filters\"] = .array(filters.map(\\.transportValue))"))
        XCTAssertTrue(client.contains("callParams[\"$sorters\"] = .array(sorters.map(\\.transportValue))"))
    }

    func testClientKeepsStructuredParamsStronglyTypedAndUsesNativeBinaryEncoding() throws {
        let input = LuxoTypeDecl(
            name: "CreateInput",
            fields: [
                LuxoField(
                    id: 1, name: "name", type: "String", typeName: nil, nullable: false, isList: false, relation: false)
            ]
        )
        let api = LuxoAPI(
            id: 4,
            name: "createPayload",
            module: "file",
            returnType: "Payload",
            returnList: false,
            paginated: false,
            stream: false,
            params: [
                LuxoParam(
                    id: 1, name: "input", type: "Model", typeName: "CreateInput", nullable: false, hasDefault: false,
                    isList: false)
            ]
        )
        let payload = LuxoModel(name: "Payload", fields: [])
        let schema = LuxoSchema(
            models: ["Payload": payload], apis: ["createPayload": api], enums: nil, types: ["CreateInput": input])
        let codegen = try makeCodegen()
        let source = codegen.generateClient(schema)
        let models = codegen.generateModels(schema)
        let generatedSchema = codegen.generateSchema(schema)

        XCTAssertTrue(source.contains("input: CreateInput"))
        XCTAssertTrue(source.contains("callParams[\"input\"] = .structured(input)"))
        XCTAssertTrue(source.contains("input: CreateInput, select: String? = nil"))
        XCTAssertTrue(source.contains("callParams[\"$select\"] = .string(select)"))
        XCTAssertTrue(models.contains("public struct CreateInput: Codable, Sendable, LuxoBinaryEncodable"))
        XCTAssertTrue(models.contains("public func writeLuxo(to encoder: inout Encoder) throws"))
        XCTAssertTrue(models.contains("encoder.writeString(name)"))
        XCTAssertTrue(
            generatedSchema.contains(
                "type: \"Model\", typeName: \"CreateInput\", isList: false, nullable: false"
            )
        )
    }

    func testStructuredInputGeneratesNestedListsNullableValuesAndArenaLength() throws {
        let role = LuxoEnum(name: "Role", values: ["ADMIN", "USER"])
        let child = LuxoTypeDecl(
            name: "ChildInput",
            fields: [field(1, "label", "String")]
        )
        let input = LuxoTypeDecl(
            name: "CreateInput",
            fields: [
                field(1, "name", "String"),
                field(2, "role", "Enum", typeName: "Role"),
                field(3, "child", "Model", typeName: "ChildInput"),
                field(4, "tags", "String", isList: true),
                field(5, "note", "String", nullable: true),
            ]
        )
        let api = LuxoAPI(
            id: 1, name: "create", module: "test", returnType: "Boolean", returnList: false, paginated: false,
            stream: false,
            params: [
                LuxoParam(
                    id: 1, name: "input", type: "Model", typeName: "CreateInput", nullable: false,
                    hasDefault: false, isList: false)
            ]
        )
        let schema = LuxoSchema(
            models: [:], apis: ["create": api], enums: ["Role": role],
            types: ["CreateInput": input, "ChildInput": child]
        )

        let source = try makeCodegen().generateModels(schema)
        for expected in [
            "encoder.writeVarint(UInt64(name.utf8.count + role.rawValue.utf8.count + (note.map { $0.utf8.count } ?? 0)))",
            "encoder.writeString(role.rawValue)",
            "try child.writeLuxo(to: &encoder, depth: depth + 1)",
            "try encoder.writeArrayHeader(tags.count)",
            "for item in tags",
            "encoder.writeBool(false)",
            "encoder.writeBool(true)",
        ] {
            XCTAssertTrue(source.contains(expected), "missing \(expected):\n\(source)")
        }
    }

    func testStructuredParamListsAndOptionalStatesStayNative() throws {
        let input = LuxoTypeDecl(name: "Input", fields: [field(1, "name", "String")])
        let api = LuxoAPI(
            id: 1, name: "write", module: "test", returnType: "Boolean", returnList: false, paginated: false,
            stream: false,
            params: [
                LuxoParam(
                    id: 1, name: "inputs", type: "Model", typeName: "Input", nullable: false, hasDefault: false,
                    isList: true),
                LuxoParam(
                    id: 2, name: "optional", type: "Model", typeName: "Input", nullable: true, hasDefault: false,
                    isList: false),
                LuxoParam(
                    id: 3, name: "defaulted", type: "Model", typeName: "Input", nullable: false, hasDefault: true,
                    isList: false),
                LuxoParam(
                    id: 4, name: "patch", type: "Model", typeName: "Input", nullable: true, hasDefault: true,
                    isList: false),
            ]
        )
        let schema = LuxoSchema(models: [:], apis: ["write": api], enums: nil, types: ["Input": input])
        let source = try makeCodegen().generateClient(schema)

        for expected in [
            "callParams[\"inputs\"] = .array(inputs.map { .structured($0) })",
            "if let optional { callParams[\"optional\"] = .structured(optional) }",
            "if let defaulted { callParams[\"defaulted\"] = .structured(defaulted) }",
            "case .present(let value):",
            "if let value { callParams[\"patch\"] = .structured(value) }",
        ] {
            XCTAssertTrue(source.contains(expected), "missing \(expected):\n\(source)")
        }
    }

    func testUnsupportedStructuredFieldGeneratesExplicitError() throws {
        let input = LuxoTypeDecl(name: "Input", fields: [field(1, "value", "Unsupported")])
        let api = LuxoAPI(
            id: 1, name: "write", module: "test", returnType: "Boolean", returnList: false, paginated: false,
            stream: false,
            params: [
                LuxoParam(
                    id: 1, name: "input", type: "Model", typeName: "Input", nullable: false, hasDefault: false,
                    isList: false)
            ]
        )
        let schema = LuxoSchema(models: [:], apis: ["write": api], enums: nil, types: ["Input": input])
        let source = try makeCodegen().generateModels(schema)

        XCTAssertTrue(
            source.contains("throw LuxoError(code: 0, message: \"unsupported binary field type: Unsupported\""))
    }

    func testClientDistinguishesRequiredNullFromAbsentPatchValue() throws {
        let api = LuxoAPI(
            id: 5,
            name: "updatePayload",
            module: "file",
            returnType: "Payload",
            returnList: false,
            paginated: false,
            stream: false,
            params: [
                LuxoParam(
                    id: 1, name: "id", type: "Int", typeName: nil, nullable: false, hasDefault: false, isList: false),
                LuxoParam(
                    id: 2, name: "note", type: "String", typeName: nil, nullable: true, hasDefault: false, isList: false
                ),
                LuxoParam(
                    id: 3, name: "caption", type: "String", typeName: nil, nullable: true, hasDefault: true,
                    isList: false),
            ]
        )
        let schema = LuxoSchema(models: [:], apis: ["updatePayload": api], enums: nil, types: nil)
        let source = try makeCodegen().generateClient(schema)

        XCTAssertTrue(source.contains("note: String?"))
        XCTAssertFalse(source.contains("note: String? = nil"))
        XCTAssertTrue(source.contains("caption: LuxoOptional<String> = .absent"))
        XCTAssertTrue(source.contains("case .present(let value):"))
        XCTAssertTrue(source.contains("callParams[\"caption\"] = LuxoValue(value)"))
        XCTAssertTrue(source.contains("callParams[\"caption\"] = .null"))
    }

    func testClientGeneratesTypedStreamSubscription() throws {
        let event = LuxoTypeDecl(
            name: "OrderEvent",
            fields: [
                LuxoField(
                    id: 1, name: "id", type: "Int", typeName: nil, nullable: false, isList: false, relation: false)
            ]
        )
        let api = LuxoAPI(
            id: 6,
            name: "watchOrders",
            module: "order",
            returnType: "OrderEvent",
            returnList: false,
            paginated: false,
            stream: true,
            params: [
                LuxoParam(
                    id: 1, name: "status", type: "String", typeName: nil, nullable: false, hasDefault: false,
                    isList: false)
            ]
        )
        let schema = LuxoSchema(models: [:], apis: ["watchOrders": api], enums: nil, types: ["OrderEvent": event])
        let source = try makeCodegen().generateClient(schema)

        XCTAssertTrue(
            source.contains(
                "public func subscribeWatchOrders(status: String, select: String? = nil, selectionPlan: PreparedSelection? = nil, observer: StreamObserver? = nil, handler: @escaping LuxoClient.SubscriptionHandler<OrderEvent>) async throws -> (@Sendable () -> Swift.Void)"
            ))
        XCTAssertTrue(
            source.contains(
                "try await transport.subscribe(\"watchOrders\", decoder: Self.decode_watchOrders, request: _watchOrdersRequest(values: .init(status: status, select: select, selectionPlan: selectionPlan)), observer: observer, handler: handler)"
            ))
        XCTAssertTrue(
            source.contains("private static func decode_watchOrders(_ result: TransportPayload) throws -> OrderEvent"))
        XCTAssertTrue(
            source.contains("try decodeLuxoResponse(result.data) { decoder in try decodeOrderEvent(&decoder) }"))
        XCTAssertFalse(source.contains("guard let decoded = try?"))
        XCTAssertFalse(source.contains("public func watchOrders("))
    }

    func testCodegenRejectsInvalidEndpoint() {
        XCTAssertThrowsError(try LuxoCodegen(endpoint: "not a URL", introspectionKey: "test"))
        XCTAssertThrowsError(try LuxoCodegen(endpoint: "ws://example.com", introspectionKey: "test"))
    }

    func testGenerateFetchesSchemaAndWritesCompletePackageFiles() async throws {
        let schema = LuxoSchema(
            models: [
                "User": LuxoModel(
                    name: "User",
                    fields: [
                        LuxoField(
                            id: 1,
                            name: "id",
                            type: "Int",
                            typeName: nil,
                            nullable: false,
                            isList: false,
                            relation: false
                        )
                    ])
            ],
            apis: [
                "getUser": LuxoAPI(
                    id: 1,
                    name: "getUser",
                    module: "user",
                    returnType: "User",
                    returnList: false,
                    paginated: false,
                    stream: false,
                    params: nil
                )
            ],
            enums: nil,
            types: nil
        )
        let payload = try JSONEncoder().encode(schema)
        let codegen = try LuxoCodegen(
            endpoint: "https://example.com/luvia",
            introspectionKey: "secret"
        ) { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Introspection-Key"), "secret")
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(
                try XCTUnwrap(request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
                    .queryItems?.first?.name, "$schema")
            XCTAssertNil(request.httpBody)
            let response = try XCTUnwrap(
                HTTPURLResponse(
                    url: try XCTUnwrap(request.url),
                    statusCode: 200,
                    httpVersion: "HTTP/2",
                    headerFields: nil
                ))
            return (payload, response)
        }
        let output = ".tmp/codegen-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: ".tmp", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: output) }

        try await codegen.generate(outputDir: output)

        for file in ["Models.swift", "Decoders.swift", "Schema.swift", "Client.swift", "LuxoSelection.json"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: "\(output)/\(file)"))
        }
        let models = try String(contentsOfFile: "\(output)/Models.swift", encoding: .utf8)
        XCTAssertTrue(models.contains("public let id: Selected<Int>"))
    }

    func testGenerateRejectsHTTPFailureBeforeWritingFiles() async throws {
        let output = ".tmp/codegen-http-failure-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: output) }
        let codegen = try LuxoCodegen(
            endpoint: "https://example.com/luvia",
            introspectionKey: "secret"
        ) { request in
            let response = try XCTUnwrap(
                HTTPURLResponse(
                    url: try XCTUnwrap(request.url),
                    statusCode: 503,
                    httpVersion: "HTTP/2",
                    headerFields: nil
                ))
            return (Data(), response)
        }

        do {
            try await codegen.generate(outputDir: output)
            XCTFail("expected introspection failure")
        } catch let error as LuxoError {
            XCTAssertEqual(error.code, 503)
            XCTAssertEqual(error.name, "IntrospectionError")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output))
    }

    func testGeneratedDecodersPropagateMalformedPayloadsWithoutCrashing() throws {
        let status = LuxoEnum(name: "Status", values: ["OPEN", "CLOSED"])
        let child = LuxoTypeDecl(
            name: "Child",
            fields: [field(1, "name", "String")]
        )
        let record = LuxoModel(
            name: "Record",
            fields: [
                field(1, "status", "Enum", typeName: "Status"),
                field(2, "child", "JSON", typeName: "Child", relation: true),
            ]
        )
        let schema = LuxoSchema(
            models: ["Record": record],
            apis: [:],
            enums: ["Status": status],
            types: ["Child": child]
        )

        let source = try makeCodegen().generateDecoders(schema)

        XCTAssertTrue(source.contains("func decodeRecord(_ decoder: inout Decoder) throws -> Record"))
        XCTAssertTrue(source.contains("throw LuxoError"))
        XCTAssertFalse(source.contains("fatalError"))
        XCTAssertFalse(source.contains("rawValue: decoder.readString())!"))
    }

    func testModelsSeparateStrictInputsFromSelectedOutputs() throws {
        let profile = LuxoTypeDecl(
            name: "Profile",
            usage: .unused,
            fields: [
                field(1, "name", "String"),
                field(2, "bio", "String", nullable: true),
            ]
        )
        let api = LuxoAPI(
            id: 1,
            name: "updateProfile",
            module: "profile",
            returnType: "Profile",
            returnList: false,
            paginated: false,
            stream: false,
            params: [
                LuxoParam(
                    id: 1, name: "profile", type: "Model", typeName: "Profile", nullable: false, hasDefault: false,
                    isList: false)
            ]
        )
        let schema = LuxoSchema(models: [:], apis: ["updateProfile": api], enums: nil, types: ["Profile": profile])
        let codegen = try makeCodegen()

        let models = codegen.generateModels(schema)
        let client = codegen.generateClient(schema)

        XCTAssertTrue(models.contains("public let name: Selected<String>"))
        XCTAssertTrue(models.contains("public let bio: Selected<String?>"))
        XCTAssertTrue(models.contains("public struct ProfileInput: Codable, Sendable"))
        XCTAssertTrue(models.contains("public let name: String"))
        XCTAssertTrue(models.contains("public let bio: String?"))
        XCTAssertTrue(client.contains("profile: ProfileInput"))
        XCTAssertTrue(client.contains("async throws -> Profile"))
    }

    private func field(
        _ id: Int,
        _ name: String,
        _ type: String,
        typeName: String? = nil,
        nullable: Bool = false,
        isList: Bool = false,
        relation: Bool = false
    ) -> LuxoField {
        LuxoField(
            id: id,
            name: name,
            type: type,
            typeName: typeName,
            nullable: nullable,
            isList: isList,
            relation: relation
        )
    }

    func testNullableArraysKeepOuterMarkersSeparateFromColumnCells() throws {
        let model = LuxoModel(
            name: "ArrayRecord",
            fields: [
                field(1, "values", "Int", nullable: true, isList: true),
                field(2, "metadata", "JSON", nullable: true, isList: true),
                field(3, "statuses", "Enum", typeName: "Status", nullable: true, isList: true),
                field(4, "children", "Model", typeName: "ArrayRecord", nullable: true, isList: true),
            ])
        let schema = LuxoSchema(
            models: ["ArrayRecord": model], apis: [:],
            enums: ["Status": LuxoEnum(name: "Status", values: ["OPEN"])], types: nil)
        let source = try makeCodegen().generateDecoders(schema)
        XCTAssertTrue(source.contains("Selected<[Int]?> = .unselected"))
        XCTAssertTrue(
            source.contains(".value(decoder.readBool() ? decoder.readArray { d in Int(d.readSvarint()) } : nil)"))
        XCTAssertTrue(source.contains("var _values: [Data?]?\n"))
        XCTAssertTrue(source.contains("_values = decoder.readColumnBytesPtr()"))
        XCTAssertTrue(
            source.contains("values[i].map { data in try decodeLuxoResponse(data) { decoder in decoder.readArray"))
        XCTAssertFalse(source.contains("decodeLuxoResponse(data) { decoder in decoder.readBool()"))
        XCTAssertTrue(source.contains("values[i].map { try decodeColumnarArrayRecord($0, depth: depth + 1) }"))
    }

    private func makeCodegen() throws -> LuxoCodegen {
        try LuxoCodegen(endpoint: "http://localhost", introspectionKey: "test")
    }
}
