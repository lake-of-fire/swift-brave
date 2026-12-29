import Darwin
import Foundation
import JavaScriptCore
import XCTest
@testable import WebMedia

final class Wave8WebMediaRegressionTests: XCTestCase {
    // SB-1: Empty MIME type before semicolon and sliced Data header probing.
    func testMimeTypeEmptyBeforeSemicolonAndSlicedDataHeader() {
        let detectorFromEmpty = WebMediaMimeTypeDetector(mimeType: "; charset=utf-8")
        XCTAssertNil(detectorFromEmpty.mimeType)
        XCTAssertNil(detectorFromEmpty.fileExtension)

        let detectorFromSpaces = WebMediaMimeTypeDetector(mimeType: "   ; foo=bar")
        XCTAssertNil(detectorFromSpaces.mimeType)
        XCTAssertNil(detectorFromSpaces.fileExtension)

        let info = WebMediaInfo(
            name: "Item",
            src: "https://example.com/media",
            pageSrc: "https://example.com/watch",
            pageTitle: "Watch",
            mimeType: "; codecs=mp4a",
            duration: 10,
            detected: true,
            tagId: "tag-sb1",
            isInvisible: false
        )
        XCTAssertNil(info.normalizedMimeType)

        // Ogg magic bytes starting at a non-zero Data slice startIndex.
        let prefixed = Data([0xAA, 0xBB, 0xCC, 0x4F, 0x67, 0x67, 0x53, 0x00])
        let slice = prefixed.dropFirst(3)
        XCTAssertEqual(slice.startIndex, 3)
        let detectorFromSlice = WebMediaMimeTypeDetector(data: slice)
        XCTAssertEqual(detectorFromSlice.mimeType, "application/ogg")
        XCTAssertEqual(detectorFromSlice.fileExtension, "ogg")

        // MP4 ftyp header at offset 4 inside a non-zero startIndex slice.
        let mp4Prefixed = Data([0xFF, 0xEE, 0x00, 0x00, 0x00, 0x20, 0x66, 0x74, 0x79, 0x70])
        let mp4Slice = mp4Prefixed.dropFirst(2)
        XCTAssertEqual(mp4Slice.startIndex, 2)
        let mp4Detector = WebMediaMimeTypeDetector(data: mp4Slice)
        XCTAssertEqual(mp4Detector.mimeType, "video/mp4")
        XCTAssertEqual(mp4Detector.fileExtension, "mp4")
    }

    // SB-2: Restarting enqueueDownload with a scope transition clears stale downloaded state before transition.
    func testEnqueueDownloadRestartResetsMetadataBeforeScopeTransition() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wave8-webmedia-\(UUID().uuidString)", isDirectory: true)
        let persistentRoot = root.appendingPathComponent("persistent", isDirectory: true)
        let transientRoot = root.appendingPathComponent("transient", isDirectory: true)
        try FileManager.default.createDirectory(at: persistentRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: transientRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ImmediateMediaURLProtocol.self]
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

        let item = WebMediaInfo(
            name: "Episode 1",
            src: "https://media.example.com/ep1.mp4",
            pageSrc: "https://example.com/watch?v=ep1",
            pageTitle: "Watch",
            mimeType: "video/mp4",
            duration: 12,
            detected: true,
            tagId: "ep1",
            isInvisible: false
        )
        let resolved = ResolvedWebMedia(
            mediaInfo: item,
            url: URL(string: "https://media.example.com/ep1.mp4")!,
            mimeType: "video/mp4",
            resolutionMethod: .direct
        )

        let initial = try await store.enqueueDownload(resolved, storageScope: .transient, thumbnail: .none)
        let downloaded = try await store.waitForDownload(id: initial.id)
        // Remove payload so enqueueDownload enters shouldRestart with existing state == .downloaded.
        try FileManager.default.removeItem(at: downloaded.localMediaURL)

        var updatedItem = item
        updatedItem.name = "Episode 1 (Updated)"
        let restartedMedia = ResolvedWebMedia(
            mediaInfo: updatedItem,
            url: URL(string: "https://media.example.com/ep1.mp4")!,
            mimeType: "video/mp4",
            resolutionMethod: .direct
        )

