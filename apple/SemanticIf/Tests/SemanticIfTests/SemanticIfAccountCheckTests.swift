
import Foundation
import XCTest

@testable import SemanticIf

final class SemanticIfAccountCheckTests: XCTestCase {
    struct Fixture: Decodable {
        struct Region: Decodable {
            let text: String
            let x: Double
            let y: Double
            let confidence: Double
        }
        let platform: String
        let handle: String
        let outcome: String
        let ownProfile: Bool
        let regions: [Region]
        let visualEvidence: String?
    }

    static let appleRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    func testExactAccountIdentityRequiresProfileEvidence() {
        XCTAssertEqual(AccountScreenPrompt.outcome(surface: .uncertain, expectedHandle: "joe",
            observedHandles: ["joe"], signInControlsVisible: false), "unreadable")
        XCTAssertEqual(AccountScreenPrompt.outcome(surface: .option("profile"), expectedHandle: "joe",
            observedHandles: ["someoneelse"], signInControlsVisible: false, ownProfileVisible: false), "unreadable")
        XCTAssertEqual(AccountScreenPrompt.outcome(surface: .option("profile"), expectedHandle: "joe",
            observedHandles: ["someoneelse"], signInControlsVisible: false, ownProfileVisible: true), "mismatch")
    }
}
