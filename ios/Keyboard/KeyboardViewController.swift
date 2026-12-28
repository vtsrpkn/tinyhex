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
    private var repeatTimer: Timer?

    private let status = UILabel()
    private let talk = UIButton(configuration: .filled())
    private let cancelKey = UIButton(configuration: .gray())
    private let level = LevelView()
    private let globe = UIButton(configuration: .gray())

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

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        visible = true
        if hasFullAccess { mic.attach(to: view) }
        globe.isHidden = !needsInputModeSwitchKey
        show()
        #if targetEnvironment(simulator)
        // scripts/ios.sh --test: dictate the whole recording without a finger.
        mic.onReplayed = { [weak self] in self?.tapTalk() }
        if mic.hasReplay { DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.tapTalk() } }
        #endif
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        visible = false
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

    @objc private func tapTalk() {
        switch phase {
        case .idle:
            guard allowed else { return }
            if let text = held {
                held = nil
                insert(text)
                return show()
            }
            note = ""
            level.clear()
            phase = .starting
            Self.dictation.begin { [weak self] failure in
                switch failure {
                case .memory(let free): self?.fail("iOS left the keyboard only \(free) MB. Close some apps and try again.")
                case .model(let why): self?.fail("The model did not load: \(why)")
                }
            }
            mic.start()
        case .recording:
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            phase = .working
            mic.stop { [weak self] in self?.finish(note: "") }
        case .starting, .working: break
        }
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
        let busy = phase == .recording || phase == .starting
        var c = talk.configuration ?? .filled()
        c.baseBackgroundColor = phase == .recording ? .systemRed : .label
        c.baseForegroundColor = phase == .recording ? .white : .systemBackground
        c.showsActivityIndicator = phase == .working || phase == .starting
        let icon = phase == .recording ? "stop.fill" : held != nil ? "text.insert" : "mic.fill"
        c.image = UIImage(systemName: icon, withConfiguration: UIImage.SymbolConfiguration(pointSize: 30, weight: .medium))
        talk.configuration = c
        talk.isEnabled = allowed && phase != .working && phase != .starting
        talk.accessibilityLabel = phase == .recording ? "Stop" : held != nil ? "Insert last dictation" : "Dictate"
        cancelKey.isHidden = !busy
        level.isHidden = phase != .recording
        status.isHidden = phase == .recording
        status.text = switch phase {
        case .starting: "Starting…"
        case .working: "Transcribing…"
        case .recording: ""
        case .idle:
            if !allowed { "Turn on Allow Full Access: Settings › General › Keyboard › Keyboards › tinyhex" }
            else if held != nil { "Your last dictation is ready. Tap to insert it." }
            else { note.isEmpty ? "Tap and speak" : note }
        }
    }

    private func key(_ button: UIButton, _ symbol: String, _ label: String, _ action: Selector, on event: UIControl.Event = .touchUpInside) {
        button.configuration?.image = UIImage(systemName: symbol)
        button.configuration?.baseForegroundColor = .label
        button.configuration?.cornerStyle = .large
        button.accessibilityLabel = label
        button.addTarget(self, action: action, for: event)
    }

    private func layout() {
        status.font = .preferredFont(forTextStyle: .subheadline)
        status.textColor = .secondaryLabel
        status.textAlignment = .center
        status.numberOfLines = 2
        status.accessibilityIdentifier = "status"
        talk.configuration?.cornerStyle = .capsule
        talk.addTarget(self, action: #selector(tapTalk), for: .touchUpInside)

        let spaceKey = UIButton(configuration: .gray()), enterKey = UIButton(configuration: .gray()), deleteKey = UIButton(configuration: .gray())
        key(globe, "globe", "Next keyboard", #selector(handleInputModeList(from:with:)), on: .allTouchEvents)
        key(spaceKey, "space", "Space", #selector(space))
        key(enterKey, "return", "Return", #selector(enter))
        key(deleteKey, "delete.left", "Delete", #selector(deleteDown), on: .touchDown)
        deleteKey.addTarget(self, action: #selector(deleteUp), for: [.touchUpInside, .touchUpOutside, .touchCancel])
        key(cancelKey, "xmark", "Cancel", #selector(cancel))
        cancelKey.configuration?.cornerStyle = .capsule

        let row = UIStackView(arrangedSubviews: [globe, spaceKey, enterKey, deleteKey])
        row.spacing = 6
        for v in [status, level, talk, cancelKey, row] {
            v.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(v)
        }
        let height = view.heightAnchor.constraint(equalToConstant: 252)
        height.priority = .init(999)
        let g = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            height,
            status.topAnchor.constraint(equalTo: g.topAnchor, constant: 12),
            status.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 20),
            status.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -20),
            status.heightAnchor.constraint(equalToConstant: 40),
            level.centerXAnchor.constraint(equalTo: g.centerXAnchor),
            level.centerYAnchor.constraint(equalTo: status.centerYAnchor),
            level.widthAnchor.constraint(equalToConstant: 220),
            level.heightAnchor.constraint(equalToConstant: 32),
            talk.centerXAnchor.constraint(equalTo: g.centerXAnchor),
            talk.topAnchor.constraint(equalTo: status.bottomAnchor, constant: 12),
            talk.widthAnchor.constraint(equalToConstant: 168),
            talk.bottomAnchor.constraint(equalTo: row.topAnchor, constant: -16),
            cancelKey.leadingAnchor.constraint(equalTo: talk.trailingAnchor, constant: 20),
            cancelKey.centerYAnchor.constraint(equalTo: talk.centerYAnchor),
            cancelKey.widthAnchor.constraint(equalToConstant: 48),
            cancelKey.heightAnchor.constraint(equalToConstant: 48),
            row.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 6),
            row.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -6),
            row.bottomAnchor.constraint(equalTo: g.bottomAnchor, constant: -6),
            row.heightAnchor.constraint(equalToConstant: 46),
            globe.widthAnchor.constraint(equalToConstant: 52),
            enterKey.widthAnchor.constraint(equalToConstant: 72),
            deleteKey.widthAnchor.constraint(equalToConstant: 72),
        ])
    }
}

/// The last two seconds of loudness as bars.
private final class LevelView: UIView {
    private var bars = [CGFloat](repeating: 0, count: 32)

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        isAccessibilityElement = false
    }

    required init?(coder: NSCoder) { fatalError() }

    func add(_ rms: Float) {
        // -55 dB is a quiet room, -15 dB is loud speech.
        let db = 20 * log10(max(rms, 1e-5))
        bars.removeFirst()
        bars.append(CGFloat(min(max((db + 55) / 40, 0), 1)))
        setNeedsDisplay()
    }

    func clear() {
        bars = .init(repeating: 0, count: bars.count)
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        UIColor.systemRed.setFill()
        let step = bounds.width / CGFloat(bars.count)
        for (i, v) in bars.enumerated() {
            let h = max(3, v * bounds.height)
            UIBezierPath(roundedRect: CGRect(x: CGFloat(i) * step, y: (bounds.height - h) / 2, width: step - 3, height: h), cornerRadius: 1.5).fill()
        }
    }
}
