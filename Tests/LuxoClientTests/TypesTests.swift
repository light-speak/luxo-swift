import XCTest
@testable import LuxoClient

final class TypesTests: XCTestCase {
    func testCompilerRelationKeyChangeSurvivesSchemaRoundTrip() throws {
        let fixture = try XCTUnwrap(
            Bundle.module.url(forResource: "GoRelationSchema", withExtension: "json", subdirectory: "Fixtures"))
        let original = try String(contentsOf: fixture, encoding: .utf8)
        let changed = original.replacingOccurrences(of: #""localKey":"teamId""#, with: #""localKey":"otherTeamId""#)
        XCTAssertNotEqual(original, changed)
        let decoder = JSONDecoder()
        let base = try decoder.decode(LuxoSchema.self, from: Data(original.utf8))
        let updated = try decoder.decode(LuxoSchema.self, from: Data(changed.utf8))
        let account = try XCTUnwrap(base.models["Account"])
        let memberships = try XCTUnwrap(account.fields.first { $0.name == "memberships" })
        XCTAssertEqual(account.module, "club")
        XCTAssertEqual(account.viaPaths?["teams"]?.collection, "memberships")
        XCTAssertEqual(account.viaPaths?["teams"]?.member, "team")
        XCTAssertEqual(memberships.relationKind, .hasMany)
        XCTAssertEqual(memberships.localKey, "id")
        XCTAssertEqual(memberships.remoteKey, "accountId")
        XCTAssertEqual(memberships.targetModule, "club")
        XCTAssertNil(memberships.foreignKey)
        XCTAssertEqual(base.models["Membership"]?.fields.first { $0.name == "team" }?.localKey, "teamId")
        XCTAssertEqual(updated.models["Membership"]?.fields.first { $0.name == "team" }?.localKey, "otherTeamId")
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let roundTrip = try encoder.encode(base)
        let updatedRoundTrip = try encoder.encode(updated)
        try assertSameSchemaJSON(roundTrip, Data(original.utf8))
        try assertSameSchemaJSON(updatedRoundTrip, Data(changed.utf8))
        XCTAssertNotEqual(roundTrip, updatedRoundTrip)
        XCTAssertEqual(
            String(decoding: roundTrip, as: UTF8.self).replacingOccurrences(
                of: #""localKey":"teamId""#, with: #""localKey":"otherTeamId""#),
            String(decoding: updatedRoundTrip, as: UTF8.self))

        let generator = try LuxoCodegen(endpoint: "http://localhost:4000/luvia", introspectionKey: "test")
        XCTAssertEqual(generator.generateSchema(base), generator.generateSchema(updated))
        XCTAssertEqual(generator.generateModels(base), generator.generateModels(updated))
        XCTAssertEqual(generator.generateDecoders(base), generator.generateDecoders(updated))
        XCTAssertEqual(generator.generateClient(base), generator.generateClient(updated))
        XCTAssertEqual(
            try generator.generateSelectionManifest(base, module: "Generated"),
            try generator.generateSelectionManifest(updated, module: "Generated"))
    }

    func testCompletePublicSchemaMetadataRoundTrip() throws {
        let raw = #"""
            {
              "models": {
                "Account": {
                  "name": "Account", "module": "accounts", "usage": "output",
                  "description": "Account information", "directives": ["noTime"],
                  "fields": [
                    {"id": 1, "name": "id", "type": "Int", "typeName": "Int",
                     "primaryKey": true, "description": "Account number", "directives": ["id"]},
                    {"id": 2, "name": "memberCount", "type": "Int", "computed": true,
                     "description": "Active members", "directives": ["select"]},
                    {"id": 3, "name": "firstMember", "type": "Model", "typeName": "Member", "relation": true,
                     "relationKind": "hasOne", "localKey": "id", "remoteKey": "accountId", "targetModule": "members",
                     "module": "extension", "foreignKey": "accountId", "description": "First member", "directives": ["by"]},
                    {"id": 4, "name": "status", "type": "Enum", "typeName": "Status", "hasDefault": true}
                  ],
                  "computedSources": {"memberCount": {"model": "Member", "module": "members"}}
                }
              },
              "types": {
                "Search": {
                  "name": "Search", "module": "accounts", "usage": "input",
                  "description": "Search options", "directives": ["doc"],
                  "fields": [{"id": 1, "name": "name", "type": "String", "nullable": true, "description": "Optional name"}]
                }
              },
              "enums": {
                "Status": {"name": "Status", "module": "accounts", "values": ["ACTIVE", "CLOSED"], "description": "Account status"}
              },
              "sealeds": {
                "Outcome": {
                  "name": "Outcome", "module": "accounts", "usage": "inputOutput", "description": "Search result",
                  "variants": [
                    {"id": 1, "name": "Found", "description": "Matched accounts", "fields": [
                      {"id": 1, "name": "items", "type": "Model", "typeName": "Account", "isList": true,
                       "nullable": true, "hasDefault": true, "description": "Selected accounts"}
                    ]},
                    {"id": 2, "name": "Empty", "fields": []}
                  ]
                }
              },
              "apis": {
                "read": {
                  "id": 1, "name": "read", "module": "accounts", "internal": false,
                  "returnType": "Account", "returnList": true, "returnNullable": true, "paginated": true,
                  "defaultPageSize": 25, "deprecated": true, "deprecatedReason": "Use search instead",
                  "description": "Read accounts", "directives": ["page", "deprecated"],
                  "params": [{"id": 1, "name": "filter", "type": "Model", "typeName": "Search", "description": "Search input"}],
                  "query": {"filters": [{"field": "id", "type": "Int", "operators": ["eq", "gte"]}], "sorters": ["id"]}
                },
                "watch": {"id": 2, "name": "watch", "module": "accounts", "internal": false, "stream": true}
              }
            }
            """#
        let data = Data(raw.utf8)
        let schema = try JSONDecoder().decode(LuxoSchema.self, from: data)
        try assertSameSchemaJSON(JSONEncoder().encode(schema), data)
        let account = try XCTUnwrap(schema.models["Account"])
        XCTAssertEqual(account.fields[0].primaryKey, true)
        XCTAssertEqual(account.fields[0].description, "Account number")
        XCTAssertEqual(account.fields[0].directives, ["id"])
        XCTAssertEqual(account.fields[1].computed, true)
        XCTAssertEqual(account.fields[2].description, "First member")
        XCTAssertEqual(account.fields[2].directives, ["by"])
        XCTAssertNil(account.fields[3].description)
        XCTAssertNil(account.fields[3].directives)
        XCTAssertEqual(schema.apis["read"]?.defaultPageSize, 25)
        XCTAssertEqual(schema.apis["read"]?.deprecated, true)
        XCTAssertEqual(schema.apis["read"]?.deprecatedReason, "Use search instead")

        let fixtures = ["GenericMonomorphic", "GoSealedSchema"]
        for fixture in fixtures {
            let url = try XCTUnwrap(
                Bundle.module.url(forResource: fixture, withExtension: "json", subdirectory: "Fixtures"))
            let goSchema = try Data(contentsOf: url)
            let decoded = try JSONDecoder().decode(LuxoSchema.self, from: goSchema)
            try assertSameSchemaJSON(JSONEncoder().encode(decoded), goSchema)
        }
    }

    func testProgrammaticSchemaMetadataConstructors() throws {
        let empty = LuxoSealedVariant(id: 2, name: "Empty", fields: [])
        try assertSameSchemaJSON(JSONEncoder().encode(empty), Data(#"{"id":2,"name":"Empty","fields":[]}"#.utf8))
        let source = LuxoComputedSource(model: "Member", module: "members")
        try assertSameSchemaJSON(JSONEncoder().encode(source), Data(#"{"model":"Member","module":"members"}"#.utf8))
    }

    private func assertSameSchemaJSON(
        _ actual: Data, _ expected: Data, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        func canonical(_ data: Data) throws -> String {
            let object = try JSONSerialization.jsonObject(with: data)
            return String(
                decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
        }
        XCTAssertEqual(try canonical(actual), try canonical(expected), file: file, line: line)
    }

    func testPublicFieldMetadataRejectsMalformedValues() {
        let members = [
            ("computed", #""true""#),
            ("primaryKey", "0"),
            ("description", "false"),
            ("directives", #"["id",true]"#),
        ]
        for (name, value) in members {
            let input = #"{"id":1,"name":"id","type":"Int","\#(name)":\#(value)}"#
            XCTAssertThrowsError(try JSONDecoder().decode(LuxoField.self, from: Data(input.utf8)), name)
        }
    }

    func testRelationSchemaPreservesModuleAndFederatedKeys() throws {
        let decoder = JSONDecoder()
        let raw = #"""
            {"name":"Account","module":"accounts","fields":[
              {"id":1,"name":"profile","type":"Model","typeName":"Profile","relation":true,"relationKind":"hasOne",
               "localKey":"id","remoteKey":"accountId","targetModule":"profiles","module":"extensions","foreignKey":"accountId"},
              {"id":2,"name":"displayName","type":"String","module":"extensions"},
              {"id":3,"name":"username","type":"String","module":null,"foreignKey":null,"localKey":null,"remoteKey":null,"targetModule":null},
              {"id":4,"name":"suffix","type":"String","module":""}
            ]}
            """#
        let model = try decoder.decode(LuxoModel.self, from: Data(raw.utf8))
        XCTAssertEqual(model.fields[0].typeName, "Profile")
        XCTAssertEqual(model.fields[0].foreignKey, "accountId")
        XCTAssertEqual(model.fields[1].module, "extensions")
        XCTAssertNil(model.fields[2].module)
        let data = try JSONEncoder().encode(model)
        let actual = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(actual["module"] as? String, "accounts")
        let fields = try XCTUnwrap(actual["fields"] as? [[String: Any]])
        let keys = ["localKey", "remoteKey", "targetModule", "module", "foreignKey"]
        XCTAssertEqual(
            keys.map { fields[0][$0] as? String }, ["id", "accountId", "profiles", "extensions", "accountId"])
        XCTAssertEqual(fields[0]["relationKind"] as? String, "hasOne")
        XCTAssertEqual(fields[1]["module"] as? String, "extensions")
        XCTAssertTrue(keys.allSatisfy { fields[2][$0] == nil })
        XCTAssertEqual(fields[3]["module"] as? String, "")

        let plain = try decoder.decode(LuxoModel.self, from: Data(#"{"name":"Plain","fields":[],"module":null}"#.utf8))
        let plainObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(plain)) as? [String: Any])
        XCTAssertNil(plainObject["module"])
    }

    func testEachRelationMetadataKeyCanAppearIndependently() throws {
        for type in ["Model", "Int", "Sealed"] {
            for key in ["localKey", "remoteKey", "targetModule", "module", "foreignKey"] {
                let input = #"{"id":3,"name":"value","type":"\#(type)","\#(key)":"catalog"}"#
                let field = try JSONDecoder().decode(LuxoField.self, from: Data(input.utf8))
                let data = try JSONEncoder().encode(field)
                let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                XCTAssertEqual(object[key] as? String, "catalog", "\(type).\(key)")
                XCTAssertEqual(object.count, 4)
            }
        }
    }

    func testFieldMetadataIsScopedToItsOwnObject() throws {
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let nested = #"""
            "types":{"Search":{"name":"Search","fields":[
              {"name":"team","type":"Int","id":1,"extra":{"localKey":"nested","module":"nested"}}
            ]}}
            """#
        let fields = [
            #""localKey":"teamId","module":"clubs","id":1,"name":"team","type":"Model""#,
            #""id":1,"name":"team","type":"Model","module":"clubs","localKey":"teamId""#,
        ]
        var output: [Data] = []
        for field in fields {
            let model = #""models":{"League":{"name":"League","fields":[{\#(field)}]}}"#
            for declarations in ["\(nested),\(model)", "\(model),\(nested)"] {
                let input = Data(#"{\#(declarations),"apis":{}}"#.utf8)
                let schema = try decoder.decode(LuxoSchema.self, from: input)
                XCTAssertEqual(schema.models["League"]?.fields.first?.localKey, "teamId")
                XCTAssertEqual(schema.models["League"]?.fields.first?.module, "clubs")
                XCTAssertNil(schema.types?["Search"]?.fields.first?.localKey)
                XCTAssertNil(schema.types?["Search"]?.fields.first?.module)
                output.append(try encoder.encode(schema))
            }
        }
        XCTAssertEqual(Set(output).count, 1)
    }

    func testRelationSchemaRejectsNonStringJoinMetadata() {
        let decoder = JSONDecoder()
        for key in ["localKey", "remoteKey", "targetModule", "module", "foreignKey"] {
            let input = #"{"id":3,"name":"team","type":"Model","\#(key)":false}"#
            XCTAssertThrowsError(try decoder.decode(LuxoField.self, from: Data(input.utf8)), key)
        }
        let model = #"{"name":"Account","fields":[],"module":false}"#
        XCTAssertThrowsError(try decoder.decode(LuxoModel.self, from: Data(model.utf8)))
    }

    func testViaMetadataSurvivesSchemaRoundTrip() throws {
        let input = """
            {"models":{"Account":{"name":"Account","fields":[
              {"id":1,"name":"id","type":"Int"},
              {"id":2,"name":"links","type":"Model","relation":true,"relationKind":"hasMany"},
              {"id":3,"name":"teams","type":"Model","relation":true,"relationKind":"via"}
            ],"viaPaths":{"teams":{"collection":"links","member":"team"}}}},"apis":{}}
            """
        let decoder = JSONDecoder()
        let schema = try decoder.decode(LuxoSchema.self, from: Data(input.utf8))
        let copy = try decoder.decode(LuxoSchema.self, from: JSONEncoder().encode(schema))
        let model = try XCTUnwrap(copy.models["Account"])
        XCTAssertNil(model.fields[0].relationKind)
        XCTAssertEqual(model.fields[1].relationKind, .hasMany)
        XCTAssertEqual(model.fields[2].relationKind, .via)
        let path = try XCTUnwrap(model.viaPaths?["teams"])
        XCTAssertEqual(path.collection, "links")
        XCTAssertEqual(path.member, "team")
    }

    func testRelationMetadataCanBeConstructedWithoutOtherAnnotations() throws {
        let field = LuxoField(
            id: 3, name: "teams", type: "Model", typeName: "Team", nullable: false, isList: true, relation: true,
            relationKind: .via)
        let model = LuxoModel(
            name: "Account", fields: [field], viaPaths: ["teams": LuxoViaPath(collection: "links", member: "team")])
        XCTAssertEqual(model.fields.first?.relationKind, .via)
        XCTAssertEqual(model.viaPaths?["teams"]?.member, "team")
        let direct = LuxoModel(name: "Account", fields: [])
        XCTAssertNil(direct.viaPaths)
        for kind in ["hasOne", "belongsTo"] {
            let data = try JSONEncoder().encode(kind)
            XCTAssertEqual(try JSONDecoder().decode(LuxoRelationKind.self, from: data).rawValue, kind)
        }
    }

    func testRelationSchemaRejectsMalformedMetadata() {
        let field = #"{"id":3,"name":"teams","type":"Model","relationKind":"indirect"}"#
        XCTAssertThrowsError(try JSONDecoder().decode(LuxoField.self, from: Data(field.utf8)))
        let model = #"{"name":"Account","fields":[],"viaPaths":{"teams":{"collection":"links"}}}"#
        XCTAssertThrowsError(try JSONDecoder().decode(LuxoModel.self, from: Data(model.utf8)))
    }

    func testSchemaEnumValuesRejectNonStringMembers() throws {
        for value in ["null", "false", "true", "0", "7", "[]", "{}"] {
            XCTAssertThrowsError(
                try JSONDecoder().decode(LuxoEnum.self, from: Data(#"{"name":"State","values":[\#(value)]}"#.utf8)))
        }
        let valid = try JSONDecoder().decode(
            LuxoEnum.self, from: Data(#"{"name":"State","values":["READY","0"]}"#.utf8))
        XCTAssertEqual(valid.values, ["READY", "0"])
    }

    func testSchemaMemberStringsRejectMalformedValues() {
        for target in ["model", "type", "param"] {
            func document(_ field: String) -> Data {
                let body: String
                switch target {
                case "model":
                    body = #"{"models":{"Payload":{"name":"Payload","fields":[\#(field)]}},"apis":{}}"#
                case "type":
                    body = #"{"models":{},"types":{"Input":{"name":"Input","fields":[\#(field)]}},"apis":{}}"#
                default:
                    body = #"{"models":{},"apis":{"read":{"id":1,"name":"read","module":"test","params":[\#(field)]}}}"#
                }
                return Data(body.utf8)
            }
            XCTAssertNoThrow(
                try JSONDecoder().decode(LuxoSchema.self, from: document(#"{"id":1,"name":"value","type":"String"}"#)))
            for member in ["name", "type", "typeName"] {
                let values =
                    member == "typeName"
                    ? ["false", "true", "0", "7", "[]", "{}"]
                    : ["missing", "null", "false", "true", "0", "7", "[]", "{}"]
                for value in values {
                    var properties = [#""id":1"#]
                    if member != "name" { properties.append(#""name":"value""#) }
                    if member != "type" { properties.append(#""type":"String""#) }
                    if value != "missing" { properties.append(#""\#(member)":\#(value)"#) }
                    let field = "{\(properties.joined(separator: ","))}"
                    XCTAssertThrowsError(
                        try JSONDecoder().decode(LuxoSchema.self, from: document(field)), "\(target).\(member)=\(value)"
                    )
                }
            }
            XCTAssertNoThrow(
                try JSONDecoder().decode(
                    LuxoSchema.self, from: document(#"{"id":1,"name":"value","type":"String","typeName":null}"#)))
        }
    }

    func testSchemaFlagsRejectNonBooleanMetadata() {
        let groups: [(flags: [String], decode: (Data) throws -> Void)] = [
            (
                ["internal", "returnList", "returnNullable", "paginated", "stream"],
                {
                    _ = try JSONDecoder().decode(LuxoAPI.self, from: $0)
                }
            ),
            (
                ["nullable", "isList", "relation", "hasDefault"],
                {
                    _ = try JSONDecoder().decode(LuxoField.self, from: $0)
                }
            ),
            (
                ["nullable", "isList", "hasDefault"],
                {
                    _ = try JSONDecoder().decode(LuxoParam.self, from: $0)
                }
            ),
        ]
        for group in groups {
            for flag in group.flags {
                for value in ["true", "false", #""true""#, #""false""#, "0", "1", "[]", "{}"] {
                    let json =
                        "{\"id\":1,\"name\":\"value\",\"type\":\"String\",\"module\":\"test\",\"\(flag)\":\(value)}"
                    if value == "true" || value == "false" {
                        XCTAssertNoThrow(try group.decode(Data(json.utf8)), "\(flag)=\(value)")
                    } else {
                        XCTAssertThrowsError(try group.decode(Data(json.utf8)), "\(flag)=\(value)")
                    }
                }
            }
        }
    }

    func testComputedSourceMetadataRoundTrips() throws {
        let input = #"""
            {"name":"User","fields":[{"id":1,"name":"postCount","type":"Int"}],
            "computedSources":{"postCount":{"model":"Post","module":"blog"},"localCount":{"model":"Local"}}}
            """#
        let model = try JSONDecoder().decode(LuxoModel.self, from: Data(input.utf8))
        XCTAssertEqual(model.computedSources?["postCount"]?.model, "Post")
        XCTAssertEqual(model.computedSources?["postCount"]?.module, "blog")
        XCTAssertNil(model.computedSources?["localCount"]?.module)
        XCTAssertEqual(model.fields.first?.type, "Int")
        let roundTrip = try JSONDecoder().decode(LuxoModel.self, from: JSONEncoder().encode(model))
        XCTAssertEqual(roundTrip.computedSources?["postCount"]?.model, "Post")
        let plain = try JSONDecoder().decode(LuxoModel.self, from: Data(#"{"name":"Plain","fields":[]}"#.utf8))
        XCTAssertNil(plain.computedSources)
    }

    func testJSONValueKeepsIntegersOnTheExactIntegerPath() throws {
        for source in ["0", "1", "42", "9007199254740991"] {
            let value = try JSONValue.parse(Data(source.utf8))
            guard case .integer(let number) = value else { return XCTFail("expected exact integer") }
            XCTAssertEqual(number, Int64(source))
        }
    }

    func testJSONValueNumericEqualityNeverRoundsAnInteger() throws {
        XCTAssertEqual(JSONValue.integer(42), .number(42))
        XCTAssertEqual(JSONValue.number(42), .integer(42))
        XCTAssertEqual(JSONValue.integer(0), .number(-0.0))
        XCTAssertNotEqual(JSONValue.integer(1), .number(1.5))
        XCTAssertNotEqual(JSONValue.integer(Int64.max), .number(Double(Int64.max)))
        XCTAssertNotEqual(JSONValue.integer(9_007_199_254_740_993), .number(9_007_199_254_740_992))
        XCTAssertNotEqual(JSONValue.integer(0), .bool(false))
        XCTAssertEqual(JSONValue.array([.integer(42)]), .array([.number(42)]))
        XCTAssertEqual(JSONValue.object(["n": .number(42)]), .object(["n": .integer(42)]))
    }

    func testJSONValuePreservesNegativeZero() throws {
        for literal in ["-0", "-0.0", "-0e0"] {
            let value = try JSONValue.parse(Data(literal.utf8))
            guard case .rawNumber(let number) = value else { return XCTFail("negative zero must retain its token") }
            XCTAssertEqual(number.literal, literal)
            XCTAssertEqual(try number.toDouble().bitPattern, (-0.0).bitPattern)
        }
    }

    func testJSONValuePreservesFullWidthIntegers() throws {
        for value in [Int64.min, -9_007_199_254_740_993, -1, 0, 1, 9_007_199_254_740_993, Int64.max] {
            let source = Data("{\"value\":\(value)}".utf8)
            let parsed = try LuxoJSONDecoder().decode(JSONValue.self, from: source)
            let result = try JSONEncoder().encode(parsed)
            XCTAssertEqual(try JSONDecoder().decode([String: Int64].self, from: result)["value"], value)
            XCTAssertEqual(try LuxoValue(parsed).jsonData(), source)
        }
    }

    private struct ProjectedInput: LuxoBinaryEncodable {
        let count: Int64

        func writeLuxo(to encoder: inout Encoder) throws {
            encoder.writeSvarint(count)
        }

        func luxoJSONValue() throws -> LuxoValue {
            .object(["count": .int(count)])
        }

        func encode(to encoder: Swift.Encoder) throws {
            throw LuxoError(code: 0, message: "intermediate serialization must not run", name: "TestError")
        }
    }

    func testStructuredInputUsesTypedProjectionWithoutIntermediateSerialization() throws {
        for count in [Int64.min, 9_007_199_254_740_993, Int64.max] {
            let value = LuxoValue.structured(ProjectedInput(count: count))
            XCTAssertEqual(try value.jsonData(), Data("{\"count\":\(count)}".utf8))
            XCTAssertEqual(value, .structured(ProjectedInput(count: count)))
        }
    }

    func testFiniteFloatConversionPreservesValuesAndRejectsNonFiniteInputs() throws {
        for value in [-Double.greatestFiniteMagnitude, -0.0, 0.0, 1.0, 1.5, Double.leastNonzeroMagnitude] {
            let converted = try LuxoValue(finiteFloat: value)
            guard case .float(let number) = converted else { return XCTFail("expected Float") }
            XCTAssertEqual(number.bitPattern, value.bitPattern)
            let encoded = try converted.jsonData()
            let decoded = try LuxoJSONDecoder().decode(Double.self, from: encoded)
            XCTAssertEqual(decoded.bitPattern, value.bitPattern)
        }
        for value in [Double.nan, .infinity, -.infinity] {
            XCTAssertThrowsError(try LuxoValue(finiteFloat: value)) { error in
                XCTAssertEqual((error as? LuxoError)?.name, "EncodingError")
            }
        }
    }

    private struct EncodedInput: Codable, Sendable {
        let count: Int64
        let ratio: Double
        let enabled: Bool
        let names: [String]
    }

    private struct BinaryInput: Codable, Sendable, LuxoBinaryEncodable {
        let name: String

        func writeLuxo(to encoder: inout Encoder) throws {
            encoder.writeVarint(UInt64(name.utf8.count))
            encoder.writeVarint(1)
            encoder.writeString(name)
            encoder.writeEnd()
        }
    }

    private struct SelectedRecord: Codable {
        let name: Selected<String>
        let note: Selected<String?>
    }

    func testSelectedDistinguishesMissingNullAndValueDuringCodableRoundTrip() throws {
        let decoded = try JSONDecoder().decode(
            SelectedRecord.self,
            from: Data(#"{"note":null}"#.utf8)
        )

        if case .unselected = decoded.name {} else { XCTFail("name should be unselected") }
        if case .value(nil) = decoded.note {} else { XCTFail("note should be selected null") }

        let encoded = try JSONEncoder().encode(decoded)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNil(object["name"])
        XCTAssertTrue(object["note"] is NSNull)
    }

    func testSelectedRequireValueRejectsUnselectedAndPreservesNull() throws {
        XCTAssertThrowsError(try Selected<Int>.unselected.requireValue())
        XCTAssertNil(try Selected<Int?>.value(nil).requireValue())
        XCTAssertEqual(try Selected.value(42).requireValue(), 42)
    }

    func testJSONValueRoundTripsEveryCase() throws {
        let value = JSONValue.object([
            "array": .array([.null, .bool(true), .integer(42), .rawNumber(try JSONNumber("1.5")), .string("luxo")]),
            "object": .object(["enabled": .bool(false)]),
        ])

        let data = try LuxoJSONEncoder().encode(value)

        XCTAssertEqual(try LuxoJSONDecoder().decode(JSONValue.self, from: data), value)
    }

    func testLuxoValueIsSendableAndPreservesWireTypes() throws {
        let value = LuxoValue.object([
            "null": .null,
            "bool": .bool(true),
            "int": .int(9_007_199_254_740_993),
            "float": .float(1.5),
            "string": .string("luxo"),
            "bytes": .bytes(Data([0, 1, 2])),
            "array": .array([.int(1), .string("two")]),
        ])

        func requireSendable<T: Sendable>(_: T) {}
        requireSendable(value)
        let wireValue = try LuxoValue.decodeJSONData(value.jsonData())
        XCTAssertEqual(
            wireValue,
            .object([
                "null": .null,
                "bool": .bool(true),
                "int": .int(9_007_199_254_740_993),
                "float": .jsonNumber(try JSONNumber("1.5")),
                "string": .string("luxo"),
                "bytes": .string("AAEC"),
                "array": .array([.int(1), .string("two")]),
            ])
        )
    }

    func testLuxoValueEncodesStructuredInputsWithoutLosingIntegers() throws {
        let value = try LuxoValue.encode(
            EncodedInput(count: 9_007_199_254_740_993, ratio: 1.25, enabled: true, names: ["a", "b"])
        )

        XCTAssertEqual(
            value,
            .object([
                "count": .int(9_007_199_254_740_993),
                "ratio": .float(1.25),
                "enabled": .bool(true),
                "names": .array([.string("a"), .string("b")]),
            ])
        )
    }

    func testLuxoValuePreservesUnsignedJSONWithoutExpandingSchemaInt() throws {
        let schema = APISchema(id: 1, params: [.init(fieldID: 1, name: "value", type: "Int")])
        for value in [UInt64(Int64.max) + 1, UInt64.max] {
            let encoded = try LuxoValue.encode(value)
            XCTAssertEqual(try encoded.jsonData(), Data(String(value).utf8))
            XCTAssertEqual(try LuxoValue.encode(["values": [value]]).jsonData(), Data("{\"values\":[\(value)]}".utf8))
            XCTAssertThrowsError(
                try LuxoJSONRequest.encode(api: "echo", params: ["value": encoded], plan: schema.jsonParameters))
            XCTAssertThrowsError(try LuxoBinaryProtocol.encodeRequest(schema: schema, params: ["value": encoded]))
        }
    }

    func testLuxoValuePreservesSignedBoundariesAndValidUnsignedInputs() throws {
        for value in [Int64.min, -1, 0, 1, 9_007_199_254_740_993, Int64.max] {
            XCTAssertEqual(try LuxoValue.encode(value), .int(value))
            XCTAssertEqual(try LuxoValue.decodeJSONData(LuxoValue.int(value).jsonData()), .int(value))
        }
        for value in [UInt64(0), 1, UInt64(Int64.max)] {
            XCTAssertEqual(try LuxoValue.encode(value), .int(Int64(value)))
        }
        XCTAssertEqual(try LuxoValue.encode(true), .bool(true))
        XCTAssertEqual(try LuxoValue.encode(false), .bool(false))
        XCTAssertEqual(try LuxoValue.encode(1.5), .float(1.5))
    }

    func testStructuredLuxoValueDefersToJSONUntilJSONTransportNeedsIt() throws {
        let value = LuxoValue.structured(BinaryInput(name: "Luxo"))
        XCTAssertEqual(
            try LuxoValue.decodeJSONData(value.jsonData()),
            .object(["name": .string("Luxo")])
        )
        XCTAssertEqual(value, .structured(BinaryInput(name: "Luxo")))
        XCTAssertNotEqual(value, .structured(BinaryInput(name: "Other")))
        XCTAssertNotEqual(value, .string("Luxo"))
    }

    func testPageCanBeConstructedAndDecoded() throws {
        let page = Page(items: [1, 2], total: 5, page: 1, pageSize: 2)
        XCTAssertEqual(page.items, [1, 2])
        XCTAssertEqual(page.total, 5)
        XCTAssertEqual(page.page, 1)
        XCTAssertEqual(page.pageSize, 2)

        let decoded = try JSONDecoder().decode(
            Page<Int>.self,
            from: Data(#"{"items":[3],"total":1,"page":2,"pageSize":10}"#.utf8)
        )
        XCTAssertEqual(decoded.items, [3])
        XCTAssertEqual(decoded.total, 1)
        XCTAssertEqual(decoded.page, 2)
        XCTAssertEqual(decoded.pageSize, 10)
    }

    func testCursorDecodesOptionalCursor() throws {
        let decoder = JSONDecoder()
        let next = try decoder.decode(
            Cursor<String>.self,
            from: Data(#"{"items":["a"],"nextCursor":"cursor-2","hasMore":true}"#.utf8)
        )
        XCTAssertEqual(next.items, ["a"])
        XCTAssertEqual(next.nextCursor, "cursor-2")
        XCTAssertTrue(next.hasMore)

        let end = try decoder.decode(
            Cursor<String>.self,
            from: Data(#"{"items":[],"nextCursor":null,"hasMore":false}"#.utf8)
        )
        XCTAssertNil(end.nextCursor)
        XCTAssertFalse(end.hasMore)
    }
}
