import PocketMacProtocol
import SwiftUI
import UIKit

/// Full-surface trackpad. Touches are classified into the gestures a Mac
/// trackpad already produces — move, click, right-click, drag, scroll,
/// pinch-zoom, swipe, four-finger pinch — and the host posts those system events.
final class TrackpadSurfaceView: UIView {
    var onEvent: ((InputEvent) -> Void)?
    var disconnect: (() -> Void)?

    lazy var disconnectButton = trackpadButton(symbol: "power", label: "Disconnect from Mac") { [weak self] in
        self?.disconnect?()
    }

    private var toolPanel: (UIView & UIContentView)?
    private let transcript = UILabel()

    func updateTools(_ tools: TrackpadTools?, message: String) {
        transcript.text = message
        transcript.isHidden = tools == nil || message.isEmpty
        guard let tools else {
            guard let panel = toolPanel else { return }
            toolPanel = nil
            panel.isUserInteractionEnabled = false
            UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.2) {
                panel.alpha = 0
                panel.transform = CGAffineTransform(translationX: 140, y: 0)
            } completion: { _ in panel.removeFromSuperview() }
            return
        }
        let config = UIHostingConfiguration { tools }.margins(.all, 0)
        if let toolPanel {
            toolPanel.configuration = config
            return
        }
        let panel = config.makeContentView()
        toolPanel = panel
        panel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(panel)
        let center = panel.centerYAnchor.constraint(equalTo: centerYAnchor)
        center.priority = .defaultHigh
        NSLayoutConstraint.activate([
            panel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            panel.widthAnchor.constraint(equalToConstant: 128),
            panel.heightAnchor.constraint(equalToConstant: 208),
            panel.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 56),
            center
        ])
        if !UIAccessibility.isReduceMotionEnabled {
            panel.alpha = 0
            panel.transform = CGAffineTransform(translationX: 145, y: 0)
            UIView.animate(springDuration: 0.44, bounce: 0.15) {
                panel.alpha = 1
                panel.transform = .identity
            }
        }
    }

    private var interpreter = TrackpadInterpreter()
    private var active: [UITouch: Int] = [:]
    private var nextID = 1
    private var lastContacts: [TrackpadContact] = []
    private var wake: DispatchWorkItem?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        isExclusiveTouch = true
        backgroundColor = .clear
        transcript.numberOfLines = 4
        transcript.font = .preferredFont(forTextStyle: .callout)
        transcript.textAlignment = .center
        transcript.textColor = .white
        transcript.lineBreakMode = .byTruncatingHead
        transcript.isHidden = true
        transcript.translatesAutoresizingMaskIntoConstraints = false
        addSubview(transcript)
        NSLayoutConstraint.activate([
            transcript.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 24),
            transcript.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -148),
            transcript.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        let power = disconnectButton
        addSubview(power)
        NSLayoutConstraint.activate([
            power.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            power.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 10)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        stopMomentum()
        for touch in touches where active[touch] == nil {
            active[touch] = nextID
            nextID += 1
        }
        ingest(removing: [], cancelled: false)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesMoved(touches, with: event)
        ingest(removing: [], cancelled: false)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        ingest(removing: touches, cancelled: false)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
        ingest(removing: touches, cancelled: true)
    }

    func endGestures() {
        wake?.cancel()
        wake = nil
        active.removeAll()
        lastContacts = []
        stopMomentum()
        deliver(interpreter.reset())
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil { endGestures() }
    }

    private func ingest(removing: Set<UITouch>, cancelled: Bool) {
        var contacts: [TrackpadContact] = []
        for (touch, id) in active where !removing.contains(touch) {
            let point = touch.location(in: self)
            contacts.append(TrackpadContact(id: id, x: Double(point.x), y: Double(point.y)))
        }
        for touch in removing { active.removeValue(forKey: touch) }
        lastContacts = contacts
        let fullyCancelled = cancelled && contacts.isEmpty
        let time = CACurrentMediaTime()
        let result = interpreter.handle(contacts: contacts, time: time, cancelled: fullyCancelled)
        deliver(result)
        for case let .scroll(dx, dy, phase) in result.events {
            if phase == .began || phase == .changed {
                momentum.sample(dx: dx, dy: dy, time: time)
            } else if phase == .ended, !cancelled, !removing.isEmpty {
                momentum.release(time: time)
                if momentum.running {
                    let link = CADisplayLink(target: self, selector: #selector(scrollFrame))
                    link.add(to: .main, forMode: .common)
                    displayLink = link
                }
            }
        }
    }

    private var momentum = ScrollMomentum()
    private var displayLink: CADisplayLink?

    @objc private func scrollFrame() {
        if let event = momentum.frame(time: CACurrentMediaTime()) { onEvent?(event) }
        if !momentum.running { stopMomentum() }
    }

    private func stopMomentum() {
        displayLink?.invalidate()
        displayLink = nil
        if let event = momentum.stop() { onEvent?(event) }
    }

    private func deliver(_ outcome: TrackpadOutcome) {
        var pressed = false
        var released = false
        for event in outcome.events {
            if case .mouseButton(.left, true, _) = event { pressed = true }
            if case .mouseButton(.left, false, _) = event { released = true }
            onEvent?(event)
        }
        if pressed, !released {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
        wake?.cancel()
        wake = nil
        guard let wakeAt = outcome.wakeAt else { return }
        let delay = max(0, wakeAt - CACurrentMediaTime())
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let outcome = self.interpreter.handle(contacts: self.lastContacts, time: CACurrentMediaTime())
            self.deliver(outcome)
        }
        wake = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }
}

