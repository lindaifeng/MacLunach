import Foundation
import JavaScriptCore
import Testing
@testable import ParserToolsFeature

@Test func jsonCanBeFormattedMinifiedEscapedAndUnescaped() throws {
    let source = #"{"name":"一念","enabled":true}"#
    let formatted = try ParserTransformer.transform(source, tool: .json, operation: .format)
    #expect(formatted.contains("\n"))
    let minified = try ParserTransformer.transform(formatted, tool: .json, operation: .minify)
    let sourceObject = try #require(
        JSONSerialization.jsonObject(with: Data(source.utf8)) as? NSDictionary
    )
    let minifiedObject = try #require(
        JSONSerialization.jsonObject(with: Data(minified.utf8)) as? NSDictionary
    )
    #expect(sourceObject == minifiedObject)

    let escaped = try ParserTransformer.transform(source, tool: .json, operation: .escape)
    #expect(try ParserTransformer.transform(escaped, tool: .json, operation: .unescape) == source)
}

@Test func jsonFormattingDoesNotExposeBinaryFloatingPointTails() throws {
    let formatted = try ParserTransformer.transform(
        #"{"rating":4.9,"price":6999.00}"#,
        tool: .json,
        operation: .format
    )
    #expect(formatted.contains("4.9"))
    #expect(!formatted.contains("4.9000000000000004"))
}

@Test func jsonMinificationPreservesKeysNumbersAndStringWhitespaceExactly() throws {
    let source = """
    {
      "account": 90071992547409931234567890,
      "amount": 6999.00,
      "label": "保留 两个 空格",
      "duplicate": 1,
      "duplicate": 2
    }
    """

    let minified = try ParserTransformer.transform(source, tool: .json, operation: .minify)

    #expect(
        minified
            == #"{"account":90071992547409931234567890,"amount":6999.00,"label":"保留 两个 空格","duplicate":1,"duplicate":2}"#
    )
}

@Test func base64RoundTripsUnicodeText() throws {
    let source = "一念 · Touch"
    let encoded = try ParserTransformer.transform(source, tool: .base64, operation: .encode)
    #expect(try ParserTransformer.transform(encoded, tool: .base64, operation: .decode) == source)
}

@Test func jwtHS256CanBeSignedAndDecoded() throws {
    let token = try ParserTransformer.transform(
        #"{"sub":"touch-user","admin":false}"#,
        tool: .jwt,
        operation: .signHS256,
        secret: "local-secret"
    )
    #expect(token.split(separator: ".").count == 3)
    let decoded = try ParserTransformer.transform(token, tool: .jwt, operation: .decodeJWT)
    #expect(decoded.contains("touch-user"))
    #expect(decoded.contains("HS256"))

    let verified = try ParserTransformer.transform(
        token,
        tool: .jwt,
        operation: .decodeJWT,
        secret: "local-secret"
    )
    #expect(verified.contains(#""valid" : true"#))

    let rejected = try ParserTransformer.transform(
        token,
        tool: .jwt,
        operation: .decodeJWT,
        secret: "wrong-secret"
    )
    #expect(rejected.contains(#""valid" : false"#))
}

@Test func jsonAndYAMLRoundTripNestedContent() throws {
    let json = #"{"name":"Touch","items":[{"id":1,"ready":true},{"id":2,"ready":false}]}"#
    let yaml = try ParserTransformer.transform(json, tool: .jsonToYAML, operation: .convert)
    #expect(yaml.contains("items:"))
    #expect(yaml.contains("- id: 1"))

    let restored = try ParserTransformer.transform(yaml, tool: .yamlToJSON, operation: .convert)
    let data = try #require(restored.data(using: .utf8))
    let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(object["name"] as? String == "Touch")
    #expect((object["items"] as? [Any])?.count == 2)
}

@Test func javascriptFormatterPreservesStringsAndMinifierRemovesComments() throws {
    let source = "const value = { name: \"a b\" }; // note\nconsole.log(value);"
    let minified = try ParserTransformer.transform(source, tool: .javascript, operation: .minify)
    #expect(minified.contains("\"a b\""))
    #expect(!minified.contains("note"))
    let formatted = try ParserTransformer.transform(minified, tool: .javascript, operation: .format)
    #expect(formatted.contains("\n"))
}

@Test func jsonFragmentsAndLargeExponentsDoNotCrashOrThrowUncaughtExceptions() throws {
    for fragment in ["1", "true", "null", #""一念""#] {
        let formatted = try ParserTransformer.transform(fragment, tool: .json, operation: .format)
        #expect(!formatted.isEmpty)
    }

    let largeExponent = try ParserTransformer.transform(
        #"{"huge":1e200,"max":1.7976931348623157e308}"#,
        tool: .json,
        operation: .format
    )
    #expect(largeExponent.contains("huge"))

    #expect(throws: ParserTransformerError.invalidJSON) {
        _ = try ParserTransformer.transform("1", tool: .jwt, operation: .signHS256, secret: "s")
    }
}

@Test func base64URLUnsignedJWTAndQuotedColonYAMLWorkSafely() throws {
    let urlSafe = "5LiA5b-1" // "一念" in UTF-8 Base64URL without '=' padding
    #expect(try ParserTransformer.transform(urlSafe, tool: .base64, operation: .decode) == "一念")

    let unsignedJWT = "eyJhbGciOiJub25lIn0.eyJzdWIiOiJ1MSJ9."
    let decodedJWT = try ParserTransformer.transform(unsignedJWT, tool: .jwt, operation: .decodeJWT)
    #expect(decodedJWT.contains(#""alg" : "none""#))

    let yaml = """
    enabled: true # 行尾注释不应污染布尔解析
    urls:
      - "https://example.com:8443/path"
      - 12:30:00
    "host:port": "127.0.0.1:8080"
    """
    let json = try ParserTransformer.transform(yaml, tool: .yamlToJSON, operation: .convert)
    let object = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    #expect(object["enabled"] as? Bool == true)
    #expect(object["host:port"] as? String == "127.0.0.1:8080")
    let urls = try #require(object["urls"] as? [String])
    #expect(urls == ["https://example.com:8443/path", "12:30:00"])
}

@Test(arguments: [
    "function f(){return\n{ok:true}}; typeof f()",
    "var a=1,b=1; var result=a + ++b; JSON.stringify([result,a,b])",
    "var re=/a  b/; re.test('a  b')",
    "const value = `hello ${1 + 2}`; value"
])
func javascriptConversionPreservesExecution(source: String) throws {
    for operation in [ParserOperation.minify, .format] {
        let output = try ParserTransformer.transform(source, tool: .javascript, operation: operation)
        let original = try #require(JSContext()?.evaluateScript(source)?.toString())
        let converted = try #require(JSContext()?.evaluateScript(output)?.toString())
        #expect(converted == original)
    }
}

@Test func javascriptConversionRejectsInvalidSyntax() {
    #expect(throws: (any Error).self) {
        _ = try ParserTransformer.transform("const = ;", tool: .javascript, operation: .minify)
    }
}

@Test func yamlSupportsBlockTextAndAliasesWithoutSilentNumericLoss() throws {
    let source = "message: |\n  hello\n  world\nbase: &base\n  enabled: true\ncopy: *base"
    let json = try ParserTransformer.transform(source, tool: .yamlToJSON, operation: .convert)
    let object = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    #expect(object["message"] as? String == "hello\nworld\n")
    #expect((object["copy"] as? [String: Bool])?["enabled"] == true)
    #expect(throws: (any Error).self) {
        _ = try ParserTransformer.transform("account: 90071992547409931234567890", tool: .yamlToJSON, operation: .convert)
    }
}
