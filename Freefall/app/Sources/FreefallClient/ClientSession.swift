import AppKit
import Foundation
import FreefallCore

public struct SessionConfig {
    public var brainURL = URL(string: Freefall.defaultBrainURL)!
    /// Background (acting, pointer untouched) by default; Dry-run on request.
    public var mode: InputMode = .background
    public var driveConsent = false
    /// The owner token of the brain the app started (BrainProcess), proved
    /// (never sent) in session.create so that brain honors the user's Drive
    /// consent, confirmations and Live provider, and required back from it
    /// before anything else leaves the app. nil for any other brain: there
    /// the brain's own settings decide and this client can only be stricter.
    public var ownerToken: String?
    public var targetApp: String?
    /// Without a target app: list the controls of the app in front of the
    /// shared display, so the planner can press them by number. Sidekick's own
    /// windows and `capture.excludedBundles` are never listed.
    public var frontElements = false
    /// `screen` (default): stream the whole display. `app`: Private mode.
    public var captureMode: CaptureMode = .defaultMode
    /// Ask before sending, deleting, paying or entering credentials. Off: ask
    /// only before quitting an app or closing a window or tab.
    public var confirmations = true
    /// How long the confirmation pill waits before answering no. The brain's
    /// countdown is a backstop (it keeps the request open longer); Settings
    /// picks this shorter one. 10 matches the old hard cap.
    public var confirmCountdown: Double = 10
    public var capture = CaptureOptions()
    /// Private mode with a target app: frames, element tables, AX answers and
    /// the reported frontmost app stay limited to that app.
    public var isPrivate: Bool { captureMode.guardsFrames(targetApp: targetApp) }
    public var captureEnabled = true
    /// Hosts that cannot authorize planner-selected clipboard pictures can refuse them.
    public var allowRegionCopy = true
    /// Without an overlay (freefall-client), confirmations are answered by this policy.
    public var autoConfirm: Bool? = nil
    public var staleMs: Double = 1500
    /// The companion flies to each pointer or element action. It flies
    /// alongside the action: the action never waits for it to land.
    public var flyToTargets = true
    /// Stop a running command when the user touches the mouse or keyboard.
    /// nil = by mode: on for drive and dry-run, off for background (the user
    /// keeps working while Freefall acts inside another app; Esc twice still
    /// stops everything).
    public var interruptOnUserInput: Bool? = nil
    /// Guide never acts, so the user's own clicks (following the pointer)
    /// never stop it.
    public var interruptsOnInput: Bool { interruptOnUserInput ?? (mode != .background && mode != .guide) }
    /// The user keeps working while the session acts (Sidekick Live). Their
    /// input never stops a task: a command waits until they pause, and one
    /// already posting is abandoned, its keys and buttons released, and given
    /// back to the brain unrun (NACK user-input; the brain continues because
    /// session.create says yield_to_user). Esc still interrupts and Esc twice
    /// still stops everything. Off: input while busy is a takeover.
    public var yieldsToUser = false
    /// How much pointer motion counts as a takeover (Settings > Safety).
    /// Applies in Drive and Dry-run; Background keeps Standard.
    public var pointerTolerance: PointerTolerance = .standard
    public var takeoverTolerance: PointerTolerance { pointerTolerance.effective(for: mode) }
    /// Live mode: play the agent's voice (brain -> client PCM). Off for freefall-client.
    public var speakLive = false
    /// This client streams the microphone (the app). The command-line client
    /// streams none, so its overlay never shows Listening: Live sees the
    /// screen there but hears nothing (public #1182).
    public var sendsMicrophone = true
    /// Spoken `say` lines (Settings > Voice). nil = silent (freefall-client default).
    public var speech: SpeechSettings?
    /// The OpenAI key for the optional cloud voice, read only when it is picked.
    public var speechKey: () -> String? = { nil }
    /// Push to talk's last speech path (OnDeviceSpeech.swift): nil = none
    /// (freefall-client). The app passes Apple's on-device recognizer.
    public var onDeviceSpeech: OnDeviceRecognizer?
    /// The language Apple's on-device speech listens for.
    public var speechLocale: Locale = .current
    /// Install the listen-only takeover tap. Drive always installs it; only
    /// the app's `--self-test` (a dry run) turns it off, so the test never
    /// asks for Input Monitoring.
    public var inputTap = true
    /// With capture off: send a plain gray frame twice a second instead of
    /// the screen. Only the app's `--self-test` uses it, with the scripted
    /// Demo model (which never looks at the frame), so the test proves the
    /// brain and the session without recording anything.
    public var blankFrames = false
    /// The model sees its own drawings in the frames (Settings > Drawings,
    /// on by default). Full-screen capture only: Private mode frames never
    /// hold the drawing layer.
    public var drawingsVisible = true
    public init() {}
}

/// Where Guide showed something, in global points (for logs and tests).
public struct GuideMark: Equatable, Sendable {
    public var kind: String  // point | clear | a draw shape (box, circle, arrow, step, answer...)
    public var point: CGPoint?
    public var rect: CGRect?
    public var label: String?
    public init(kind: String, point: CGPoint? = nil, rect: CGRect? = nil, label: String? = nil) {
        self.kind = kind
        self.point = point
        self.rect = rect
        self.label = label
    }
}

/// What the UI (or freefall-client) hears about. All callbacks run on the main queue.
public struct SessionEvents {
    public var log: (String) -> Void = { _ in }
    public var connected: (SessionCreated) -> Void = { _ in }
    public var disconnected: (String) -> Void = { _ in }
    public var label: (LabelUpdated) -> Void = { _ in }
    public var task: (TaskUpdated) -> Void = { _ in }
    /// What `steer` sent, and whether the running task took it.
    public var steered: (String, Bool) -> Void = { _, _ in }
    public var clock: (ClockReport) -> Void = { _ in }
    public var say: (String) -> Void = { _ in }
    public var error: (ErrorEvent) -> Void = { _ in }
    public var commandStarting: (Command) -> Void = { _ in }
    /// Optional real-pointer motion for approved Drive actions. Quartz global
    /// points, no buttons. Check authorization on every frame, throw to abort.
    public var approach: (@MainActor (CGPoint, () -> Bool) async throws -> Void)?
    public var commandDone: (WireCommand, ExecOutcome) -> Void = { _, _ in }
    /// Input the host never lets the planner drive: return the app's name
    /// when the command would act in it (in front, or under the point in
    /// Quartz global points). Refused as `protected_app`, posting nothing.
    /// `points`: the global points a pointer command lands on (both ends of
    /// a drag); empty for keys and text, which go to the focused app.
    public var protectedTarget: ((Command, [CGPoint]) -> String?)?
    public var safety: (SafetyEvent, Bool) -> Void = { _, _ in }  // (event, finished)
    public var frame: (CapturedFrame) -> Void = { _ in }
    public var liveState: (LiveState) -> Void = { _ in }
    public var liveTranscript: (LiveTranscript) -> Void = { _ in }
    public var liveActivity: (LiveActivity) -> Void = { _ in }
    public var axQuery: (AXQuery, Int, Double) -> Void = { _, _, _ in }  // (query, elements, ms)
    /// Hosts with their own companion can present the native approval UI instead.
    public var approval: ((ConfirmRequest, @escaping (Bool) -> Void) -> Void)?
    /// A Return approval supplies a one-shot executor check, or nil to decline.
    public var reviewReturn: ((ConfirmRequest, @escaping ((() -> Bool)?) -> Void) -> Void)?
    public var cancelReturn: (() -> Void)?
    public var emergencyStop: () -> Void = {}
    /// Yield mode: true once a command has waited `yieldNotice` for the user
    /// to pause (shown as "Waiting for you to pause"), false when one goes
    /// ahead or the run ends.
    public var yielding: (Bool) -> Void = { _ in }
    /// A point or ink line was shown on the overlay.
    public var guide: (GuideMark) -> Void = { _ in }
    public init() {}
}

/// The client half of PROTOCOL.md: streams frames up, runs commands down,
/// acknowledges every line, NACKs on user input, releases held input on stop.
public final class ClientSession {
    public let config: SessionConfig
    /// Pill timeout, copied from `config` so Settings can change it on the
    /// session that is already open.
    public var confirmCountdown: Double
    /// Live voice playback, copied from `config` so turning spoken replies off
    /// in Settings silences the session that is already open.
    public var speakLive: Bool { didSet { if oldValue, !speakLive { voice.flush() } } }
    public var events = SessionEvents()
    public let clock = SessionClock()
    public let executor: Executor
    public let connection: BrainConnection
    public let overlay: OverlayController?
    public private(set) var sessionID: String?
    public private(set) var busy = false
    public private(set) var stopped = false
    private var planning = false
    private var takeoverPending = false
    private var escapeEpoch = UUID()
    private var pendingInput: (id: UUID, decision: InputArbiter.Decision)?

    func observeDecision(_ decision: InputArbiter.Decision, input: ObservedInput? = nil) {
        guard !stopped, decision != .ignore else { return }
        // Yield mode: only Esc interrupts. Other input waits (userActivity).
        if config.yieldsToUser, decision == .interrupt, !Self.isEscape(input) { return }
        if pendingInput != nil {
            if decision == .killAll { pendingInput?.decision = .killAll }
            return
        }
        let id = UUID()
        generation = id
        pendingInput = (id, decision)
        DispatchQueue.main.async { [weak self] in
            guard let self, let next = self.pendingInput, next.id == id else { return }
            self.pendingInput = nil
            self.userInput(next.decision)
        }
    }
    static func isEscape(_ input: ObservedInput?) -> Bool {
        input?.kind == .keyDown && input?.keyCode == Keys.escapeKeyCode
    }

    // MARK: - Yield mode

    /// When the user last used the mouse or keyboard, and last pressed a key
    /// or button (session clock). Under dispatchLock.
    private var lastActivity = -Double.infinity
    private var lastPress = -Double.infinity
    /// Capture time of each recent frame (session clock). Under dispatchLock.
    private var sampled: [UInt32: Double] = [:]
    /// The command handed to the executor: user input now abandons it.
    private(set) var dispatching: String?
    /// The dispatching command the user's input abandoned: the executor
    /// stops before its next event, and `finish` reports what it did.
    /// Under dispatchLock (the executor's guards read it).
    private var _abandoned: String?
    func yielded(_ id: String) -> Bool { dispatchLock.withLock { _abandoned == id } }
    /// The wait for the user to pause, while there is one, and since when.
    private var hold: (id: UUID, since: Double)?
    private var yieldShown = false
    private var pendingYield: UUID?
    /// Seconds without user input before a held command runs.
    var yieldIdle = 0.5
    /// Longest a command waits; then it goes back to the brain unrun.
    var yieldLimit = 15.0
    /// Seconds a command waits before the wait is shown.
    var yieldNotice = 1.0
    /// Seconds after a command arrived in which it may act. The brain gives
    /// up on an answer after 30 s (dispatch.py) and may plan something else:
    /// nothing is posted for the old line by then.
    var postLimit = 25.0
    /// When each unfinished command arrived (session clock).
    private var receivedAt: [String: Double] = [:]
    /// Error of a command that posted nothing because the user was active.
    public static let userActive = "user_active"
    /// Error of a command the user interrupted after it posted part of its input.
    public static let userActivePartial = "user_active_partial"

    /// Every user activity (the tap's main-thread callback). In yield mode it
    /// is remembered, and a command already posting is abandoned: the
    /// executor stops before its next event and `finish` reports what it did
    /// (done, nothing posted, or partly posted). Keys or buttons a finished
    /// command left down are released and the brain told (NACK user-input).
    func userActivity(_ input: ObservedInput) {
        guard config.yieldsToUser else { return }
        let press = input.kind == .keyDown || input.kind == .mouseDown
        dispatchLock.withLock {
            lastActivity = max(lastActivity, input.time)
            if press { lastPress = max(lastPress, input.time) }
        }
        // Esc stops the task through its decision instead.
        guard !Self.isEscape(input), !stopped, pendingYield == nil else { return }
        if let id = dispatching {
            dispatchLock.withLock { _abandoned = id }
            return
        }
        guard !executor.held.isEmpty else { return }
        generation = UUID()
        let id = UUID()
        pendingYield = id
        DispatchQueue.main.async { [weak self] in
            guard let self, self.pendingYield == id else { return }
            self.pendingYield = nil
            self.halt(nack: .userInput)
        }
    }

    enum YieldCheck: Equatable { case run, wait(Double), refuse }

    /// Yield mode: may `command` post input now? Only once the user has left
    /// the mouse and keyboard alone for `yieldIdle` seconds and a frame
    /// captured after their last input exists, so the stale-target checks
    /// see what they changed. A line that acts where the focus or pointer is
    /// (keys, a bare mouse press) is refused when the user pressed a key or
    /// button (moved, for the mouse) after the frame it was planned on: it
    /// could land in the field the user is typing in.
    func yieldCheck(_ cmd: WireCommand, _ command: Command) -> YieldCheck {
        let now = clock.now()
        return dispatchLock.withLock {
            // After the user's input, not necessarily within `freshFor`: the
            // frame checks still decide whether the command's frame is current.
            let fresh = !config.captureEnabled || !lastActivity.isFinite ||
                recentSample(after: lastActivity, now: now, within: softSampleAge)
            // An unknown frame counts as older than any input. Without capture
            // there is no frame to compare with, and only the pause applies.
            let unknown = config.captureEnabled ? -Double.infinity : Double.infinity
            return Self.yieldCheck(command, now: now, idleFor: yieldIdle, lastActivity: lastActivity, lastPress: lastPress,
                                   planned: cmd.frame_seq.flatMap { sampled[$0] } ?? unknown, freshFrame: fresh)
        }
    }

    /// `yieldCheck` without the session: `planned` is when the command's
    /// frame was captured, `freshFrame` whether one captured after the
    /// user's last input exists.
    static func yieldCheck(_ command: Command, now: Double, idleFor: Double, lastActivity: Double, lastPress: Double,
                           planned: Double, freshFrame: Bool) -> YieldCheck {
        switch command {
        case .release, .releaseMouse: return .run
        default: if command.isGuideSafe { return .run }
        }
        let idle = now - lastActivity
        if idle < idleFor { return .wait(idleFor - idle) }
        // Opening an app by name does not act on what the frame shows.
        if case .open = command { return .run }
        if !freshFrame { return .wait(0.05) }
        switch command {
        case .type, .press, .hold: return lastPress.isFinite && lastPress >= planned ? .refuse : .run
        case .holdMouse: return lastActivity.isFinite && lastActivity >= planned ? .refuse : .run
        default: return .run
        }
    }

    private func endHold() {
        hold = nil
        if yieldShown {
            yieldShown = false
            events.yielding(false)
        }
    }

