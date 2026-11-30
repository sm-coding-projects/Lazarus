import Foundation
import Testing
@testable import LazarusCore

@Suite("Helper identity & code signing")
struct LazarusCoreTests {
    @Test func identifiersRoundTrip() {
        let helper = HelperIdentity.helperIdentifier(forAppIdentifier: "com.example.lazarus")
        #expect(helper == "com.example.lazarus.helper")
        #expect(HelperIdentity.appIdentifier(forHelperIdentifier: helper) == "com.example.lazarus")
        #expect(HelperIdentity.appIdentifier(forHelperIdentifier: "com.example.other") == nil)
        #expect(HelperIdentity.launchdPlistName(forAppIdentifier: "com.example.lazarus") == "com.example.lazarus.helper.plist")
    }

    @Test func teamRequirementPinsAnchorTeamAndIdentifier() {
        let req = CodeSigning.peerRequirement(identifier: "com.example.lazarus", teamID: "ABCDE12345", allowAdHoc: false)
        #expect(req == #"anchor apple generic and identifier "com.example.lazarus" and certificate leaf[subject.OU] = "ABCDE12345""#)
    }

    @Test func adHocOnlyWhenAllowed() {
        #expect(CodeSigning.peerRequirement(identifier: "com.example.lazarus", teamID: nil, allowAdHoc: false) == nil)
        #expect(CodeSigning.peerRequirement(identifier: "com.example.lazarus", teamID: nil, allowAdHoc: true)
                == #"identifier "com.example.lazarus""#)
    }

    @Test func rejectsInjectionInLiterals() {
        #expect(CodeSigning.peerRequirement(identifier: #"x" or anchor apple"#, teamID: nil, allowAdHoc: true) == nil)
        #expect(CodeSigning.peerRequirement(identifier: "com.example.lazarus", teamID: #"A" or true"#, allowAdHoc: false) == nil)
    }

    @Test func requirementsCompile() throws {
        for text in [
            CodeSigning.peerRequirement(identifier: "com.example.lazarus", teamID: "ABCDE12345", allowAdHoc: false),
            CodeSigning.peerRequirement(identifier: "com.example.lazarus", teamID: nil, allowAdHoc: true),
        ] {
            var req: SecRequirement?
            #expect(SecRequirementCreateWithString(try #require(text) as CFString, [], &req) == errSecSuccess)
        }
    }

    @Test func helperErrorCarriesPOSIXCause() {
        let err = HelperError.make(.openFailed, "nope", errno: EACCES)
        #expect(err.domain == HelperError.domain)
        #expect(err.code == HelperError.Code.openFailed.rawValue)
        #expect((err.userInfo[NSUnderlyingErrorKey] as? NSError)?.code == Int(EACCES))
    }
}

@Test func onceFlagGrantsExactlyOneClaim() async {
    let flag = OnceFlag()
    let wins = await withTaskGroup(of: Bool.self) { group in
        for _ in 0..<100 { group.addTask { flag.claim() } }
        return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
    }
    #expect(wins == 1)
}
