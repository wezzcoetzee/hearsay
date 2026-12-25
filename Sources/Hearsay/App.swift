import AppKit
import SwiftUI

enum AppInfo {
    static let displayName = "Hearsay"
}

private enum Studio {
    static let background = Color(red: 0.094, green: 0.098, blue: 0.133)
    static let action = Color(red: 0.33, green: 0.28, blue: 0.77)
    static let violet = Color(red: 0.69, green: 0.65, blue: 1)
    static let mint = Color(red: 0.32, green: 0.87, blue: 0.8)
    static let coral = Color(red: 1, green: 0.39, blue: 0.42)
    static let card = LinearGradient(
        colors: [Color(red: 0.21, green: 0.2, blue: 0.32), Color(red: 0.14, green: 0.14, blue: 0.2)],
        startPoint: .topLeading, endPoint: .bottomTrailing)
}

/// The menu-bar icon is the only status visible without opening the menu, so it
/// carries the states worth noticing: recording, recording with a capture problem
/// (the one failure that costs the call), and something waiting on you (a failure,
/// Needs Attention, or the participant review).
enum MenuBarIcon {
    enum Status: Equatable { case idle, recording, recordingWithIssue(CaptureIssue), attention }

    @MainActor
    static func status(of recorder: RecordingController) -> Status {
        switch recorder.state {
        case .recording:
            if let issue = recorder.captureWarning ?? (recorder.levels.micSilent ? .micSilent : nil) {
                return .recordingWithIssue(issue)
            }
            return .recording
        case .failed, .processing(.reviewing): return .attention
        default: return recorder.needsAttention.isEmpty ? .idle : .attention
        }
    }

    static func image(_ status: Status) -> NSImage {
        switch status {
        case .idle, .attention:
            let name = status == .idle ? "waveform" : "waveform.badge.exclamationmark"
            let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)!
            image.isTemplate = true
            return image
        case .recording:
            return symbol("record.circle.fill", color: .systemRed)
        case .recordingWithIssue:
            // The red record symbol with an orange warning badge in its corner, so it
            // still reads as recording.
            let record = symbol("record.circle.fill", color: .systemRed)
            let badge = symbol("exclamationmark.triangle.fill", color: .systemOrange, pointSize: 8)
            let image = NSImage(
                size: NSSize(width: record.size.width + 3, height: record.size.height),
                flipped: false
            ) { rect in
                record.draw(in: NSRect(origin: .zero, size: record.size))
                badge.draw(
                    in: NSRect(
                        x: rect.maxX - badge.size.width, y: 0,
                        width: badge.size.width, height: badge.size.height))
                return true
            }
            image.isTemplate = false
            return image
        }
    }

    private static func symbol(_ name: String, color: NSColor, pointSize: CGFloat? = nil) -> NSImage {
        var configuration = NSImage.SymbolConfiguration(paletteColors: [color])
        if let pointSize {
            configuration = configuration.applying(.init(pointSize: pointSize, weight: .bold))
        }
        let base = NSImage(systemSymbolName: name, accessibilityDescription: nil)!
        let colored = base.withSymbolConfiguration(configuration) ?? base
        colored.isTemplate = false
        return colored
    }

    static func accessibilityLabel(_ status: Status) -> String {
        switch status {
        case .idle: AppInfo.displayName
        case .recording: "\(AppInfo.displayName), recording"
        case .recordingWithIssue(let issue): "\(AppInfo.displayName), recording, \(issue.title)"
        case .attention: "\(AppInfo.displayName), needs attention"
        }
    }
}

@main
struct HearsayApp: App {
    @StateObject private var coordinator = AppCoordinator()

    var body: some Scene {
        MenuBarExtra {
            MenuContent(
                recorder: coordinator.recorder,
                settings: coordinator.settings,
                permissions: coordinator.permissions,
                history: coordinator.recorder.history,
                levels: coordinator.recorder.levels,
                onShowReview: { coordinator.participantReview.bringToFront() })
        } label: {
            let status = MenuBarIcon.status(of: coordinator.recorder)
            Image(nsImage: MenuBarIcon.image(status))
                .accessibilityLabel(MenuBarIcon.accessibilityLabel(status))
        }
        .menuBarExtraStyle(.window)

        SwiftUI.Settings {
            SettingsView(
                settings: coordinator.settings, permissions: coordinator.permissions,
                recorder: coordinator.recorder)
        }
    }
}