        let restarted = try await store.enqueueDownload(restartedMedia, storageScope: .persistent, thumbnail: .none)
        XCTAssertEqual(restarted.storageScope, .persistent)
        XCTAssertEqual(restarted.mediaInfo.name, "Episode 1 (Updated)")
        let redownloaded = try await store.waitForDownload(id: restarted.id)
        XCTAssertEqual(redownloaded.storageScope, .persistent)
        XCTAssertEqual(redownloaded.mediaInfo.name, "Episode 1 (Updated)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: redownloaded.localMediaURL.path))
    }

    // SB-3: WebMediaPlaybackEvent decodes both nested Codable JSON and flat JS payloads.
    func testPlaybackEventDecodesNestedAndFlatJSON() throws {
        let snapshot = WebMediaPlaybackSnapshot(
            tagId: "vid-1",
            pageSrc: "https://example.com/watch",
            pageTitle: "Demo",
            src: "https://example.com/video.mp4",
            currentSrc: "https://example.com/video.mp4",
            mimeType: "video/mp4",
            mediaType: .video,
            currentTime: 4.5,
            duration: 120,
            paused: false,
            ended: false,
            playbackRate: 1.25,
            muted: false,
            volume: 0.8,
            readyState: 4,
            networkState: 2,
            presentationMode: .inline,
            isInvisible: false
        )
        let event = WebMediaPlaybackEvent(eventName: .timeupdate, snapshot: snapshot)

        // Nested Codable round-trip.
        let encoded = try JSONEncoder().encode(event)
        let decodedNested = try JSONDecoder().decode(WebMediaPlaybackEvent.self, from: encoded)
        XCTAssertEqual(decodedNested, event)

        // Flat JS dictionary format.
        let flat: [String: Any] = [
            "messageKind": "playback",
            "eventName": "play",
            "tagId": "vid-2",
            "pageSrc": "https://example.com/watch2",
            "src": "https://example.com/v2.mp4",
            "mediaType": "video",
            "currentTime": 2.0,
            "duration": 60.0,
            "paused": false,
        ]
        let decodedFlat = try XCTUnwrap(WebMediaPlaybackEvent.decode(from: flat))
        XCTAssertEqual(decodedFlat.eventName, .play)
        XCTAssertEqual(decodedFlat.snapshot.tagId, "vid-2")
        XCTAssertEqual(decodedFlat.snapshot.currentTime, 2.0)
        XCTAssertEqual(decodedFlat.snapshot.paused, false)
    }

    // SB-4: secureScript escapes JS string delimiters and line separators deterministically.
    func testSecureScriptEscapesSpecialCharactersAndIsDeterministic() throws {
        let specialToken = "tok'\\\"\n\r\u{2028}\u{2029}end"
        let handlers = [
            "$<b>": "b'\\name\n",
            "$<a>": "a'\\name\u{2028}\u{2029}",
        ]
        let body = "window.__captured = { token: SECURITY_TOKEN };"
        let first = WebMediaScriptEngine.secureScript(
            handlerNamesMap: handlers,
            securityToken: specialToken,
            script: body
        )
        let second = WebMediaScriptEngine.secureScript(
            handlerNamesMap: handlers,
            securityToken: specialToken,
            script: body
        )
        XCTAssertEqual(first, second)

        let ctx = try XCTUnwrap(JSContext())
        var jsException: String?
        ctx.exceptionHandler = { _, exc in jsException = exc?.toString() }
        ctx.evaluateScript("var window = {};")
        ctx.evaluateScript(first)
        XCTAssertNil(jsException, "secureScript output failed to evaluate: \(jsException ?? "")")
        XCTAssertEqual(ctx.evaluateScript("window.__captured.token")?.toString(), specialToken)
    }

    // SB-5: Non-finite durations never outrank finite durations or corrupt selection.
    func testCandidateSelectorHandlesNonFiniteDurations() {
        func makeCandidate(tag: String, duration: TimeInterval, name: String) -> WebMediaInfo {
            WebMediaInfo(
                name: name,
                src: "https://example.com/\(tag).mp4",
                pageSrc: "https://example.com/watch",
                pageTitle: "Watch",
                mimeType: "video/mp4",
                duration: duration,
                detected: true,
                tagId: tag,
                isInvisible: false
            )
        }

        let nanCandidate = makeCandidate(tag: "nan", duration: .nan, name: "Z")
        let infCandidate = makeCandidate(tag: "inf", duration: .infinity, name: "Y")
        let finiteCandidate = makeCandidate(tag: "fin", duration: 30, name: "A")
        let winner = WebMediaCandidateSelector.preferredCandidate(
            from: [nanCandidate, infCandidate, finiteCandidate],
            preferringAudio: false
        )
        XCTAssertEqual(winner?.tagId, "fin")

        let negInf = makeCandidate(tag: "ninf", duration: -.infinity, name: "A")
        let finiteShort = makeCandidate(tag: "short", duration: 5, name: "B")
        let winner2 = WebMediaCandidateSelector.preferredCandidate(
            from: [negInf, finiteShort],
            preferringAudio: false
        )
        XCTAssertEqual(winner2?.tagId, "short")
    }

