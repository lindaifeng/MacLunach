import CryptoKit
import CoreFoundation
import Foundation
import JavaScriptCore

public enum ParserTool: String, CaseIterable, Identifiable, Sendable {
    case json
    case base64
    case jwt
    case jsonToYAML
    case yamlToJSON
    case javascript

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .json: "JSON 压缩转义"
        case .base64: "Base64 转码"
        case .jwt: "JWT 解析与签名"
        case .jsonToYAML: "JSON 转 YAML"
        case .yamlToJSON: "YAML 转 JSON"
        case .javascript: "JS 压缩格式化"
        }
    }

    public var symbolName: String {
        switch self {
        case .json: "curlybraces"
        case .base64: "arrow.triangle.2.circlepath"
        case .jwt: "lock.shield"
        case .jsonToYAML: "arrow.right.square"
        case .yamlToJSON: "arrow.left.square"
        case .javascript: "chevron.left.forwardslash.chevron.right"
        }
    }

    public var operations: [ParserOperation] {
        switch self {
        case .json: [.format, .minify, .escape, .unescape]
        case .base64: [.encode, .decode]
        case .jwt: [.decodeJWT, .signHS256]
        case .jsonToYAML, .yamlToJSON: [.convert]
        case .javascript: [.format, .minify]
        }
    }

    public var inputHint: String {
        switch self {
        case .json, .jsonToYAML: "在这里粘贴 JSON…"
        case .base64: "输入文本或 Base64 内容…"
        case .jwt: "粘贴 JWT，或输入要签名的 JSON Payload…"
        case .yamlToJSON: "在这里粘贴 YAML…"
        case .javascript: "在这里粘贴 JavaScript…"
        }
    }
}

public enum ParserOperation: String, Identifiable, Sendable {
    case format
    case minify
    case escape
    case unescape
    case encode
    case decode
    case decodeJWT
    case signHS256
    case convert

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .format: "格式化"
        case .minify: "压缩"
        case .escape: "转义"
        case .unescape: "去转义"
        case .encode: "编码"
        case .decode: "解码"
        case .decodeJWT: "解析"
        case .signHS256: "HS256 签名"
        case .convert: "转换"
        }
    }
}

public enum ParserTransformerError: LocalizedError, Equatable {
    case emptyInput
    case inputTooLarge
    case invalidJSON
    case invalidBase64
    case invalidJWT
    case missingSecret
    case invalidYAML(String)
    case invalidJavaScript(String)

    public var errorDescription: String? {
        switch self {
        case .emptyInput: "等待输入内容"
        case .inputTooLarge: "输入超过 5 MiB，请缩小内容后重试。原输入已保留。"
        case .invalidJSON: "JSON 语法无效，请检查括号、引号或逗号。"
        case .invalidBase64: "Base64 内容无效，无法解码。"
        case .invalidJWT: "JWT 格式无效，应包含由两个点分隔的三段内容。"
        case .missingSecret: "生成 HS256 签名需要填写密钥。"
        case let .invalidJavaScript(message): "JavaScript 转换失败：\(message)"
        case let .invalidYAML(message): "YAML 解析失败：\(message)"
        }
    }
}

public enum ParserTransformer {
    public static func transform(
        _ input: String,
        tool: ParserTool,
        operation: ParserOperation,
        secret: String = ""
    ) throws -> String {
        guard input.utf8.count <= 5 * 1024 * 1024 else { throw ParserTransformerError.inputTooLarge }
        try Task.checkCancellation()
        guard !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ParserTransformerError.emptyInput
        }

