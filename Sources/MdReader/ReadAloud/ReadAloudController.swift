import AppKit
import MdReaderCore
import UnivocalClient
import WebKit

/// Read Aloud: Univocal speaks the previewed document and reports the word
/// and sentence it is on; the preview highlights them (read-aloud.js).
///
/// Flow on play: ask the page for its text → `backend.startReading` (which
/// connects, launching Univocal and waiting for the user's approval in
/// Univocal if needed) → forward the session's word/sentence events to the
/// page. Reading stops on a document switch and on Edit view; a document
/// edit mid-session restarts at the re-mapped current sentence.
///
/// PreviewMD only starts a reading. Univocal's floating pill is the one
/// transport control (play/pause, previous/next sentence, speed, voice,
/// stop); its actions arrive as ordinary session events (`state`,
/// `sentence`/`word`, `rate`, `ended{stopped}`), which this controller
/// follows. Univocal's ⌥⇧R also pauses/resumes a reading server-side.
///
/// Nothing launches Univocal before a click, and without Univocal installed
/// Read Aloud only offers its download page.
///
/// Univocal's own read hotkey (⌥⇧R, SPEC §16): PreviewMD announces
/// `hotkey-target` and connects quietly at launch (and whenever Univocal
/// starts) if the user allowed it before — never prompting, never launching
/// Univocal. When the hotkey is pressed with PreviewMD frontmost, Univocal
/// sends a `readRequest` and PreviewMD reads in place
/// (`handleReadRequest(_:)`): in the preview from the selection, else from
/// the first visible block; in the editor (Edit view, or Split view with the
/// editor focused) the raw text from the selection or caret, highlighted in
/// the editor. A second press pauses/resumes — Univocal does that itself.
@MainActor
final class ReadAloudController: ObservableObject {
    enum Status: Equatable {
        /// Univocal is not installed: the toolbar button says "Read
        /// Aloud" and a click offers the download.
        case unavailable
        /// Only a Univocal too old for Connect is installed: the same,
        /// and the popover asks for a newer one.
        case outdated
        case idle
        /// Launching, connecting or loading; optional detail from Univocal.
        case starting(String?)
        /// Univocal is asking the user to allow PreviewMD.
        case awaitingConsent
        /// Univocal didn't allow PreviewMD (or access was removed); the
        /// message explains, and the next click asks again.
        case unauthorized(String)
        case playing
        case paused
        /// The last attempt failed; cleared by the next action.
        case failed(String)

        /// A session is reading (or paused in Univocal's pill).
        var isReading: Bool { self == .playing || self == .paused }

        /// A session is starting or running.
        var isActive: Bool {
            switch self {
            case .starting, .awaitingConsent, .playing, .paused: return true
            default: return false
            }
        }
    }

    @Published private(set) var status: Status {
        didSet { noteClickOutcome() }
    }

    /// Why the last Read Aloud click didn't start a reading, shown in a
    /// popover on the toolbar button until dismissed. Without it a click
    /// that fails at once (e.g. while access is revoked) looks like nothing
    /// happened: the message was only in the tooltip.
    @Published var notice: String? {
        didSet { if notice == nil { noticeDownload = nil } }
    }

    /// Set when the notice is about a missing or too-old Univocal: the
    /// popover then offers its download page.
    @Published private(set) var noticeDownload: DownloadPrompt?

    /// The Read Aloud command was used and its outcome is not known yet.
    private var awaitingClickOutcome = false

    /// The range being read. Not published: they change several times a
    /// second and only the page shows them.
    private(set) var currentWord: Range<Int>?
    private(set) var currentSentence: Range<Int>?
    /// The page's highlight mechanism ("css-highlight" or "mark"), for
    /// diagnostics.
    private(set) var highlightMode: String?

    /// The document's display name, sent to Univocal as `meta.title`.
    var documentTitle: () -> String? = { nil }

    /// What Univocal's hotkey would read right now (decided by `AppState`
    /// from the selected document, the key window and the view mode).
    enum HotkeySource {
        /// No document, or it failed to load → `noContent`.
        case noDocument
        /// No document window (only a panel, or none) → `notFocused`.
        case noWindow
        /// The document is still being read from disk → `busy`.
        case loading
        /// Read the preview.
        case preview
        /// Read the editor; nil when the editor is in front but its text
        /// view can't be found → `other`/"editView" (Univocal reads the raw
        /// selection in its panel).
        case editor((any ReadAloudEditorSurface)?)
    }