struct MenuContent: View {
    @ObservedObject var recorder: RecordingController
    @ObservedObject var settings: Settings
    @ObservedObject var permissions: PermissionsManager
    @ObservedObject var history: RecordingHistory
    /// Not observed here: only `RecordingStatus` redraws with the meters.
    let levels: AudioLevelMonitor
    var onShowReview: () -> Void = {}

    // Confirmations in the menu are asked inline, never in a dialog: one attached to
    // the menu window is a window of its own, and a click there closes the menu before
    // the button acts. One question at a time, so Esc has one thing to cancel.
    @State private var confirmingClear = false
    @State private var deleting: RecordingSession?
    @State private var showingAllPending = false

    static let width: CGFloat = 340

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header.tint(.primary)

            // Setup that's still missing comes first, and its button is the prominent
            // one: a disabled Start would only draw the eye to something that can't work.
            if !permissions.microphone.isGranted {
                Divider()
                permissionsBanner
            } else if !settings.hasOutputFolder {
                Divider()
                folderBanner
            }

            if startDisabledReason == nil || !recorder.state.isIdle {
                currentJob
            }
            if permissions.microphone.isGranted, !permissions.screenRecording.isGranted, recorder.state.isIdle {
                callsNeedScreenRecording
            }
            statusRow
            needsAttentionBlock
            historyBlock

