import XCTest
@testable import JellyJams

final class HandoverAuthenticatorTests: XCTestCase {
    /// A counting validator stand-in: the server round trip is what the
    /// cache exists to avoid.
    private actor CountingValidator {
        var calls = 0
        var answer: String?
        var failure: Error?

        init(answer: String? = "user-1", failure: Error? = nil) {
            self.answer = answer
            self.failure = failure
        }

        func validate(_ token: String) async throws -> String? {
            calls += 1
            if let failure { throw failure }
            return answer
        }
    }

    func testVerifiedTokenIsCached() async throws {
        let validator = CountingValidator()
        let authenticator = HandoverAuthenticator { token in try await validator.validate(token) }
        let first = try await authenticator.userId(forToken: "t")
        let second = try await authenticator.userId(forToken: "t")
        XCTAssertEqual(first, "user-1")
        XCTAssertEqual(second, "user-1")
        let calls = await validator.calls
        XCTAssertEqual(calls, 1)
    }

    func testRejectedTokenIsNotCached() async throws {
        let validator = CountingValidator(answer: nil)
        let authenticator = HandoverAuthenticator { token in try await validator.validate(token) }
        _ = try await authenticator.userId(forToken: "t")
        _ = try await authenticator.userId(forToken: "t")
        let calls = await validator.calls
        XCTAssertEqual(calls, 2)
    }

    func testExpiredEntryRevalidates() async throws {
        let validator = CountingValidator()
        let authenticator = HandoverAuthenticator(ttl: 0) { token in try await validator.validate(token) }
        _ = try await authenticator.userId(forToken: "t")
        _ = try await authenticator.userId(forToken: "t")
        let calls = await validator.calls
        XCTAssertEqual(calls, 2)
    }

    func testValidationFailurePropagates() async throws {
        let authenticator = HandoverAuthenticator { _ in throw HandoverError.connectionFailed }
        do {
            _ = try await authenticator.userId(forToken: "t")
            XCTFail("Expected the failure to propagate so the caller fails closed")
        } catch HandoverError.connectionFailed {
            // Expected.
        }
    }
}
