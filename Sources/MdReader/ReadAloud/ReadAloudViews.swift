import SwiftUI

/// Toolbar Read Aloud button. It only starts a reading: while one runs it
/// shows a non-interactive "reading" speaker — Univocal's floating pill is
/// the control (pause, previous/next sentence, speed, voice, stop). Observes
/// the controller itself so word-by-word progress never re-renders the
/// window.
///
/// Without a usable Univocal the button adds the words "Read Aloud" to its
/// speaker, so someone who has never met Univocal can tell what it does;
/// the click then explains what is needed (NAR-1433).
struct ReadAloudToolbarControls: View {
    @ObservedObject var readAloud: ReadAloudController
    /// A document is shown in Preview or Split view.
    let isDocumentReady: Bool

    var body: some View {
        content
            .popover(isPresented: noticeShown, arrowEdge: .bottom) {
                noticeContent
                    .frame(width: 260, alignment: .leading)
                    .padding(12)
            }
    }

    /// Why the click didn't read; for a missing or too-old Univocal, with
    /// a Download button.
    @ViewBuilder
    private var noticeContent: some View {
        if let prompt = readAloud.noticeDownload {
            VStack(alignment: .leading, spacing: 8) {
                Text(prompt.message)
                    .fontWeight(.semibold)
                    .fixedSize(horizontal: false, vertical: true)
                Text(prompt.detail)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button("Download") { readAloud.downloadFromNotice() }
                        .keyboardShortcut(.defaultAction)
                }
            }
        } else {
            Text(readAloud.notice ?? "")
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The popover is up while the controller has a notice.
    private var noticeShown: Binding<Bool> {
        Binding(get: { readAloud.notice != nil },
                set: { if !$0 { readAloud.dismissNotice() } })
    }

    @ViewBuilder
    private var content: some View {
        if readAloud.status.isReading {
            Image(systemName: readAloud.status == .paused ? "speaker.fill" : "speaker.wave.2.fill")
                .foregroundStyle(Color.accentColor)
                .frame(minWidth: 28, minHeight: 22)
                .contentShape(Rectangle())
                .help(readAloud.helpText)
                .accessibilityLabel(readAloud.status == .paused ? "Reading Aloud, Paused" : "Reading Aloud")
                .accessibilityHint("Use Univocal's controls to pause or stop")
        } else {
            Button {
                readAloud.readAloud()
            } label: {
                if needsUnivocal {
                    label.labelStyle(.titleAndIcon)
                } else {
                    label.labelStyle(.iconOnly)
                }
            }
            .help(readAloud.helpText)
            .accessibilityLabel(Self.title)
            .disabled(!isEnabled)
        }
    }

    private static let title = "Read Aloud"

    private var label: some View {
        Label {
            Text(Self.title)
        } icon: {
            icon
        }
    }

    /// Univocal is missing or too old: a click offers its download.
    private var needsUnivocal: Bool {
        readAloud.status == .unavailable || readAloud.status == .outdated
    }

    private var isEnabled: Bool {
        needsUnivocal || readAloud.canStart(documentReady: isDocumentReady)
    }

    @ViewBuilder
    private var icon: some View {
        switch readAloud.status {
        case .unavailable, .outdated, .idle, .failed, .playing, .paused:
            Image(systemName: "speaker.wave.2")
        case .starting:
            ProgressView().controlSize(.small)
        case .awaitingConsent:
            Image(systemName: "person.badge.clock")
        case .unauthorized:
            Image(systemName: "speaker.slash")
        }
    }
}

/// Edit ▸ Read Aloud submenu. ⇧⌘R starts reading (⌥⌘R is Reveal in
/// Finder); while a reading runs the item is disabled and says the controls
/// are in Univocal — ⇧⌘R does nothing then, and there is no Stop item.
/// Univocal's ⌥⇧R pauses/resumes from anywhere. Not called "Speech": the
/// standard Edit menu may already carry AppKit's Speech submenu
/// (Start/Stop Speaking).
struct ReadAloudCommands: View {
    @ObservedObject var readAloud: ReadAloudController
    let isDocumentReady: Bool

    var body: some View {
        Button(readAloud.menuTitle) {
            readAloud.readAloud()
        }
        .keyboardShortcut("r", modifiers: [.command, .shift])
        .disabled(!readAloud.canStart(documentReady: isDocumentReady))

        if readAloud.status == .unavailable || readAloud.status == .outdated {
            Divider()
            Button(readAloud.status == .outdated ? "Update Univocal…" : "Get Univocal…") {
                readAloud.openDownloadPage()
            }
        }
    }
}
