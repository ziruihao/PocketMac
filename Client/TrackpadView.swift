import PocketMacProtocol
import SwiftUI
import UIKit

/// Full-surface trackpad. Touches are classified into the gestures a Mac
/// trackpad already produces — move, click, right-click, drag, scroll,
/// pinch-zoom, swipe, four-finger pinch — and the host posts those system events.
final class TrackpadSurfaceView: UIView {
    var onEvent: ((InputEvent) -> Void)?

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
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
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
        deliver(interpreter.handle(contacts: contacts, time: CACurrentMediaTime(), cancelled: fullyCancelled))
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

struct TrackpadView: UIViewRepresentable {
    let onEvent: (InputEvent) -> Void

    func makeUIView(context: Context) -> TrackpadSurfaceView {
        let view = TrackpadSurfaceView()
        view.backgroundColor = .clear
        view.onEvent = onEvent
        return view
    }

    func updateUIView(_ view: TrackpadSurfaceView, context: Context) {
        view.onEvent = onEvent
    }

    static func dismantleUIView(_ uiView: TrackpadSurfaceView, coordinator: ()) {
        uiView.endGestures()
    }
}
