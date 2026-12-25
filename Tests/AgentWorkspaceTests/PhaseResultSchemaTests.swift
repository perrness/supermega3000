import Foundation
import Testing

@testable import AgentWorkspace

struct PhaseResultSchemaTests {
    private static func parses(_ data: Data) -> Bool { (try? PhaseJSON.parse(data)) != nil }

    // The answers match the contract's own validator at the pinned commit.
    @Test(arguments: [
        ("\u{FEFF}{}", false), (#"{"a":1,"a":2}"#, false), (#"{"a":1,"\u0061":2}"#, false),
        ("{\"\u{E9}\":1,\"e\u{301}\":2}", true), ("[1,]", false), ("{,}", false), (#"{"a":1,}"#, false),
        ("[NaN]", false), ("[Infinity]", false), ("[1e999]", false), ("[-1e999]", false), ("[1e-999]", true),
        (#"["\ud800"]"#, false), (#"["\udc00"]"#, false), (#"["\ud800\n"]"#, false), (#"["\ud800\ud800"]"#, false),
        (#"["\ud83d\ude00"]"#, true), (#"["\uD83D\uDE00\/\b\f\n\r\t\"\\"]"#, true), ("[\"\t\"]", false),
        ("[\"\u{7F}\"]", true), ("[01]", false), ("[-]", false), ("[-01]", false), ("[+1]", false), ("[1.]", false),
        ("[.5]", false), ("[1e]", false), ("[1E+2,0.5e-1,-0]", true), (" \t\r\n{} \n", true), ("\u{0C}{}", false),
        ("\u{A0}{}", false), ("```json\n{}\n```", false), ("{} {}", false), (#"["\u0000"]"#, true), ("{}\0", false),
        (#"["\x"]"#, false), (#"["\u+123"]"#, false), (#"["\u12"]"#, false), ("{}//", false), ("1", true),
        (" \n", false), ("", false), ("[tru]", false), ("[truee]", false), ("[true,false,null]", true),
        ("[1", false), ("{\"a\"", false), ("\"a", false), ("\"\\", false), ("{1:2}", false), ("[1 2]", false),
        ("Done. {}", false),
    ])
    func readsJSONAsStrictlyAsTheContract(text: String, accepted: Bool) {
        #expect(Self.parses(Data(text.utf8)) == accepted)
    }

    @Test(arguments: [
        Data([0xFF, 0xFE]) + "{}".data(using: .utf16LittleEndian)!,
        Data([0x5B, 0x22, 0xFF, 0x22, 0x5D]), Data([0x5B, 0x22, 0xC0, 0xAF, 0x22, 0x5D]),
        Data([0x5B, 0x22, 0xED, 0xA0, 0x80, 0x22, 0x5D]),
    ])
    func refusesOtherEncodings(data: Data) {
        #expect(!Self.parses(data))
    }

    @Test func decodesEscapesAndKeepsFieldOrder() throws {
        let value = try PhaseJSON.parse(Data(#"{"b":"\ud83d\ude00\u00e9","a":[1.0,-2]}"#.utf8))
        #expect(
            value
                == .object([
                    .init(name: Array("b".utf8), value: .string(Array("😀\u{E9}".utf8))),
                    .init(name: Array("a".utf8), value: .array([.number(1), .number(-2)])),
                ]))
    }

    // The app takes its locale from the system region, and strtod then stops at a dot in many of them.
    @Test func readsNumbersTheSameInEveryLocale() throws {
        let locale = try #require(newlocale(LC_NUMERIC_MASK, "nb_NO.UTF-8", nil))
        let previous = uselocale(locale)
        defer {
            uselocale(previous)
            freelocale(locale)
        }
        try #require(strtod("1.5", nil) == 1)
        try #require(strtod("1,5", nil) == 1.5)

        #expect(
            try PhaseJSON.parse(Data("[1.5,-0.25,1.0,2.5e1]".utf8)) == .array([1.5, -0.25, 1, 25].map { .number($0) }))
        #expect(!Self.parses(Data("[1,5e]".utf8)))
        let valid = String(decoding: try PhaseContractFixture.payload("plan/completed.result.json").data, as: UTF8.self)
        let text = valid.replacingOccurrences(of: #""version": 1,"#, with: #""version": 1.5,"#)
        #expect(text != valid)
        let contract = try PhaseContract.load()
        let problem = #expect(throws: PhaseResultProblem.self) { try contract.check(.init(Data(text.utf8))) }
        #expect(problem?.kind == .schemaViolation)
        #expect(problem?.at == "result.version")
    }

    // The Python validator reads integers of up to 4,300 digits.
    @Test func differsFromThePythonValidatorForIntegersBeyondDoubleRange() {
        #expect(Self.parses(Data("[\(String(repeating: "1", count: 300))]".utf8)))
        #expect(!Self.parses(Data("[\(String(repeating: "1", count: 400))]".utf8)))
    }

    // The Python validator stops at its recursion limit instead.
    @Test func differsFromThePythonValidatorBeyond128Levels() {
        func nested(_ depth: Int) -> Data {
            Data((String(repeating: "[", count: depth) + String(repeating: "]", count: depth)).utf8)
        }
        #expect(Self.parses(nested(128)))
        #expect(!Self.parses(nested(129)))
        #expect(!Self.parses(nested(100_000)))
        #expect(!Self.parses(Data(String(repeating: #"{"a":"#, count: 129).utf8)))
    }

    private static let schema = #"""
        {
          "$schema": "s", "$id": "i", "title": "t", "description": "d", "type": "object",
          "additionalProperties": false, "required": ["name", "count"],
          "properties": {
            "name": {"type": "string", "minLength": 2, "enum": ["ab", "é", "x"]},
            "count": {"type": ["integer", "null"], "minimum": 1},
            "list": {"type": "array", "minItems": 1, "items": {"$ref": "#/$defs/item"}},
            "open": {"type": "object"},
            "choice": {"anyOf": [{"$ref": "#/$defs/item"}, {"type": "null"}]}
          },
          "$defs": {"item": {"type": "object", "required": ["id"], "properties": {"id": {"type": "string"}}}}
        }
        """#

    @Test(arguments: [
        (#"{"name":"ab","count":1.0,"list":[{"id":""}],"open":{"any":1},"choice":null}"#, nil),
        (#"{"count":null,"name":"ab"}"#, nil),
        ("[]", "result Expected object."),
        ("{}", "result.name Required field is missing."),
        (#"{"zzz":1,"name":"q"}"#, "result.count Required field is missing."),
        (#"{"zzz":1,"name":"q","count":0}"#, "result.zzz Unknown field."),
        (#"{"count":0,"zzz":1,"name":"q"}"#, "result.count Must be at least 1."),
        (#"{"name":"q","count":1}"#, "result.name Expected “ab”, “é”, “x”."),
        // One scalar, and spelled differently from the allowed value.
        (#"{"name":"e\u0301","count":1}"#, "result.name Expected “ab”, “é”, “x”."),
        (#"{"name":"é","count":1}"#, "result.name Needs 2 characters."),
        (#"{"name":"ab","count":true}"#, "result.count Expected integer or null."),
        (#"{"name":"ab","count":1.5}"#, "result.count Expected integer or null."),
        (#"{"name":"ab","count":1,"list":[]}"#, "result.list Needs at least 1 item(s)."),
        (#"{"name":"ab","count":1,"list":[{"id":"a"},{}]}"#, "result.list[1].id Required field is missing."),
        (#"{"name":"ab","count":1,"choice":{"id":1}}"#, "result.choice.id Expected string."),
        (#"{"name":"ab","count":1,"choice":1}"#, "result.choice Expected object."),
        (#"{"name":"ab","count":1,"a\nb\u202e":1}"#, "result.a\u{FFFD}b\u{FFFD} Unknown field."),
    ])
    func reportsTheFirstProblem(json: String, expected: String?) throws {
        let schema = try PhaseResultSchema(Data(Self.schema.utf8))
        let mismatch = schema.mismatch(in: try PhaseJSON.parse(Data(json.utf8)), at: "result")
        #expect(mismatch.map { "\($0.at) \($0.message)" } == expected)
    }

    @Test func shortensUnknownFieldNames() throws {
        let schema = try PhaseResultSchema(Data(#"{"additionalProperties":false}"#.utf8))
        let name = String(repeating: "é", count: 5000)
        let mismatch = schema.mismatch(in: try PhaseJSON.parse(Data(#"{"\#(name)":1}"#.utf8)), at: "result")
        #expect(mismatch?.at == "result." + name.prefix(64) + "…")
    }

    @Test(arguments: [
        "[]", "{", #"{"type":"boolean"}"#, #"{"type":[]}"#, #"{"pattern":"a"}"#, #"{"maxLength":1}"#,
        #"{"properties":{"a":{"const":1}}}"#, #"{"items":{"format":"date"}}"#, #"{"anyOf":[{"not":{}}]}"#,
        #"{"$defs":{"a":{"oneOf":[]}}}"#, #"{"additionalProperties":true}"#, #"{"additionalProperties":{}}"#,
        ##"{"$ref":"#/$defs/a"}"##, ##"{"$ref":"other.json"}"##, #"{"minLength":-1}"#, #"{"enum":[[]]}"#,
        ##"{"$defs":{"a":{}},"items":{"$ref":"#/$defs/a","type":"string"}}"##, #"{"type":"string","type":"null"}"#,
    ])
    func refusesASchemaItCannotFullyCheck(schema: String) {
        #expect(throws: WorkflowError.self) { try PhaseResultSchema(Data(schema.utf8)) }
    }
}
