import Foundation
import JavaScriptCore
import XCTest
@testable import WebMedia

private final class Wave15ProbeURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let (response, data) = handler(request)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private actor Wave15DownloadGate {
    private var readyID: String?
    private var continuation: CheckedContinuation<String, Never>?

    func waitForReadyID() async -> String {
        if let readyID { return readyID }
        return await withCheckedContinuation { continuation = $0 }
    }

    func release(id: String) {
        readyID = id
        continuation?.resume(returning: id)
        continuation = nil
    }
}

final class Wave15WebMediaRegressionTests: XCTestCase {
    // SB-1: Corrupt metadata fallback or deleted directory after download must never orphan waitForDownload waiters.
    func testWaitForDownloadResolvesPromptlyOnPostDownloadMetadataFallbackOrDeletion() async throws {
        for deleteDirectory in [false, true] {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("wave15-webmedia-\(UUID().uuidString)", isDirectory: true)
            let persistentRoot = root.appendingPathComponent("persistent", isDirectory: true)
            let transientRoot = root.appendingPathComponent("transient", isDirectory: true)
            try FileManager.default.createDirectory(at: persistentRoot, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: transientRoot, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let payload = Data(repeating: 0x11, count: 128)
            Wave15ProbeURLProtocol.handler = { request in
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "video/mp4", "Content-Length": "\(payload.count)"]
                )!
                return (response, payload)
            }
            defer { Wave15ProbeURLProtocol.handler = nil }

            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [Wave15ProbeURLProtocol.self]
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }

            let store = WebMediaOfflineStore(
                configuration: .init(
                    persistentRootURL: persistentRoot,
                    transientRootURL: transientRoot,
                    excludeFromBackup: false
                ),
                downloader: WebMediaAssetDownloader(urlSession: session),
                urlSession: session
            )

            let info = WebMediaInfo(
                name: "Episode",
                src: "https://media.example.com/ep.mp4",
                pageSrc: "https://example.com/watch",
                pageTitle: "Watch",
                mimeType: "video/mp4",
                duration: 10,
                detected: true,
                tagId: "ep-\(deleteDirectory)",
                isInvisible: false
            )
            let resolved = ResolvedWebMedia(
                mediaInfo: info,
                url: URL(string: info.src)!,
                mimeType: "video/mp4",
                resolutionMethod: .direct
            )

            let waiterRegistered = expectation(description: "waiter registered")
            let gate = Wave15DownloadGate()
            let waiterTask = try await WebMediaOfflineStoreTesting.$afterDownloadedArtifact.withValue({
                let id = await gate.waitForReadyID()
                let dir = transientRoot.appendingPathComponent(id, isDirectory: true)
                if deleteDirectory {
                    try? FileManager.default.removeItem(at: dir)
                } else {
                    let metadataURL = dir.appendingPathComponent("metadata.json")
                    let raw = try Data(contentsOf: metadataURL)
                    var json = try JSONSerialization.jsonObject(with: raw) as! [String: Any]
                    json["state"] = "queued"
                    let queuedData = try JSONSerialization.data(withJSONObject: json)
                    try queuedData.write(
                        to: dir.appendingPathComponent(".metadata.previous.json"),
                        options: .atomic
                    )
                    try Data("corrupt-json".utf8).write(to: metadataURL, options: .atomic)
                }
            }) {
                let record = try await store.enqueueDownload(resolved, storageScope: .transient, thumbnail: .none)
                let waiter = Task { () -> Error? in
                    await WebMediaOfflineStoreTesting.$downloadWaiterDidRegister.withValue({
                        waiterRegistered.fulfill()
                    }) {
                        do {
                            _ = try await store.waitForDownload(id: record.id)
                            return nil
                        } catch {
                            return error
                        }
                    }
                }
                await fulfillment(of: [waiterRegistered], timeout: 3)
                await gate.release(id: record.id)
                return waiter
            }