            if settings.cloudSummaryActive || permissions.screenRecording.isGranted {
                Divider()
                footer
            }
        }
        .padding(16)
        .frame(width: Self.width)
        .background(Studio.background)
        .tint(Studio.violet)
        .environment(\.colorScheme, .dark)
        // Back to the short list once it's short again, so Show Fewer never goes
        // missing while a scroller is still up.
        .onChange(of: recorder.needsAttention.count) { _, count in
            if count <= Self.visiblePending { showingAllPending = false }
        }
        .onAppear {
            permissions.refresh()
            // A vault moved or an external volume unplugged shows now, before a call is
            // recorded with nowhere to go.
            settings.revalidateFolders()
            recorder.saveConfirmationSeen()
            // A question left open when the menu closed isn't one the user is still asking.
            deleting = nil
            confirmingClear = false
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "waveform")
                .font(.title2.weight(.semibold))
                .foregroundStyle(Studio.violet)
                .accessibilityHidden(true)
            Text(AppInfo.displayName).font(.title3.bold())
            Spacer()
            SettingsLink {
                Image(systemName: "slider.horizontal.3").frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .help("Settings…")
            .accessibilityLabel("Settings")
            .keyboardShortcut(",")
            IconButton(symbol: "power", label: "Quit \(AppInfo.displayName)", help: "Quit") {
                guard recorder.isBusy else { return NSApplication.shared.terminate(nil) }
                guard
                    Self.confirmInAlert(
                        "Quit before this call is a note?",
                        message: "Its audio is kept and shows under Needs Attention when you reopen the app.",
                        action: "Quit", destructive: true)
                else { return }
                Task {
                    await recorder.finishForQuit()
                    NSApplication.shared.terminate(nil)
                }
            }
            .keyboardShortcut("q")
        }
    }

    /// For the questions that can't sit in a menu row. A standalone alert, run modally,
    /// so its answer comes back even though clicking it closes the menu.
    private static func confirmInAlert(
        _ title: String, message: String, action: String, destructive: Bool = false
    ) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: action).hasDestructiveAction = destructive
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// One slot always holds what the app is doing: the live recording with its Stop
    /// button, the note being made from it, or the way to start the next one.
    @ViewBuilder
    private var currentJob: some View {
        switch recorder.state {
        case .recording(let since):
            RecordingStatus(
                since: since, source: recorder.lastSource,
                folderPath: settings.outputFolderPath,
                levels: levels, issue: recorder.captureWarning
            ) {
                Task { await recorder.toggle() }
            }
        case .finishing:
            ProcessingCard(title: "Saving audio", source: recorder.processingSource)
        case .processing(.reviewing):
            // Waiting on the user, not working: no spinner. Recording stays one click
            // away, as it is on the call prompt; starting parks this review under Needs
            // Attention to name later.
            ProcessingCard(
                title: "Who was talking?", source: recorder.processingSource,
                waitingOnUser: true, onReview: onShowReview)
            startControls
        case .processing(let stage):
            // Cancelling once the note is being written could leave it written and
            // queued for a retry, so the last stage runs to the end.
            ProcessingCard(
                title: stage.title, source: recorder.processingSource,
                onCancel: stage == .saving ? nil : { recorder.cancelProcessing() })
        case .idle, .failed:
            startControls
        }
    }

    /// Starting is one click: Record a Call leads, Record in Person sits beside it.
    /// Without Screen Recording a call can't be captured, so the only button records in
    /// person instead of offering something that would fail.
    private var startControls: some View {
        HStack(spacing: 6) {
            if permissions.screenRecording.isGranted {
                Button {
                    begin(.manual)
                } label: {
                    recordLabel("Record a Call", symbol: "record.circle")
                }
                // Both kinds of recording in plain sight: a stranger in a meeting room
                // shouldn't have to find the second one inside a menu.
                Button {
                    begin(.inPerson)
                } label: {
                    Text("In Person")
                        .font(.body.weight(.semibold))
                        .padding(.vertical, 3)
                }
                .buttonStyle(.bordered)
                .tint(Studio.violet)
                .fixedSize()
                .help("Record a meeting in the room: the microphone only, every voice told apart")
                .accessibilityLabel("Record in Person")
            } else {
                // Without Screen Recording only the room can be recorded, so that's
                // the one button; the line below says how to add calls.
                Button {
                    begin(.inPerson)
                } label: {
                    recordLabel("Record in Person", symbol: "record.circle")
                }
            }
        }
        .buttonStyle(.borderedProminent)
        .tint(Studio.action)
        .controlSize(.large)
        .disabled(startDisabledReason != nil)
        .help(startDisabledReason ?? "")
    }

    private func recordLabel(_ title: String, symbol: String) -> some View {
        Label(title, systemImage: symbol).leadButtonLabel()
    }

    /// Why Start can't be pressed right now, or `nil` when it can.
    private var startDisabledReason: String? {
        if !permissions.microphone.isGranted { return "Allow Microphone access to record." }
        if !settings.hasOutputFolder { return "Choose a notes folder to record." }
        return nil
    }

    private func begin(_ source: RecordingSource) {
        if !settings.hasAcknowledgedConsent {
            guard
                Self.confirmInAlert(
                    "Start recording?",
                    message: Copy.consent(for: source, cloud: settings.cloudSummaryActive),
                    action: "Start Recording")
            else { return }
            settings.hasAcknowledgedConsent = true
        }
        Task { await record(source) }
    }

    /// Starts recording; a review still waiting for names is parked to name later.
    private func record(_ source: RecordingSource) async {
        if case .processing(.reviewing) = recorder.state {
            await recorder.nameLaterAndRecord(source)
        } else {
            await recorder.toggle(source: source)
        }
    }

    @ViewBuilder
    private var statusRow: some View {
        if case .failed(let message) = recorder.state {
            failureRow(message)
        }
        if let save = recorder.lastSave {
            savedRow(save)
        }
    }

    private func failureRow(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Caution(message, tint: .red).font(.subheadline)
            Spacer(minLength: 0)
            IconButton(symbol: "xmark", label: "Dismiss message", help: "Dismiss") { recorder.dismissFailure() }
        }
    }

    private var folderBanner: some View {
        setupStep(
            "Choose where notes are saved", symbol: "folder",
            detail: "Pick a folder or Obsidian vault. Each recording becomes a markdown note there.",
            action: "Choose Notes Folder…", perform: settings.chooseOutputFolder)
    }

    /// A setup step the menu can't record without: what's missing, why, and the one
    /// prominent button that fixes it. The microphone and the notes folder look alike.
    private func setupStep(
        _ title: String, symbol: String, detail: String,
        action: String, perform: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Caution(title, symbol: symbol, tint: .accentColor)
            Text(detail)
                .font(.subheadline).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button(action: perform) {
                Text(action).leadButtonLabel()
            }
            .buttonStyle(.borderedProminent)
            .tint(Studio.action)
            .controlSize(.large)
        }
    }

    private func savedRow(_ save: RecordingController.SaveConfirmation) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    .accessibilityHidden(true)
                Text("Note saved to \(save.folderName)")
                    .lineLimit(1).truncationMode(.middle)
                    .help(settings.outputFolderPath.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? "")
                Spacer()
                if let url = save.noteURL {
                    Button("Open") { NSWorkspace.shared.open(url) }
                        .controlSize(.small)
                }
                if save.warning != nil {
                    IconButton(symbol: "xmark", label: "Dismiss message", help: "Dismiss") { recorder.dismissSave() }
                }
            }
            if let warning = save.warning {
                Caution(warning).font(.subheadline)
            }
        }
        .accessibilityElement(children: .contain)
    }

    /// Recordings that never became notes. Audio is kept until the user processes or
    /// deletes each one, so a crash mid-transcription costs a retry, not the call.
    @ViewBuilder
    private var needsAttentionBlock: some View {
        let pending = recorder.needsAttention
        if !pending.isEmpty {
            Divider()
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Label {
                        Text("Needs Attention · \(pending.count)")
                    } icon: {
                        Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                    }
                    .font(.subheadline.weight(.semibold))
                    Spacer()
                    if pending.count > 1 {
                        Button("Make All Notes") { Task { await recorder.processAll() } }
                            .controlSize(.small)
                            .disabled(processBlockedReason != nil)
                            .help(processBlockedReason ?? "Make notes from every recording, one at a time.")
                    }
                }
                .padding(.horizontal, 2)
                .padding(.bottom, 2)
                if showingAllPending {
                    // Every row reachable, so each can be made into a note or deleted on
                    // its own; scrolled so the menu still fits the screen.
                    ScrollView { pendingRows(pending) }
                        .frame(height: min(CGFloat(pending.count) * 46, 276))
                } else {
                    pendingRows(pending.prefix(Self.visiblePending))
                }
                if pending.count > Self.visiblePending {
                    Button(showingAllPending ? "Show Fewer" : "Show All \(pending.count)") {
                        showingAllPending.toggle()
                    }
                    .buttonStyle(.link)
                    .font(.subheadline)
                    .padding(.horizontal, 8)
                }
            }
        }
    }

    private func pendingRows(_ sessions: some Sequence<RecordingSession>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(sessions), id: \.id) { session in
                PendingRow(
                    session: session,
                    blockedReason: processBlockedReason,
                    confirmingDelete: Binding(
                        get: { deleting?.id == session.id },
                        set: { asking in
                            confirmingClear = false
                            deleting = asking ? session : nil
                        }),
                    onProcess: { Task { await recorder.retry(session) } },
                    onDelete: { Task { await recorder.discard(session) } })
            }
        }
    }

    /// Why a recording can't be made into a note right now, or `nil` when it can.
    private var processBlockedReason: String? {
        if recorder.isBusy { return "Available once the current recording is done." }
        if !settings.hasOutputFolder { return "Choose a notes folder first." }
        return nil
    }

    /// Kept short so the menu fits a laptop screen with every block showing.
    private static let visiblePending = 3
    private var visibleHistory: Int { recorder.needsAttention.isEmpty ? 5 : 3 }

    @ViewBuilder
    private var historyBlock: some View {
        if !history.entries.isEmpty {
            historySection.tint(.primary)
        } else if permissions.allGranted && settings.hasOutputFolder && recorder.needsAttention.isEmpty
            && recorder.state.isIdle && recorder.lastSave == nil
        {
            Divider()
            VStack(spacing: 5) {
                Image(systemName: "waveform.and.mic")
                    .font(.title3)
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
                Text("Recordings will appear here.")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 10) {
            if settings.cloudSummaryActive {
                Label(Copy.cloudBoundary, systemImage: "cloud")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // Detection only offers calls it can record, so without Screen Recording the
            // switch would do nothing; the "Calls need Screen Recording" line covers it.
            if permissions.screenRecording.isGranted {
                TrailingSwitch(title: "Auto-detect calls", isOn: $settings.autoDetect)
                    .controlSize(.small)
                    .tint(.indigo)
                    .help(Copy.autoDetectExplanation)
            }
        }
    }

    /// Nothing can be recorded without the microphone, so this is the first step and
    /// its button is the prominent one.
    private var permissionsBanner: some View {
        setupStep(
            "Allow the microphone to start recording", symbol: "mic",
            detail: "It records your side of a call, and everyone in the room in person.",
            action: permissions.microphone == .denied ? "Open System Settings" : "Allow Microphone…"
        ) {
            Task { await permissions.request(.microphone) }
        }
    }

    /// Recording in person works without Screen Recording, so a missing grant is a
    /// quiet note, not a warning. Relaunch is offered once it's been asked for.
    private var callsNeedScreenRecording: some View {
        HStack(spacing: 6) {
            Text(permissions.screenRecordingRequested ? Copy.relaunchHint : "Calls need Screen Recording.")
                .font(.subheadline).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if permissions.screenRecordingRequested {
                RelaunchButton(isBusy: recorder.isBusy)
            } else {
                Button("Allow…") { Task { await permissions.request(.screenRecording) } }
                    .accessibilityLabel("Allow Screen Recording")
            }
        }
        .controlSize(.small)
    }

    private var historySection: some View {
        VStack(alignment: .leading, spacing: 2) {
            if confirmingClear {
                InlineConfirm(
                    question: "Clear the recent recordings list?",
                    detail: "Notes stay in \(settings.outputFolderName ?? "your notes folder")",
                    action: "Clear",
                    onCancel: { confirmingClear = false },
                    onConfirm: {
                        confirmingClear = false
                        history.clear()
                    }
                )
                .padding(.horizontal, 2)
            } else {
                HStack(spacing: 6) {
                    Text("Recent recordings").font(.body.weight(.semibold))
                    Spacer()
                    if let folder = settings.outputFolderPath {
                        IconButton(symbol: "folder", label: "Open the notes folder") {
                            NSWorkspace.shared.open(URL(fileURLWithPath: folder))
                        }
                    }
                    IconButton(symbol: "ellipsis", label: "Clear recent recordings…", help: "Clear this list. Notes are not deleted.") {
                        deleting = nil
                        confirmingClear = true
                    }
                }
                .padding(.horizontal, 2)
            }
            ForEach(history.entries.prefix(visibleHistory)) { entry in
                HistoryRow(entry: entry, onRemove: { history.remove(entry) })
            }
        }
    }
}

/// The note being made from a recording, in the slot the recording occupied.
private struct ProcessingCard: View {
    let title: String
    let source: RecordingSource
    var waitingOnUser = false
    var onReview: (() -> Void)?
    var onCancel: (() -> Void)?

    var body: some View {
        HStack(spacing: 10) {
            if waitingOnUser {
                Image(systemName: "person.2.fill").foregroundStyle(.tint)
                    .accessibilityHidden(true)
            } else {
                ProgressView().controlSize(.small)
                    .accessibilityLabel("Working")
            }
            VStack(alignment: .leading, spacing: 1) {
                // An ellipsis says "in progress", which waiting on the user isn't.
                Text(waitingOnUser ? title : "\(title)…").lineLimit(1)
                Text(source.recordingName)
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 4)
            if let onCancel {
                Button("Cancel", action: onCancel)
                    .help("Stop making this note. The recording moves to Needs Attention.")
            }
            // Plain, not prominent: Record a Call below stays the one lead action.
            if let onReview {
                Button("Review…", action: onReview)
                    .help("Show the window asking who was talking")
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 10).padding(.vertical, 9)
        .background(Studio.card, in: RoundedRectangle(cornerRadius: 13))
        .help(waitingOnUser ? "The note is saved once you've named the speakers." : "You can record again once this note is saved.")
    }
}

private struct RecordingStatus: View {
    let since: Date
    let source: RecordingSource
    let folderPath: String?
    @ObservedObject var levels: AudioLevelMonitor
    let issue: CaptureIssue?
    let stop: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            TimelineView(.periodic(from: since, by: 1)) { context in
                let elapsed = Int(context.date.timeIntervalSince(since))
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 5) {
                            Circle().fill(Studio.coral).frame(width: 7, height: 7)
                            Text("RECORDING").font(.caption.bold()).tracking(1)
                                .foregroundStyle(Color(red: 1, green: 0.58, blue: 0.59))
                        }
                        Text(source.recordingName).fontWeight(.semibold).lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Text(ElapsedTime.clock(elapsed))
                        .font(.system(size: 34, weight: .medium, design: .rounded)).monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.68)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Recording \(source.recordingName), \(ElapsedTime.spoken(elapsed))")
            }
            VStack(spacing: 4) {
                meter("Mic", channel: \.mic, color: levels.micSilent ? .orange : Studio.violet)
                if levels.tracksSystemAudio {
                    meter("Call audio", channel: \.system, color: Studio.mint)
                }
            }
            if let shown = issue ?? (levels.micSilent ? .micSilent : nil) {
                Caution("\(shown.title). \(shown.detail)").font(.subheadline)
            }
            HStack {
                if let folderPath {
                    Label("Saves to \((folderPath as NSString).lastPathComponent)", systemImage: "folder")
                        .font(.subheadline).lineLimit(1).truncationMode(.middle)
                        .help((folderPath as NSString).abbreviatingWithTildeInPath)
                }
                Spacer(minLength: 4)
                Button(action: stop) {
                    Label("Stop", systemImage: "stop.fill")
                        .font(.body.weight(.semibold)).foregroundStyle(Studio.background)
                        .padding(.horizontal, 15).padding(.vertical, 8)
                        .background(Studio.coral, in: Capsule())
                }
                .buttonStyle(.plain).fixedSize()
                .accessibilityLabel("Stop Recording")
            }
        }
        .padding(14)
        .background(Studio.card, in: RoundedRectangle(cornerRadius: 13))
    }

    private func meter(_ name: String, channel: KeyPath<LevelHistory.Sample, Float>, color: Color) -> some View {
        let samples = levels.history.samples
        let level = samples.last.map { $0[keyPath: channel] } ?? Float.zero
        return HStack(spacing: 8) {
            Text(name).font(.subheadline).frame(width: 60, alignment: .leading)
            Canvas { context, size in
                let step = size.width / CGFloat(LevelHistory.capacity)
                for (index, sample) in samples.enumerated() {
                    let height = 3 + CGFloat(sample[keyPath: channel]) * (size.height - 3)
                    let bar = CGRect(x: CGFloat(index) * step, y: (size.height - height) / 2, width: step - 2, height: height)
                    context.fill(Path(roundedRect: bar, cornerRadius: 2), with: .color(color))
                }
            }
            .frame(height: 28)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(name) level")
        .accessibilityValue(level == 0 ? "no sound" : "\(Int((level * 100).rounded())) percent")
    }
}

