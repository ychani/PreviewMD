import MdReaderCore
import SwiftUI
import UnivocalClient
import WebKit
import XCTest
@testable import MdReader

/// Read Aloud clicked while the preview page is still loading, and after the
/// page that spoke last is gone: the real preview view, page and bridge, with
/// a stand-in for Univocal (NAR-1528).
@MainActor
final class ReadAloudEarlyClickTests: XCTestCase {
    private final class Session: ReadAloudSession, @unchecked Sendable {
        let id = "s"
        let events = AsyncStream<ReadingEvent> { _ in }
        func stop() async throws {}
        func seek(toUTF16Offset offset: Int) async throws {}
    }

    private final class Backend: ReadAloudBackend, @unchecked Sendable {
        private let lock = NSLock()
        private var _texts: [String] = []
        var texts: [String] { lock.withLock { _texts } }

        func availability() -> UnivocalAvailability {
            .installed(appURL: URL(fileURLWithPath: "/Applications"), running: true)
        }
        func connectionStates() -> AsyncStream<UnivocalConnectionState> { AsyncStream { _ in } }
        func startReading(_ request: ReadRequest) async throws -> any ReadAloudSession {
            lock.withLock { _texts.append(request.text) }
            return Session()
        }
        func readRequests() -> AsyncStream<UnivocalReadRequest> { AsyncStream { _ in } }
        func accept(_ request: UnivocalReadRequest) async throws {}
        func decline(_ request: UnivocalReadRequest, reason: UnivocalDeclineReason, detail: String?) async throws {}
        func startReading(_ request: ReadRequest, answering hotkey: UnivocalReadRequest) async throws
            -> any ReadAloudSession { try await startReading(request) }
        func connectIfAuthorized() async throws -> Bool { false }
        func connectForWake(requestId: String) async throws {}
        func serverAppearances() -> AsyncStream<UnivocalDiscovery> { AsyncStream { _ in } }
    }

    private var backend: Backend!
    private var controller: ReadAloudController!
    private var ready = 0
    private var windows: [NSWindow] = []

    override func setUp() async throws {
        backend = Backend()
        controller = ReadAloudController(backend: backend, openURL: { _ in })
        ready = 0
    }

    override func tearDown() async throws {
        controller.stop()
        for window in windows { window.contentView = nil; window.orderOut(nil) }
        windows = []
        controller = nil
        backend = nil
    }

    /// A window with a preview of `markdown`, as `PreviewPane` sets it up.
    @discardableResult
    private func openPreview(_ markdown: String) -> NSWindow {
        open(NSHostingView(rootView: MarkdownPreviewView(
            markdownText: markdown,
            onReadAloudMessage: { [weak self] message, webView in
                if case .ready = message { self?.ready += 1 }
                self?.controller.handle(message, from: webView)
            })))
    }

    private func open(_ view: NSView) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 700, height: 500),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderFrontRegardless()
        window.contentView?.layoutSubtreeIfNeeded()
        windows.append(window)
        return window
    }

    private func spin(_ what: String, _ seconds: TimeInterval = 20, _ done: () -> Bool) {
        let deadline = Date().addingTimeInterval(seconds)
        while !done() {
            guard Date() < deadline else { return XCTFail("timed out: \(what); status \(controller.status)") }
            autoreleasepool { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        }
    }

    func testClickBeforeThePageIsReadyReadsTheDocument() {
        openPreview("Hello there.")
        XCTAssertEqual(ready, 0, "the click must come first")
        controller.readAloud()
        spin("a reading") { !backend.texts.isEmpty || !controller.status.isActive }
        XCTAssertEqual(backend.texts, ["Hello there.\n\n"])
        XCTAssertNil(controller.notice)
    }

    /// `ready` comes before the first render: the request must not find an
    /// empty page.
    func testClickRightAtReadyReadsTheDocument() {
        openPreview("Hello there.")
        spin("ready") { ready == 1 }
        controller.readAloud()
        spin("a reading") { !backend.texts.isEmpty || !controller.status.isActive }
        XCTAssertEqual(backend.texts, ["Hello there.\n\n"])
        XCTAssertNil(controller.notice)
    }

    /// The app's own state and preview pane: a click while the file is still
    /// being read waits for its text, both for the first document and with
    /// the page already up (which then shows an empty placeholder).
    func testClickWhileTheFileIsBeingReadReadsThatFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let state = AppState(readAloud: controller)
        var pane: NSWindow?
        for (i, text) in ["First file.", "Second file."].enumerated() {
            let url = dir.appendingPathComponent("\(i).md")
            try text.write(to: url, atomically: true, encoding: .utf8)
            state.selectFile(MarkdownFile(url: url))
            if pane == nil { pane = open(NSHostingView(rootView: PreviewPane().environmentObject(state))) }
            XCTAssertTrue(state.isReadingFile, "the click must come first")
            controller.readAloud()
            spin("a reading") { backend.texts.count > i || !controller.status.isActive }
            XCTAssertEqual(backend.texts.last, text + "\n\n")
            XCTAssertNil(controller.notice)
            spin("rendered") { !state.isLoading }
        }
        XCTAssertEqual(backend.texts.count, 2)
    }

    /// Two windows; the one whose page spoke last is closed and its web view
    /// released. The other one is still there to read.
    func testClickAfterTheLastPageIsReleasedReadsTheOneOnScreen() {
        openPreview("First window.")
        spin("first ready") { ready == 1 }
        weak var last: WKWebView?
        autoreleasepool {
            let second = openPreview("Second window.")
            spin("second ready") { ready == 2 }
            last = controller.bridge.webView
            second.contentView = nil
            second.orderOut(nil)
            windows.removeLast()
        }
        XCTAssertFalse(windows.isEmpty)
        spin("the second page to be released") { last == nil }
        controller.readAloud()
        spin("a reading") { !backend.texts.isEmpty || !controller.status.isActive }
        XCTAssertEqual(backend.texts, ["First window.\n\n"])
    }
}