        switch tool {
        case .json:
            return try transformJSON(input, operation: operation)
        case .base64:
            return try transformBase64(input, operation: operation)
        case .jwt:
            return try transformJWT(input, operation: operation, secret: secret)
        case .jsonToYAML:
            _ = try jsonObject(input)
            return try JavaScriptTransformer.shared.transform(input, operation: operation, tool: .jsonToYAML)
        case .yamlToJSON:
            return try JavaScriptTransformer.shared.transform(input, operation: operation, tool: .yamlToJSON)
        case .javascript:
            return try JavaScriptTransformer.shared.transform(input, operation: operation)
        }
    }

    private static func transformJSON(_ input: String, operation: ParserOperation) throws -> String {
        switch operation {
        case .escape:
            let data = try JSONEncoder().encode(input)
            return String(decoding: data, as: UTF8.self)
        case .unescape:
            let candidate = input.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let data = candidate.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode(String.self, from: data) else {
                throw ParserTransformerError.invalidJSON
            }
            return decoded
        case .minify:
            _ = try jsonObject(input)
            return minifyJSONWithoutReencoding(input)
        default:
            let object = normalizedJSONValue(try jsonObject(input))
            let data = try serializeJSONData(
                object,
                options: [.prettyPrinted, .withoutEscapingSlashes, .fragmentsAllowed]
            )
            return String(decoding: data, as: UTF8.self)
        }
    }

    /// 只移除 JSON 字符串之外的空白，避免对象化重编码合并重复键或改变数字精度。
    private static func minifyJSONWithoutReencoding(_ input: String) -> String {
        var output = ""
        output.reserveCapacity(input.count)
        var isInsideString = false
        var isEscaped = false

        for character in input {
            if isInsideString {
                output.append(character)
                if isEscaped {
                    isEscaped = false
                } else if character == "\\" {
                    isEscaped = true
                } else if character == "\"" {
                    isInsideString = false
                }
            } else if character == "\"" {
                isInsideString = true
                output.append(character)
            } else if !character.isWhitespace {
                output.append(character)
            }
        }
        return output
    }

    private static func transformBase64(_ input: String, operation: ParserOperation) throws -> String {
        if operation == .decode {
            let compact = input.filter { !$0.isWhitespace }
            guard !compact.isEmpty,
                  let data = Data(base64Encoded: compact) ?? base64URLData(compact),
                  let output = String(data: data, encoding: .utf8) else {
                throw ParserTransformerError.invalidBase64
            }
            return output
        }
        return Data(input.utf8).base64EncodedString()
    }

    private static func transformJWT(
        _ input: String,
        operation: ParserOperation,
        secret: String
    ) throws -> String {
        if operation == .signHS256 {
            guard !secret.isEmpty else { throw ParserTransformerError.missingSecret }
            let header = #"{"alg":"HS256","typ":"JWT"}"#
            let headerPart = base64URL(Data(header.utf8))
            let payloadObject = normalizedJSONValue(try jsonObject(input))
            guard payloadObject is [String: Any] else {
                throw ParserTransformerError.invalidJSON
            }
            let payloadData = try serializeJSONData(payloadObject, options: [])
            let payloadPart = base64URL(payloadData)
            let signingInput = "\(headerPart).\(payloadPart)"
            let key = SymmetricKey(data: Data(secret.utf8))
            let signature = HMAC<SHA256>.authenticationCode(for: Data(signingInput.utf8), using: key)
            return "\(signingInput).\(base64URL(Data(signature)))"
        }

        let parts = input
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              !parts[0].isEmpty,
              !parts[1].isEmpty,
              let headerData = base64URLData(String(parts[0])),
              let payloadData = base64URLData(String(parts[1])),
              let header = try? JSONSerialization.jsonObject(with: headerData),
              let payload = try? JSONSerialization.jsonObject(with: payloadData) else {
            throw ParserTransformerError.invalidJWT
        }
        var object: [String: Any] = [
            "header": normalizedJSONValue(header),
            "payload": normalizedJSONValue(payload),
            "signature": String(parts[2]),
            "verificationStatus": "未验签：解析不代表内容可信；签名不会隐藏 Payload"
        ]
        if !secret.isEmpty {
            let signature = base64URLData(String(parts[2]))
            let algorithm = (header as? [String: Any])?["alg"] as? String
            let key = SymmetricKey(data: Data(secret.utf8))
            let signingInput = Data("\(parts[0]).\(parts[1])".utf8)
            let isValid = algorithm == "HS256"
                && !parts[2].isEmpty
                && signature.map {
                    HMAC<SHA256>.isValidAuthenticationCode(
                        $0,
                        authenticating: signingInput,
                        using: key
                    )
                } == true
            object["verificationStatus"] = algorithm != "HS256" ? "不支持的验签算法" : (isValid ? "HS256 验签通过" : "HS256 验签失败")
            object["verification"] = [
                "algorithm": algorithm ?? "unknown",
                "valid": isValid
            ]
        }
        let data = try serializeJSONData(object, options: [.prettyPrinted, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    private static func jsonObject(_ input: String) throws -> Any {
        guard let data = input.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            throw ParserTransformerError.invalidJSON
        }
        return object
    }

    fileprivate static func serializeJSONData(
        _ value: Any,
        options: JSONSerialization.WritingOptions
    ) throws -> Data {
        guard isSerializableJSONValue(value, allowsFragment: options.contains(.fragmentsAllowed)) else {
            throw ParserTransformerError.invalidJSON
        }
        return try JSONSerialization.data(withJSONObject: value, options: options)
    }

    private static func isSerializableJSONValue(_ value: Any, allowsFragment: Bool) -> Bool {
        if JSONSerialization.isValidJSONObject(value) {
            return true
        }
        guard allowsFragment else { return false }
        if value is String || value is NSNull { return true }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return true }
            if let decimal = number as? NSDecimalNumber, decimal == NSDecimalNumber.notANumber {
                return false
            }
            return number.doubleValue.isFinite
        }
        return false
    }

    fileprivate static func normalizedJSONValue(_ value: Any) -> Any {
        if let dictionary = value as? [String: Any] {
            return dictionary.mapValues(normalizedJSONValue)
        }
        if let array = value as? [Any] {
            return array.map(normalizedJSONValue)
        }
        if let number = value as? NSNumber,
           CFGetTypeID(number) != CFBooleanGetTypeID() {
            guard number.doubleValue.isFinite else { return number }
            let decimal = NSDecimalNumber(string: number.stringValue)
            return decimal == NSDecimalNumber.notANumber ? number : decimal
        }
        return value
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func base64URLData(_ string: String) -> Data? {
        var base64 = string.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        return Data(base64Encoded: base64)
    }
}

