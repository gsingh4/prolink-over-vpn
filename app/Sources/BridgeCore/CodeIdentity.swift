import Foundation
import Security

/// Tells programs apart by their code signature, as requirements that macOS can check.
///
/// Without a Developer ID, the requirement is for exactly one build.
public enum CodeIdentity {
    /// Requirements for the running app, and for the `tool` inside it.
    public static func current(tool: URL) throws -> (app: String, tool: String) {
        var running: SecCode?, app: SecStaticCode?, inside: SecStaticCode?
        try check(SecCodeCopySelf([], &running))
        guard let running else { throw failure }
        try check(SecCodeCopyStaticCode(running, [], &app))
        guard let app else { throw failure }
        // Without this, any program could load its own code into the app, and then ask.
        guard try hasHardenedRuntime(app) else {
            throw BridgeError("This needs the app as built by app/build.sh, so that the helper can recognize it.")
        }
        // The files could have been replaced since the app was opened. The app's
        // signature covers the tool, too.
        try check(SecCodeCheckValidity(running, [], nil))
        try check(SecStaticCodeCheckValidity(app, SecCSFlags(rawValue: kSecCSCheckNestedCode | kSecCSStrictValidate), nil))
        try check(SecStaticCodeCreateWithPath(tool as CFURL, [], &inside))
        guard let inside else { throw failure }
        return (try requirement(for: app), try requirement(for: inside))
    }

    static func hasHardenedRuntime(_ code: SecStaticCode) throws -> Bool {
        guard let flags = try information(code)[kSecCodeInfoFlags as String] as? UInt32 else { throw failure }
        return SecCodeSignatureFlags(rawValue: flags).contains(.runtime)
    }

    static func requirement(for code: SecStaticCode) throws -> String {
        var requirement: SecRequirement?, text: CFString?
        try check(SecCodeCopyDesignatedRequirement(code, [], &requirement))
        guard let requirement else { throw failure }
        try check(SecRequirementCopyString(requirement, [], &text))
        guard let text else { throw failure }
        return text as String
    }

    /// Throws if `requirement` isn't one.
    static func check(_ requirement: String) throws {
        var parsed: SecRequirement?
        guard SecRequirementCreateWithString(requirement as CFString, [], &parsed) == errSecSuccess else {
            throw BridgeError("--app needs a code signing requirement.")
        }
    }

    private static func information(_ code: SecStaticCode) throws -> [String: Any] {
        var details: CFDictionary?
        try check(SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &details))
        return details as? [String: Any] ?? [:]
    }

    private static let failure = BridgeError("The app's signature can't be checked. Install the app again.")
    private static func check(_ status: OSStatus) throws { if status != errSecSuccess { throw failure } }
}