            let error = await waiterTask.value
            if deleteDirectory {
                guard let storeError = error as? WebMediaOfflineStoreError else {
                    XCTFail("Expected WebMediaOfflineStoreError.mediaNotFound, got \(String(describing: error))")
                    return
                }
                XCTAssertEqual(storeError, .mediaNotFound)
            } else {
                guard let storeError = error as? WebMediaOfflineStoreError else {
                    XCTFail("Expected WebMediaOfflineStoreError.downloadFailed, got \(String(describing: error))")
                    return
                }
                XCTAssertEqual(storeError, .downloadFailed)
            }
        }
    }

    // SB-2: Multibyte Japanese HTML/JSON error pages split at the 4096-byte probe limit must still be rejected as non-media.
    func testProbeMimeTypeRejectsMultibyteHTMLAndJSONSplitAt4096Bytes() async throws {
        // Construct payloads so a 3-byte UTF-8 character straddles byte index 4096.
        let htmlPrefix = "<!doctype html><html><body>"
        let htmlPad = String(repeating: "a", count: 4095 - htmlPrefix.utf8.count)
        let htmlBody = htmlPrefix + htmlPad + "あ" + String(repeating: "い", count: 20) + "</body></html>"

        let jsonPrefix = "{\"error\":\""
        let jsonPad = String(repeating: "x", count: 4095 - jsonPrefix.utf8.count)
        let jsonBody = jsonPrefix + jsonPad + "あ" + String(repeating: "う", count: 20) + "\"}"

        for body in [htmlBody, jsonBody] {
            let data = Data(body.utf8)
            XCTAssertGreaterThan(data.count, 4096)
            Wave15ProbeURLProtocol.handler = { request in
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/octet-stream"]
                )!
                return (response, data)
            }
            defer { Wave15ProbeURLProtocol.handler = nil }

            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [Wave15ProbeURLProtocol.self]
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }

            let streamer = WebMediaStreamer(urlSession: session)
            let item = WebMediaInfo(
                name: "Bad",
                src: "https://media.example.com/episode.mp4",
                pageSrc: "https://example.com/watch",
                pageTitle: "Watch",
                mimeType: "video/mp4",
                duration: 10,
                detected: true,
                tagId: "bad-mp4",
                isInvisible: false
            )
            do {
                _ = try await streamer.resolveMedia(item)
                XCTFail("Expected multibyte document error page to be rejected as non-media")
            } catch let error as WebMediaStreamer.PlaybackError {
                XCTAssertEqual(error, .couldNotDeterminePlayableMedia)
            }
        }
    }

    // SB-3 & SB-4: CSS length parsing in isElementVisible and readyState === 'interactive' in onReady.
    func testDetectorVisibilityParsesCSSLengthsAndRunsOnInteractiveReadyState() throws {
        let url = try XCTUnwrap(
            Bundle.module.url(forResource: "WebMediaDetectorScript", withExtension: "js", subdirectory: "UserScripts")
                ?? Bundle.module.url(forResource: "WebMediaDetectorScript", withExtension: "js")
        )
        let raw = try String(contentsOf: url, encoding: .utf8)
        let script = WebMediaScriptEngine.secureScript(
            handlerNamesMap: [
                "$<message_handler>": "mediaHandler",
                "$<tagUUID>": "tagId_w15",
                "$<sendMessageTimeout>": "smt_w15",
                "$<webMediaLongPressed>": "webMediaLongPressed_w15",
                "$<webMediaProcessDocumentLoad>": "webMediaProcessDocumentLoad_w15",
                "$<mediaCurrentTimeFromTag>": "mediaCurrentTimeFromTag_w15",
                "$<stopMediaPlayback>": "stopMediaPlayback_w15",
                "$<telemetryAttached>": "webMediaTelemetryAttached_w15",
                "$<telemetryHeartbeat>": "webMediaTelemetryHeartbeat_w15",
            ],
            securityToken: "w15-token",
            script: raw
        )

        let ctx = try XCTUnwrap(JSContext())
        var jsException: String?
        ctx.exceptionHandler = { _, exc in jsException = exc?.toString() }
        ctx.evaluateScript("""
        var __messages = [];
        var __listeners = [];
        var window = globalThis;
        window.top = window;
        window.innerWidth = 800;
        window.innerHeight = 600;
        window.location = { href: 'https://example.com/page', origin: 'https://example.com' };
        window.scrollX = 0;
        window.scrollY = 0;
        var crypto = { getRandomValues: function(arr) { arr[0] = 3; return arr; } };
        window.webkit = { messageHandlers: { mediaHandler: { postMessage: function(m) { __messages.push(m); } } } };
        window.__firefox__ = {
          includeOnce: function(name, fn) {
            function $(v) { return v; }
            $.postNativeMessage = function(h, m) { __messages.push(m); };
            fn($);
          }
        };
        function Element() {}
        function HTMLMediaElement() {}
        HTMLMediaElement.prototype = {};
        function HTMLVideoElement() {}
        function HTMLAudioElement() {}
        function makeVideo(src, widthCSS, heightCSS) {
          return {
            tagName: 'VIDEO',
            nodeName: 'VIDEO',
            currentSrc: src,
            src: src,
            duration: 30,
            paused: true,
            ended: false,
            muted: false,
            volume: 1,
            playbackRate: 1,
            readyState: 4,
            networkState: 1,
            title: 'Clip',
            offsetWidth: 0,
            offsetHeight: 0,
            parentNode: {},
            _style: { width: widthCSS, height: heightCSS, opacity: '1', display: 'block', visibility: 'visible' },
            getClientRects: function() { return []; },
            getBoundingClientRect: function() { return { left: 0, top: 0, width: 0, height: 0, right: 0, bottom: 0 }; },
            getAttribute: function() { return null; },
            hasAttribute: function() { return false; },
            querySelector: function() { return null; },
            querySelectorAll: function() { return []; },
            addEventListener: function() {},
          };
        }
        var hiddenVideo = makeVideo('https://example.com/hidden.mp4', '0px', '0px');
        var visibleVideo = makeVideo('https://example.com/visible.mp4', '320px', '180px');
        var document = {
          readyState: 'interactive',
          title: 'Test Page',
          elementsFromPoint: function() { return [hiddenVideo]; },
          querySelector: function() { return null; },
          querySelectorAll: function(sel) { return sel === 'video' ? [hiddenVideo, visibleVideo] : []; },
          addEventListener: function(name) { __listeners.push(name); },
        };
        window.document = document;
        function getComputedStyle(el) { return el._style; }
        function setTimeout(fn) { fn(); return 1; }
        function clearTimeout() {}
        """)
        ctx.evaluateScript(script)
        XCTAssertNil(jsException, "Detector script failed to load: \(jsException ?? "")")

        // SB-4: interactive readyState ran onReady immediately without waiting for DOMContentLoaded.
        let listeners = ctx.evaluateScript("__listeners")?.toArray() as? [String] ?? []
        XCTAssertFalse(listeners.contains("DOMContentLoaded"))

        // SB-3: long-press skips 0px x 0px hidden video and selects visible 320px x 180px video.
        ctx.evaluateScript("document.elementsFromPoint = function() { return [hiddenVideo, visibleVideo]; };")
        ctx.evaluateScript("__messages.length = 0;")
        ctx.evaluateScript("window.__firefox__.webMediaLongPressed_w15(10, 10, 'w15-token');")
        XCTAssertNil(jsException)
        let mixedMessages = ctx.evaluateScript("__messages")?.toArray() as? [[String: Any]] ?? []
        XCTAssertEqual(mixedMessages.count, 1)
        XCTAssertEqual(mixedMessages.first?["src"] as? String, "https://example.com/visible.mp4")

        ctx.evaluateScript("document.elementsFromPoint = function() { return [hiddenVideo]; };")
        ctx.evaluateScript("__messages.length = 0;")
        ctx.evaluateScript("window.__firefox__.webMediaLongPressed_w15(10, 10, 'w15-token');")
        XCTAssertNil(jsException)
        let hiddenOnlyMessages = ctx.evaluateScript("__messages")?.toArray() as? [[String: Any]] ?? []
        XCTAssertEqual(hiddenOnlyMessages.count, 0)
    }
}