/// JSContext 只能在锁内访问；用户代码只作为字符串参数，不在此执行。
private final class JavaScriptTransformer: @unchecked Sendable {
    static let shared = JavaScriptTransformer()
    private let lock = NSLock()
    private var context: JSContext?

    func transform(_ input: String, operation: ParserOperation, tool: ParserTool = .javascript) throws -> String {
        lock.lock()
        defer { lock.unlock() }
        if context == nil {
            guard let url = Bundle.module.url(forResource: "parser", withExtension: "js", subdirectory: "Resources"),
                  let runtime = JSContext() else {
                throw ParserTransformerError.invalidJavaScript("离线解析资源不可用，请重新安装应用。")
            }
            runtime.evaluateScript(try String(contentsOf: url, encoding: .utf8))
            guard runtime.exception == nil else {
                throw ParserTransformerError.invalidJavaScript("离线解析资源无法载入。")
            }
            context = runtime
        }
        guard let context else { throw ParserTransformerError.invalidJavaScript("解析器不可用。") }
        context.exception = nil
        let function = context.objectForKeyedSubscript("TouchParser")?.forProperty("transform")
        let result = function?.call(withArguments: [input, operation == .minify ? "minify" : "format", tool.rawValue])
        if let exception = context.exception {
            let message = exception.toString() ?? "语法无效"
            context.exception = nil
            throw tool == .javascript ? ParserTransformerError.invalidJavaScript(message) : ParserTransformerError.invalidYAML(message)
        }
        guard let result, !result.isUndefined, let output = result.toString() else {
            throw ParserTransformerError.invalidJavaScript("未生成结果。")
        }
        return output
    }
}
