import UIKit

/// One big button: tap, speak, tap again, and the text appears at the cursor.
final class KeyboardViewController: UIInputViewController {
    private enum Phase { case idle, starting, recording, working }

    /// The extension's process outlives its views, so the model is loaded once.
    private static let dictation = Dictation()
    /// Text that was ready only after the keyboard had closed.
    private static let heldKey = "held"

    private let mic = Microphone()
    private var phase = Phase.idle { didSet { show() } }
    private var note = ""
    private var visible = false
    private var startedOnTouch = false
    private var repeatTimer: Timer?

    private let status = UILabel()
    private let talk = Key(primary: true)
    private let cancelKey = UIButton(configuration: .plain())
    private let progress = UILabel()
    private let level = LevelView()
    private let spinner = UIActivityIndicatorView(style: .large)
    private let globe = Key()

    override func viewDidLoad() {
        super.viewDidLoad()
        layout()
        mic.onStarted = { [weak self] in
            guard let self, phase == .starting else { return }
            phase = .recording
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        }
        mic.onAudio = { [weak self] data, rms in
            Self.dictation.push(data)
            self?.level.add(rms)
        }
        mic.onFailed = { [weak self] reason in
            guard let self else { return }
            // What was said before an interruption is still worth having.
            if phase == .recording { finish(note: "Stopped: \(reason).") } else { fail("Can't record: \(reason). Is the microphone allowed in tinyhex?") }
        }
        show()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // Load only the local page during the keyboard animation. No audio session until touch-down.
        if hasFullAccess { mic.attach(to: view) }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        visible = true
        if hasFullAccess { mic.attach(to: view) }
        globe.isHidden = !needsInputModeSwitchKey
        show()
        #if targetEnvironment(simulator)
        // scripts/ios.sh --test: dictate the whole recording without a finger.
        mic.onReplayed = { [weak self] in self?.simulateTap() }
        if mic.hasReplay { DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.simulateTap() } }
        #endif
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        visible = false
        startedOnTouch = false
        repeatTimer?.invalidate()
        if phase == .recording {
            mic.halt()
            finish(note: "")
        } else if phase == .starting {
            cancel()
        }
    }

    // MARK: Dictation

    private var allowed: Bool {
        #if targetEnvironment(simulator)
        true
        #else
        hasFullAccess
        #endif
    }

    private var held: String? {
        get { UserDefaults.standard.string(forKey: Self.heldKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.heldKey) }
    }

    #if targetEnvironment(simulator)
    private func simulateTap() {
        talk.sendActions(for: .touchDown)
        talk.sendActions(for: .touchUpInside)
    }
    #endif

    // Start on contact. Stop, held-text insertion and VoiceOver activation still commit on release.
    @objc private func touchTalk() {
        startedOnTouch = phase == .idle && allowed && held == nil
        if startedOnTouch { begin() }
    }

    @objc private func abortTouch() {
        if startedOnTouch && (phase == .starting || phase == .recording) { cancel() }
        startedOnTouch = false
    }

    @objc private func tapTalk() {
        if startedOnTouch {
            startedOnTouch = false
            return
        }
        switch phase {
        case .idle:
            guard allowed else { return }
            if let text = held {
                held = nil
                insert(text)
                return show()
            }
            begin()
        case .recording:
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            phase = .working
            mic.stop { [weak self] in self?.finish(note: "") }
        case .starting, .working: break
        }
    }

    private func begin() {
        note = ""
        level.clear()
        // The model loads on the decoder queue. Incoming audio waits there, not at the microphone.
        Self.dictation.begin { [weak self] failure in
            switch failure {
            case .memory(let free): self?.fail("iOS left the keyboard only \(free) MB. Close some apps and try again.")
            case .model(let why): self?.fail("The model did not load: \(why)")
            }
        }
        phase = .starting
        mic.start()
    }

    private func finish(note: String) {
        phase = .working
        // Strong on purpose: the text must be kept even if the keyboard is closing.
        Self.dictation.finish { [self] text in
            self.note = text.isEmpty ? "No speech heard." : note
            if !text.isEmpty { if visible { insert(text) } else { held = text } }
            phase = .idle
        }
    }

    @objc private func cancel() {
        mic.halt()
        Self.dictation.cancel()
        note = ""
        phase = .idle
    }

    private func fail(_ why: String) {
        mic.halt()
        Self.dictation.cancel()
        note = why
        phase = .idle
    }

    private func insert(_ text: String) {
        let before = textDocumentProxy.documentContextBeforeInput?.last
        let glue = before.map { $0.isWhitespace || "([{«\"'/@#".contains($0) } ?? true
        textDocumentProxy.insertText(glue ? text : " " + text)
    }

    // MARK: Keys

    @objc private func space() { textDocumentProxy.insertText(" ") }
    @objc private func enter() { textDocumentProxy.insertText("\n") }

    @objc private func deleteDown() {
        textDocumentProxy.deleteBackward()
        repeatTimer?.invalidate()
        repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { _ in
                    MainActor.assumeIsolated { self?.textDocumentProxy.deleteBackward() }
                }
            }
        }
    }

    @objc private func deleteUp() { repeatTimer?.invalidate() }

    // MARK: Looks

    private func show() {
        let hasText = held != nil
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        let recording = phase == .recording
        let busy = phase == .starting || phase == .working
        cancelKey.isHidden = !recording && phase != .starting
        level.isHidden = !recording || reduceMotion
        status.isHidden = phase != .idle
        // Hiding the button on touch-down would cancel the touch before the finger lifts.
        talk.isHidden = phase == .working
        if phase == .starting {
            talk.fill = .clear
            talk.tintColor = .clear
            talk.isAccessibilityElement = false
        }
        progress.isHidden = !busy
        if busy && !reduceMotion { spinner.startAnimating() } else { spinner.stopAnimating() }

        if busy {
            progress.text = phase == .starting ? "Starting…" : "Transcribing…"
            announce(progress.text)
            return
        }

        let locked = !allowed && !recording
        talk.isUserInteractionEnabled = allowed
        talk.isAccessibilityElement = !locked
        status.isAccessibilityElement = locked || (!hasText && !note.isEmpty)
        if locked {
            talk.fill = .clear
            talk.tintColor = .label
            talk.icon("lock", size: 32)
            status.text = "Settings › General › Keyboard › Keyboards › tinyhex\nTurn on Allow Full Access."
        } else if recording {
            talk.fill = Key.record
            talk.tintColor = .systemBackground
            talk.icon("stop.fill", size: 32, label: "Stop and insert dictation")
            announce("Recording")
        } else {
            talk.fill = .label
            talk.tintColor = .systemBackground
            talk.icon(hasText ? "text.insert" : "mic.fill", size: 32, label: hasText ? "Insert last dictation" : "Dictate")
            status.text = hasText ? "Insert last dictation" : note.isEmpty ? "Tap to dictate" : note
        }
        if !recording && (status.isAccessibilityElement || hasText) { announce(status.text) }
    }

    private func announce(_ text: String?) {
        if visible && UIAccessibility.isVoiceOverRunning {
            UIAccessibility.post(notification: .announcement, argument: text)
        }
    }

    private func layout() {
        status.font = .systemFont(ofSize: 15, weight: .medium)
        status.textColor = .label
        status.textAlignment = .center
        status.numberOfLines = 2
        status.adjustsFontSizeToFitWidth = true
        status.minimumScaleFactor = 0.85
        status.accessibilityIdentifier = "status"
        talk.addTarget(self, action: #selector(touchTalk), for: .touchDown)
        talk.addTarget(self, action: #selector(tapTalk), for: .touchUpInside)
        talk.addTarget(self, action: #selector(abortTouch), for: [.touchCancel, .touchUpOutside])

        progress.font = .systemFont(ofSize: 17, weight: .medium)
        spinner.color = .label
        spinner.isAccessibilityElement = false
        let activity = UIStackView(arrangedSubviews: [spinner, progress])
        activity.isUserInteractionEnabled = false
        activity.axis = .vertical
        activity.alignment = .center
        activity.spacing = 12

        cancelKey.configuration?.title = "Cancel"
        cancelKey.configuration?.baseForegroundColor = .label
        cancelKey.configuration?.background.backgroundColor = .secondarySystemFill
        cancelKey.configuration?.background.backgroundInsets = .init(top: 5, leading: 0, bottom: 5, trailing: 0)
        cancelKey.configuration?.cornerStyle = .capsule
        cancelKey.accessibilityLabel = "Cancel dictation"
        cancelKey.addTarget(self, action: #selector(cancel), for: .touchUpInside)

        let spaceKey = Key(), enterKey = Key(), deleteKey = Key()
        globe.icon("globe", label: "Next keyboard")
        globe.addTarget(self, action: #selector(handleInputModeList(from:with:)), for: .allTouchEvents)
        spaceKey.icon("space", label: "Space")
        spaceKey.addTarget(self, action: #selector(space), for: .touchUpInside)
        enterKey.icon("return", label: "Return")
        enterKey.addTarget(self, action: #selector(enter), for: .touchUpInside)
        deleteKey.icon("delete.left", label: "Delete")
        deleteKey.addTarget(self, action: #selector(deleteDown), for: .touchDown)
        deleteKey.addTarget(self, action: #selector(deleteUp), for: [.touchUpInside, .touchUpOutside, .touchCancel])

        let row = UIStackView(arrangedSubviews: [globe, spaceKey, enterKey, deleteKey])
        row.spacing = 7
        globe.isHidden = true
        for v in [level, talk, activity, status, cancelKey, row] {
            v.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(v)
        }
        let height = view.heightAnchor.constraint(equalToConstant: 214)
        height.priority = .init(999)
        let g = view.safeAreaLayoutGuide
        let globeWidth = globe.widthAnchor.constraint(equalToConstant: 52)
        globeWidth.priority = .defaultHigh
        NSLayoutConstraint.activate([
            height,
            talk.centerXAnchor.constraint(equalTo: g.centerXAnchor),
            talk.topAnchor.constraint(equalTo: g.topAnchor, constant: 16),
            talk.widthAnchor.constraint(equalToConstant: 88),
            talk.heightAnchor.constraint(equalToConstant: 88),
            activity.centerXAnchor.constraint(equalTo: talk.centerXAnchor),
            activity.centerYAnchor.constraint(equalTo: talk.centerYAnchor),
            level.centerXAnchor.constraint(equalTo: talk.centerXAnchor),
            level.centerYAnchor.constraint(equalTo: talk.centerYAnchor),
            level.widthAnchor.constraint(equalToConstant: 328),
            level.heightAnchor.constraint(equalToConstant: 60),
            status.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 12),
            status.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -12),
            status.topAnchor.constraint(equalTo: talk.bottomAnchor, constant: 7),
            status.heightAnchor.constraint(equalToConstant: 44),
            cancelKey.centerXAnchor.constraint(equalTo: status.centerXAnchor),
            cancelKey.centerYAnchor.constraint(equalTo: status.centerYAnchor),
            cancelKey.widthAnchor.constraint(equalToConstant: 100),
            cancelKey.heightAnchor.constraint(equalToConstant: 44),
            row.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 7),
            row.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -7),
            row.bottomAnchor.constraint(equalTo: g.bottomAnchor, constant: -4),
            row.heightAnchor.constraint(equalToConstant: 44),
            globeWidth,
            enterKey.widthAnchor.constraint(equalTo: row.widthAnchor, multiplier: 0.22),
            deleteKey.widthAnchor.constraint(equalTo: enterKey.widthAnchor),
        ])
    }
}

private final class Key: UIButton {
    static let record = UIColor { traits in
        if traits.userInterfaceStyle == .dark { return UIColor(red: 1, green: 0.38, blue: 0.36, alpha: 1) }
        return UIColor(red: traits.accessibilityContrast == .high ? 0.70 : 0.81, green: 0.09, blue: 0.14, alpha: 1)
    }

    // The extension inherits the host field's keyboardAppearance, including live changes.
    var fill: UIColor = UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(white: 0.267, alpha: 1) : .white
    } { didSet { backgroundColor = fill } }
    private static let pressed = UIColor { traits in
        UIColor(white: traits.userInterfaceStyle == .dark ? 0.42 : 0.74, alpha: 1)
    }
    private let primary: Bool

    init(primary: Bool = false) {
        self.primary = primary
        super.init(frame: .zero)
        backgroundColor = fill
        tintColor = .label
        layer.cornerRadius = primary ? 44 : 8
        layer.cornerCurve = primary ? .circular : .continuous
        if !primary { accessibilityTraits.insert(.keyboardKey) }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.borderWidth = !primary && traitCollection.accessibilityContrast == .high ? 1 : 0
        layer.borderColor = UIColor.label.cgColor
    }

    override var isHighlighted: Bool {
        didSet {
            if primary { alpha = isHighlighted ? 0.8 : 1 }
            else { backgroundColor = isHighlighted ? Self.pressed : fill }
        }
    }

    func icon(_ name: String, size: CGFloat = 19, label: String? = nil) {
        let config = UIImage.SymbolConfiguration(pointSize: size, weight: .medium)
        let image = UIImage(systemName: name, withConfiguration: config)
        setImage(image, for: .normal)
        setImage(image, for: .highlighted)
        accessibilityLabel = label
    }
}

/// Show the most recent samples nearest the button, mirrored around it.
private final class LevelView: UIView {
    private var levels = [Int](repeating: 0, count: 17)

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) { fatalError() }

    func add(_ rms: Float) {
        guard !isHidden else { return }
        let db = 20 * log10(max(rms, 1e-5))
        levels.removeLast()
        levels.insert(Int(min(max((db + 50) / 11, 0), 4).rounded()), at: 0)
        setNeedsDisplay()
    }

    func clear() {
        levels = .init(repeating: 0, count: levels.count)
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        UIColor.label.withAlphaComponent(traitCollection.accessibilityContrast == .high ? 1 : 0.72).setFill()
        for (i, level) in levels.enumerated() {
            let offset = CGFloat(64 + 6 * i)
            for x in [bounds.midX - offset, bounds.midX + offset] {
                for row in -level...level {
                    let y = bounds.midY + CGFloat(row * 6)
                    context.fillEllipse(in: CGRect(x: x - 1.5, y: y - 1.5, width: 3, height: 3))
                }
            }
        }
    }
}
