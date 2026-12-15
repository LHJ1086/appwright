import Testing
@testable import EditRunKit

@Suite struct SignPolicyTests {
    @Test func theTestsSlotIsForceSignedEveryTimeAndTheAppOnlyAtFirst() {
        let app = "studio.blackpaw.guest.hello"
        #expect(SignPolicy.forcesSign(bundleId: app, alreadySigned: false))
        #expect(!SignPolicy.forcesSign(bundleId: app, alreadySigned: true))
        #expect(SignPolicy.forcesSign(bundleId: BuildMode.testsBundleID(for: app), alreadySigned: true))
    }
}