private func trackpadButton(symbol: String, label: String, action: @escaping () -> Void) -> UIButton {
    let button = UIButton(type: .system)
    button.accessibilityLabel = label
    button.setImage(UIImage(systemName: symbol), for: .normal)
    button.tintColor = .white
    button.backgroundColor = UIColor.white.withAlphaComponent(0.12)
    button.layer.cornerRadius = 22
    button.addAction(UIAction { _ in action() }, for: .touchUpInside)
    button.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
        button.widthAnchor.constraint(equalToConstant: 44),
        button.heightAnchor.constraint(equalToConstant: 44)
    ])
    return button
}

struct TrackpadView: UIViewRepresentable {
    let onEvent: (InputEvent) -> Void
    let disconnect: () -> Void
    var overVideo = false
    var tools: TrackpadTools? = nil
    var message: String = ""

    func makeUIView(context: Context) -> TrackpadSurfaceView {
        let view = TrackpadSurfaceView()
        if overVideo {
            view.disconnectButton.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        }
        return view
    }

    func updateUIView(_ view: TrackpadSurfaceView, context: Context) {
        view.onEvent = onEvent
        view.disconnect = disconnect
        view.updateTools(tools, message: message)
    }

    static func dismantleUIView(_ uiView: TrackpadSurfaceView, coordinator: ()) {
        uiView.endGestures()
    }
}

/// Present the trackpad in the keyboard slot, without accepting local edits.
struct TrackpadInput: UIViewRepresentable {
    let send: (InputEvent) -> Void
    let disconnect: () -> Void
    let showKeyboard: () -> Void
    let unavailable: () -> Void
    let tools: TrackpadTools?
    let message: String

    func makeUIView(context: Context) -> TrackpadResponder { TrackpadResponder() }

    func updateUIView(_ view: TrackpadResponder, context: Context) {
        view.surface.onEvent = send
        view.surface.disconnect = disconnect
        view.surface.updateTools(tools, message: message)
        view.showKeyboard = showKeyboard
        view.unavailable = unavailable
    }

    static func dismantleUIView(_ view: TrackpadResponder, coordinator: ()) {
        view.surface.endGestures()
        view.surface.onEvent = nil
        view.surface.disconnect = nil
        view.showKeyboard = nil
        view.unavailable = nil
        view.resignFirstResponder()
    }
}

final class TrackpadResponder: UITextField {
    let surface = TrackpadSurfaceView()
    var unavailable: (() -> Void)?
    var showKeyboard: (() -> Void)?
    private let panel = UIInputView(frame: .zero, inputViewStyle: .keyboard)
    private lazy var height = panel.heightAnchor.constraint(equalToConstant: 1)

    override init(frame: CGRect) {
        super.init(frame: frame)
        inputView = panel
        keyboardAppearance = .dark
        tintColor = .clear
        isAccessibilityElement = false
        autocorrectionType = .no
        panel.allowsSelfSizing = true
        panel.overrideUserInterfaceStyle = .dark
        height.priority = .required - 1
        height.isActive = true
        surface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        panel.addSubview(surface)

        let button = trackpadButton(symbol: "keyboard", label: "Show keyboard") { [weak self] in
            self?.showKeyboard?()
        }
        panel.addSubview(button)
        NSLayoutConstraint.activate([
            button.topAnchor.constraint(equalTo: panel.topAnchor, constant: 10),
            button.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -10)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func insertText(_ text: String) {}

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.height > 0 else { return }
        height.constant = bounds.height
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, window != nil, showKeyboard != nil else { return }
            height.constant = bounds.height
            panel.frame = bounds
            guard becomeFirstResponder() else {
                unavailable?()
                return
            }
            reloadInputViews()
            // A hardware keyboard or system policy can suppress the panel
            // even when the field successfully becomes first responder.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, window != nil, panel.window == nil else { return }
                unavailable?()
            }
        }
    }
}
