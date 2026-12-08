import Foundation
import OSLog
import ScreenshotServiceProtocol
import Security
import Darwin

final class ScreenshotServiceDelegate: NSObject, NSXPCListenerDelegate {
    private let endpoint = ScreenshotServiceEndpoint()

    func listener(
        _ listener: NSXPCListener,
        shouldAcceptNewConnection newConnection: NSXPCConnection
    ) -> Bool {
        guard TrustedXPCClientValidator.accepts(newConnection) else {
            return false
        }
        newConnection.exportedInterface = ScreenshotXPCInterface.make()
        newConnection.exportedObject = endpoint
        newConnection.resume()
        return true
    }
}

private enum TrustedXPCClientValidator {
    private static let logger = Logger(
        subsystem: "me.touch.launcher.ScreenshotService",
        category: "XPCAuthentication"
    )

    static func accepts(_ connection: NSXPCConnection) -> Bool {
        guard let expectedBundleIdentifier = hostBundleIdentifier else { return reject("missingHostIdentifier") }
        guard connection.effectiveUserIdentifier == getuid() else { return reject("unexpectedUser") }
        guard let clientCode = code(for: connection.processIdentifier) else { return reject("missingClientCode") }
        guard let serviceCode = currentCode,
              SecCodeCheckValidity(serviceCode, SecCSFlags(), nil) == errSecSuccess else {
            return reject("invalidServiceSignature")
        }

        if let serviceTeamIdentifier = teamIdentifier(for: serviceCode) {
            guard let requirement = teamRequirement(
                for: expectedBundleIdentifier,
                teamIdentifier: serviceTeamIdentifier
            ) else { return reject("invalidTeamRequirement") }
            guard SecCodeCheckValidity(clientCode, SecCSFlags(), requirement) == errSecSuccess else {
                return reject("invalidTeamSignature")
            }
            return true
        }

        // 免费 Ad Hoc 分发没有 Team ID。此时不能只校验可伪造的 bundle identifier，
        // 还必须要求客户端进程就是当前 XPC 所在同一 App 包内的主可执行文件。
        guard let expectedExecutableURL = enclosingHostExecutableURL,
              let clientExecutableURL = processExecutableURL(
                for: connection.processIdentifier
              ),
              clientExecutableURL == expectedExecutableURL else {
            return reject("unexpectedAdHocClientPath")
        }
        guard let requirement = identifierRequirement(
            for: expectedBundleIdentifier
        ) else { return reject("invalidIdentifierRequirement") }
        guard SecCodeCheckValidity(clientCode, SecCSFlags(), requirement) == errSecSuccess else {
            return reject("invalidAdHocSignature")
        }
        return true
    }

    private static func reject(_ reason: StaticString) -> Bool {
        logger.error("拒绝 XPC 客户端：\(reason, privacy: .public)")
        return false
    }

    private static var hostBundleIdentifier: String? {
        guard let serviceIdentifier = Bundle.main.bundleIdentifier else { return nil }
        let components = serviceIdentifier.split(separator: ".")
        guard components.count > 1 else { return nil }
        return components.dropLast().joined(separator: ".")
    }

    private static var currentCode: SecCode? {
        var code: SecCode?
        guard SecCodeCopySelf(SecCSFlags(), &code) == errSecSuccess else { return nil }
        return code
    }

    private static func code(for processIdentifier: pid_t) -> SecCode? {
        var code: SecCode?
        let status = SecCodeCopyGuestWithAttributes(
            nil,
            [kSecGuestAttributePid: processIdentifier] as CFDictionary,
            SecCSFlags(),
            &code
        )
        guard status == errSecSuccess else { return nil }
        return code
    }

    private static func teamIdentifier(for code: SecCode) -> String? {
        var staticCode: SecStaticCode?
        var information: CFDictionary?
        guard SecCodeCopyStaticCode(code, SecCSFlags(), &staticCode) == errSecSuccess,
              let staticCode,
              SecCodeCopySigningInformation(
                staticCode,
                SecCSFlags(rawValue: kSecCSSigningInformation),
                &information
              ) == errSecSuccess,
              let values = information as? [CFString: Any] else {
            return nil
        }
        return values[kSecCodeInfoTeamIdentifier] as? String
    }

    private static func teamRequirement(
        for bundleIdentifier: String,
        teamIdentifier: String
    ) -> SecRequirement? {
        var requirement: SecRequirement?
        let text = "anchor apple generic and identifier \"\(bundleIdentifier)\" and certificate leaf[subject.OU] = \"\(teamIdentifier)\""
        guard SecRequirementCreateWithString(text as CFString, SecCSFlags(), &requirement) == errSecSuccess else {
            return nil
        }
        return requirement
    }

    private static func identifierRequirement(
        for bundleIdentifier: String
    ) -> SecRequirement? {
        var requirement: SecRequirement?
        let text = "identifier \"\(bundleIdentifier)\""
        guard SecRequirementCreateWithString(
            text as CFString,
            SecCSFlags(),
            &requirement
        ) == errSecSuccess else {
            return nil
        }
        return requirement
    }

    private static var enclosingHostExecutableURL: URL? {
        let appURL = Bundle.main.bundleURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        guard appURL.pathExtension == "app",
              let executableURL = Bundle(url: appURL)?.executableURL else {
            return nil
        }
        return normalizedFileURL(executableURL)
    }

    private static func processExecutableURL(
        for processIdentifier: pid_t
    ) -> URL? {
        // PROC_PIDPATHINFO_MAXSIZE 宏不会导入 Swift；其系统定义为 4 * MAXPATHLEN。
        let bufferSize = 4_096
        var buffer = [CChar](
            repeating: 0,
            count: bufferSize
        )
        let length = proc_pidpath(
            processIdentifier,
            &buffer,
            UInt32(bufferSize)
        )
        guard length > 0 else { return nil }
        return normalizedFileURL(URL(fileURLWithPath: String(cString: buffer)))
    }

    private static func normalizedFileURL(_ url: URL) -> URL {
        url.standardizedFileURL.resolvingSymlinksInPath()
    }
}