private struct PendingRow: View {
    let session: RecordingSession
    let blockedReason: String?
    /// The row is asking whether to delete, in place of its usual content.
    @Binding var confirmingDelete: Bool
    let onProcess: () -> Void
    let onDelete: () -> Void

    @State private var hovering = false

    var body: some View {
        Group {
            if confirmingDelete {
                InlineConfirm(
                    question: "Delete \(session.source.recordingName)?",
                    detail: "\(Self.when(session)) · can't be undone",
                    action: "Delete",
                    onCancel: { confirmingDelete = false },
                    onConfirm: onDelete
                )
                .help(Copy.deleteRecordingConsequence)
            } else {
                content
            }
        }
        .rowChrome(hovering: hovering || confirmingDelete)
        .onHover { hovering = $0 }
    }

    private var content: some View {
        HStack(spacing: 4) {
            // What's missing leads, since that's what the row asks you to act on.
            RowText(
                title: session.source.recordingName,
                subtitle: "\(status) · \(Self.when(session))", subtitleLines: 1
            )
            .help("\(status) · \(Self.when(session)) · \(ElapsedTime.length(session.duration))")
            Spacer()
            // The way to recover, so it's drawn at full strength; delete stays quiet.
            IconButton(
                symbol: waitingForNames ? "person.2" : "arrow.clockwise",
                label: "\(waitingForNames ? "Name the speakers" : "Make a note"), \(Self.name(session))",
                help: blockedReason ?? (waitingForNames ? "Name the speakers and save the note" : "Make a note from this recording"),
                emphasized: true, action: onProcess
            )
            .disabled(blockedReason != nil)
            IconButton(
                symbol: "trash", label: "Delete \(Self.name(session))",
                help: "Delete recording", emphasized: hovering
            ) { confirmingDelete = true }
        }
    }

