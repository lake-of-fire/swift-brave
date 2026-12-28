import Foundation
import XCTest
@testable import BraveAdblock

private final class Wave5AdblockStubURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class Wave5AdblockRegressionTests: XCTestCase {
    private var tempDir: URL!
    private var session: URLSession!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Wave5AdblockStore-\(UUID().uuidString)", isDirectory: true)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Wave5AdblockStubURLProtocol.self]
        session = URLSession(configuration: config)
    }

    override func tearDownWithError() throws {
        Wave5AdblockStubURLProtocol.handler = nil
        session.invalidateAndCancel()
        try? FileManager.default.removeItem(at: tempDir)
    }

    func testRecordRefreshErrorCreatesDirectoryWhenMissing() async {
        let store = AdblockRulesStore(cacheDirectory: tempDir, urlSession: session)
        let expected = AdblockRulesRefreshError(
            message: "offline",
            recordedAt: Date(timeIntervalSince1970: 1_700_000_000),
            isConnectivityIssue: true
        )
        await store.recordRefreshError(expected)
        let loaded = await store.loadLastRefreshError()
        XCTAssertEqual(loaded, expected)
    }

    func testConditionalHeadersSkippedWhenRulesMissingAndClearedOn200And304() async throws {
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let metadataURL = tempDir.appendingPathComponent("metadata.json")
        let seededMetadata: [String: String] = ["etag": "\"stale-etag\"", "lastModified": "Wed, 01 Jan 2025 00:00:00 GMT"]
        try JSONEncoder().encode(seededMetadata).write(to: metadataURL)

        let endpoint = AdblockListEndpoint(baseURL: URL(string: "https://rules.example")!, path: "latest.txt")
        let store = AdblockRulesStore(endpoint: endpoint, cacheDirectory: tempDir, urlSession: session)

        // 1. Missing rules.txt: conditional headers must NOT be sent; 304 must clear stale ETag/Last-Modified.
        var capturedIfNoneMatch: String?
        var capturedIfModifiedSince: String?
        Wave5AdblockStubURLProtocol.handler = { request in
            capturedIfNoneMatch = request.value(forHTTPHeaderField: "If-None-Match")
            capturedIfModifiedSince = request.value(forHTTPHeaderField: "If-Modified-Since")
            let response = HTTPURLResponse(url: request.url!, statusCode: 304, httpVersion: nil, headerFields: nil)!
            return (response, Data())
        }
        do {
            _ = try await store.refreshContentRules()
            XCTFail("Expected missingCachedRules")
        } catch AdblockRulesStoreError.missingCachedRules {
            // expected
        }
        XCTAssertNil(capturedIfNoneMatch)
        XCTAssertNil(capturedIfModifiedSince)
        let clearedAfter304 = try JSONSerialization.jsonObject(with: Data(contentsOf: metadataURL)) as? [String: Any]
        XCTAssertNil(clearedAfter304?["etag"])
        XCTAssertNil(clearedAfter304?["lastModified"])

        // 2. Seed ETag + rules.txt, then return 200 without ETag/Last-Modified -> stale validators must be cleared.
        try JSONEncoder().encode(seededMetadata).write(to: metadataURL)
        try "||ads.example^".write(to: tempDir.appendingPathComponent("rules.txt"), atomically: true, encoding: .utf8)
        Wave5AdblockStubURLProtocol.handler = { request in
            capturedIfNoneMatch = request.value(forHTTPHeaderField: "If-None-Match")
            capturedIfModifiedSince = request.value(forHTTPHeaderField: "If-Modified-Since")
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data("||tracker.example^".utf8))
        }
        _ = try await store.refreshContentRules()
        XCTAssertEqual(capturedIfNoneMatch, "\"stale-etag\"")
        XCTAssertEqual(capturedIfModifiedSince, "Wed, 01 Jan 2025 00:00:00 GMT")
        let clearedAfter200 = try JSONSerialization.jsonObject(with: Data(contentsOf: metadataURL)) as? [String: Any]
        XCTAssertNil(clearedAfter200?["etag"])
        XCTAssertNil(clearedAfter200?["lastModified"])
    }

    func testThirdPartyHostComparisonIsCaseInsensitive() {
        XCTAssertFalse(BraveAdblockEngine.isThirdParty(requestHost: "Example.COM", sourceHost: "example.com"))
        XCTAssertTrue(BraveAdblockEngine.isThirdParty(requestHost: "cdn.Example.COM", sourceHost: "example.com"))
    }
}
