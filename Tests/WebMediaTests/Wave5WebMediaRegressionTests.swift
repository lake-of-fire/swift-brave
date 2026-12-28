import Foundation
import XCTest
@testable import WebMedia

final class Wave5WebMediaRegressionTests: XCTestCase {
    func testCookieHeaderScopesBySchemeDomainPathAndExpiry() throws {
        let now = Date()
        let exact = try makeCookie(name: "exact", value: "1", domain: "example.com", path: "/media", secure: false, expires: now.addingTimeInterval(60))
        let domain = try makeCookie(name: "domain", value: "2", domain: ".example.com", path: "/", secure: true, expires: now.addingTimeInterval(60))
        let otherSite = try makeCookie(name: "other", value: "3", domain: ".other.com", path: "/", secure: false, expires: now.addingTimeInterval(60))
        let expired = try makeCookie(name: "old", value: "4", domain: ".example.com", path: "/", secure: false, expires: now.addingTimeInterval(-1))
        let all = [exact, domain, otherSite, expired]

        let httpsHeader = WebMediaRequestContextBuilder.cookieHeader(
            for: all,
            url: URL(string: "https://example.com/media/stream.m3u8")!,
            now: now
        )
        XCTAssertEqual(httpsHeader, "exact=1; domain=2")

        let httpHeader = WebMediaRequestContextBuilder.cookieHeader(
            for: all,
            url: URL(string: "http://example.com/media/stream.m3u8")!,
            now: now
        )
        XCTAssertEqual(httpHeader, "exact=1")

        let subdomainHeader = WebMediaRequestContextBuilder.cookieHeader(
            for: all,
            url: URL(string: "https://sub.example.com/media2/stream.m3u8")!,
            now: now
        )
        XCTAssertEqual(subdomainHeader, "domain=2")

        let prefixMismatchHeader = WebMediaRequestContextBuilder.cookieHeader(
            for: [exact],
            url: URL(string: "https://example.com/media2/stream.m3u8")!,
            now: now
        )
        XCTAssertNil(prefixMismatchHeader)

        let context = WebMediaRequestContextBuilder.make(
            referer: URL(string: "https://example.com/media/watch")!,
            cookies: [exact, otherSite]
        )
        XCTAssertEqual(context.headers["Cookie"], "exact=1")
    }

    func testRedirectPolicyBlocksIntermediateHTTPSDowngradeAndNormalizesReferer() {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let dummyTask = session.dataTask(with: URL(string: "http://example.com/start")!)
        defer { dummyTask.cancel() }

        // http -> https -> http must be blocked via response.url scheme.
        let policyFromHTTP = WebMediaRequestRedirectPolicy(url: URL(string: "http://example.com/start")!)
        let httpsResponse = HTTPURLResponse(
            url: URL(string: "https://example.com/mid")!,
            statusCode: 302,
            httpVersion: nil,
            headerFields: nil
        )!
        let downgradeRequest = URLRequest(url: URL(string: "http://other.example/end")!)
        let blockedDowngrade = evaluate(policy: policyFromHTTP, session: session, task: dummyTask, response: httpsResponse, request: downgradeRequest)
        XCTAssertNil(blockedDowngrade)

        // Default port 443 omitted on cross-origin Referer.
        let policyFromHTTPS = WebMediaRequestRedirectPolicy(url: URL(string: "https://a.example/video")!)
        let aResponse = HTTPURLResponse(
            url: URL(string: "https://a.example/video")!,
            statusCode: 302,
            httpVersion: nil,
            headerFields: nil
        )!
        var reqWithDefaultPort = URLRequest(url: URL(string: "https://cdn.example/stream.m3u8")!)
        reqWithDefaultPort.setValue("https://a.example:443/page?token=secret", forHTTPHeaderField: "Referer")
        let redirectedDefault = evaluate(policy: policyFromHTTPS, session: session, task: dummyTask, response: aResponse, request: reqWithDefaultPort)
        XCTAssertEqual(redirectedDefault?.value(forHTTPHeaderField: "Referer"), "https://a.example/")

        // Non-default port preserved on cross-origin Referer.
        var reqWithCustomPort = URLRequest(url: URL(string: "https://cdn.example/stream.m3u8")!)
        reqWithCustomPort.setValue("https://a.example:8443/page?token=secret", forHTTPHeaderField: "Referer")
        let redirectedCustom = evaluate(policy: policyFromHTTPS, session: session, task: dummyTask, response: aResponse, request: reqWithCustomPort)
        XCTAssertEqual(redirectedCustom?.value(forHTTPHeaderField: "Referer"), "https://a.example:8443/")

        // Default port 80 omitted and https Referer stripped when redirecting to http.
        let httpResponse = HTTPURLResponse(
            url: URL(string: "http://a.example/video")!,
            statusCode: 302,
            httpVersion: nil,
            headerFields: nil
        )!
        var reqWithHTTPPort = URLRequest(url: URL(string: "http://cdn.example/stream.m3u8")!)
        reqWithHTTPPort.setValue("http://a.example:80/page", forHTTPHeaderField: "Referer")
        let redirectedHTTP = evaluate(policy: policyFromHTTP, session: session, task: dummyTask, response: httpResponse, request: reqWithHTTPPort)
        XCTAssertEqual(redirectedHTTP?.value(forHTTPHeaderField: "Referer"), "http://a.example/")

        var reqWithHTTPSRefToHTTP = URLRequest(url: URL(string: "http://cdn.example/stream.m3u8")!)
        reqWithHTTPSRefToHTTP.setValue("https://a.example/secret-page", forHTTPHeaderField: "Referer")
        let strippedHTTPSRef = evaluate(policy: policyFromHTTP, session: session, task: dummyTask, response: httpResponse, request: reqWithHTTPSRefToHTTP)
        XCTAssertNil(strippedHTTPSRef?.value(forHTTPHeaderField: "Referer"))

        // Unparseable Referer stripped.
        var reqWithBadRef = URLRequest(url: URL(string: "https://cdn.example/stream.m3u8")!)
        reqWithBadRef.setValue("not a valid url\u{0000}", forHTTPHeaderField: "Referer")
        let strippedBadRef = evaluate(policy: policyFromHTTPS, session: session, task: dummyTask, response: aResponse, request: reqWithBadRef)
        XCTAssertNil(strippedBadRef?.value(forHTTPHeaderField: "Referer"))
    }

    private final class RedirectBox: @unchecked Sendable {
        var request: URLRequest?
    }

    private func evaluate(
        policy: WebMediaRequestRedirectPolicy,
        session: URLSession,
        task: URLSessionTask,
        response: HTTPURLResponse,
        request: URLRequest
    ) -> URLRequest? {
        let exp = expectation(description: "redirect evaluated")
        let box = RedirectBox()
        policy.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: request) { result in
            box.request = result
            exp.fulfill()
        }
        wait(for: [exp], timeout: 2)
        return box.request
    }

    private func makeCookie(
        name: String,
        value: String,
        domain: String,
        path: String,
        secure: Bool,
        expires: Date
    ) throws -> HTTPCookie {
        var props: [HTTPCookiePropertyKey: Any] = [
            .name: name,
            .value: value,
            .domain: domain,
            .path: path,
            .expires: expires,
        ]
        if secure {
            props[.secure] = "TRUE"
        }
        return try XCTUnwrap(HTTPCookie(properties: props))
    }
}