    /// Which recording, in words that tell rows of the same app apart: for VoiceOver
    /// labels.
    static func name(_ session: RecordingSession) -> String {
        "\(session.source.recordingName) from \(when(session))"
    }

    static func when(_ session: RecordingSession) -> String {
        session.startedAt.formatted(.dateTime.month().day().hour().minute())
    }

    private var waitingForNames: Bool { session.setAsideReason == RecordingController.waitingForNames }

    /// What's still missing, not how far it got.
    private var status: String {
        session.setAsideReason ?? (session.progress == .transcribed ? "transcribed, note not saved" : "not transcribed yet")
    }
}

/// A recent note. The whole row opens it; removing it from the list is a hover (or
/// context-menu) action, since it's rare and never deletes the note itself.
private struct HistoryRow: View {
    let entry: HistoryEntry
    let onRemove: () -> Void

    @State private var hovering = false

    /// Notes can be moved or deleted in the vault; don't offer to open a ghost.
    private var note: URL? {
        entry.noteURL.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
    }

    var body: some View {
        HStack(spacing: 4) {
            Button {
                if let note { NSWorkspace.shared.open(note) }
            } label: {
                HStack(spacing: 9) {
                    avatar
                    VStack(alignment: .leading, spacing: 2) {
                        Text(people ?? entry.source).fontWeight(.semibold)
                        Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                    Spacer(minLength: 0)
                    if let duration = entry.duration, !hovering {
                        Text(ElapsedTime.length(duration)).font(.subheadline).foregroundStyle(.secondary).fixedSize()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(note == nil)
            .help(note == nil ? "The note was moved or deleted" : "Open note")
            .accessibilityLabel([people ?? entry.source, subtitle, entry.duration.map(ElapsedTime.length)].compactMap { $0 }.joined(separator: ", "))
            .accessibilityHint(note == nil ? "" : "Opens the note")
            .accessibilityAction(named: "Remove from list", onRemove)

            if hovering {
                IconButton(
                    symbol: "minus.circle", label: "Remove \(entry.source) from list",
                    help: "Remove from list (the note is kept)", action: onRemove
                )
                .accessibilityHidden(true)
            }
        }
        .frame(minHeight: 36)
        .rowChrome(hovering: hovering)
        .onHover { hovering = $0 }
        .contextMenu {
            if let note {
                Button("Open Note") { NSWorkspace.shared.open(note) }
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([note]) }
                Divider()
            }
            Button("Remove from List", action: onRemove)
        }
    }

    private var avatar: some View {
        let name = entry.participants?.first ?? entry.source
        let initials = String(name.split(separator: " ").prefix(2).compactMap(\.first))
        let colors = [Studio.violet, Studio.mint, Color(red: 1, green: 0.74, blue: 0.56)]
        let index = initials.utf8.reduce(0) { $0 + Int($1) } % colors.count
        return Text(initials.uppercased())
            .font(.caption.bold()).foregroundStyle(Studio.background)
            .lineLimit(1).minimumScaleFactor(0.6)
            .frame(width: 31, height: 31).background(colors[index], in: Circle())
    }

    private var subtitle: String {
        let time = entry.date.formatted(date: .omitted, time: .shortened)
        let date = Calendar.current.isDateInToday(entry.date) ? time : entry.date.formatted(.dateTime.month().day().hour().minute())
        let detail = note == nil ? "Note not found" : (people == nil ? nil : entry.source)
        return [detail, date].compactMap { $0 }.joined(separator: " · ")
    }

    private var people: String? {
        guard let names = entry.participants, !names.isEmpty else { return nil }
        let shown = names.prefix(2).joined(separator: ", ")
        return names.count > 2 ? "\(shown) +\(names.count - 2)" : shown
    }
}

/// A yes-or-no question asked where the thing it's about sits, with Cancel (Esc) and
/// the destructive action beside it. See `MenuContent` for why the menu never uses a
/// dialog.
private struct InlineConfirm: View {
    let question: String
    let detail: String
    let action: String
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            RowText(title: question, subtitle: detail, subtitleLines: 1)
                .lineLimit(1)
            Spacer(minLength: 4)
            Button("Cancel", action: onCancel)
                .keyboardShortcut(.cancelAction)
            Button(action, role: .destructive, action: onConfirm)
                .buttonStyle(.borderedProminent)
                .tint(.red)
        }
        .controlSize(.small)
    }
}

private struct RowText: View {
    let title: String
    let subtitle: String
    var subtitleLines = 2

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
            Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
                .lineLimit(subtitleLines)
        }
    }
}

private extension View {
    /// The lead button's label in the menu's main slot (Record a Call,
    /// or a setup step), so the slot keeps its size and weight as setup finishes.
    func leadButtonLabel() -> some View {
        font(.body.weight(.semibold))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 3)
    }

    /// The menu row's padding and its hover highlight.
    func rowChrome(hovering: Bool) -> some View {
        padding(.horizontal, 8).padding(.vertical, 4)
            .background(
                hovering ? Color.primary.opacity(0.07) : .clear,
                in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}