    var hotkeySource: () -> HotkeySource = { .noDocument }

    /// The selected document is still being read or rendered: the page shows
    /// a placeholder, not its text. `documentDidLoad()` follows.
    var isDocumentLoading: () -> Bool = { false }

    /// Why Read Aloud can't run yet: shown in the toolbar popover, which
    /// offers the download page.
    enum DownloadPrompt: Equatable {
        case missing, outdated

        var message: String {
            switch self {
            case .missing: return "Read aloud requires the Univocal app."
            case .outdated: return "Read aloud requires Univocal 0.3.29 or later."
            }
        }

        var detail: String {
            switch self {
            case .missing: return "Download Univocal, then click Read Aloud again."
            case .outdated: return "Download the latest Univocal, then click Read Aloud again."
            }
        }
    }

    let bridge: ReadAloudWebBridging
    private let backend: ReadAloudBackend
    private let openURL: (URL) -> Void

    /// Bumped whenever a session (or an attempt) is abandoned; work started
    /// for an older token is dropped.
    private var sessionToken = 0
    private var requestCounter = 0
    /// The `requestText` the page has not answered yet.
    private var pendingRequest: Int?
    /// The page that posted the text being read. Its generation stamps are
    /// only meaningful to that page; any other page gets the text itself.
    private var textSource: ObjectIdentifier?
    private var startTask: Task<Void, Never>?
    private var eventTask: Task<Void, Never>?
    private var connectionTask: Task<Void, Never>?
    private var session: (any ReadAloudSession)?
    private(set) var sessionText: String?
    private var sessionGeneration: Int?
    /// An edit arrived while paused: restart there when Univocal resumes.
    private var pendingRestart: (text: String, startOffset: Int, generation: Int)?
    /// A non-fatal session error, reported if the session then ends.
    private var lastSessionError: UnivocalError?
    private var serverCapabilities: Set<String>?
    nonisolated(unsafe) private var activationObserver: NSObjectProtocol?

    /// The hotkey request the current attempt answers (until it ends).
    private var hotkeyRequest: UnivocalReadRequest?
    /// Where the pending `requestText` should start (hotkey reads).
    private var pendingPrefer: ReadAloudBridge.StartPreference?
    /// `readAccepted` in flight; the answering `read` goes out after it.
    private var acceptTask: Task<Void, Never>?
    /// The editor being read (hotkey reads in Edit/Split view); nil while
    /// reading the preview.
    private var editor: (any ReadAloudEditorSurface)?
    nonisolated(unsafe) private var hotkeyTasks: [Task<Void, Never>] = []

    /// How long a click waits for the page's text, loading included.
    var textTimeout: Duration = .seconds(5)
    /// A hotkey read is declined (`busy`) when the page's text is not in
    /// hand this long before Univocal's `acceptedMs` deadline.
    static let hotkeyMargin: Duration = .milliseconds(150)
    /// Univocal's default `limits.maxTextBytes`.
    static let maxTextBytes = 8 * 1024 * 1024

