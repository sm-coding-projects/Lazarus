import Foundation
import Security

/// Builds the code-signing requirements both ends of the XPC connection enforce, so only a
/// genuine Lazarus app can talk to the root helper (and the app only trusts a genuine helper).
public enum CodeSigning {
    /// Team ID of the running process's signature, or `nil` if it's ad-hoc signed or unsigned.
    public static func currentTeamID() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info)
                == errSecSuccess,
              let dict = info as? [String: Any]
        else { return nil }
        return dict[kSecCodeInfoTeamIdentifier as String] as? String
    }

    /// The requirement the peer with bundle identifier `identifier` must satisfy.
    ///
    /// - With a Team ID (Developer ID builds): Apple-anchored, same team, exact identifier.
    /// - Ad-hoc signed and `allowAdHoc`: identifier only. That is weak, so only Debug builds pass
    ///   `true`. Release builds without a team get `nil`, and the helper refuses every connection.
    public static func peerRequirement(identifier: String, teamID: String?, allowAdHoc: Bool) -> String? {
        guard isSafeLiteral(identifier) else { return nil }
        if let teamID {
            guard isSafeLiteral(teamID) else { return nil }
            return #"anchor apple generic and identifier "\#(identifier)" and certificate leaf[subject.OU] = "\#(teamID)""#
        }
        return allowAdHoc ? #"identifier "\#(identifier)""# : nil
    }

    /// Identifiers are spliced into requirement language, so reject anything that could escape the quotes.
    private static func isSafeLiteral(_ s: String) -> Bool {
        !s.isEmpty && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }
    }
}
