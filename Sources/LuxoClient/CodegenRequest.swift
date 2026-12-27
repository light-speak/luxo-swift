import Foundation

enum SwiftRequestCodegen {
    static func selectionFactory(api: String, method: String) -> String {
        """
            public static func prepareSelection_\(method)(_ text: String) throws -> PreparedSelection {
                guard let schema = LUXO_SCHEMA["\(api)"] else {
                    throw LuxoError(code: 0, message: "Missing generated selection schema", name: "ConfigError")
                }
                return try PreparedSelection(text, schema: schema)
            }

        """
    }

    typealias Field = (name: String, type: String)

    // These fragments depend only on the two capabilities. Share their text
    // across methods without adding any work to the generated client.
    struct QueryControls: Sendable {
        let parameters: String
        let arguments: String
        let stored: String
        let properties: String
        let bindings: String
        let json: String

        private static let filter: Field = ("filters", "[LuxoFilter]?")
        private static let sorter: Field = ("sorters", "[LuxoSorter]?")
        private static let filters = QueryControls([filter])
        private static let sorters = QueryControls([sorter])
        private static let both = QueryControls([filter, sorter])

        static func forAPI(_ api: LuxoAPI) -> Self? {
            let canFilter = api.query?.filters?.isEmpty == false
            let canSort = api.query?.sorters?.isEmpty == false
            if canFilter { return canSort ? both : filters }
            return canSort ? sorters : nil
        }

        private init(_ fields: [Field]) {
            parameters = fields.map { "\($0.name): \($0.type) = nil" }.joined(separator: ", ")
            arguments = fields.map { "\($0.name): \($0.name)" }.joined(separator: ", ")
            stored = fields.map { "        let \($0.name): \($0.type)\n" }.joined()
            properties = fields.map { "    var \($0.name): \($0.type) { values.\($0.name) }\n" }.joined()
            bindings = fields.map { "        let \($0.name) = values.\($0.name)\n" }.joined()
            json = fields.map {
                "        if let \($0.name) { callParams[\"$\($0.name)\"] = .array(\($0.name).map(\\.transportValue)) }\n"
            }.joined()
        }
    }

    static func optional(_ api: LuxoAPI, _ param: LuxoParam) -> Bool {
        param.hasDefault == true || (api.paginated == true && (param.name == "page" || param.name == "pageSize"))
    }

    // Resolve the method, initializer and stored fields in the same order.
    static func signature(
        _ api: LuxoAPI, selection: Bool, controls: QueryControls?, type: (LuxoParam) -> String
    ) -> (fields: [Field], parameters: String, invocation: String) {
        var fields: [Field] = []
        fields.reserveCapacity((api.params?.count ?? 0) + (selection ? 2 : 0))
        var parameters = ""
        var invocation = "_\(api.name)Request(values: .init("
        func append(_ field: Field, defaultValue: String) {
            if !fields.isEmpty {
                parameters += ", "
                invocation += ", "
            }
            fields.append(field)
            parameters += "\(field.name): \(field.type)" + defaultValue
            invocation += "\(field.name): \(field.name)"
        }
        for param in api.params ?? [] {
            let base = type(param)
            if param.nullable == true && param.hasDefault == true {
                append((param.name, "LuxoOptional<\(base)>"), defaultValue: " = .absent")
            } else {
                let hasDefault = optional(api, param)
                let value = base + (param.nullable == true || hasDefault ? "?" : "")
                append((param.name, value), defaultValue: hasDefault ? " = nil" : "")
            }
        }
        if selection {
            append(("select", "String?"), defaultValue: " = nil")
            append(("selectionPlan", "PreparedSelection?"), defaultValue: " = nil")
        }
        if let controls {
            if !fields.isEmpty {
                parameters += ", "
                invocation += ", "
            }
            parameters += controls.parameters
            invocation += controls.arguments
        }
        invocation += "))"
        return (fields, parameters, invocation)
    }

    static func generate(
        _ api: LuxoAPI, selection: Bool, controls: QueryControls?, stored: [Field],
        jsonSetup: String, scalar: (LuxoField, String) -> String
    ) -> String {
        var out = "\nprivate struct _\(api.name)Request: GeneratedRequest {\n    struct Values: Sendable {\n"
        for (name, type) in stored { out += "        let \(name): \(type)\n" }
        if let controls { out += controls.stored }
        out += "    }\n    let values: Values\n    var apiID: Int { \(api.id) }\n"
        if selection {
            out += "    var selection: String? { values.select ?? values.selectionPlan?.text }\n"
            out += "    var selectionPlan: PreparedSelection? { values.selectionPlan }\n"
        }
        if let controls { out += controls.properties }
        out += "    func toJSONParameters() throws -> [String: LuxoValue] {\n"
        for (name, type) in stored where name != "selectionPlan" {
            let value = selection && name == "select" ? "selection" : "values.\(name)"
            let annotation =
                api.params?.contains(where: { $0.name == name && $0.type == "Sealed" }) == true
                ? ": " + type : ""
            out += "        let \(name)\(annotation) = \(value)\n"
        }
        if let controls { out += controls.bindings }
        out += jsonSetup
        if let controls { out += controls.json }
        out += "        return \(jsonSetup.isEmpty ? "[:]" : "callParams")\n    }\n"
        out += "    func writeParameters(to encoder: inout Encoder) throws {\n"
        for param in api.params ?? [] {
            let explicitType = param.type == "Sealed" ? stored.first(where: { $0.0 == param.name })?.1 : nil
            out += writeParameter(api, param, explicitType: explicitType, scalar: scalar)
        }
        return out + "    }\n}\n"
    }

    private static func writeParameter(
        _ api: LuxoAPI, _ param: LuxoParam, explicitType: String?,
        scalar: (LuxoField, String) -> String
    ) -> String {
        let tri = param.nullable == true && param.hasDefault == true
        var out = "        do {\n"
        if tri {
            out += "        if case .present(let value) = values.\(param.name) {\n"
        } else if optional(api, param) {
            out += "        if let value = values.\(param.name) {\n"
        } else {
            out += "        let value\(explicitType.map { ": " + $0 } ?? "") = values.\(param.name)\n"
        }
        out += "        encoder.writeVarint(\(param.id))\n"
        let unwrap = param.nullable == true && (tri || !optional(api, param))
        if unwrap {
            let nonNull = param.type == "JSON" && param.isList != true ? ", value != .null" : ""
            out += "        if let value\(nonNull) {\n"
        }
        if param.nullable == true { out += "        encoder.writeBool(true)\n" }
        let field = LuxoField(
            id: param.id, name: param.name, type: param.type, typeName: param.typeName,
            nullable: false, isList: false, relation: false)
        if param.isList == true {
            out += "        try encoder.writeArrayHeader(value.count)\n        for item in value {\n"
        }
        let value = param.isList == true ? "item" : "value"
        out +=
            param.type == "Model"
            ? "        try encoder.writeDelimited { encoder in try \(value).writeLuxo(to: &encoder) }\n"
            : scalar(field, value)
        if param.isList == true { out += "        }\n" }
        if unwrap { out += "        } else { encoder.writeBool(false) }\n" }
        if optional(api, param) { out += "        }\n" }
        return out + "        }\n"
    }
}