    init(
        backend: ReadAloudBackend = UnivocalBackend(),
        bridge: ReadAloudWebBridging? = nil,
        openURL: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) }
    ) {
        self.backend = backend
        self.bridge = bridge ?? ReadAloudWebBridge()
        self.openURL = openURL
        status = Self.status(for: backend.availability())
        // The user may have just installed (or removed) Univocal.
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshAvailability() }
        }
    }

    deinit {
        if let activationObserver { NotificationCenter.default.removeObserver(activationObserver) }
        for task in hotkeyTasks { task.cancel() }
    }

    // MARK: - Actions

    /// The Read Aloud command (toolbar, ⇧⌘R): starts reading the preview
    /// from the top; without Univocal (or with one too old), says so in the
    /// toolbar popover, which offers the download page.
    /// Does nothing while a reading is starting or running — Univocal's pill
    /// (or its ⌥⇧R) pauses, skips and stops it.
    func readAloud() {
        switch status {
        case .unavailable, .outdated, .idle, .failed, .unauthorized:
            notice = nil
            refreshAvailability(force: true)
            if status == .unavailable || status == .outdated {
                let prompt: DownloadPrompt = status == .outdated ? .outdated : .missing
                noticeDownload = prompt
                notice = prompt.message
            } else {
                awaitingClickOutcome = true
                start()
            }
        case .starting, .awaitingConsent, .playing, .paused:
            break
        }
    }

    /// A click's attempt ended: if it failed, say why in the popover.
    private func noteClickOutcome() {
        guard awaitingClickOutcome else { return }
        switch status {
        case .starting, .awaitingConsent:
            return
        case .failed(let message), .unauthorized(let message):
            notice = message
        case .unavailable, .outdated, .idle, .playing, .paused:
            break
        }
        awaitingClickOutcome = false
    }

    /// Stops reading (or the attempt to start) and clears the highlights.
    /// Not a user control: a document switch, Edit view or an editor edit
    /// ends the reading this way.
    func stop() {
        guard status.isActive || session != nil || pendingRequest != nil else { return }
        let old = session
        endSession()
        if let old { Task { try? await old.stop() } }
        status = .idle
        refreshAvailability()
    }

    /// The selected document changed (or closed).
    func documentDidChange() {
        stop()
    }

    /// The selected document's text is on the page now.
    func documentDidLoad() {
        askForText()
    }

    /// The view mode changed. Edit view has no preview to highlight, and
    /// the editor an editor reading highlights is replaced in any switch.
    func viewModeDidChange(toEdit: Bool) {
        if toEdit || editor != nil { stop() }
    }

    func seek(toUTF16Offset offset: Int) {
        guard let session, status == .playing || status == .paused else { return }
        if let serverCapabilities, !serverCapabilities.contains("seek") { return }
        Task { try? await session.seek(toUTF16Offset: offset) }
    }

    /// Where the in-app Get Univocal buttons go: a univocalapp.com redirect
    /// that is counted in Cloudflare (the README uses /go/previewmd), so the
    /// app's clicks can be told apart from the plain home page.
    static let downloadURL = URL(string: "https://univocalapp.com/go/previewmd-app")!

    func openDownloadPage() {
        openURL(Self.downloadURL)
    }

    /// The popover's Download button.
    func downloadFromNotice() {
        notice = nil
        openDownloadPage()
    }

    /// Re-checks whether Univocal is installed. Leaves a running session and
    /// a shown failure alone unless `force`.
    func refreshAvailability(force: Bool = false) {
        guard !status.isActive else { return }
        let found = Self.status(for: backend.availability())
        if found != .idle {
            if status != found { status = found }
        } else if status == .unavailable || status == .outdated || (force && status != .idle) {
            status = .idle
        }
    }

    private static func status(for availability: UnivocalAvailability) -> Status {
        switch availability {
        case .notInstalled: return .unavailable
        case .outdated: return .outdated
        case .installed: return .idle
        }
    }

    // MARK: - Univocal's read hotkey (SPEC §16)

    /// Starts answering Univocal's hotkey: consumes `readRequests()` and
    /// keeps a quiet connection whenever Univocal runs (SPEC §16.9). Once.
    func startHotkeyIntegration() {
        guard hotkeyTasks.isEmpty else { return }
        let requests = backend.readRequests()
        hotkeyTasks.append(Task { [weak self] in
            for await request in requests {
                guard let self else { return }
                self.handleReadRequest(request)
            }
        })
        let backend = backend
        let appearances = backend.serverAppearances()
        hotkeyTasks.append(Task {
            // Quiet: only with a stored grant and Univocal already running.
            _ = try? await backend.connectIfAuthorized()
            for await _ in appearances {
                _ = try? await backend.connectIfAuthorized()
            }
        })
        let states = backend.connectionStates()
        hotkeyTasks.append(Task {
            // Lost the connection while Univocal keeps running: a few
            // quiet retries; after that, wait for its next launch.
            var wasConnected = false
            for await state in states {
                if case .connected = state {
                    wasConnected = true
                } else if state == .disconnected, wasConnected {
                    wasConnected = false
                    for delay in [1, 2, 4] {
                        try? await Task.sleep(for: .seconds(delay))
                        if Task.isCancelled { return }
                        if (try? await backend.connectIfAuthorized()) == true { break }
                    }
                }
            }
        })
    }

    /// Univocal opened PreviewMD's wake URL (SPEC §16.5): connect and name
    /// the request, which then arrives on `readRequests()`. No window,
    /// document or activation changes.
    /// After a revoke, this is Univocal's Connect button being clicked: once
    /// connected, the crossed-out speaker goes back to Read Aloud.
    func handleWakeURL(requestId: String) {
        Task { [weak self, backend] in
            guard (try? await backend.connectForWake(requestId: requestId)) != nil else { return }
            guard let self, case .unauthorized = self.status else { return }
            self.status = .idle
        }
    }

    /// Answers one hotkey request: a `read` from the preview or the editor,
    /// or a `readDecline` so Univocal reads in its own panel.
    func handleReadRequest(_ request: UnivocalReadRequest) {
        let source = hotkeySource()
        switch source {
        case .noDocument:
            return decline(request, .noContent, nil)
        case .noWindow:
            return decline(request, .notFocused, nil)
        case .loading:
            return decline(request, .busy, "loading")
        case .editor(nil):
            return decline(request, .other, "editView")
        case .preview, .editor:
            break
        }
        // A reading the user started here is still starting (waiting for
        // the page or for approval in Univocal). An older hotkey attempt is
        // simply replaced: Univocal dropped it (newest press wins).
        if session == nil, startTask != nil || pendingRequest != nil, hotkeyRequest == nil {
            return decline(request, .busy, "starting")
        }
        // A session of ours that is still running was preempted by
        // Univocal before it asked (its `ended` follows); end it here.
        switch source {
        case .editor(let surface?):
            answerFromEditor(request, surface)
        case .preview:
            answerFromPreview(request)
        default:
            break
        }
    }

    private func answerFromPreview(_ request: UnivocalReadRequest) {
        endSession()
        awaitingClickOutcome = false
        requestCounter &+= 1
        let textRequest = requestCounter
        pendingRequest = textRequest
        pendingPrefer = request.prefer == .document ? .document : .selection
        hotkeyRequest = request
        status = .starting(nil)
        observeConnection()
        // The page answers asynchronously: buy time first (SPEC §16.6).
        acceptTask = Task { [backend] in try? await backend.accept(request) }
        askForText()
        let token = sessionToken
        Task { [weak self] in
            try? await Task.sleep(until: request.acceptedDeadline - Self.hotkeyMargin, clock: .continuous)
            guard let self, token == self.sessionToken, self.pendingRequest == textRequest else { return }
            self.abandon(request, .busy, "textTimeout")
        }
    }

    /// The editor's raw text, from the selection's start (or the caret)
    /// for `prefer: selection`, from the first visible line for
    /// `prefer: document`. The text is in hand, so no `readAccepted`.
    private func answerFromEditor(_ request: UnivocalReadRequest, _ surface: any ReadAloudEditorSurface) {
        let text = surface.text
        guard text.contains(where: { !$0.isWhitespace }) else { return decline(request, .noContent, "emptyEditor") }
        guard text.utf8.count <= Self.maxTextBytes else { return decline(request, .other, "tooLarge") }
        guard let startOffset = Self.editorStartOffset(
            text: text, selection: surface.selectedRange, focused: surface.isFocused,
            prefer: request.prefer, visibleStart: surface.visibleStartOffset())
        else { return decline(request, .noContent, "nothingAfterCursor") }
        endSession()
        awaitingClickOutcome = false
        editor = surface
        hotkeyRequest = request
        let token = sessionToken
        // Any edit ends the reading: its offsets no longer match the text.
        surface.onInvalidate = { [weak self] in
            guard let self, token == self.sessionToken else { return }
            self.stop()
        }
        status = .starting(nil)
        begin(text: text, startOffset: startOffset, generation: nil, replacing: nil)
    }

    /// Where a hotkey read of the editor starts (a UTF-16 offset into
    /// `text`), or nil when nothing readable follows it (→ `noContent`).
    /// A selection wins; else the caret, but only while the editor has
    /// focus; else — and for `prefer: document` — the first visible line.
    static func editorStartOffset(text: String, selection: NSRange, focused: Bool,
                                  prefer: UnivocalReadRequest.Preference, visibleStart: Int) -> Int? {
        let ns = text as NSString
        var start: Int
        switch prefer {
        case .document:
            start = visibleStart
        case .selection:
            if selection.location != NSNotFound, selection.length > 0 {
                start = selection.location
            } else if focused, selection.location != NSNotFound {
                start = selection.location
            } else {
                start = visibleStart
            }
        }
        start = max(0, min(start, ns.length))
        let rest = ns.substring(from: start)
        return rest.contains(where: { !$0.isWhitespace && !$0.isPunctuation }) ? start : nil
    }

    /// Gives up on a hotkey request: Univocal reads in its panel instead.
    private func abandon(_ request: UnivocalReadRequest, _ reason: UnivocalDeclineReason, _ detail: String?) {
        endSession()
        status = .idle
        refreshAvailability()
        decline(request, reason, detail)
    }

    private func decline(_ request: UnivocalReadRequest, _ reason: UnivocalDeclineReason, _ detail: String?) {
        Task { [backend] in try? await backend.decline(request, reason: reason, detail: detail) }
    }

    // MARK: - Page messages

    func handle(_ message: ReadAloudBridge.Message, from webView: WKWebView?) {
        if let webView { bridge.webView = webView }
        switch message {
        case .ready(let mode):
            // A new page (the shell loaded or reloaded): generation stamps
            // from the old one mean nothing here.
            highlightMode = mode
            textSource = nil
            if pendingRequest != nil {
                askForText()
            } else if session != nil, editor == nil, let text = sessionText {
                bridge.reattach(text: text, word: currentWord, sentence: currentSentence)
            }
        case .text(let text, let generation, let request, let startOffset):
            guard request == pendingRequest else { return }
            pendingRequest = nil
            textSource = webView.map(ObjectIdentifier.init)
            begin(text: text, startOffset: hotkeyRequest == nil ? 0 : startOffset,
                  generation: generation, replacing: nil)
        case .textChanged(let text, let startOffset, let generation):
            guard sessionText != nil, editor == nil else { return }
            textSource = webView.map(ObjectIdentifier.init)
            if status == .paused {
                pendingRestart = (text, startOffset, generation)
            } else {
                restartSession(text: text, startOffset: startOffset, generation: generation)
            }
        case .seek(let offset):
            seek(toUTF16Offset: offset)
        case .error(let code, let request):
            guard (request != nil && request == pendingRequest)
                    || (request == nil && sessionText != nil && editor == nil)
            else { return }
            if request != nil, let hotkey = hotkeyRequest {
                // Nothing to read here: Univocal falls back to its panel.
                abandon(hotkey, code == "noContent" ? .noContent : .other, code == "noContent" ? nil : code)
                return
            }
            let old = session
            endSession()
            if let old { Task { try? await old.stop() } }
            if code == "noContent" && request == nil {
                // Everything was deleted mid-session: nothing left to read.
                status = .idle
            } else {
                status = .failed(code == "tooLarge"
                                 ? "This document is too long to read aloud"
                                 : "There is no text to read in this document")
            }
        }
    }

    // MARK: - Sessions

    /// Asks the page for the text the current attempt waits for. A page that
    /// is still loading is asked at its `ready`, a document that is still
    /// being read at `documentDidLoad()`; the attempt's timeout is the limit.
    private func askForText() {
        guard let request = pendingRequest, !isDocumentLoading() else { return }
        bridge.requestText(request: request, prefer: pendingPrefer)
    }

    private func start() {
        endSession()
        requestCounter &+= 1
        let request = requestCounter
        pendingRequest = request
        status = .starting(nil)
        observeConnection()
        askForText()
        let token = sessionToken
        let timeout = textTimeout
        Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard let self, token == self.sessionToken, self.pendingRequest == request else { return }
            self.endSession()
            self.status = .failed("The preview isn't ready")
        }
    }

    /// Starts a session on `text`; with `replacing`, stops that one first.
    /// While `hotkeyRequest` is set the session answers it. `generation` is
    /// the page's stamp for preview text (nil for the editor).
    private func begin(text: String, startOffset: Int, generation: Int?,
                       replacing old: (any ReadAloudSession)?) {
        let token = sessionToken
        var request = ReadRequest(text: text)
        request.startOffset = startOffset
        request.title = documentTitle()
        sessionText = text
        sessionGeneration = generation
        currentWord = nil
        currentSentence = nil
        if case .starting = status {} else { status = .starting(nil) }
        observeConnection()
        let hotkey = hotkeyRequest
        let accepted = acceptTask
        startTask = Task { [weak self, backend] in
            if let old { try? await old.stop() }
            do {
                let session: any ReadAloudSession
                if let hotkey {
                    // `readAccepted` must reach Univocal before the `read`.
                    await accepted?.value
                    session = try await backend.startReading(request, answering: hotkey)
                } else {
                    session = try await backend.startReading(request)
                }
                guard let self, token == self.sessionToken else {
                    try? await session.stop()
                    return
                }
                self.attach(session, token: token)
            } catch let error as UnivocalError where hotkey != nil && error.code == .unknownRequest {
                // Too late: Univocal already read in its panel. Not a failure.
                guard let self, token == self.sessionToken else { return }
                self.endSession()
                self.status = .idle
                self.refreshAvailability()
            } catch {
                guard let self, token == self.sessionToken else { return }
                self.fail(with: error)
            }
        }
    }

    private func attach(_ session: any ReadAloudSession, token: Int) {
        self.session = session
        startTask = nil
        if editor != nil {
            // Highlights go to the editor; the page stays inactive.
        } else if let generation = sessionGeneration, let webView = bridge.webView,
           ObjectIdentifier(webView) == textSource {
            bridge.activate(generation: generation)
        } else if let text = sessionText {
            bridge.reattach(text: text, word: nil, sentence: nil)
        }
        eventTask = Task { [weak self] in
            for await event in session.events {
                guard let self, token == self.sessionToken else { return }
                self.handle(event)
            }
            // The stream finished without `.ended` (should not happen).
            guard let self, token == self.sessionToken else { return }
            self.finish(.error)
        }
    }

    private func handle(_ event: ReadingEvent) {
        switch event {
        case .state(.loading, let detail):
            status = .starting(detail)
        case .state(.playing, _):
            if let restart = pendingRestart {
                // Univocal resumed after an edit: read the edited text.
                restartSession(text: restart.text, startOffset: restart.startOffset,
                               generation: restart.generation)
                return
            }
            status = .playing
        case .state(.paused, _):
            status = .paused
        case .sentence(let range):
            currentSentence = range
            currentWord = nil
            paint(word: nil, sentence: range)
        case .word(let range):
            currentWord = range
            paint(word: range, sentence: currentSentence)
        case .progress, .rate:
            break
        case .error(let error):
            lastSessionError = error
        case .ended(let reason, _):
            finish(reason)
        }
    }

    private func paint(word: Range<Int>?, sentence: Range<Int>?) {
        if let editor {
            editor.paint(word: word, sentence: sentence)
        } else {
            bridge.apply(word: word, sentence: sentence)
        }
    }

    private func finish(_ reason: EndReason) {
        let error = lastSessionError
        endSession()
        switch reason {
        case .finished, .stopped, .preempted:
            // Preempted: Univocal (or another app) started reading; nothing
            // to report.
            status = .idle
            refreshAvailability()
        case .revoked:
            status = .unauthorized(Self.revokedMessage)
        case .error:
            if error?.code == .unauthorized {
                status = .unauthorized(Self.revokedMessage)
            } else {
                status = .failed(Self.message(for: error))
            }
        }
    }

    private func restartSession(text: String, startOffset: Int, generation: Int) {
        let old = session
        endSession()
        status = .starting(nil)
        begin(text: text, startOffset: startOffset, generation: generation, replacing: old)
    }

    private func fail(with error: Error) {
        let error = error as? UnivocalError
        endSession()
        switch error?.code {
        case .notInstalled?:
            status = .unavailable
        case .consentDenied?:
            status = .unauthorized(Self.consentMessage(reason: error?.reason))
        case .consentTimedOut?:
            status = .unauthorized(Self.consentMessage(reason: "timeout"))
        case .unauthorized?:
            status = .unauthorized(Self.revokedMessage)
        default:
            status = .failed(Self.message(for: error))
        }
    }

    /// Forgets the current session or attempt (the caller sets `status`).
    private func endSession() {
        sessionToken &+= 1
        pendingRequest = nil
        startTask?.cancel()
        startTask = nil
        eventTask?.cancel()
        eventTask = nil
        session = nil
        sessionText = nil
        sessionGeneration = nil
        pendingRestart = nil
        lastSessionError = nil
        currentWord = nil
        currentSentence = nil
        hotkeyRequest = nil
        pendingPrefer = nil
        acceptTask = nil
        if let editor {
            editor.onInvalidate = nil
            editor.clear()
            self.editor = nil
        }
        bridge.deactivate()
    }

    /// Follows the SDK's connection state while starting: launching,
    /// connecting, waiting for the user's approval in Univocal.
    private func observeConnection() {
        guard connectionTask == nil else { return }
        let states = backend.connectionStates()
        connectionTask = Task { [weak self] in
            for await state in states {
                guard let self else { return }
                self.connectionChanged(state)
            }
            self?.connectionTask = nil
        }
    }

    private func connectionChanged(_ state: UnivocalConnectionState) {
        let starting = session == nil && (startTask != nil || pendingRequest != nil)
        switch state {
        case .connected(let info):
            serverCapabilities = info.capabilities
            if status == .awaitingConsent { status = .starting(nil) }
        case .awaitingConsent:
            if starting { status = .awaitingConsent }
        case .launching:
            if starting { status = .starting("Starting Univocal…") }
        case .connecting:
            if starting, status != .awaitingConsent { status = .starting("Connecting to Univocal…") }
        case .disconnected:
            serverCapabilities = nil
        }
    }

    // MARK: - Text

    private static let revokedMessage =
        "PreviewMD's access was removed in Univocal. To allow it again, go to Univocal ▸ Settings ▸ Connections and click Connect next to PreviewMD."

    static func consentMessage(reason: String?) -> String {
        switch reason {
        case "timeout": return "No answer in Univocal. Click to ask again."
        case "disabled": return "Univocal doesn't allow other apps. Turn that on in Univocal's settings."
        case "rateLimited": return "Too many requests. Wait a minute, then try again."
        default: return "Univocal didn't allow PreviewMD. Click to ask again."
        }
    }

    static func message(for error: UnivocalError?) -> String {
        guard let error else { return "Reading stopped unexpectedly" }
        switch error.code {
        case .launchTimedOut: return "Univocal didn't start"
        case .notRunning: return "Univocal isn't running"
        case .unsupportedVersion: return "Update Univocal to read aloud from PreviewMD"
        case .transportFailure, .disconnected: return "Lost the connection to Univocal"
        case .textTooLarge, .limitExceeded: return "This document is too long to read aloud"
        case .engineUnavailable:
            return error.message.isEmpty ? "Univocal's voice isn't ready yet" : error.message
        case .engineError: return "Univocal couldn't read this document"
        default: return error.message.isEmpty ? "Reading stopped unexpectedly" : error.message
        }
    }

    // MARK: - Presentation

    /// Menu title: "Read Aloud", or what is going on instead.
    var menuTitle: String {
        switch status {
        case .awaitingConsent: return "Waiting for Approval in Univocal…"
        case .playing, .paused: return "Reading Aloud — Controls in Univocal"
        // Too long for a menu; the popover and tooltip say where to fix it.
        case .unauthorized(Self.revokedMessage): return "Read Aloud (Access Removed in Univocal)"
        case .failed(let message), .unauthorized(let message): return "Read Aloud — \(message)"
        default: return "Read Aloud"
        }
    }

    func dismissNotice() {
        notice = nil
    }

    /// Toolbar tooltip.
    var helpText: String {
        switch status {
        case .unavailable: return "Read aloud needs the Univocal app. Click to get it."
        case .outdated: return "Read aloud needs Univocal 0.3.29 or later. Click to get it."
        case .idle: return "Read Aloud"
        case .starting(let detail): return detail ?? "Starting…"
        case .awaitingConsent: return "Waiting for approval in Univocal…"
        case .unauthorized(let message): return message
        case .playing: return "Reading aloud — pause, skip or stop in Univocal's controls"
        case .paused: return "Reading paused — resume or stop in Univocal's controls"
        case .failed(let message): return "Read Aloud — \(message)"
        }
    }

    /// Whether Read Aloud can start now (the menu item's enabled state).
    /// Never while a reading is starting or running.
    func canStart(documentReady: Bool) -> Bool {
        switch status {
        case .unavailable, .outdated, .starting, .awaitingConsent, .playing, .paused: return false
        case .idle, .failed, .unauthorized: return documentReady
        }
    }
}