    // SB-6: WebMediaCaptureDownloader applies WebMediaRequestRedirectPolicy over real loopback HTTP.
    func testCaptureDownloaderAppliesRedirectPolicyOverLoopback() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 5
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wave8-capture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Part A: Cross-origin redirect strips custom auth headers and normalizes Referer to origin.
        let server2 = try LoopbackHTTPServer { _ in
            "HTTP/1.1 200 OK\r\nContent-Type: video/mp4\r\nContent-Length: 11\r\nConnection: close\r\n\r\nvideo-bytes"
        }
        defer { server2.stop() }
        let server1 = try LoopbackHTTPServer { _ in
            "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:\(server2.port)/final.mp4\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        }
        defer { server1.stop() }

        let startURL = URL(string: "http://127.0.0.1:\(server1.port)/start.mp4")!
        let candidate = WebMediaCaptureCandidate(
            WebMediaInfo(
                name: "Redirected",
                src: startURL.absoluteString,
                pageSrc: "http://127.0.0.1:\(server1.port)/watch",
                pageTitle: "Watch",
                mimeType: "video/mp4",
                duration: 10,
                detected: true,
                tagId: "redir",
                isInvisible: false
            )
        )
        let resolvedA = WebMediaCaptureResolvedMedia(
            ResolvedWebMedia(
                mediaInfo: candidate.rawValue,
                url: startURL,
                mimeType: "video/mp4",
                requestHeaders: [
                    "X-Custom-Auth": "secret-token",
                    "Referer": "http://127.0.0.1:\(server1.port)/watch?token=abc",
                ],
                resolutionMethod: .direct
            )
        )

        let downloaded = try await WebMediaCaptureDownloader.download(
            resolvedA,
            using: session,
            temporaryDirectory: tempDir
        )
        XCTAssertEqual(try String(decoding: Data(contentsOf: downloaded.fileURL), as: UTF8.self), "video-bytes")
        let capturedHeaders = server2.waitForCapturedHeaders()
        XCTAssertNil(capturedHeaders["x-custom-auth"])
        XCTAssertEqual(capturedHeaders["referer"], "http://127.0.0.1:\(server1.port)/")

        // Part B: Excess redirect hops (> maximumRedirects = 8) are blocked and surface 302.
        let server3 = try LoopbackHTTPServer { _ in
            "HTTP/1.1 302 Found\r\nLocation: /loop\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        }
        defer { server3.stop() }

        let blockedURL = URL(string: "http://127.0.0.1:\(server3.port)/loop")!
        let resolvedB = WebMediaCaptureResolvedMedia(
            ResolvedWebMedia(
                mediaInfo: candidate.rawValue,
                url: blockedURL,
                mimeType: "video/mp4",
                resolutionMethod: .direct
            )
        )

        do {
            let result = try await WebMediaCaptureDownloader.download(
                resolvedB,
                using: session,
                temporaryDirectory: tempDir
            )
            XCTFail("Expected excessive redirect loop to be blocked, got \(result.response)")
        } catch let error as WebMediaOfflineStoreError {
            if case .invalidHTTPStatus(302) = error {
                // Expected.
            } else {
                XCTFail("Unexpected WebMediaOfflineStoreError: \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // SB-7: __firefox__.js generateToString uses target and Proxy deleteProperty handles values & hiddenProperties.
    func testFirefoxShimToStringAndProxyDeleteProperty() throws {
        let url = try XCTUnwrap(
            Bundle.module.url(forResource: "__firefox__", withExtension: "js", subdirectory: "UserScripts")
                ?? Bundle.module.url(forResource: "__firefox__", withExtension: "js")
        )
        let source = try String(contentsOf: url, encoding: .utf8)
        let ctx = try XCTUnwrap(JSContext())
        var jsException: String?
        ctx.exceptionHandler = { _, exc in jsException = exc?.toString() }
        ctx.evaluateScript("var window = globalThis; var webkit = { messageHandlers: {} }; var UserMessageHandler = {};")
        ctx.evaluateScript(source)
        XCTAssertNil(jsException, "__firefox__.js threw on load: \(jsException ?? "")")

        let check = ctx.evaluateScript("""
        (function() {
          var shim = window.__firefox__;
          var includeOnceToString = shim.includeOnce.toString();
          var wrappedObjectToString = '';
          shim.includeOnce('wave8-test', function($) {
            wrappedObjectToString = $({}).toString();
          });
          shim.wave8Prop = 123;
          var hadBefore = shim.wave8Prop === 123;
          var deletedNormal = delete shim.wave8Prop;
          var goneAfter = shim.wave8Prop === undefined;
          var deletedHidden = delete shim.includeOnce;
          var hiddenPreserved = typeof shim.includeOnce === 'function';
          return JSON.stringify({
            includeOnceToString: includeOnceToString,
            wrappedObjectToString: wrappedObjectToString,
            hadBefore: hadBefore,
            deletedNormal: deletedNormal,
            goneAfter: goneAfter,
            deletedHidden: deletedHidden,
            hiddenPreserved: hiddenPreserved
          });
        })();
        """)?.toString()
        XCTAssertNil(jsException, "__firefox__.js check threw: \(jsException ?? "")")
        let data = try XCTUnwrap(check?.data(using: .utf8))
        let dict = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(dict["includeOnceToString"] as? String, "function () {\n    [native code]\n}")
        XCTAssertEqual(dict["wrappedObjectToString"] as? String, "[object Object]")
        XCTAssertEqual(dict["hadBefore"] as? Bool, true)
        XCTAssertEqual(dict["deletedNormal"] as? Bool, true)
        XCTAssertEqual(dict["goneAfter"] as? Bool, true)
        XCTAssertEqual(dict["deletedHidden"] as? Bool, false)
        XCTAssertEqual(dict["hiddenPreserved"] as? Bool, true)
    }

    // SB-8: Detector script reports 'audio' for audio nodes and isolates cross-origin iframe exceptions.
    func testDetectorLongPressAudioTypeAndIframeIsolation() throws {
        let url = try XCTUnwrap(
            Bundle.module.url(forResource: "WebMediaDetectorScript", withExtension: "js", subdirectory: "UserScripts")
                ?? Bundle.module.url(forResource: "WebMediaDetectorScript", withExtension: "js")
        )
        let raw = try String(contentsOf: url, encoding: .utf8)
        let script = WebMediaScriptEngine.secureScript(
            handlerNamesMap: [
                "$<message_handler>": "mediaHandler",
                "$<tagUUID>": "tagId_test",
                "$<sendMessageTimeout>": "smt_test",
                "$<webMediaLongPressed>": "webMediaLongPressed_test",
                "$<webMediaProcessDocumentLoad>": "webMediaProcessDocumentLoad_test",
                "$<mediaCurrentTimeFromTag>": "mediaCurrentTimeFromTag_test",
                "$<stopMediaPlayback>": "stopMediaPlayback_test",
                "$<telemetryAttached>": "webMediaTelemetryAttached_test",
                "$<telemetryHeartbeat>": "webMediaTelemetryHeartbeat_test",
            ],
            securityToken: "test-token",
            script: raw
        )

        let ctx = try XCTUnwrap(JSContext())
        var jsException: String?
        ctx.exceptionHandler = { _, exc in jsException = exc?.toString() }
        ctx.evaluateScript("""
        var __messages = [];
        var window = globalThis;
        window.top = window;
        window.innerWidth = 800;
        window.innerHeight = 600;
        window.location = { href: 'https://example.com/page', origin: 'https://example.com' };
        window.scrollX = 0;
        window.scrollY = 0;
        var crypto = {
          getRandomValues: function(arr) { arr[0] = 7; return arr; }
        };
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
        function makeAudio(src) {
          return {
            tagName: 'AUDIO',
            nodeName: 'AUDIO',
            currentSrc: src,
            src: src,
            duration: 42,
            paused: true,
            ended: false,
            muted: false,
            volume: 1,
            playbackRate: 1,
            readyState: 4,
            networkState: 1,
            title: 'Podcast',
            offsetWidth: 100,
            offsetHeight: 40,
            parentNode: {},
            getClientRects: function() { return [{}]; },
            getBoundingClientRect: function() { return { left: 0, top: 0, width: 100, height: 40, right: 100, bottom: 40 }; },
            getAttribute: function() { return null; },
            hasAttribute: function() { return false; },
            querySelector: function() { return null; },
            querySelectorAll: function() { return []; },
            addEventListener: function() {},
          };
        }
        var goodFrameAudio = makeAudio('https://example.com/good-frame.mp3');
        var badFrame = {
          getBoundingClientRect: function() { throw new Error('cross-origin'); }
        };
        var goodFrame = {
          getBoundingClientRect: function() { return { left: 0, top: 0, width: 200, height: 100 }; },
          contentWindow: {
            document: {
              elementsFromPoint: function() { return [goodFrameAudio]; },
              querySelector: function() { return null; }
            }
          }
        };
        var document = {
          readyState: 'complete',
          title: 'Test Page',
          elementsFromPoint: function() { return []; },
          querySelector: function() { return null; },
          querySelectorAll: function(sel) {
            if (sel === 'iframe') return [badFrame, goodFrame];
            return [];
          },
          addEventListener: function() {},
        };
        window.document = document;
        function getComputedStyle() { return { display: 'block', visibility: 'visible', opacity: '1' }; }
        function setTimeout(fn) { fn(); return 1; }
        function clearTimeout() {}
        """)
        ctx.evaluateScript(script)
        XCTAssertNil(jsException, "Detector script failed to load: \(jsException ?? "")")
        ctx.evaluateScript("__messages.length = 0;")
        ctx.evaluateScript("window.__firefox__.webMediaLongPressed_test(10, 10, 'test-token');")
        XCTAssertNil(jsException, "Detector long press threw: \(jsException ?? "")")

        XCTAssertEqual(ctx.evaluateScript("__messages.length")?.toInt32(), 1)
        XCTAssertEqual(ctx.evaluateScript("__messages[0].src")?.toString(), "https://example.com/good-frame.mp3")
        XCTAssertEqual(ctx.evaluateScript("__messages[0].mimeType")?.toString(), "audio")
    }
}

private final class ImmediateMediaURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let data = Data("video-bytes".utf8)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "video/mp4", "Content-Length": "\(data.count)"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class LoopbackHTTPServer: @unchecked Sendable {
    let port: UInt16
    private let listenFD: Int32
    private let lock = NSLock()
    private let requestHandled = DispatchSemaphore(value: 0)
    private var capturedHeaders: [String: String] = [:]
    private var stopped = false

    init(responseProvider: @escaping @Sendable ([String: String]) -> String) throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var reuse: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0, Darwin.listen(fd, 4) == 0 else {
            let code = errno
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }

        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(fd, sockPtr, &boundLen)
            }
        }
        guard nameResult == 0 else {
            let code = errno
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }

        self.listenFD = fd
        self.port = UInt16(bigEndian: boundAddr.sin_port)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            while true {
                let clientFD = Darwin.accept(self.listenFD, nil, nil)
                if clientFD < 0 { break }
                var buffer = [UInt8](repeating: 0, count: 8192)
                let count = Darwin.recv(clientFD, &buffer, buffer.count, 0)
                let rawRequest = count > 0 ? String(decoding: buffer.prefix(count), as: UTF8.self) : ""
                let headers = Self.parseHeaders(rawRequest)
                self.lock.lock()
                self.capturedHeaders = headers
                let shouldStop = self.stopped
                self.lock.unlock()
                if !shouldStop {
                    let response = responseProvider(headers)
                    let bytes = Array(response.utf8)
                    bytes.withUnsafeBytes { rawBuf in
                        guard let base = rawBuf.baseAddress else { return }
                        var sent = 0
                        while sent < rawBuf.count {
                            let written = Darwin.send(clientFD, base.advanced(by: sent), rawBuf.count - sent, 0)
                            if written <= 0 { break }
                            sent += written
                        }
                    }
                }
                Darwin.close(clientFD)
                self.requestHandled.signal()
            }
        }
    }

    func waitForCapturedHeaders(timeout: TimeInterval = 5) -> [String: String] {
        _ = requestHandled.wait(timeout: .now() + timeout)
        lock.lock()
        defer { lock.unlock() }
        return capturedHeaders
    }

    func stop() {
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        stopped = true
        lock.unlock()
        Darwin.shutdown(listenFD, SHUT_RDWR)
        Darwin.close(listenFD)
    }

    private static func parseHeaders(_ raw: String) -> [String: String] {
        var headers: [String: String] = [:]
        let lines = raw.components(separatedBy: "\r\n")
        for line in lines.dropFirst() {
            if line.isEmpty { break }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }
        return headers
    }
}