    var acceptsTakeover: Bool {
        config.interruptsOnInput && !takeoverPending && !stopped &&
            (planning || busy || !executor.held.isEmpty)
    }
    var capturer: ScreenCapturer?
    /// The largest display-time lead the screen stream has shown (seconds)
    /// and the frames it dropped for leading by more than the clamp.
    public var displayLead: (max: Double, drops: Int) { capturer?.leadSeen ?? (0, 0) }
    var tap: UserInputTap?
    var history: FrameHistory
    var frames: [UInt32: Mapping] = [:]
    /// The app in front when each frame was taken: keys and text planned on
    /// a frame go only to that process. Under dispatchLock.
    private var frontAt: [UInt32: FrontApp] = [:]
    /// The process an `open` planned on a frame brought forward: that frame's
    /// later plain keys and text go to it instead. Under dispatchLock.
    private var openedOn: [UInt32: FrontApp] = [:]
    /// Frames an open, click, double, drag, `press #N` or `focus #N` planned
    /// on them has run on: their close, quit and delete keys are stale (the
    /// step may have changed what such a key acts on). Under dispatchLock.
    private var movedOn: Set<UInt32> = []
    /// The app each approved command was approved for, and a check that the
    /// window it was approved in is still focused (close, quit and delete
    /// keys). Dropped when the command finishes. Under dispatchLock.
    var approvedFront: [String: FrontApp] = [:]
    private var approvedWindow: [String: () -> Bool?] = [:]
    /// The window focused in the front app when each frame went out: a check
    /// that it is still focused with no sheet (nil: the app cannot say). Keys
    /// planned on a frame post only while it is; when it was not or cannot be
    /// read, close, quit and delete keys are refused and plain ones go on.
    /// Read off the main thread. Under dispatchLock.
    private var windowAt: [UInt32: () -> Bool?] = [:]
    /// The same for a window that showed a sheet then, for plain keys and
    /// text only: they go on while it still does. Under dispatchLock.
    private var sheetAt: [UInt32: () -> Bool?] = [:]
    /// The windows on screen when each frame went out: a click, drag, scroll
    /// or press planned on it posts only while the same ones are at its
    /// points; a frame with none read refuses it. Under dispatchLock.
    private var shownAt: [UInt32: Executor.WindowList] = [:]
    /// Where each frame's keys would go, read with `windowAt`. Under dispatchLock.
    private var keyTargetAt: [UInt32: KeyTarget] = [:]
    /// A read that came back this long after its frame went out may show a
    /// later focus than the frame does.
    static let keyTargetAge = 1.0
    let windowReads = DispatchQueue(label: "freefall.frame-window", qos: .userInitiated)
    /// The window `hold mouse` last pressed on. Used on the executor queue only.
    private var pressedOn: Executor.DriveWindow?
    /// Apart from `windowReads`, so a slow app never makes a window list late.
    let listReads = DispatchQueue(label: "freefall.frame-windows", qos: .userInitiated)
    /// When each frame went out (session clock). Under dispatchLock.
    private var sentAt: [UInt32: Double] = [:]
    /// When another app last came to the front (session clock; the last few).
    /// Under dispatchLock.
    private var activations: [Double] = []
    /// How long before a frame's capture an app activation still makes its
    /// recorded front app doubtful.
    static let activationSlack = 0.25
    private var activationObserver: NSObjectProtocol?
    private var _requestApp: RequestApp?
    /// The apps the current request names: destructive keys post only while
    /// one of them is in front. Set by the host per request; nil: no such binding.
    public var requestApp: RequestApp? {
        get { dispatchLock.withLock { _requestApp } }
        set {
            dispatchLock.withLock { _requestApp = newValue }
            if let newValue { events.log("request names \(newValue)") }
        }
    }
    /// Who is in front, and who Accessibility says has keyboard focus.
    /// Replaced in tests.
    public var frontApp: () -> FrontApp? = FrontApp.current
    public var focusedPID: () -> pid_t? = { FrontApp.focusedPID() }
    var processOf: (pid_t) -> ProcessIdentity? = ProcessIdentity.of
    /// The front app's focused window at approval: a check that it is still
    /// focused with no sheet, or nil. Replaced in tests.
    public var focusedWindow: (pid_t) -> (() -> Bool?)? = FrontApp.focusedWindow

    /// The same for a focused window that shows a sheet. Replaced in tests.
    var sheetWindow: (pid_t) -> (() -> Bool?)? = { FrontApp.focusedWindow(pid: $0, sheet: true) }

    /// Where the front app's keys go now. Replaced in tests.
    public var keyTarget: (pid_t) -> KeyTarget? = KeyTarget.read

    /// Another app came to the front at `t` (session clock).
    func noteActivation(at t: Double) {
        dispatchLock.withLock {
            activations.append(t)
            if activations.count > 8 { activations.removeFirst(activations.count - 8) }
        }
    }
    /// The planner's refusal when a destructive key meets another app in front.
    public static let wrongApp = "wrong_app"
    var latest: Mapping?
    /// Runs dry-run commands. Internal so tests can read what it recorded.
    let simulation = Executor(mode: .dryRun)
    /// Changes on every stop. A command checks it on the executor queue right
    /// before it runs, and `halt` changes it before it waits on that queue,
    /// so a command still queued when the user stops never posts input.
    private var generation: UUID {
        get { dispatchLock.withLock { _generation } }
        set { dispatchLock.withLock { _generation = newValue } }
    }
    private var _generation = UUID()
    private let dispatchLock = NSLock()

    func backend(for command: WireCommand) -> Executor? {
        guard !stopped, pendingInput == nil else { return nil }
        if command.mode == InputMode.dryRun.rawValue { return simulation }
        guard command.mode == config.mode.rawValue,
              config.mode != .drive || config.driveConsent else { return nil }
        return executor
    }

    var queue: [WireCommand] = []
    var inFlight: WireCommand?
    /// Input this session started and has not finished: a command queued or
    /// running, or a key or mouse button still held. Stop clears all of it.
    public var inputUnfinished: Bool { inFlight != nil || !queue.isEmpty || !executor.held.isEmpty }
    let work = DispatchQueue(label: "freefall.exec")
    let axWork = DispatchQueue(label: "freefall.ax")
    public private(set) var live: LiveState?
    /// Whether the app's microphone is capturing right now (push to talk
    /// held, or Live on). The app owns the microphone, so it answers; nil
    /// counts Live alone. Read on the main thread, where brain events land.
    public var microphoneOpen: (() -> Bool)?
    lazy var voice = VoicePlayer()
    var lastState: ClientState?
    var lastFocus: (role: String, title: String, context: String)?
    var lastFocusAfter: String?  // the last command run when `lastFocus` was read
    var lastRanCmd: String?  // cmd_id of the last command this client finished
    var seenCmds = SeenCommands()  // each cmd_id runs once per session
    var readingFocus = false
    var stateTimer: Timer?
    /// The brain answered session.created and, for the brain the app
    /// started, proved it holds the owner token. Until then nothing leaves
    /// this client but session.create, and nothing the brain sends runs.
    var brainVerified = false
    /// The owner proof the brain must send back (nil: no owner token, any brain).
    var expectedBrainProof: String?
    /// Events, frames, audio and state may go to the brain, and its events
    /// run. With an owner token only once the brain proved it; a brain the
    /// user chose (no token) as before, though capture still waits for
    /// session.created.
    var mayTalk: Bool { brainVerified || config.ownerToken == nil }

    /// Speaks `say` lines; nil = silent. Replaceable (tests use a fake).
    public var speaker: SpeechEngine?

    /// For a drawing at a point: the window under it (the drawing follows it)
    /// and the password fields of the app to check (frames only). Tests
    /// replace it so they never read the real screen.
    public var drawLookup: (_ at: CGPoint, _ pid: pid_t?, _ window: Bool) -> (window: (id: UInt32, origin: CGPoint, pid: pid_t)?, fields: [CGRect]) = { p, pid, window in
        let win = window ? DrawOverlayController.window(at: p) : nil
        let owner = pid ?? win?.pid
        return (win, owner.map { SecureFields.rects(pid: $0) } ?? [])
    }

    public convenience init(config: SessionConfig, overlay: OverlayController? = nil) {
        self.init(config: config, overlay: overlay, poster: nil)
    }

    /// Isolated dispatch tests can supply a recording poster.
    init(config: SessionConfig, overlay: OverlayController? = nil, poster: RecordingPoster?) {
        self.config = config
        confirmCountdown = config.confirmCountdown
        speakLive = config.speakLive
        self.overlay = overlay
        executor = Executor(mode: config.mode, targetApp: config.targetApp, poster: poster, clock: clock)
        executor.restrictClicksToTarget = config.captureMode.restrictsClicks(targetApp: config.targetApp)
        executor.frontElements = config.frontElements
        simulation.frontElements = config.frontElements
        simulation.targetApp = config.targetApp  // element commands check the target even in dry-run
        connection = BrainConnection(url: config.brainURL)
        history = FrameHistory(staleMs: config.staleMs)
        let browser: () -> URL? = { [weak self] in
            guard let self, let target = self.config.targetApp else { return nil }
            let bound = self.capturer?.bound
            guard !self.config.isPrivate || bound != nil,
                  let bundle = AXSearch.app(target: target, bound: bound)?.bundleURL?.standardizedFileURL else { return nil }
            // Only an app registered for both web schemes, never an arbitrary URL handler.
            for scheme in ["https", "http"] {
                guard let sample = URL(string: "\(scheme)://example.com"),
                      NSWorkspace.shared.urlsForApplications(toOpen: sample).contains(where: { $0.standardizedFileURL == bundle })
                else { return nil }
            }
            return bundle
        }
        executor.targetBrowser = browser
        // Private Drive types only while the app capture is bound to is in front.
        executor.boundTarget = { [weak self] in
            guard let self, self.config.isPrivate else { return nil }
            return self.capturer?.bound
        }
        simulation.targetBrowser = browser
        if let s = config.speech { setSpeech(s, key: config.speechKey) }
    }

    /// Swap the voice (Settings > Voice changed): stops the old one first.
    public func setSpeech(_ settings: SpeechSettings?, key: () -> String?) {
        speaker?.stop()
        speaker = settings.flatMap { Speech.make($0, openAIKey: key) }
        if let cloud = speaker as? OpenAISpeech {
            cloud.onError = { [weak self] m in DispatchQueue.main.async { self?.events.log(m) } }
        }
    }

    /// Silence now (talk shortcut, Esc). Queued lines are dropped too.
    public func stopSpeaking() { speaker?.stop() }

    /// One Esc: stop talking and wipe the drawings (the brain hears it).
    /// Esc twice still stops everything.
    func escapePressed() {
        stopSpeaking()
        overlay?.model.clearInk()
        overlay?.drawing.store.clear(byUser: true)
    }

    /// What this client tells the brain it can do.
    var capabilities: [String] {
        var c = Freefall.capabilities
        if config.frontElements { c.append(Freefall.frontElements) }
        if overlay != nil {
            c.append("draw")
            if config.drawingsVisible && config.captureMode == .screen && !config.isPrivate { c.append("draw.visible") }
        }
        return c
    }

    // MARK: - Lifecycle

    public func start() {
        KeyboardLayout.shared.warmUp()
        connection.onOpen = { [weak self] in self?.opened() }
        connection.onEvent = { [weak self] in self?.handle($0) }
        connection.onMedia = { [weak self] m in
            guard let self, self.mayTalk, m.kind == .voice, self.speakLive, !self.stopped else { return }
            self.voice.play(m.payload)
        }
        connection.onClose = { [weak self] why in
            self?.events.disconnected(why)
            self?.close()
        }
        // Connect only after the takeover tap is installed in drive mode.
        if config.inputTap || config.mode == .drive {
            let t = UserInputTap(clock: clock)
            t.tolerance = config.takeoverTolerance
            t.agentBusy = { [weak self] in self?.acceptsTakeover ?? false }
            t.onDecision = { [weak self] d, input in
                self?.observeDecision(d, input: input)
            }
            t.onActivity = { [weak self] input in self?.userActivity(input) }
            t.onEscape = { [weak self] in
                guard let epoch = self?.escapeEpoch else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.escapeEpoch == epoch else { return }
                    self.escapePressed()
                }
            }
            if !t.start() {
                if config.mode == .drive {
                    events.disconnected("Drive requires Input Monitoring")
                    return
                }
                events.log("input tap unavailable; user takeover detection is off")
            }
            tap = t
        } else {
            events.log("input tap off for this session")
        }
        connection.connect()
        overlay?.model.onStop = { [weak self] in self?.userStop() }
        overlay?.model.onLog = { [weak self] line in self?.events.log(line) }
        overlay?.model.onConfirm = { [weak self] id, ok in
            self?.send(EventType.confirmReply, ConfirmReply(confirmID: id, approved: ok))
        }
        overlay?.drawing.store.onEvent = { [weak self] e in
            guard let self, !self.stopped else { return }
            self.send(EventType.drawEvent, e)
        }
        installCrashRelease()
    }

    public func close() {
        escapeEpoch = UUID()
        pendingInput = nil
        stopped = true
        connection.onEvent = nil
        connection.onOpen = nil
        connection.onClose = nil
        halt(nack: nil)
        appObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        appObservers.removeAll()
        if let o = activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(o) }
        activationObserver = nil
        capturing = true  // no more retries
        capturer?.stop()
        // Electron apps and browsers asked for their accessibility tree go
        // back as they were: here, not on a capture restart inside the session.
        if capturer != nil { SecureFieldMask.restoreManualAccessibility() }
        tap?.stop()
        stateTimer?.invalidate()
        blankTimer?.invalidate()
        connection.close()
    }

    func opened() {
        let displays = Displays.all().map(Displays.info)
        let create = SessionCreate(displays: displays, mode: config.mode, inputBackend: executor.inputBackend, targetApp: config.targetApp,
                                   capture: config.captureMode, confirmations: config.confirmations, capabilities: capabilities)
        var data = (try? JSONValue.from(create)) ?? [:]
        if case .object(var o) = data {
            o["drive_consent"] = .bool(config.driveConsent)
            if config.yieldsToUser { o["yield_to_user"] = .bool(true) }
            if let token = config.ownerToken {
                // Prove the token without sending it, and ask the brain to prove it too.
                let nonce = BrainLaunch.newOwnerToken()
                o["owner_nonce"] = .string(nonce)
                o["owner_proof"] = .string(BrainLaunch.ownerProof(token: token, role: .app, nonce: nonce))
                expectedBrainProof = BrainLaunch.ownerProof(token: token, role: .brain, nonce: nonce)
            }
            data = .object(o)
        }
        connection.send(Envelope(type: EventType.sessionCreate, ts: clock.now(), data: data))
        events.log("connected to brain, mode \(config.mode.rawValue)")
        // A listener that never answers session.created gets nothing either;
        // the session ends instead of waiting forever.
        DispatchQueue.main.asyncAfter(deadline: .now() + createdTimeout) { [weak self] in
            guard let self, !self.brainVerified, !self.stopped else { return }
            self.events.log("no session.created in time; closing")
            self.events.disconnected(Self.noAnswer)
            self.close()
        }
    }

    /// How long the brain has to answer session.create.
    var createdTimeout: Double = 10
    public static let noAnswer = "The brain did not answer in time, so nothing was sent to it."

    /// session.created arrived. The brain the app started must prove it holds
    /// the owner token first; anything else listening on its port gets no
    /// frame, no state and no input.
    func created(_ c: SessionCreated) -> Bool {
        if let expected = expectedBrainProof {
            guard let proof = c.owner_proof, BrainLaunch.proofsMatch(proof, expected) else {
                events.log("brain did not prove it is the one this app started; closing")
                overlay?.model.showError("Another program answered as the brain")
                events.disconnected(Self.unverifiedBrain)
                close()
                return false
            }
        }
        brainVerified = true
        if config.captureEnabled {
            startCapture()
        } else if config.blankFrames {
            startBlankFrames()
        }
        stateTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.publishState() }
        return true
    }

    public static let unverifiedBrain = "Another program is answering on the brain's port and could not prove it is the brain Freefall started. Nothing was sent to it."

    /// A capturer for this session. A restart (Private mode retry) continues
    /// the numbering: the brain refuses a frame whose seq is not above the
    /// last one it has.
    func newCapturer() -> ScreenCapturer {
        let source = UUID()
        let c = ScreenCapturer(options: configCapture(), clock: clock) { [weak self] f in
            DispatchQueue.main.async {
                self?.sendFrame(f, source: source)
            }
        }
        c.onGap = { [weak self, weak c] in
            guard let self else { return }
            self.dispatchLock.withLock {
                guard self.captureID == source else { return }
                self.invalidateScreen(c?.gapReason ?? "lost_screen")
                if c?.stopped != false { self.captureID = nil }
            }
        }
        // A brief password-check hold (System Settings answers Accessibility
        // slowly, so its focus check times out now and then): no new sample
        // until it passes, but frames already sent were still the screen.
        // They need a newer sample showing their target unchanged
        // (`revalidation`) instead of failing for good as before (0.2.40:
        // every command with System Settings in front failed lost_screen).
        c.onPause = { [weak self] why in
            guard let self else { return }
            self.dispatchLock.withLock {
                guard self.captureID == source else { return }
                // Not `lastGap`: a frame captured before the hold but delivered
                // after it must still enter the history, or its change would
                // be lost (the capturer's baseline is already that frame).
                self.pauseSince = self.clock.now()
                self.pauseCause = "frames_paused:\(why)"
                self.sampleGapThrough = self.lastFrameSeq
            }
        }
        c.seq = dispatchLock.withLock {
            if captureID != nil { invalidateScreen("capture_restarted") }
            captureID = source
            return lastFrameSeq
        }
        return c
    }

    func startCapture() {
        capturer?.stop()
        let c = newCapturer()
        c.onLog = { [weak self] m in DispatchQueue.main.async { self?.events.log(m) } }
        c.onHold = { [weak self, weak c] why, since in
            DispatchQueue.main.async {
                guard let c, self?.capturer === c, !c.stopped else { return }
                self?.heldFrames(why, since: since)
            }
        }
        c.onError = { [weak self, weak c] e in
            DispatchQueue.main.async {
                guard let c, self?.capturer === c else { return }
                self?.events.log(e)
                if e == ScreenCapturer.streamFailure {
                    self?.capturing = false
                    self?.events.error(ErrorEvent(code: "capture_stopped", message: e))
                    return
                }
                if e.contains("target app exited") { self?.capturing = false }
                if e == ScreenCapturer.needsAccessibility {
                    self?.overlay?.model.showError("Allow Accessibility to share the screen")
                    self?.events.error(ErrorEvent(code: "accessibility", message: e))
                }
            }
        }
        capturer = c
        capturing = true
        Task {
            do { try await c.start() } catch {
                await MainActor.run {
                    self.captureStartFailed(c, error: error, permitted: ScreenCapturer.hasPermission)
                }
            }
        }
        watchTargetApp()
        watchActivations()
    }

    private var lastCaptureFailure: String?

    /// The socket can be healthy even when capture never produced a frame.
    /// Keep system error text and private app names out of the overlay.
    func captureStartFailed(_ source: ScreenCapturer, error: Error, permitted: Bool) {
        guard capturer === source, !source.stopped else { return }
        capturing = false
        let cause = error as NSError
        let message: String
        if !permitted {
            message = "Check Screen Recording permission"
        } else if cause.domain == "Freefall", cause.code == 2 {
            message = source.options.targetApp == nil ? "Choose an app to share" : "Show the shared app's window"
        } else {
            message = "Screen capture failed. Try reconnecting."
        }
        events.log("capture failed: \(cause.domain) (\(cause.code))")
        // Launching any app can trigger a retry in Private mode.
        guard lastCaptureFailure != message else { return }
        lastCaptureFailure = message
        overlay?.model.showError(message)
        events.error(ErrorEvent(code: "capture_start", message: message))
    }

    /// False when target-app capture refused (app not on screen yet) or the
    /// bound process exited.
    var capturing = false
    var appObservers: [NSObjectProtocol] = []

    /// Private mode: when the target app launches (or relaunches) after the
    /// session started, or the user switches Space, try capture again. Each
    /// start() binds to the new process instance (pid + start time) from scratch.
    func watchTargetApp() {
        guard config.isPrivate, appObservers.isEmpty else { return }
        let ws = NSWorkspace.shared.notificationCenter
        let retry: (Notification) -> Void = { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                guard let self, self.connection.isOpen, !self.capturing else { return }
                self.capturer?.stop()
                self.events.log("capture: retrying target app")
                self.startCapture()
            }
        }
        appObservers = [
            ws.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main, using: retry),
            ws.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main, using: retry),
        ]
    }

    /// A new turn can arrive between heartbeats on a completely still screen.
    /// Request a fresh filtered sample without restarting or changing the stream.
    @MainActor public func refreshScreen() {
        guard config.captureEnabled, !stopped else { return }
        capturer?.interact(refresh: true)
    }

    /// Records app activations (not Freefall's own): keys planned on a frame
    /// captured around one are refused, since the app recorded with the frame
    /// when it went out may not be the one it shows.
    func watchActivations() {
        guard activationObserver == nil, config.captureEnabled else { return }
        let me = ProcessInfo.processInfo.processIdentifier
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard let self, app?.processIdentifier != me else { return }
            self.noteActivation(at: self.clock.now())
        }
    }

    func configCapture() -> CaptureOptions {
        var o = config.capture
        if o.targetApp == nil { o.targetApp = config.targetApp }
        o.mode = config.captureMode
        // Screen mode: the display the user is working on (the pointer's).
        if o.mode == .screen, let d = Displays.containing(Displays.pointer) { o.displayID = d.id }
        return o
    }

    // MARK: - Outgoing

    func send<T: Encodable>(_ type: String, _ payload: T) {
        guard mayTalk, let data = try? JSONValue.from(payload) else { return }
        connection.send(Envelope(type: type, session: sessionID, ts: clock.now(), data: data))
    }

    public func resumeInput() {
        stopped = false
        tap?.resetKillSwitch()
    }

    /// `replay: true` (History's replay) asks the brain to start it as a
    /// model task: the title may be model text, so it is never remembered.
    public func sendText(_ text: String, replay: Bool = false) {
        guard pendingInput?.decision != .killAll else { return }
        resumeInput()
        send(EventType.inputTextAppend, InputTextAppend(text: text, replay: replay ? true : nil))
    }

    /// Add `text` to the task that is running. `events.steered` says whether
    /// it was taken or the task had ended.
    public func steer(_ text: String) {
        guard pendingInput?.decision != .killAll else { return }
        send(EventType.inputTextSteer, ["text": text.prefixScalars(WireLimits.memoryChars)])
    }

    public func sendAudio(_ chunk: Data, seq: UInt32) {
        guard mayTalk else { return }
        talk.keep(chunk)
        connection.send(media: MediaFrame(kind: .pcm16, ts: clock.now(), seq: seq, payload: chunk))
    }

    /// This push to talk's audio, kept on this Mac only for the on-device
    /// fallback; replaced by the next push to talk. The microphone's thread
    /// appends while the main thread starts, ends and takes it: one lock.
    final class TalkAudio: @unchecked Sendable {
        private let lock = NSLock()
        private var pcm = Data()
        private var keeping = false

        func begin(keeping on: Bool) { lock.withLock { pcm = Data(); keeping = on } }
        func end() { lock.withLock { keeping = false } }
        func keep(_ chunk: Data) {
            lock.withLock {
                if keeping, pcm.count + chunk.count <= SpeechFallback.maxBytes { pcm.append(chunk) }
            }
        }
        /// The recording, emptied: used once.
        func take() -> Data { lock.withLock { defer { pcm = Data() }; return pcm } }
        var copy: Data { lock.withLock { pcm } }
    }

    let talk = TalkAudio()
    /// The kept recording (tests).
    var talkPCM: Data { talk.copy }
    var saidOnDeviceNotice = false

    /// The brain could not transcribe this recording (`speech_fallback`):
    /// Apple's on-device speech tries the copy kept on this Mac. The text goes
    /// to the brain like a typed request; when nothing on this Mac can
    /// transcribe it, the brain's message (which says what to set up) shows.
    func transcribeOnDevice(_ pcm: Data, after e: ErrorEvent) async {
        let recognizer = config.onDeviceSpeech
        let locale = config.speechLocale
        let choice = await SpeechFallback.choose(brainAsked: e.speech_fallback == true, recognizer: recognizer,
                                                 locale: locale, hasAudio: !pcm.isEmpty)
        var text: String?
        if choice == .appleOnDevice, let recognizer {
            text = try? await recognizer.transcribe(pcm, locale: locale)
        }
        let heard = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        await MainActor.run { self.finishOnDevice(heard, after: e) }
    }

    func finishOnDevice(_ text: String, after e: ErrorEvent) {
        guard !text.isEmpty else {
            overlay?.model.showError(CompanionNotice.error(code: e.code, message: e.message).short)
            events.error(e)
            return
        }
        events.log("push to talk: transcribed with Apple's on-device speech (\(e.message))")
        if saidOnDeviceNotice {
            overlay?.model.transcript(text)
        } else {
            saidOnDeviceNotice = true
            overlay?.model.say(SpeechFallback.notice)
        }
        resumeInput()
        send(EventType.inputTextAppend, InputTextAppend(text: text, spoken: true))
    }

    /// Push to talk pressed (not Live, which streams continuously).
    public func beginTalk() {
        talk.begin(keeping: config.onDeviceSpeech != nil)
    }

    /// Push to talk released. Carries the pointer at that moment, so a spoken
    /// "click" (an instant command) lands where the user points. Typed text
    /// carries none: the pointer is then on the popover, not on the app.
    public func endAudio() {
        talk.end()
        let p = Displays.pointer
        send(EventType.inputAudioEnd, ["pointer": ClientState.Point(x: Double(p.x).rounded(), y: Double(p.y).rounded())])
    }

    public func taskAction(_ type: String, id: String) { send(type, ["task_id": id]) }

    /// Planner context from the local memory ("" clears it on the brain).
    /// `history` false: `text` already lists the earlier requests, so the
    /// brain keeps no list of its own.
    public func setMemory(_ text: String, history: Bool = true) {
        let text = JSONValue.string(text.prefixScalars(WireLimits.memoryChars))  // the brain refuses longer
        send(EventType.memorySet, JSONValue.object(history ? ["text": text] : ["text": text, "history": .bool(false)]))
    }

    /// Ask the brain to type `text` into the focused field. It runs as a
    /// `type` command through the safety gate in the session's mode, and
    /// comes back down as a normal command. False when there is nothing to type.
    @discardableResult
    public func insertAnswer(_ text: String) -> Bool {
        guard let t = AnswerText.forInsert(text) else { return false }
        resumeInput()
        insertPending = true
        send(EventType.answerInsert, ["text": t])
        return true
    }

    /// Set while an Insert waits for its `type` line (the brain refuses an
    /// Insert while anything else runs, so the next `type` is the Insert's).
    var insertPending = false

    /// Tests replace this; the app asks macOS which app is frontmost.
    var targetFrontmostCheck: (() -> Bool)?

    func targetFrontmost() -> Bool {
        if let check = targetFrontmostCheck { return check() }
        guard let t = config.targetApp, let pid = Apps.find(t)?.processIdentifier else { return false }
        return Apps.frontmost?.processIdentifier == pid
    }

    /// Private mode: Insert types only into the shared app. Background mode
    /// already types into that app's process alone; Drive types into the
    /// frontmost app, so there the shared app must be frontmost. Nil = allowed.
    static func insertRefusal(mode: InputMode, targetApp: String?, targetFrontmost: Bool) -> String? {
        guard let app = targetApp, !app.isEmpty, mode == .drive, !targetFrontmost else { return nil }
        return "off_target_app: Private mode inserts only into \(app); switch to it and try again"
    }

    /// Start the always-on live session (voice + screen). Audio then goes to
    /// the live model continuously via `sendAudio`; no `endAudio` needed.
    public func startLive(provider: String? = nil) {
        stopped = false
        tap?.resetKillSwitch()
        send(EventType.liveStart, LiveStart(provider: provider, speak: speakLive))
    }

    public func stopLive() {
        send(EventType.liveStop, [String: String]())
        voice.flush()
    }

    func answerAX(_ q: AXQuery) {
        // An offline fixture must not ask for information from real apps.
        if config.blankFrames && !config.captureEnabled {
            send(EventType.axResult, AXResult(queryID: q.query_id, app: "", elements: [], windows: [], frame: nil))
            return
        }
        // A session with a target app answers about that target only (in
        // Private mode, the process the capture is bound to); the query's own
        // `app` is ignored.
        let target = config.targetApp ?? q.app
        let bound = config.isPrivate ? capturer?.bound : nil
        let mapping = latest
        let t0 = Date()
        axWork.async { [weak self] in
            let app = AXSearch.app(target: target, bound: bound)
            let (name, els) = AXSearch.elements(of: app, mapping: mapping)
            let wins = AXSearch.windowRects(of: app, mapping: mapping)
            DispatchQueue.main.async {
                guard let self else { return }
                self.send(EventType.axResult, AXResult(queryID: q.query_id, app: name, elements: els, windows: wins,
                                                          frame: mapping.map { [$0.shotW, $0.shotH] }))
                self.events.axQuery(q, els.count, Date().timeIntervalSince(t0) * 1000)
            }
        }
    }

    var blankTimer: Timer?

    /// Gray frames shaped like the main display (no pixels from the screen).
    /// With no active display (screen locked and asleep, or a headless
    /// machine) they take a fixed 1440 x 900 point shape instead.
    func startBlankFrames() {
        let display = Displays.all().first
            ?? DisplayGeometry(id: CGMainDisplayID(), x: 0, y: 0, widthPt: 1440, heightPt: 900, scale: 2)
        let map = Displays.mapping(for: display)
        guard let jpeg = Self.grayJPEG(width: map.shotW, height: map.shotH) else { return }
        var seq: UInt32 = 0
        let tick = { [weak self] in
            guard let self, !self.stopped else { return }
            seq &+= 1
            self.sendFrame(CapturedFrame(jpeg: jpeg, seq: seq, ts: self.clock.now(), width: map.shotW, height: map.shotH,
                                         display: display))
        }
        tick()
        blankTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in tick() }
    }

    static func grayJPEG(width: Int, height: Int) -> Data? {
        guard width > 0, height > 0,
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(gray: 0.85, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let img = ctx.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: img).representation(using: .jpeg, properties: [.compressionFactor: 0.7])
    }

    func sendFrame(_ f: CapturedFrame, source: UUID? = nil) {
        guard pendingInput?.decision != .killAll else { return }
        guard connection.isOpen, mayTalk else { return }
        guard acceptFrame(f, source: source) else { return }
        lastCaptureFailure = nil
        // A frame goes out: whatever held frames before (even a capture that
        // was restarted while holding) is over.
        if framesHeld != nil { heldFrames(nil, since: 0) }
        connection.send(media: MediaFrame(kind: .jpeg, ts: f.ts, seq: f.seq, payload: f.jpeg))
        // The app in front goes with the frame: the brain names it for the
        // turn planned on it, and the frame's keys are bound to it.
        let front = config.captureEnabled ? frontApp() : nil
        send(EventType.mediaFrameMeta, frameMeta(f, front: front))
        remember(f, front: .some(front))
        readWindows(f.seq)
        readWindow(f.seq, front: front)
        events.frame(f)
        refreshElements(seq: f.seq, mapping: f.mapping)
    }

    /// Reads the windows on screen for frame `seq` off the main thread.
    func readWindows(_ seq: UInt32) {
        guard config.captureEnabled, config.mode == .drive else { return }
        let read = executor.shownWindows
        listReads.async { [weak self] in
            let list = read()
            guard let self else { return }
            self.dispatchLock.withLock {
                guard let list, let sent = self.sentAt[seq], self.clock.now() - sent <= Self.keyTargetAge else { return }
                self.shownAt[seq] = list
                if self.shownAt.count > 64, let oldest = self.shownAt.keys.min() { self.shownAt[oldest] = nil }
            }
        }
    }

    /// Why `windows` (now at `points`) are not where input planned on frame
    /// `seq` may land, or nil: `window_changed` when the frame showed others
    /// there, `own_window` when one of our own panels was over a point then
    /// and still is (looking again would not help).
    func landingProblem(_ seq: UInt32?, _ points: [CGPoint], _ windows: [Executor.DriveWindow?]) -> String? {
        guard config.captureEnabled, !points.isEmpty else { return nil }
        guard let shown = dispatchLock.withLock({ seq.flatMap { shownAt[$0] } }) else { return "window_changed" }
        let then = points.map(shown.at)
        guard then == windows else { return "window_changed" }
        return then.contains(nil) ? Self.ownWindow : nil
    }

    /// `landingProblem` for a `move` with the button held on `pressed`: that
    /// window may have followed the pointer, so it is left out on both sides.
    /// Where the frame showed it, it must still be there.
    func dropProblem(_ seq: UInt32?, _ points: [CGPoint], pressed: Executor.DriveWindow?, now: Executor.WindowList?) -> String? {
        let now = now?.withoutDragImages()
        let why = landingProblem(seq, points, points.map { now?.at($0) })
        guard why == "window_changed", let pressed, let now, let rest = now.without(pressed),
              let shown = dispatchLock.withLock({ seq.flatMap { shownAt[$0] } }), let then = shown.without(pressed),
              points.allSatisfy({ p in
                  then.at(p) == rest.at(p)
                      && (shown.at(p)?.isSame(as: pressed) != true || now.at(p)?.isSame(as: pressed) == true)
              }) else { return why }
        return nil
    }

    /// Reads the front app's focused window for frame `seq` off the main
    /// thread (an app that does not answer Accessibility costs at most 0.1 s
    /// there, never here). Keys run seconds later, after the model's turn.
    func readWindow(_ seq: UInt32, front: FrontApp?) {
        guard config.captureEnabled, let pid = front?.pid else { return }
        let read = focusedWindow, readSheet = sheetWindow, readTarget = keyTarget
        windowReads.async { [weak self] in
            let window = read(pid)
            let sheet = window == nil ? readSheet(pid) : nil
            guard let self else { return }
            self.dispatchLock.withLock {
                self.windowAt[seq] = window
                self.sheetAt[seq] = sheet
                if self.sheetAt.count > 64, let oldest = self.sheetAt.keys.min() { self.sheetAt[oldest] = nil }
                if self.windowAt.count > 64, let oldest = self.windowAt.keys.min() { self.windowAt[oldest] = nil }
            }
            guard self.config.mode == .drive, let target = readTarget(pid) else { return }
            self.dispatchLock.withLock {
                guard let sent = self.sentAt[seq], self.clock.now() - sent <= Self.keyTargetAge else { return }
                self.keyTargetAt[seq] = target
                if self.keyTargetAt.count > 64, let oldest = self.keyTargetAt.keys.min() { self.keyTargetAt[oldest] = nil }
            }
        }
    }

    /// A frame's metadata with the app that was in front when it went out,
    /// under the rule client.state follows (in Private mode only the target).
    func frameMeta(_ f: CapturedFrame, front: FrontApp?) -> FrameMeta {
        var meta = f.meta
        guard let front else { return meta }
        let targetPID = config.isPrivate
            ? config.targetApp.flatMap { t in capturer?.bound?.pid ?? ScreenCapturer.targetProcess(t)?.processIdentifier }
            : nil
        meta.front_app = Self.reportedFrontmost(name: front.name, pid: front.pid, hasTarget: config.isPrivate,
                                                targetPID: targetPID).map { String($0.prefix(256)) }
        return meta
    }

    /// Whether a captured frame may go out (its source, order, display and
    /// capture time), noting a pause in sampling before it.
    func acceptFrame(_ f: CapturedFrame, source: UUID?) -> Bool {
        guard config.captureEnabled else { return true }
        let accepted = dispatchLock.withLock {
            guard let source, captureID == source, f.seq > lastFrameSeq else { return false }
            guard currentDisplay(f.display) else { return false }
            guard let t = f.captured, t >= 0, t <= f.ts else { invalidateScreen("bad_capture_time"); return false }
            guard t > lastGap, t >= (screenSample ?? 0) else { return false }
            // Nothing was sampled for a while: frames before the pause need a
            // newer sample of an unchanged target before they can be acted on.
            if let prior = screenSample, t - prior > freshFor { sampleGapThrough = lastFrameSeq }
            // Captured before a hold, delivered after it: kept (its change
            // counts), but like the frames before the hold it needs a newer sample.
            if t <= pauseSince { sampleGapThrough = f.seq }
            lastFrameSeq = f.seq
            return true
        }
        if accepted { noteScreenFrame() }
        return accepted
    }

    /// Publish the mapping and its change history together to the serial
    /// executor. Stop can wait on that queue, so it cannot sync to main.
    func remember(_ f: CapturedFrame, front known: FrontApp?? = nil) {
        let front = known ?? (config.captureEnabled ? frontApp() : nil)
        dispatchLock.withLock {
            frontAt[f.seq] = front
            if frontAt.count > 64, let oldest = frontAt.keys.min() { frontAt[oldest] = nil }
            sentAt[f.seq] = clock.now()
            if sentAt.count > 64, let oldest = sentAt.keys.min() { sentAt[oldest] = nil }
            history.record(seq: f.seq, ts: f.ts, changedRect: f.changedRect, mask: f.changeMask)
            sampled[f.seq] = f.captured ?? f.ts
            if sampled.count > 64, let oldest = sampled.keys.min() { sampled[oldest] = nil }
            frames[f.seq] = f.mapping
            if frames.count > 64, let oldest = frames.keys.min() { frames[oldest] = nil }
            latest = f.mapping
            screenSample = f.captured.flatMap { $0 >= 0 && $0 <= f.ts ? $0 : nil }
        }
    }

    // MARK: element tables (ax.elements)

    var tables = ElementTableStore<AXNode>()
    var lastTable: (id: String, entries: [ElementEntry<AXNode>], size: [Int], app: String?)?
    var readingElements = false
    var pendingElements: (seq: UInt32, mapping: Mapping)?
    /// How long one read of the front app's controls may take, and the rest
    /// after a slow one: a big page must not keep its app busy answering.
    static let frontReadBudget: TimeInterval = 0.6
    static func elementRest(afterMS ms: Double) -> TimeInterval { ms < 150 ? 0 : min(1, ms / 1000 * 1.5) }
    public private(set) var elementReads: [Double] = []  // ms per table read, for logs and benches

    /// After each frame, read the target app's element table for it and send
    /// it when it changed (else a short `unchanged` note, so the brain knows
    /// the table it has still holds for this frame). Only with a target app:
    /// the table holds that app's elements and nothing else (in Private mode,
    /// of the process instance the capture is bound to). One read at a time;
    /// the newest frame waiting goes next.
    func refreshElements(seq: UInt32, mapping: Mapping) {
        guard !stopped else { return }
        guard config.targetApp != nil else {
            if config.frontElements { refreshFrontElements(seq: seq, mapping: mapping) }
            return
        }
        let bound = capturer?.bound
        if config.isPrivate && bound == nil { return }
        if readingElements {
            pendingElements = (seq, mapping)
            return
        }
        readingElements = true
        let target = config.targetApp
        axWork.async { [weak self] in
            let t0 = Date()
            let app = AXSearch.app(target: target, bound: bound)
            let (entries, truncated) = ElementReader.table(of: app, mapping: mapping)
            let ms = Date().timeIntervalSince(t0) * 1000
            DispatchQueue.main.async {
                guard let self else { return }
                self.readingElements = false
                self.elementReads.append(ms)
                if self.elementReads.count > 200 { self.elementReads.removeFirst(100) }
                self.publishTable(seq: seq, mapping: mapping, entries: entries, truncated: truncated)
                if let next = self.pendingElements {
                    self.pendingElements = nil
                    self.refreshElements(seq: next.seq, mapping: next.mapping)
                }
            }
        }
    }

    /// The app whose controls may be listed for a shared display: the one in
    /// front, never this app and never an excluded one.
    static func listsElements(of front: FrontApp?, excluded: Set<String>, own: pid_t = getpid()) -> Bool {
        guard let front, front.pid != own else { return false }
        return front.bundle.map { !excluded.contains($0) } ?? true
    }

    /// `refreshElements` for a shared display: the controls of the app that
    /// was in front when the frame went out. An app that may not be listed
    /// gets an empty table, so the brain never keeps the one before it.
    private func refreshFrontElements(seq: UInt32, mapping: Mapping) {
        if readingElements {
            pendingElements = (seq, mapping)
            return
        }
        let front = dispatchLock.withLock { frontAt[seq] }
        guard Self.listsElements(of: front, excluded: config.capture.excludedBundles), let front else {
            publishTable(seq: seq, mapping: mapping, entries: [], truncated: false, app: front?.name)
            return
        }
        readingElements = true
        let windows = executor.shownWindows
        axWork.async { [weak self] in
            let t0 = ProcessInfo.processInfo.systemUptime
            var entries: [ElementEntry<AXNode>] = [], truncated = false
            if let app = NSRunningApplication(processIdentifier: front.pid), !app.isTerminated,
               front.process == nil || ProcessIdentity.of(front.pid) == front.process {
                (entries, truncated) = ElementReader.table(of: app, mapping: mapping, budget: Self.frontReadBudget)
                entries = ElementReader.visible(entries, pid: front.pid, in: windows())
            }
            let ms = (ProcessInfo.processInfo.systemUptime - t0) * 1000
            DispatchQueue.main.async {
                guard let self, !self.stopped else { return }
                self.elementReads.append(ms)
                if self.elementReads.count > 200 { self.elementReads.removeFirst(100) }
                self.publishTable(seq: seq, mapping: mapping, entries: entries, truncated: truncated, app: front.name)
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.elementRest(afterMS: ms)) { [weak self] in
                    guard let self else { return }
                    self.readingElements = false
                    if let next = self.pendingElements {
                        self.pendingElements = nil
                        self.refreshElements(seq: next.seq, mapping: next.mapping)
                    }
                }
            }
        }
    }

    func publishTable(seq: UInt32, mapping: Mapping, entries: [ElementEntry<AXNode>], truncated: Bool, app: String? = nil) {
        guard connection.isOpen else { return }
        let app = app.map { String($0.prefix(200)) }
        let size = [mapping.shotW, mapping.shotH]
        if let last = lastTable, last.size == size, last.app == app, ElementOrdering.sameTable(last.entries, entries) {
            send(EventType.axElements, AXElements(table: last.id, frameSeq: seq, frame: size, elements: nil, unchanged: true))
            return
        }
        let id = tables.add(entries)
        lastTable = (id, entries, size, app)
        send(EventType.axElements, AXElements(table: id, frameSeq: seq, frame: size, elements: entries.map(\.info),
                                              truncated: truncated ? true : nil, app: app))
    }

    /// The label the overlay shows for the brain's `label`. "Listening" is
    /// the brain's resting label: it sends it between tasks whether or not
    /// anything is heard. It shows only while this client's microphone is
    /// capturing, and as idle otherwise (public #1242). A client that
    /// streams no microphone never shows it (public #1182).
    static func shownLabel(_ label: String, microphoneOpen: Bool) -> String {
        !microphoneOpen && label == AgentLabel.listening.rawValue ? AgentLabel.idle.rawValue : label
    }

    /// This client's microphone is capturing now: the app's answer
    /// (`microphoneOpen`) when it gives one, else whether Live is on.
    var microphoneCapturing: Bool {
        config.sendsMicrophone && (microphoneOpen?() ?? (live != nil))
    }

    /// The frontmost app name the brain may see (it goes into the planner's
    /// context): in Private mode only the target's own name, never another
    /// app's; on the whole screen, whichever app is in front.
    static func reportedFrontmost(name: String?, pid: pid_t?, hasTarget: Bool, targetPID: pid_t?) -> String? {
        guard hasTarget else { return name }
        guard let pid, let targetPID, pid == targetPID else { return nil }
        return name
    }

    /// The front app's bundle id for client.state, only while a key line
    /// would go to that same app (`keysPID`: `Executor.targetPID(at: nil)`).
    /// In Background mode keys go to the app last acted on, which need not be
    /// in front: a Return for a chat window behind must not borrow the
    /// exemption of the editor in front. Unknown or over 255 characters: nil.
    static func reportedBundle(_ bundle: String?, frontPID: pid_t?, keysPID: pid_t?) -> String? {
        guard let bundle, bundle.count <= 255, let frontPID, let keysPID, frontPID == keysPID else { return nil }
        return bundle
    }

    /// Frames held for a while (SecureFieldMask): the brain pauses until they
    /// flow again, and the user sees why.
    var framesHeld: (why: SecureFieldMask.Hold, since: Double)?
    /// The last frame seq sent this session, across capture restarts.
    var lastFrameSeq: UInt32 = 0
    // Guarded with the corresponding mapping. Delivery time cannot renew stale pixels.
    private var screenSample: Double?
    private var lastGap = -Double.infinity
    private var captureID: UUID?
    private var invalidThrough: UInt32 = 0
    /// Frames up to this seq were followed by a pause in sampling (no new
    /// picture for over `freshFor`), e.g. while a local model filled the GPU.
    /// Unlike `invalidThrough` (a lost, blanked or moved screen) a command
    /// planned on one may still run once a newer sample shows its target
    /// unchanged (`revalidate`).
    private var sampleGapThrough: UInt32 = 0
    /// The command a newer sample revalidated: its sampling gap no longer
    /// counts, but samples must still stay within `freshFor`. Under dispatchLock.
    private var revalidated: String?
    /// How recent the newest sample must be for a command to act on its frame.
    var freshFor = 2.5
    /// How long a command whose frame was not freshly sampled waits for a
    /// newer sample before it fails as stale_target.
    var sampleWait = 4.0
    /// The oldest a sample may be to revalidate a waiting command (and, in
    /// yield mode, to show the screen after the user's input).
    var softSampleAge = 5.0
    /// The capture source frames must come from (tests feed frames with it).
    var captureSource: UUID? { dispatchLock.withLock { captureID } }

    // Called under dispatchLock. Later identical pixels cannot renew older commands.
    private func invalidateScreen(_ cause: String) {
        lastGap = clock.now()
        invalidThrough = lastFrameSeq
        invalidCause = cause
        gapCause = cause
    }
    /// The last brief password-check hold began (session clock), and why.
    /// Only samples captured after it show the screen now. Under dispatchLock.
    private var pauseSince = -Double.infinity
    private var pauseCause = "frames_paused"

    /// Why no sample since the last lost screen or hold can show the screen now, or nil.
    private func screenGone(_ t: Double) -> String? {
        if t <= lastGap { return gapCause }
        if t <= pauseSince { return pauseCause }
        return nil
    }
    /// Why `lastGap` last moved, for diagnostics.
    private var gapCause = "lost_screen"
    /// Why `invalidThrough` last moved, for diagnostics.
    private var invalidCause = "gap_invalidated"

    // A monitor can move or disappear between delivery, a warm request and
    // execution. Remember any observed change even if the old layout returns.
    // Called under dispatchLock for enabled capture only.
    private func currentDisplay(_ display: DisplayGeometry) -> Bool {
        guard config.captureMode == .screen else { return true }
        guard Displays.activeGeometry(for: display.id) == display else {
            invalidateScreen("display_changed")
            return false
        }
        return true
    }

    private func recentSample(after: Double?, now: Double, within: Double? = nil) -> Bool {
        guard sampleProblem(now: now, within: within ?? freshFor) == nil, let t = screenSample else { return false }
        return after.map { t > $0 } ?? true
    }

    /// Why the newest sample cannot vouch for the screen now, or nil.
    /// Under dispatchLock.
    private func sampleProblem(now: Double, within: Double) -> String? {
        if config.captureEnabled {
            guard let latest else { return "no_frame" }
            guard currentDisplay(latest.display) else { return "display_changed" }
        }
        if let held = framesHeld { return "frames_held:\(held.why)" }
        guard let t = screenSample else { return "no_sample" }
        if let gone = screenGone(t) { return gone }
        if t > now { return "sample_future" }
        if now - t > within { return String(format: "sample_old:%.1fs", now - t) }
        return nil
    }


    public func hasRecentScreen(after: Double?) -> Bool {
        dispatchLock.withLock { recentSample(after: after, now: clock.now()) }
    }

    /// When ScreenCaptureKit last delivered a real frame (never the gray
    /// self-test frames). Proof that Screen Recording works even when
    /// `CGPreflightScreenCaptureAccess()` says it does not.
    public private(set) var lastScreenFrameAt: Date?

    /// Called on the main queue for every captured screen frame.
    public func noteScreenFrame(at date: Date = Date()) {
        lastScreenFrameAt = date
    }

    func heldFrames(_ why: SecureFieldMask.Hold?, since: Double) {
        dispatchLock.withLock { framesHeld = why.map { ($0, since) } }
        if let why {
            events.log("frames held for \(Int(clock.now() - since)) s: \(why.rawValue)")
            overlay?.model.showError(why.overlayText)
        } else {
            events.log("frames flow again")
        }
        lastState = nil  // report the change now
        publishState(force: true)
    }

    func publishState(force: Bool = false) {
        if config.blankFrames && !config.captureEnabled { return }
        guard mayTalk else { return }
        let front = Apps.frontmost
        let p = Displays.pointer
        guard !busy || force else { return }
        let targetPID = config.targetApp.flatMap { t in capturer?.bound?.pid ?? ScreenCapturer.targetProcess(t)?.processIdentifier }
        let frontName = Self.reportedFrontmost(name: front?.localizedName, pid: front?.processIdentifier,
                                               hasTarget: config.isPrivate, targetPID: targetPID)
        // What Space or Return would press, for the brain's safety gate: read
        // only from the app AX may read (the target, else the frontmost app),
        // off the main thread so an app that hangs cannot stall the client;
        // the next report carries it.
        // Each read carries the last command that had run when it started
        // (`after_cmd`): the brain discards a read that a later focus-moving
        // command may have made stale, however late the read arrives.
        if AXPermission.trusted, !readingFocus {
            readingFocus = true
            let app = AXSearch.app(target: config.targetApp, bound: capturer?.bound)
            let after = lastRanCmd
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let f = AXSearch.focus(of: app)
                DispatchQueue.main.async {
                    self?.lastFocus = f
                    self?.lastFocusAfter = after
                    self?.readingFocus = false
                }
            }
        }
        let focus = lastFocus
        var s = ClientState(held: executor.held.names, frontmostApp: frontName, pointerX: p.x.rounded(), pointerY: p.y.rounded(),
                            axFocus: focus.map { ($0.role, $0.title) }, focusContext: focus?.context,
                            focusAfterCmd: lastFocusAfter)
        // Its bundle id under the same rule, and only while keys go to it:
        // the safety gate lets Return in a text area run only in a short list
        // of editor apps it names.
        s.frontmost_bundle = Self.reportedBundle(
            Self.reportedFrontmost(name: front?.bundleIdentifier, pid: front?.processIdentifier,
                                   hasTarget: config.isPrivate, targetPID: targetPID),
            frontPID: front?.processIdentifier, keysPID: executor.targetPID(at: nil))
        s.frames_held = framesHeld?.why.rawValue
        s.frames_held_since = framesHeld?.since
        // Only on change, and the pointer only coarsely, to keep traffic low.
        var coarse = s
        coarse.pointer = .init(x: (p.x / 50).rounded() * 50, y: (p.y / 50).rounded() * 50)
        guard coarse != lastState else { return }
        lastState = coarse
        var data = (try? JSONValue.from(s)) ?? [:]
        if case .object(var o) = data {
            o["drive_consent"] = .bool(config.driveConsent)
            data = .object(o)
        }
        connection.send(Envelope(type: EventType.clientState, session: sessionID, ts: clock.now(), data: data))
    }

    // MARK: - Incoming

    func handle(_ env: Envelope) {
        guard pendingInput?.decision != .killAll || env.type == EventType.sessionCreated else { return }
        // Before the brain is verified only session.created counts: no
        // command, AX query or confirmation from it runs.
        guard mayTalk || env.type == EventType.sessionCreated else { return }
        switch env.type {
        case EventType.sessionCreated:
            guard !brainVerified, !stopped, pendingInput?.decision != .killAll else { return }
            if let c = try? env.payload(SessionCreated.self), created(c) {
                sessionID = c.session
                seenCmds.reset()  // a new session numbers its commands from 1 again
                events.connected(c)
            }
        case EventType.labelUpdated:
            if let l = try? env.payload(LabelUpdated.self) {
                // The first response can take seconds. A confirmation
                // is waiting for the user to click or type.
                planning = l.label == "Thinking" || l.label == "Working"
                if l.label == "Paused" || l.label == "Listening" {
                    takeoverPending = false
                    halt(nack: nil)
                }
                overlay?.model.setLabel(Self.shownLabel(l.label, microphoneOpen: microphoneCapturing), detail: l.detail)
                events.label(l)
            }
        case EventType.commands:
            guard !takeoverPending else { return }  // old commands may still be in flight
            if let c = try? env.payload(CommandsEvent.self) {
                // A command delivered again never runs twice; the brain
                // already has (or will get) the first run's result.
                let fresh = c.cmds.filter { cmd in
                    if seenCmds.take(cmd.cmd_id) { return true }
                    events.log("cmd \(cmd.cmd_id): delivered again, not run")
                    return false
                }
                for cmd in fresh { receivedAt[cmd.cmd_id] = clock.now() }
                queue += fresh.map { var w = $0; if w.frame_seq == nil { w.frame_seq = c.frame_seq }; return w }
                pump()
            }
        case EventType.safetyStarted, EventType.safetyFinished:
            if let s = try? env.payload(SafetyEvent.self) {
                if env.type == EventType.safetyStarted { preview(s) }
                if s.withdrawn == true, s.cmd_id == returnID { cancelReturn() }
                events.safety(s, env.type == EventType.safetyFinished)
                // Blocked, or allowed and then not sent after all (stale target,
                // repeat guard): no click comes, so the Drop goes back now.
                if s.outcome == "block" || s.withdrawn == true { overlay?.model.cancelPreview() }
                if s.outcome == "block" { overlay?.model.showError(s.reason ?? "Blocked for safety") }  // showError fits it in 40
            }
        case EventType.confirmRequest:
            guard !takeoverPending else { return }
            if let r = try? env.payload(ConfirmRequest.self) { confirm(r) }
        case EventType.inkDraw:
            if let i = try? env.payload(InkDraw.self) { ink(i) }
        case EventType.say:
            if let s = try? env.payload(SayEvent.self) { say(s.text) }
        case EventType.taskUpdated:
            if let t = try? env.payload(TaskUpdated.self) {
                if t.state == "done", overlay?.model.state != .error { overlay?.model.set(state: .done) }
                if t.state == "done" || t.state == "stopped", hold == nil { endHold() }
                events.task(t)
            }
        case EventType.inputTextSteered:
            if let s = try? env.payload(TextSteered.self) { events.steered(s.text, s.ok) }
        case EventType.axQuery:
            if let q = try? env.payload(AXQuery.self) { answerAX(q) }
        case EventType.liveState:
            if let l = try? env.payload(LiveState.self) {
                live = l.on ? l : nil
                if !l.on { voice.flush() }
                overlay?.model.set(state: l.on && config.sendsMicrophone ? .listening : .idle)
                if let e = l.error { overlay?.model.showError(e) }
                events.liveState(l)
            }
        case EventType.liveTranscript:
            if let t = try? env.payload(LiveTranscript.self) {
                if t.role == "user" { overlay?.model.transcript(t.text) } else { overlay?.model.say(t.text) }
                events.liveTranscript(t)
            }
        case EventType.liveActivity:
            if let a = try? env.payload(LiveActivity.self) {
                if a.interrupted == true { voice.flush() }
                if a.who == "user", a.active, !busy { overlay?.model.set(state: .listening) }
                events.liveActivity(a)
            }
        case EventType.clockReport:
            if let c = try? env.payload(ClockReport.self) { events.clock(c) }
        case EventType.error:
            if let e = try? env.payload(ErrorEvent.self) {
                if e.code == "audio", e.speech_fallback == true, config.onDeviceSpeech != nil {
                    let pcm = talk.take()
                    if !pcm.isEmpty {
                        Task { await self.transcribeOnDevice(pcm, after: e) }
                        return
                    }
                }
                if e.code == "insert" || e.code == "bad_event" { insertPending = false }  // that Insert will not come down
                // A plain line that fits; the app puts the whole reason in the answer card.
                overlay?.model.showError(CompanionNotice.error(code: e.code, message: e.message).short)
                events.error(e)
            }
        default:
            events.log("unhandled event \(env.type)")
        }
    }

    /// The gate is deciding a line that acts at a point: fly the Drop there
    /// now, so the user sees where it will act before the decision lands.
    /// Feedback only: nothing is posted until the line itself arrives, and
    /// the preview lands with no click ripple. A block, a declined or timed
    /// out confirmation, a withdrawn line or Stop takes it back
    /// (`BuddyModel.cancelPreview`).
    func preview(_ s: SafetyEvent) {
        guard !takeoverPending, !stopped, config.flyToTargets, let o = overlay,
              let p = Self.previewPoint(s, mapping: s.frame_seq.flatMap { frames[$0] } ?? latest) else { return }
        o.model.preview(to: p)
    }

    /// The global point a `computer.safety.started` target names, or nil.
    static func previewPoint(_ s: SafetyEvent, mapping: Mapping?) -> CGPoint? {
        guard let t = s.target, let m = mapping, t.x.isFinite, t.y.isFinite else { return nil }
        let g = m.toGlobal(t.x, t.y)
        return CGPoint(x: g.x, y: g.y)
    }

    /// The pill waits the shorter of the brain's countdown and Settings.
    /// A missing or nonsense value falls back to the 10 s cap.
    static func confirmWait(requested: Double, limit: Double) -> Double {
        let cap = limit.isFinite && limit > 0 ? limit : 10
        let asked = requested.isFinite && requested > 0 ? requested : cap
        return min(asked, cap)
    }

    // Reserve the serial before the UI starts, even on denial. Retain the
    // high-water mark beyond SeenCommands' bounded duplicate cache.
    private var returnID = ""
    private var reviewing: (id: String, bundle: String?)?
    private var returnCheck: ((Command) -> Bool)?

    /// A line a manual focus review may let through: a Return, or typed
    /// text (the brain asks for that review only when its one press is a
    /// space).
    static func reviewable(_ command: Command) -> Bool {
        if case .type = command { return true }
        return pressesReturn(command)
    }

    private static func pressesReturn(_ command: Command) -> Bool {
        switch command {
        case .press(let keys): return keys.contains("return")
        case .hold("return"): return true
        default: return false
        }
    }

    private func cancelReturn() {
        returnCheck = nil
        if let review = reviewing {
            reviewing = nil
            if !stopped { send(EventType.confirmReply, ConfirmReply(confirmID: review.id, approved: false)) }
            events.cancelReturn?()
        }
    }

    public func reviewingReturn(_ request: ConfirmRequest, app: NSRunningApplication) -> Bool {
        // While the alert is up the latest report can name the companion itself.
        reviewing?.id == request.confirm_id && returnID == request.cmd_id && framesHeld == nil &&
            reviewing?.bundle == app.bundleIdentifier &&
            AXSearch.app(target: config.targetApp, bound: capturer?.bound) == app
    }

    func confirm(_ r: ConfirmRequest) {
        let ticket = generation
        func reply(_ approved: Bool) {
            guard !stopped else { return }
            send(EventType.confirmReply, ConfirmReply(confirmID: r.confirm_id, approved: approved && generation == ticket))
        }
        if let automatic = r.recheck_return, let review = events.reviewReturn {
            guard config.mode == .drive, config.driveConsent, config.confirmations, !stopped, !takeoverPending,
                  !inputUnfinished, framesHeld == nil, reviewing == nil,
                  let id = r.cmd_id, id.count == 14, id.hasPrefix("c_"),
                  id.dropFirst(2).allSatisfy({ $0.isASCII && $0.isNumber }), id > returnID,
                  r.countdown_s.isFinite, r.countdown_s > 0 else { reply(false); return }
            returnID = id
            returnCheck = nil
            reviewing = (r.confirm_id, lastState?.frontmost_bundle)
            let timeout = min(15, r.countdown_s)
            let expiry = clock.now() + timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self, self.returnID == id else { return }
                self.cancelReturn()
            }
            review(r) { [weak self] verify in
                guard let self, self.reviewing?.id == r.confirm_id, self.returnID == id,
                      self.generation == ticket else { return }
                self.reviewing = nil
                guard let verify, !self.stopped, !self.takeoverPending, !self.inputUnfinished,
                      self.framesHeld == nil, self.clock.now() < expiry else { reply(false); return }
                self.returnCheck = { [clock = self.clock] command in
                    (automatic ? command == .press(keys: ["return"]) : Self.reviewable(command)) &&
                        clock.now() < expiry && verify() && clock.now() < expiry
                }
                reply(true)
            }
        } else if let approval = events.approval {
            approval(r) { [weak self] approved in
                // Valid only for the app it was shown for (the host restores
                // that app before it answers), and for a close, quit or
                // delete key only in the window it was shown over.
                if approved, let self, let id = r.cmd_id, let front = self.frontApp() {
                    let window = self.focusedWindow(front.pid)
                    self.dispatchLock.withLock {
                        self.approvedFront[id] = front
                        self.approvedWindow[id] = window
                        if self.approvedFront.count > 32, let oldest = self.approvedFront.keys.min() {
                            self.approvedFront[oldest] = nil
                            self.approvedWindow[oldest] = nil
                        }
                    }
                }
                reply(approved)
            }
        } else if let o = overlay {
            o.model.requestConfirm(id: r.confirm_id, summary: r.summary,
                                   countdown: Self.confirmWait(requested: r.countdown_s, limit: confirmCountdown))
        } else {
            let ok = config.autoConfirm ?? false
            events.log("confirmation \(ok ? "approved" : "denied") by --confirm policy")
            send(EventType.confirmReply, ConfirmReply(confirmID: r.confirm_id, approved: ok))
        }
    }

    func ink(_ i: InkDraw) {
        guard let o = overlay, let m = latest else { return }
        let x = i.params["x"]?.double ?? 0, y = i.params["y"]?.double ?? 0
        let w = i.params["w"]?.double ?? i.params["r"].map { ($0.double ?? 10) * 2 } ?? 40
        let h = i.params["h"]?.double ?? w
        let a = m.toGlobal(x, y), b = m.toGlobal(x + w, y + h)
        let color = Theme.Palette.canopy
        o.model.draw(.init(shape: i.shape, rect: CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y), color: color,
                           until: BuddyModel.now + Double(i.ttl_ms ?? 1200) / 1000, text: i.params["text"]?.string,
                           clip: inkClip(m)))
    }

    /// A `say` line: the bubble, and the voice unless Live is talking itself.
    func say(_ text: String) {
        guard pendingInput?.decision != .killAll else { return }
        overlay?.model.say(text)
        if live == nil, !stopped { speaker?.speak(text) }
        events.say(text)
    }

    /// Where ink may land: the target app's windows (the process the capture
    /// is bound to), else the frame's area. Global points.
    func inkClip(_ m: Mapping?) -> [CGRect]? {
        if config.targetApp != nil {
            guard let pid = capturer?.bound?.pid else { return m.map { [Self.area($0)] } ?? [] }
            return ScreenCapturer.windowBounds(pid: pid).map { CGRect(x: $0.x, y: $0.y, width: $0.w, height: $0.h) }
        }
        return m.map { [Self.area($0)] }
    }

    static func area(_ m: Mapping) -> CGRect {
        CGRect(x: m.display.x, y: m.display.y, width: m.display.widthPt, height: m.display.heightPt)
    }

    /// Point and draw lines: what they show, in global points (pure, testable).
    /// `area`: the element's frame for `#N` lines; `bounds`: its display.
    static func mark(for c: Command, mapping m: Mapping?, area: CGRect? = nil, at center: CGPoint? = nil,
                     bounds: CGRect? = nil) -> GuideMark? {
        func g(_ x: Int, _ y: Int) -> CGPoint? { m.map { let p = $0.toGlobal(Double(x), Double(y)); return CGPoint(x: p.x, y: p.y) } }
        switch c {
        case .pointAt(let x, let y, let label):
            guard let p = g(x, y) else { return nil }
            return GuideMark(kind: "point", point: p, rect: CGRect(origin: p, size: .zero), label: label)
        case .pointElement(_, let label):
            guard let p = center else { return nil }
            return GuideMark(kind: "point", point: p, rect: area ?? CGRect(origin: p, size: .zero), label: label)
        case .draw(let d):
            guard let place = DrawGeometry.place(d, mapping: m, element: d.element != nil ? area : nil, bounds: bounds) else {
                return d.shape == .answer || d.shape == .erase ? GuideMark(kind: d.shape.rawValue, label: d.text ?? d.id) : nil
            }
            let point = d.shape == .arrow || d.shape == .line ? place.points.last : place.anchor
            return GuideMark(kind: d.shape.rawValue, point: point, rect: place.rect, label: d.text)
        case .clearInk:
            return GuideMark(kind: "clear")
        default:
            return nil
        }
    }

    /// Show a point or `clear`. The overlay flies, the real pointer never moves.
    /// Draw lines go through `runDraw`, which can refuse them.
    func show(_ c: Command, mapping: Mapping?, outcome out: ExecOutcome) {
        guard let mark = Self.mark(for: c, mapping: mapping, area: out.area, at: out.cursor) else { return }
        events.guide(mark)
        guard let o = overlay else { return }
        let store = o.drawing.store
        let now = BuddyModel.now
        switch mark.kind {
        case "clear":
            o.model.clearInk()
            store.clear(byUser: false)
        case "point":
            guard let p = mark.point else { return }
            o.model.point(to: p)
            var below = p.y + 34  // under the companion, which lands on the point
            if let r = mark.rect, r.width > 2, r.height > 2 {  // an element: outline it too
                try? store.add(DrawItem(spec: DrawSpec(shape: .box), place: DrawPlacement(rect: r.insetBy(dx: -4, dy: -4)), start: now))
                below = max(below, r.maxY + 8)
            }
            if let label = mark.label, !label.isEmpty {
                try? store.add(DrawItem(spec: DrawSpec(shape: .label, text: label),
                                        place: DrawPlacement(rect: CGRect(origin: p, size: .zero), anchor: CGPoint(x: p.x, y: below)),
                                        start: now))
            }
        default:
            break
        }
    }

    /// A draw line: place it, check it (drawing paused, password fields,
    /// limits), show it, then acknowledge. A refusal is an ordinary error
    /// (draw_secure_field, draw_limit, draw_paused); the brain only tells the
    /// model, the run goes on.
    func runDraw(_ cmd: WireCommand, _ spec: DrawSpec, mapping: Mapping?, element: (node: AXNode, frame: CGRect)?, ticket: UUID) {
        func done(_ out: ExecOutcome) { if generation == ticket { finish(cmd, out) } }
        guard let o = overlay else {
            done(ExecOutcome(ok: true, via: "overlay", postedAt: clock.now()))
            return
        }
        let store = o.drawing.store
        if spec.shape == .erase {
            if let name = spec.id {
                store.erase(name: name)
            } else if let place = DrawGeometry.place(spec, mapping: mapping) {
                store.erase(touching: place.rect)
            }
            events.guide(GuideMark(kind: "erase", label: spec.id))
            done(ExecOutcome(ok: true, via: "overlay", postedAt: clock.now()))
            return
        }
        let pointer = Displays.pointer
        let displays = Displays.all()
        var guess = pointer
        if let e = element {
            guess = CGPoint(x: e.frame.midX, y: e.frame.midY)
        } else if let m = mapping, spec.nums.count >= 2 {
            let g = m.toGlobal(Double(spec.nums[0]), Double(spec.nums[1]))
            guess = CGPoint(x: g.x, y: g.y)
        }
        let bounds = OverlayGeometry.display(for: guess, in: displays).map(OverlayGeometry.frame(of:))
        let placed = DrawGeometry.place(spec, mapping: mapping, element: element?.frame, bounds: bounds)
            ?? (spec.shape == .answer ? DrawPlacement(rect: CGRect(origin: pointer, size: .zero), anchor: pointer) : nil)
        guard let place = placed else {
            done(ExecOutcome(ok: false, error: "no_frame_mapping", via: "none"))
            return
        }
        if store.paused {
            done(ExecOutcome(ok: false, error: "draw_paused: the user turned drawing off", via: "none"))
            return
        }
        let target = config.targetApp
        let free = spec.shape == .answer && spec.nums.isEmpty && element == nil
        let center = CGPoint(x: place.rect.midX, y: place.rect.midY)
        axWork.async { [weak self] in
            // The window it sits on (it follows that window), and that app's
            // password fields: frames only, never values, never sent.
            guard let self else { return }
            let pid = target.flatMap { Apps.find($0)?.processIdentifier } ?? element?.node.pid
            let found = free ? (window: nil, fields: []) : self.drawLookup(center, pid, element == nil)
            let win = found.window
            let covers = SecureFields.covers(place, shape: spec.shape, fields: found.fields)
            DispatchQueue.main.async {
                guard self.generation == ticket else { return }
                if covers {
                    done(ExecOutcome(ok: false, error: "draw_secure_field: never drawn over a password field", via: "none"))
                    return
                }
                var start = BuddyModel.now
                var drawTime = 0.45
                if spec.shape.isInk || spec.shape == .stroke {
                    let speed = Double(spec.speed ?? (spec.shape == .marker ? 900 : spec.shape == .stroke ? 1400 : 700))
                    drawTime = Polyline.duration(place.points, speed: speed)
                    if spec.shape.isInk { start += o.model.trace(place.points, duration: drawTime) }
                }
                let item = DrawItem(spec: spec, place: place, start: start, drawTime: drawTime, window: win?.id,
                                    onElement: element != nil)
                do {
                    try store.add(item, element: element?.node)
                } catch DrawError.limit(let why) {
                    done(ExecOutcome(ok: false, error: why, via: "none"))
                    return
                } catch {
                    done(ExecOutcome(ok: false, error: "draw_limit", via: "none"))
                    return
                }
                if let w = win { o.drawing.anchor(window: w.id, origin: w.origin) }
                self.events.guide(GuideMark(kind: spec.shape.rawValue,
                                            point: spec.shape == .arrow || spec.shape == .line ? place.points.last : place.anchor,
                                            rect: place.rect, label: spec.text))
                done(ExecOutcome(ok: true, via: "overlay", postedAt: self.clock.now(), cursor: place.anchor))
            }
        }
    }

    // MARK: - Commands

    /// Coordinate commands on both queues must still have their own mapping.
    /// AX commands re-read the referenced node. Guide lines post no input.
    private func validFrame(_ seq: UInt32?, _ command: Command, _ mapping: Mapping?, id: String? = nil) -> Bool {
        frameCheck(seq, command, mapping, id: id) == .valid
    }

    /// `unsampled`: the frame is still the screen's, but no fresh sample
    /// shows it now (sampling paused or is slow). The command waits for one
    /// (`awaitSample`) instead of failing.
    enum FrameCheck: Equatable { case valid, stale, unsampled }

    func frameCheck(_ seq: UInt32?, _ command: Command, _ mapping: Mapping?, id: String? = nil) -> FrameCheck {
        frameVerdict(seq, command, mapping, id: id).check
    }

    /// The check and, unless valid, which condition decided it (a code for
    /// local diagnostics: no_frame, mapping_changed, frames_held:<why>,
    /// lost_screen, display_changed, capture_restarted, sample_old:<age>,
    /// sample_gap, region_changed...).
    func frameVerdict(_ seq: UInt32?, _ command: Command, _ mapping: Mapping?,
                      id: String? = nil) -> (check: FrameCheck, why: String?) {
        if command.isGuideSafe { return (.valid, nil) }
        switch command {
        case .release, .releaseMouse: return (.valid, nil)
        // Opens an app or folder by name: what it does never depends on the
        // pixels the model saw, so it needs no fresh sample (the brain's gate
        // still decides whether it may run). Not while frames are held or
        // the screen is lost, blanked or locked.
        case .open:
            // Only the screen now matters, not whether its planned frame
            // predates a gap: waits (awaitSample) while the screen is lost.
            return dispatchLock.withLock {
                if let held = framesHeld { return (.stale, "frames_held:\(held.why)") }
                guard config.captureEnabled else { return (.valid, nil) }
                guard let t = screenSample else { return (.unsampled, "no_sample") }
                if let gone = screenGone(t) { return (.unsampled, gone) }
                return (.valid, nil)
            }
        default: break
        }
        let point = command.point
        guard point != nil || (config.captureEnabled && config.mode == .drive) else { return (.valid, nil) }
        return dispatchLock.withLock {
            guard let seq, let mapping, let planned = frames[seq] else { return (.stale, "no_frame") }
            guard planned == mapping, latest == mapping else { return (.stale, "mapping_changed") }
            if let held = framesHeld { return (.stale, "frames_held:\(held.why)") }
            let now = clock.now()
            if config.captureEnabled {
                if seq <= invalidThrough { return (.stale, invalidCause) }
                // A revalidated command is past its sampling gap, but every
                // check while it runs still needs a sample within `freshFor`:
                // a screen unseen for longer may hide a new dialog.
                let revalidatedCmd = id != nil && id == revalidated
                if let problem = sampleProblem(now: now, within: freshFor) { return (.unsampled, problem) }
                if !revalidatedCmd && seq <= sampleGapThrough { return (.unsampled, "sample_gap") }
            }
            let (changed, cellsPassed) = targetChanged(seq, command, now: now)
            if changed { return (.stale, "region_changed") }
            if cellsPassed, let id {
                if passedByCells.count >= 64 { passedByCells.removeAll() }  // commands that never finished
                passedByCells.insert(id)
            }
            return (.valid, nil)
        }
    }

    static func seconds(_ value: Double) -> String {
        value.isFinite ? String(format: "%.1fs", value) : "none"
    }

    /// The planned frame's and the newest sample's age, for diagnostics.
    func frameAges(_ seq: UInt32?) -> String {
        let now = clock.now()
        return dispatchLock.withLock {
            let planned = seq.flatMap { sampled[$0] }.map { now - $0 } ?? .infinity
            let newest = screenSample.map { now - $0 } ?? .infinity
            return "frame_age " + Self.seconds(planned) + " · sample_age " + Self.seconds(newest)
        }
    }

    /// One command's key and guard checks, for its diagnostic and its log
    /// line (local only). Used on the executor queue only.
    final class InputNotes: @unchecked Sendable {
        /// Why its keys were refused (`keyProblem`).
        var key: String?
        /// Which part of the approach guard refused: guard:window_changed,
        /// guard:pointer_off_<N>pt, guard:<frame reason>, guard:user_active...
        var approach: String?
        /// Accessibility gave no focus answer in time once: not asked again
        /// for the rest of the command.
        var focusGaveUp = false
        /// Accessibility could not name the window for plain keys once: the
        /// rest of the command goes on without it.
        var windowGaveUp = false
        var bound: pid_t?
        var front: pid_t?
        /// The last focus answer: a pid, none, or - (not asked).
        var ax = "-"
    }

    /// Why keys or text planned on frame `seq` must not post now, or nil.
    /// `held`: keys the executor holds (`hold cmd` then `press w` is cmd+w).
    /// - Keys and text go only to the app in front when the frame was taken
    ///   (`front_changed`; a frame with no record refuses them too), or, for
    ///   plain keys and text, to the app an `open` planned on the same frame
    ///   brought forward. Accessibility must not name another process with
    ///   keyboard focus (`front_changed:focus`).
    /// - Except after that open, they go only to the window focused for their
    ///   frame, with a sheet only if it had one (`front_changed:window`). An app that cannot
    ///   name its window still gets plain keys and text.
    /// - Close, quit and delete keys are stale once an open, click, double,
    ///   drag, `press #N` or `focus #N` planned on their frame has run
    ///   (`front_changed:moved`), and after an approval only post while the
    ///   window it was given over is focused with no sheet (`front_changed:window`).
    /// - An approved key goes only to the app it was approved for
    ///   (`front_changed:approval`), and a destructive key (or `type #N` text
    ///   that submits) only to an app the request names (`wrong_app`).
    /// Only for Drive with screen capture; any thread.
    func keyProblem(_ cmd: WireCommand, _ command: Command, mode: InputMode, held: [String] = [],
                    notes: InputNotes? = nil) -> (error: String, why: String)? {
        guard mode == .drive, config.captureEnabled else { return nil }
        let keys = command.isKeyInput
        let destructive = command.isDestructiveKey(held: held)
        guard keys || destructive else { return nil }
        let closes = command.closesOrDeletes(held: held)
        // Quit and close only as exactly cmd+q and cmd+w, whatever was approved.
        if command.closeVariant(held: held) { return (Self.closeVariant, "close_variant") }
        // Delete only as exactly cmd+delete (or plain delete keys).
        if command.deleteVariant(held: held) { return (Self.deleteVariant, "delete_variant") }
        let seq = cmd.frame_seq
        let (bound, opened, moved, approved, window, named, frameWindow, sheetWindow, activated) = dispatchLock.withLock {
            // An app came forward around the frame's capture: the app recorded
            // when it went out may not be the one the frame shows.
            let activated = seq.map { s in
                guard let start = sampled[s], let end = sentAt[s] else { return false }
                return activations.contains { $0 >= start - Self.activationSlack && $0 <= end }
            } ?? false
            return (seq.flatMap { frontAt[$0] }, seq.flatMap { openedOn[$0] }, seq.map { movedOn.contains($0) } ?? false,
                    approvedFront[cmd.cmd_id], approvedWindow[cmd.cmd_id], _requestApp, seq.flatMap { windowAt[$0] },
                    seq.flatMap { sheetAt[$0] },
                    activated)
        }
        let front = frontApp()
        notes?.front = front?.pid
        if keys {
            let target = closes ? bound : (opened ?? bound)
            notes?.bound = target?.pid
            if closes && moved { return ("stale_target", "front_changed:moved") }
            // An open rebinds plain keys to the app it brought forward, after the frame.
            if activated && !(opened != nil && !closes) { return ("stale_target", "front_changed:activation") }
            guard let front, let target, front.sameProcess(as: target) else {
                return ("stale_target", bound == nil ? "front_changed:no_frame" : "front_changed")
            }
            var focusKnown = false
            if notes?.focusGaveUp != true {
                if let focused = focusedPID() {
                    notes?.ax = String(focused)
                    if focused != front.pid { return ("stale_target", "front_changed:focus") }
                    focusKnown = true
                } else {
                    notes?.focusGaveUp = true
                    notes?.ax = "none"
                }
            }
            // Plain keys may go on without a focus answer; a close, quit or
            // delete key never does.
            if closes && !focusKnown { return ("stale_target", "front_changed:focus_unknown") }
        }
        guard let front else { return ("stale_target", "front_changed") }
        if let approved, !approved.sameProcess(as: front) { return ("stale_target", "front_changed:approval") }
        // Close, quit and delete keys act on a window: the one focused for
        // their frame (and, if one was given, at approval) with no sheet.
        if closes, frameWindow?() != true { return ("stale_target", "front_changed:window") }
        if closes, approved != nil, window?() != true { return ("stale_target", "front_changed:window") }
        if keys, !closes, opened == nil, notes?.windowGaveUp != true {
            switch (frameWindow ?? sheetWindow)?() {
            case true?: break
            case false?: return ("stale_target", "front_changed:window")
            case nil: notes?.windowGaveUp = true
            }
        }
        if destructive, let named, !named.accepts(front) { return (Self.wrongApp, "wrong_app") }
        return nil
    }

    /// The error for a quit or close chord other than exactly cmd+q or cmd+w.
    public static let closeVariant = "close_variant"
    /// The planner's refusal when one of our own panels covers the target.
    public static let ownWindow = "own_window"
    /// The error for a delete chord with cmd other than exactly cmd+delete.
    public static let deleteVariant = "delete_variant"

    /// Steps after which a close, quit or delete key planned on the same
    /// frame may act on something else.
    static func movesKeys(_ command: Command) -> Bool {
        switch command {
        case .open, .click, .double, .drag, .pressElement, .focusElement: return true
        default: return false
        }
    }

    /// Pointer, key and text input (not opening an app by name or releasing held input).
    static func drivesInput(_ command: Command) -> Bool {
        switch command {
        case .open, .release, .releaseMouse, .wait: return false
        default: return !command.isGuideSafe && !command.isShow
        }
    }

    /// A stale_target outcome naming its reason and the frame ages (local only).
    func staleOutcome(_ cmd: WireCommand, _ why: String?) -> ExecOutcome {
        var out = ExecOutcome(ok: false, error: "stale_target", via: "none")
        out.diagnostic = (why ?? "stale") + " · " + frameAges(cmd.frame_seq)
        if why?.hasPrefix(Self.frontChanged) == true { out.observed["detail"] = Self.frontChanged }
        return out
    }

    /// The outcome for a `landingProblem`.
    func landingOutcome(_ cmd: WireCommand, _ why: String?) -> ExecOutcome {
        var out = staleOutcome(cmd, why)
        if why == Self.ownWindow { out.error = why }
        return out
    }

    /// Sent as `observed.detail` when keys were refused because the app they
    /// were planned for is not the one in front (no app names): the brain
    /// tells the planner what happened instead of only that the screen changed.
    public static let frontChanged = "front_changed"

    /// The current reason a command's frame fails, or `fallback` when it passes.
    func staleReason(_ cmd: WireCommand, _ command: Command, _ mapping: Mapping?, fallback: String) -> String {
        let v = frameVerdict(cmd.frame_seq, command, mapping, id: cmd.cmd_id)
        return v.check == .valid ? fallback : (v.why ?? fallback)
    }

    /// The command's target changed since frame `seq`: near the point (and
    /// a drag's end) for a pointer line; and whether it passed only because
    /// of changed cells. Under dispatchLock.
    private func targetChanged(_ seq: UInt32, _ command: Command, now: Double) -> (changed: Bool, cellsPassed: Bool) {
        guard let point = command.point else { return (false, false) }
        let start = history.check(seq: seq, now: now, point: point)
        if start.stale { return (true, false) }
        if case .drag(_, _, let x, let y) = command {
            let end = history.check(seq: seq, now: now, point: (x, y))
            return (end.stale, !end.stale && (start.cellsPassed || end.cellsPassed))
        }
        return (false, start.cellsPassed)
    }

    /// Commands that passed a frame check only because of changed cells
    /// inside a rectangle that covered their target. Under dispatchLock.
    private var passedByCells: Set<String> = []
    /// How many finished commands ran because of changed cells (`passedByCells`).
    public private(set) var regionCellsPassed = 0

    /// A command planned on `seq` while sampling paused: may a sample taken
    /// at `sample` (after the command arrived, at `since`) stand in for a
    /// fresh one? Only when nothing changed under it since `seq`: near the
    /// point for a pointer line, anywhere on screen otherwise (keys act
    /// wherever the focus is). `unsampled`: no such sample yet.
    static func revalidation(seq: UInt32, point: (x: Int, y: Int)?, end: (x: Int, y: Int)?, history: FrameHistory,
                             sample: Double?, since: Double, now: Double, maxAge: Double) -> FrameCheck {
        guard let sample, sample > since, sample <= now, now - sample <= maxAge else { return .unsampled }
        guard let index = history.entries.lastIndex(where: { $0.seq == seq }) else { return .stale }
        guard let point else {
            return history.entries[(index + 1)...].allSatisfy { $0.changedRect == [] } ? .valid : .stale
        }
        // As old as a paused frame is, only changes near the target count.
        if history.isStale(seq: seq, now: now, point: point) { return .stale }
        if let end, history.isStale(seq: seq, now: now, point: end) { return .stale }
        return .valid
    }

    /// How much of the front window may change around the focused field (a
    /// caret, a line of text), and in all (an animated ad), before keys
    /// planned on an older frame are stale. A dialog drawn inside a page
    /// covers more, dims the page, or takes the focus.
    static let fieldChange = 0.02, windowChange = 0.15

    /// Keys planned on `seq` act on `window` and the `field` focused in it
    /// (Quartz global points): did only little change there since? What
    /// changed outside the window does not count; a change that was not
    /// measured, or a window outside the frame, does. The host still checks
    /// that window and field are the same (`KeyTarget.problem`).
    static func keysUndisturbed(seq: UInt32, history: FrameHistory, mapping: Mapping, window: CGRect, field: CGRect?) -> Bool {
        guard let index = history.entries.lastIndex(where: { $0.seq == seq }) else { return false }
        var all = ChangeMask(cols: FrameGate.cols, rows: FrameGate.rows, width: mapping.shotW, height: mapping.shotH)
        for e in history.entries[(index + 1)...] {
            guard let r = e.changedRect else { return false }
            if r.isEmpty { continue }
            if let mask = e.mask {
                guard all.add(mask) else { return false }
            } else {
                guard r.count == 4, r[2] >= 0, r[3] >= 0 else { return false }
                all.set(x0: Double(r[0]), y0: Double(r[1]), x1: Double(r[0] + r[2]), y1: Double(r[1] + r[3]))
            }
        }
        let d = mapping.display, sx = Double(mapping.shotW) / d.widthPt, sy = Double(mapping.shotH) / d.heightPt
        func count(_ r: CGRect, margin: Double) -> (changed: Int, all: Int) {
            all.count(x0: (r.minX - d.x) * sx - margin, y0: (r.minY - d.y) * sy - margin,
                      x1: (r.maxX - d.x) * sx + margin, y1: (r.maxY - d.y) * sy + margin)
        }
        guard window.intersects(CGRect(x: d.x, y: d.y, width: d.widthPt, height: d.heightPt)) else { return false }
        let inWindow = count(window, margin: 0)
        guard inWindow.all > 0 else { return false }
        // An unknown field may be anywhere in the window.
        var near = inWindow
        if let field {
            let part = field.intersection(window)
            if !part.isEmpty { near = count(part, margin: FrameHistory.cellMargin) }
        }
        return Double(inWindow.changed) <= windowChange * Double(inWindow.all)
            && Double(near.changed) <= fieldChange * Double(inWindow.all)
    }

    /// The command's frame was not freshly sampled: ScreenCaptureKit can
    /// deliver late or seldom while a local model fills the GPU. Wait up to
    /// `sampleWait` for a sample taken after the command arrived, then run
    /// it only if that sample shows its target unchanged since the planned
    /// frame (`revalidation`; for plain keys and text, the window and field
    /// they go to: `keysUndisturbed`, `KeyTarget`). A lost or moved screen, held frames or a
    /// changed target still fail as stale_target: never act on a screen
    /// that changed under the command.
    /// `confirmed`: the window and field were just found to be the same.
    private func awaitSample(_ cmd: WireCommand, _ command: Command, since: Double, deadline: Double, confirmed: Bool = false,
                             retry: @escaping () -> Void) {
        let ticket = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + (confirmed ? 0 : 0.05)) { [weak self] in
            guard let self, self.generation == ticket, self.inFlight?.cmd_id == cmd.cmd_id else { return }
            let now = self.clock.now()
            // Close, quit and delete keys act on more than the focused field.
            let plainKeys = command.isKeyInput && !command.closesOrDeletes(held: self.executor.held.keys)
                && self.config.mode == .drive && (cmd.mode ?? InputMode.drive.rawValue) == InputMode.drive.rawValue
            var confirm: KeyTarget?
            let (verdict, why): (FrameCheck, String) = self.dispatchLock.withLock {
                if case .open = command {
                    if let held = self.framesHeld { return (.stale, "frames_held:\(held.why)") }
                    guard let t = self.screenSample else { return (.unsampled, "no_sample") }
                    return self.screenGone(t).map { (.unsampled, $0) } ?? (.valid, "")
                }
                guard let seq = cmd.frame_seq, let mapping = self.frames[seq] else { return (.stale, "no_frame") }
                guard self.latest == mapping else { return (.stale, "mapping_changed") }
                if let held = self.framesHeld { return (.stale, "frames_held:\(held.why)") }
                if seq <= self.invalidThrough { return (.stale, self.invalidCause) }
                // The newest sample must also be on the current display, after any lost screen.
                if let problem = self.sampleProblem(now: now, within: self.softSampleAge) { return (.unsampled, problem) }
                guard let t = self.screenSample, t > since else { return (.unsampled, "no_new_sample") }
                var end: (x: Int, y: Int)?
                if case .drag(_, _, let x, let y) = command { end = (x, y) }
                var v = Self.revalidation(seq: seq, point: command.point, end: end, history: self.history,
                                          sample: self.screenSample, since: since, now: now, maxAge: self.softSampleAge)
                if v == .stale, plainKeys, self.openedOn[seq] == nil, let target = self.keyTargetAt[seq],
                   Self.keysUndisturbed(seq: seq, history: self.history, mapping: mapping, window: target.window, field: target.field) {
                    v = .valid
                    if !confirmed { confirm = target }
                }
                if v == .valid, confirm == nil { self.revalidated = cmd.cmd_id }
                return (v, v == .stale ? "region_changed" : "no_new_sample")
            }
            if let confirm {
                // Accessibility can take a moment: never on main or under the lock.
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    let problem = confirm.problem()
                    DispatchQueue.main.async {
                        guard let self, self.generation == ticket, self.inFlight?.cmd_id == cmd.cmd_id else { return }
                        if let problem { return self.finish(cmd, self.staleOutcome(cmd, problem)) }
                        self.awaitSample(cmd, command, since: since, deadline: deadline, confirmed: true, retry: retry)
                    }
                }
                return
            }
            switch verdict {
            case .valid:
                retry()
            case .unsampled where now < deadline:
                self.awaitSample(cmd, command, since: since, deadline: deadline, retry: retry)
            case .unsampled:
                self.finish(cmd, self.staleOutcome(cmd, "unsampled_timeout:" + why))
            case .stale:
                self.finish(cmd, self.staleOutcome(cmd, why))
            }
        }
    }

    /// Run queued commands one at a time; acknowledge each.
    func pump() {
        guard pendingInput == nil, inFlight == nil, !queue.isEmpty else { return }
        let cmd = queue.removeFirst()
        inFlight = cmd
        busy = true
        // An Insert's `type` line, checked before any backend is picked.
        if insertPending, case .type? = CommandParser.parse(cmd.line)?.command {
            insertPending = false
            let mode = cmd.mode.flatMap(InputMode.init(rawValue:)) ?? config.mode
            if let refusal = Self.insertRefusal(mode: mode, targetApp: config.targetApp, targetFrontmost: targetFrontmost()) {
                finish(cmd, ExecOutcome(ok: false, error: refusal, via: "none"))
                return
            }
        }
        guard let backend = backend(for: cmd) else {
            finish(cmd, ExecOutcome(ok: false, error: "mode_unavailable", via: "none"))
            return
        }
        let ticket = generation
        let mapping = cmd.frame_seq.flatMap { frames[$0] } ?? latest
        let parsed = CommandParser.parse(cmd.line, width: mapping?.shotW, height: mapping?.shotH)
        guard let p = parsed, let command = p.command else {
            var reason = "unparsed"
            if case .rejected(let r)? = parsed?.result { reason = r }
            finish(cmd, ExecOutcome(ok: false, error: "bad_command: \(reason)", via: "none"))
            return
        }
        var verifyReturn: (() -> Bool)?
        let pending = returnCheck
        let overlap = pending != nil || reviewing != nil
        if overlap { cancelReturn() }
        // A later Return cannot borrow an earlier review. Ordinary newer
        // commands can still run once that review has been invalidated.
        if !returnID.isEmpty && (cmd.cmd_id <= returnID || (overlap && Self.pressesReturn(command))) {
            // Typed text whose only press is a space is reviewed the same
            // way (never as routine): focus checked again before it posts.
            let typed: Bool
            if case .type = command { typed = true } else { typed = false }
            guard cmd.cmd_id == returnID, backend.mode == .drive, Self.pressesReturn(command) || typed,
                  let pending, framesHeld == nil, !takeoverPending else {
                finish(cmd, staleOutcome(cmd, "return_review"))
                return
            }
            verifyReturn = { pending(command) }
        }
        if case .copyRegion = command, !config.allowRegionCopy, backend.mode == .drive || backend.mode == .background {
            finish(cmd, ExecOutcome(ok: false, error: "region_copy_disabled", via: "none"))
            return
        }
        events.commandStarting(command)
        if command.element != nil {
            runElement(cmd, command, backend: backend, ticket: ticket)
            return
        }
        if case .copyRegion = command {
            // No screen point to act on, so no stale check: the picture is the
            // frame region the model chose, cut by the brain.
            finish(cmd, backend.copyPicture(cmd.image.flatMap { Data(base64Encoded: $0.png) }))
            return
        }
        // inspect reads the original frame without input (public #938).
        // A frame that only lacks a fresh sample waits for one in dispatchInput.
        let verdict = frameVerdict(cmd.frame_seq, command, mapping)
        if verdict.check == .stale {
            finish(cmd, staleOutcome(cmd, verdict.why))
            return
        }
        // Never block the serial input queue (and therefore Stop) on a wait.
        if case .wait(let ms) = command {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms)) { [weak self] in
                guard let self, self.generation == ticket else { return }
                self.finish(cmd, ExecOutcome(ok: true, via: "noop", postedAt: self.clock.now()))
            }
            return
        }
        if command.isShow {
            // Point and ink: the executor checks the mode (and posts nothing),
            // then the overlay shows it; the ack does not wait for the flight.
            let out = backend.execute(command, mapping: mapping)
            if out.ok, case .draw(let d) = command {
                runDraw(cmd, d, mapping: mapping, element: nil, ticket: ticket)
                return
            }
            if out.ok { show(command, mapping: mapping, outcome: out) }
            finish(cmd, out)
            return
        }
        // The action runs now; the Drop flies to the target alongside it.
        if let pt = command.point, let m = mapping, let o = overlay, config.flyToTargets {
            let g = m.toGlobal(Double(pt.x), Double(pt.y))
            o.model.fly(to: CGPoint(x: g.x, y: g.y))
        }
        dispatchInput(cmd, command, backend: backend, mapping: mapping, ticket: ticket, verifyReturn: verifyReturn)
    }

    /// What the brain gets for one command: `error` and `observed` only,
    /// never `localNote`.
    /// `press #N` and friends: resolve N in the table the brain named, then
    /// re-read and act on the executor's queue (never on the main thread).
    func runElement(_ cmd: WireCommand, _ command: Command, backend: Executor, ticket: UUID) {
        guard let ref = cmd.element, ref.n == command.element, let entry = tables.lookup(table: ref.table, n: ref.n) else {
            // An unknown or dropped table: the brain replans on a newer one.
            finish(cmd, staleOutcome(cmd, "element_table"))
            return
        }
        let mapping = latest
        if let o = overlay, let c = entry.snapshot.center, config.flyToTargets, !command.isShow {
            o.model.fly(to: CGPoint(x: c.x, y: c.y))
        }
        dispatchInput(cmd, command, backend: backend, mapping: mapping, ticket: ticket, entry: entry)
    }

    /// Where a command lands (Quartz global): its element's centre, or its own points.
    private static func points(_ command: Command, mapping: Mapping?, entry: ElementEntry<AXNode>?) -> [CGPoint] {
        if let c = entry?.snapshot.center { return [CGPoint(x: c.x, y: c.y)] }
        guard let mapping else { return [] }
        var shot: [(x: Int, y: Int)] = command.point.map { [$0] } ?? []
        if case .drag(_, _, let x2, let y2) = command { shot.append((x2, y2)) }
        return shot.map { let g = mapping.toGlobal(Double($0.x), Double($0.y)); return CGPoint(x: g.x, y: g.y) }
    }

    private func dispatchInput(_ cmd: WireCommand, _ command: Command, backend: Executor,
                               mapping: Mapping?, ticket: UUID, entry: ElementEntry<AXNode>? = nil,
                               verifyReturn: (() -> Bool)? = nil, since: Double? = nil) {
        // The first try's time, kept through every wait and retry.
        let started = since ?? clock.now()
        let deadline = (receivedAt[cmd.cmd_id] ?? started) + postLimit
        // Once per command: a revalidated one that lost its sample again fails below.
        if frameCheck(cmd.frame_seq, command, mapping, id: cmd.cmd_id) == .unsampled,
           dispatchLock.withLock({ revalidated != cmd.cmd_id }) {
            let now = clock.now()
            awaitSample(cmd, command, since: now, deadline: now + sampleWait) { [weak self] in
                self?.dispatchInput(cmd, command, backend: backend, mapping: mapping, ticket: ticket,
                                    entry: entry, verifyReturn: verifyReturn, since: started)
            }
            return
        }
        if events.protectedTarget != nil, Self.drivesInput(command) {
            if let out = protectedOutcome(command, points: Self.points(command, mapping: mapping, entry: entry)) {
                finish(cmd, out)
                return
            }
        }
        if config.yieldsToUser {
            switch yieldCheck(cmd, command) {
            case .run:
                endHold()
            case .refuse:
                endHold()
                finish(cmd, ExecOutcome(ok: false, error: Self.userActive, via: "none"))
                return
            case .wait(let seconds):
                let now = clock.now()
                guard now - started < yieldLimit else {
                    // Still busy: say so, and give the line back unrun. The
                    // brain looks again and sends the next one, which waits too.
                    if !yieldShown { yieldShown = true; events.yielding(true) }
                    finish(cmd, ExecOutcome(ok: false, error: Self.userActive, via: "none"))
                    return
                }
                let id = UUID()
                let since = hold?.since ?? now
                hold = (id, since)
                if !yieldShown, now - since >= yieldNotice { yieldShown = true; events.yielding(true) }
                DispatchQueue.main.asyncAfter(deadline: .now() + max(0.02, seconds)) { [weak self] in
                    guard let self, self.hold?.id == id, self.generation == ticket,
                          self.inFlight?.cmd_id == cmd.cmd_id else { return }
                    self.dispatchInput(cmd, command, backend: backend, mapping: mapping, ticket: ticket,
                                       entry: entry, verifyReturn: verifyReturn, since: started)
                }
                return
            }
        }
        if !command.isGuideSafe { dispatching = cmd.cmd_id }
        // The user's input stopped the line before it did anything: it waits
        // for the pause and goes through every check again, within one
        // `yieldLimit` in all. Not an open or an element line (either may have
        // acted without posting events), nor one with a one-shot approval.
        var again: (() -> Void)?
        if verifyReturn == nil, entry == nil, Self.drivesInput(command) {
            again = { [weak self] in
                self?.dispatchInput(cmd, command, backend: backend, mapping: mapping, ticket: ticket,
                                    since: started)
            }
        }
        let waitAgain: () -> (() -> Void)? = { [weak self] in
            guard let self, self.clock.now() - started < self.yieldLimit else { return nil }
            return again
        }
        let run: (Executor.DriveTarget?) -> Void = { [weak self] target in
            guard let self, self.generation == ticket else { return }
            // Yield mode: the user's input abandons the command before its
            // next event. In every mode, so does its deadline.
            let inTime = { self.clock.now() < deadline }
            let live = { self.generation == ticket && !self.yielded(cmd.cmd_id) && inTime() }
            if self.yielded(cmd.cmd_id) {
                DispatchQueue.main.async { self.yieldResult(cmd, ticket: ticket, posted: 0, nil, again: waitAgain()) }
                return
            }
            var acts = Self.drivesInput(command)
            if case .open = command { acts = true }
            if acts, !inTime() {
                DispatchQueue.main.async {
                    guard self.generation == ticket else { return }
                    self.finish(cmd, self.staleOutcome(cmd, "deadline"))
                }
                return
            }
            // Installed only on the serial executor for this one command,
            // including any permitted AX-to-pixel fallback. Each part that
            // refuses names itself in the diagnostic.
            let notes = InputNotes()
            func part(_ passed: Bool, _ why: @autoclosure () -> String) -> Bool {
                if !passed { notes.approach = why() }
                return passed
            }
            func frameValid() -> Bool {
                let v = self.frameVerdict(cmd.frame_seq, command, mapping, id: cmd.cmd_id)
                return part(v.check == .valid, "guard:" + (v.why ?? "frame"))
            }
            func stillAt(_ pinned: Executor.DriveTarget) -> Bool {
                let why = backend.notStillAt(pinned)
                return part(why == nil, "guard:" + (why ?? ""))
            }
            let stillLive = { part(live(), inTime() ? "guard:user_active" : "guard:deadline") }
            // Every press, drag and scroll lands on the window its frame
            // showed there. Not an Accessibility-only element line, which
            // never uses the pointer; `target` was checked before the pointer moved.
            var landing: [CGPoint] = []
            if backend.mode == .drive, self.config.captureEnabled, target == nil, cmd.ax_only != true {
                switch command {
                case .click, .double, .drag, .scroll, .pressElement, .typeElement, .focusElement:
                    landing = Self.points(command, mapping: mapping, entry: entry)
                case .move where backend.held.button != nil:  // the drop end of a drag by hand
                    landing = Self.points(command, mapping: mapping, entry: nil)
                case .holdMouse:
                    let p = backend.pointerLocation()
                    landing = [CGPoint(x: p.x, y: p.y)]
                default: break
                }
            }
            func onFrame() -> Bool {
                guard !landing.isEmpty else { return true }
                if case .move = command {
                    let why = self.dropProblem(cmd.frame_seq, landing, pressed: self.pressedOn, now: backend.shownWindows())
                    return part(why == nil, why ?? "")
                }
                let windows = backend.windowsNow(landing)
                if case .holdMouse = command { self.pressedOn = windows.first ?? nil }
                let why = self.landingProblem(cmd.frame_seq, landing, windows)
                return part(why == nil, why ?? "")
            }
            let before = backend.postedCount
            if let verifyReturn {
                backend.approachGuard = {
                    part(backend.held.isEmpty, "guard:keys_held") && part(verifyReturn(), "guard:return_target")
                        && stillLive()
                }
            } else if case .drag = command, backend.mode == .drive {
                let pinned = target ?? backend.driveTarget(command, mapping: mapping, entry: nil)
                backend.approachGuard = {
                    guard let pinned else { return part(false, "guard:no_target") }
                    // After mouse-down the pointer must move away from the start.
                    let checkStart = target != nil && backend.pressedAt == nil
                    return (checkStart ? stillAt(pinned) : part(backend.sameWindows(pinned), "guard:window_changed"))
                        && frameValid() && stillLive()
                }
            } else if target == nil, entry != nil, !landing.isEmpty {
                // Accessibility calls come before a click at the element's
                // centre; text after that click has its own focus checks.
                backend.approachGuard = { (backend.postedCount > before || onFrame()) && stillLive() }
            } else if target != nil || command.point != nil {
                backend.approachGuard = {
                    (target.map(stillAt) ?? onFrame()) && frameValid() && stillLive()
                }
            }
            // Keys and text go only to the app they were planned for: checked
            // before each key as well as before the command.
            let keyMode = backend.mode
            let keyCommand = keyMode == .drive && self.config.captureEnabled
                && (command.isKeyInput || command.isDestructiveKey(held: backend.held.keys))
            func keysBound() -> Bool {
                guard let problem = self.keyProblem(cmd, command, mode: keyMode, held: backend.held.keys, notes: notes)
                else { return true }
                notes.key = problem.why
                return false
            }
            // A Return approval is one-shot. Recheck only screen provenance for each key.
            if backend.mode == .drive && self.config.captureEnabled {
                backend.screenGuard = {
                    keysBound() && self.validFrame(cmd.frame_seq, command, mapping, id: cmd.cmd_id) && live()
                }
            } else {
                // User input mid-command, or its deadline, abandons it: stop
                // before the next key or press.
                backend.screenGuard = live
            }
            defer { backend.approachGuard = nil; backend.screenGuard = nil }
            var out: ExecOutcome
            let verdict = self.frameVerdict(cmd.frame_seq, command, mapping, id: cmd.cmd_id)
            let ages = self.frameAges(cmd.frame_seq)
            if verdict.check != .valid {
                out = self.staleOutcome(cmd, verdict.why)
            } else if !onFrame() {
                // Nothing posted. A drag by hand ends where it began.
                if backend.held.button != nil { backend.releaseAll() }
                out = self.landingOutcome(cmd, notes.approach)
            } else if let target, let refused = self.protectedOutcome(command, points: target.points) {
                // The pointer flew here after dispatchInput's check: a protected
                // window may have come under it meanwhile. Nothing posted.
                out = refused
            } else if !keysBound(), let why = notes.key {
                // Nothing posted.
                // A refusal by rule is not a stale screen: never replayed.
                out = [Self.wrongApp, Self.closeVariant, Self.deleteVariant].contains(why) ? ExecOutcome(ok: false, error: why, via: "none")
                    : self.staleOutcome(cmd, why)
            } else if let entry {
                out = backend.executeElement(command, node: entry.ref, expected: entry.snapshot, mapping: mapping,
                                             axOnly: cmd.ax_only == true)
            } else {
                out = backend.execute(command, mapping: mapping)
            }
            let posted = backend.postedCount - before
            if !out.ok, let why = notes.key {
                // The app in front changed under the keys: before the first one
                // nothing ran (stale, replayable); after, the error stands.
                let rule = [Self.wrongApp, Self.closeVariant, Self.deleteVariant].contains(why)
                if posted == 0 && !rule { out = self.staleOutcome(cmd, why) }
                else if rule && posted == 0 { out = ExecOutcome(ok: false, error: why, via: "none") }
                else if why.hasPrefix(Self.frontChanged) { out.observed["detail"] = Self.frontChanged }
                out.diagnostic = why + " · " + ages
            }
            // A guard can refuse mid-command (the screen changed under it).
            if out.error == "stale_target", out.diagnostic == nil {
                out.diagnostic = (notes.approach ?? self.staleReason(cmd, command, mapping, fallback: "guard_refused"))
                    + " · " + ages
            }
            if out.diagnostic == nil { out.diagnostic = ages }
            if keyCommand {
                // Per key command, in the host's action trace and the client log:
                // the process the keys were bound to, the one in front, what
                // Accessibility said has focus, and what was posted.
                let bound = notes.bound.map { String($0) } ?? "none", front = notes.front.map { String($0) } ?? "none"
                let keys = "bound \(bound) front \(front) ax \(notes.ax) · posted \(posted)"
                out.diagnostic = (out.diagnostic ?? ages) + " · " + keys
                let result = out.ok ? "ok" : (out.error ?? "failed") + (notes.key.map { " (\($0))" } ?? "")
                let unnamed = notes.windowGaveUp ? " · window unnamed" : ""
                self.events.log("keys \(cmd.cmd_id): \(keys)\(unnamed) · \(ages) · \(result)")
            }
            DispatchQueue.main.async {
                guard self.generation == ticket else { return }
                if self.yielded(cmd.cmd_id) {
                    self.yieldResult(cmd, ticket: ticket, posted: posted, out, again: waitAgain())
                    return
                }
                if let entry, out.ok, case .draw(let d) = command, let area = out.area {
                    self.runDraw(cmd, d, mapping: mapping, element: (entry.ref, area), ticket: ticket)
                    return
                }
                if out.ok, command.isShow { self.show(command, mapping: mapping, outcome: out) }
                self.finish(cmd, out)
            }
        }
        guard let approach = events.approach, backend.mode == .drive, cmd.ax_only != true,
              backend.held.isEmpty, Executor.approaches(command) else {
            work.async { run(nil) }
            return
        }
        // Never block work waiting for the main thread. Stop must be able
        // to invalidate the generation and synchronously release held input.
        work.async { [weak self] in
            guard let self, self.generation == ticket else { return }
            let target = backend.driveTarget(command, mapping: mapping, entry: entry)
            let points = target?.points ?? Self.points(command, mapping: mapping, entry: entry)
            if let why = self.landingProblem(cmd.frame_seq, points, target?.windows ?? backend.windowsNow(points)) {
                DispatchQueue.main.async {
                    guard self.generation == ticket else { return }
                    self.finish(cmd, self.landingOutcome(cmd, why))
                }
                return
            }
            Task { @MainActor in
                func authorized() -> Bool {
                    guard self.generation == ticket, !self.yielded(cmd.cmd_id), !Task.isCancelled, !self.takeoverPending,
                          self.inFlight?.cmd_id == cmd.cmd_id, self.backend(for: cmd) === backend,
                          self.latest == mapping, self.mayTalk else { return false }
                    if let ref = cmd.element, self.tables.lookup(table: ref.table, n: ref.n) == nil { return false }
                    return self.validFrame(cmd.frame_seq, command, mapping, id: cmd.cmd_id)
                }
                do {
                    guard let target, authorized() else { throw CancellationError() }
                    try await approach(target.point, authorized)
                    guard authorized() else { throw CancellationError() }
                    self.work.async { run(target) }
                } catch {
                    guard self.generation == ticket else { return }
                    if self.yielded(cmd.cmd_id) { self.yieldResult(cmd, ticket: ticket, posted: 0, nil, again: waitAgain()); return }
                    self.finish(cmd, self.staleOutcome(cmd, self.staleReason(cmd, command, mapping, fallback: "approach_cancelled")))
                }
            }
        }
    }

    /// `protected_app` when the host keeps the planner out of where `command`
    /// lands (`points`, Quartz global; empty for keys and text); nil to run.
    func protectedOutcome(_ command: Command, points: [CGPoint]) -> ExecOutcome? {
        guard let check = events.protectedTarget, Self.drivesInput(command), let app = check(command, points) else {
            return nil
        }
        var out = ExecOutcome(ok: false, error: "protected_app", via: "none")
        out.localNote = "\(app) is protected"
        out.diagnostic = "protected_app"
        return out
    }

    func commandResult(_ cmd: WireCommand, _ out: ExecOutcome) -> CommandResult {
        var obs = out.observedJSON
        if case .object(var o) = obs, !out.planned.isEmpty, config.mode == .dryRun {
            o["planned"] = .array(out.planned.prefix(12).map { .string($0.describe) })
            obs = .object(o)
        }
        return CommandResult(cmdID: cmd.cmd_id, ok: out.ok, at: out.postedAt ?? clock.now(), error: out.error, observed: obs)
    }

    /// Yield mode: the result of a command the user's input abandoned. One
    /// that finished stands as it is; one that posted nothing did not run
    /// (`user_active`), so it waits and runs `again` when it may; one that
    /// posted part of its input, or wrote text it could not read back, may
    /// have partly run (`user_active_partial`), so the brain checks before
    /// repeating it.
    private func yieldResult(_ cmd: WireCommand, ticket: UUID, posted: Int, _ out: ExecOutcome?, again: (() -> Void)?) {
        guard generation == ticket else { return }
        let wrote = posted > 0 || ["insertion_unverified", "replacement_unverified"].contains(out?.error)
        if let out, out.ok {
            finish(cmd, out)
        } else if !wrote, let again {
            dispatching = nil
            dispatchLock.withLock { _abandoned = nil }
            again()
        } else {
            var given = out ?? ExecOutcome(ok: false, via: "none")
            given.ok = false
            given.error = wrote ? Self.userActivePartial : Self.userActive
            finish(cmd, given)
        }
    }

    func finish(_ cmd: WireCommand, _ out: ExecOutcome) {
        guard inFlight?.cmd_id == cmd.cmd_id else { return }  // NACKed meanwhile
        receivedAt[cmd.cmd_id] = nil
        // Given back to a busy user, the wait goes on with the next line.
        if out.error != Self.userActive { endHold() }
        let abandoned = dispatchLock.withLock {
            defer { _abandoned = nil }
            return _abandoned == cmd.cmd_id
        }
        inFlight = nil
        dispatching = nil
        hold = nil
        busy = !queue.isEmpty
        lastRanCmd = cmd.cmd_id
        var out = out
        if dispatchLock.withLock({ passedByCells.remove(cmd.cmd_id) != nil }), out.ok {
            // The rectangle-only rule (before 0.2.41) would have refused it.
            regionCellsPassed += 1
            out.diagnostic = ["region_cells_passed", out.diagnostic].compactMap { $0 }.joined(separator: " · ")
            events.log("cmd \(cmd.cmd_id): region_cells_passed")
        }
        if config.captureEnabled, let seq = cmd.frame_seq, out.ok || out.postedAt != nil,
           let command = CommandParser.parse(cmd.line)?.command, Self.movesKeys(command) {
            // What later keys planned on this frame act on may have changed:
            // its close, quit and delete keys are stale, and its plain keys
            // and text follow an open to the process it brought forward
            // (when that is unknown they stay bound to the frame's app).
            var opened: FrontApp?
            if out.ok, case .open = command, let pid = out.openedPID {
                opened = FrontApp(pid: pid, bundle: nil, process: processOf(pid))
            }
            dispatchLock.withLock {
                movedOn.insert(seq)
                if movedOn.count > 64, let oldest = movedOn.min() { movedOn.remove(oldest) }
                if let opened {
                    openedOn[seq] = opened
                    if openedOn.count > 64, let oldest = openedOn.keys.min() { openedOn[oldest] = nil }
                }
            }
        }
        dispatchLock.withLock {
            approvedFront[cmd.cmd_id] = nil
            approvedWindow[cmd.cmd_id] = nil
        }
        send(EventType.commandResults, CommandResults(results: [commandResult(cmd, out)]))
        // The local note may name another app: log and show it, never send it.
        // While the model may see Freefall the pill can land in a frame, so
        // it then shows the error without the name.
        if let note = out.localNote {
            events.log("cmd \(cmd.cmd_id): \(note)")
            if let o = overlay { o.model.showError(o.visibleToCapture ? "Blocked by another app" : note) }
        }
        events.commandDone(cmd, out)
        if abandoned && !executor.held.isEmpty {
            // It finished with keys or buttons down while the user is active.
            halt(nack: .userInput)
            return
        }
        if !queue.isEmpty {
            DispatchQueue.main.async { [weak self] in self?.pump() }
        }
    }

    // MARK: - Stop paths

    func userInput(_ d: InputArbiter.Decision) {
        switch d {
        case .ignore: return
        case .interrupt where config.yieldsToUser:
            // Only Esc gets here in yield mode: stop the task, as a takeover did.
            halt(nack: .userInput, stop: true)
        case .interrupt: halt(nack: .userInput)
        case .killAll:
            halt(nack: .escape)
            stopped = true
            overlay?.model.set(state: .paused, text: "Stopped")
            events.emergencyStop()
            stopBeforeHandshake()
        }
    }

    // Before session.created, no capturer or reconnectable session exists.
    // End the pending connection rather than accepting a late owner reply
    // or leaving the startup timer waiting for an event we declined.
    private func stopBeforeHandshake() {
        guard !brainVerified, connection.onEvent != nil else { return }
        close()
        events.disconnected("Stopped")
    }

    public func userStop() {
        escapeEpoch = UUID()
        pendingInput = nil
        stopped = true
        halt(nack: .escape)
        stopBeforeHandshake()
    }

    /// Cancel pending work, release held input, tell the brain.
    func halt(nack scope: NackScope?, stop: Bool = false) {
        // Yield mode: the user's input gives commands back; the task goes on.
        // Esc once (`stop`) stops the task as a takeover does.
        let yielding = scope == .userInput && config.yieldsToUser && !stop
        let interruptPlan = !yielding && scope == .userInput && config.interruptsOnInput && planning && !takeoverPending
        if !yielding { planning = false }
        pendingYield = nil
        dispatching = nil
        dispatchLock.withLock { _abandoned = nil }
        endHold()
        overlay?.model.cancelPreview()  // nothing previewed runs after a stop
        let ids = ([inFlight] + queue.map { Optional($0) }).compactMap { $0?.cmd_id }
        queue.removeAll()
        receivedAt.removeAll()
        cancelReturn()
        insertPending = false
        if scope == .escape {
            voice.flush()
            escapePressed()
        }
        inFlight = nil
        busy = false
        generation = UUID()
        let released = work.sync {
            simulation.releaseAll()
            return executor.releaseAll()
        }
        guard let scope else { return }
        if interruptPlan || !ids.isEmpty || scope == .escape || !released.isEmpty {
            if scope == .userInput && !yielding { takeoverPending = true }
            send(EventType.inputNack, InputNack(scope: scope, cmdIDs: ids, released: released, stop: stop ? true : nil))
            events.log("nack \(scope.rawValue) cmds=\(ids) released=\(released)")
        }
    }

    /// Release held keys and buttons if the process dies with them down.
    func installCrashRelease() {
        ClientSession.current = self
        atexit { ClientSession.current?.executor.releaseAll() }
        for sig in [SIGINT, SIGTERM, SIGHUP] {
            signal(sig) { s in
                ClientSession.current?.executor.releaseAll()
                signal(s, SIG_DFL)
                raise(s)
            }
        }
    }

    nonisolated(unsafe) static weak var current: ClientSession?
}
