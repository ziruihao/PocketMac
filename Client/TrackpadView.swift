import PocketMacProtocol
import SwiftUI
import UIKit

/// Touch surface that behaves like a Mac trackpad:
/// - one-finger drag moves the pointer (with acceleration)
/// - tap clicks, a quick second tap double-clicks
/// - two-finger tap right-clicks
/// - two-finger drag scrolls (natural direction)
/// - press-and-hold then drag performs a click-drag
final class TrackpadSurfaceView: UIView, UIGestureRecognizerDelegate {
    var onEvent: ((InputEvent) -> Void)?
    var pointerScale: Double = 1.6

    private let acceleration = PointerAcceleration()
    private var lastPanTimestamp: TimeInterval = 0
    private var lastDragLocation: CGPoint = .zero
    private var lastClickTime: TimeInterval = 0
    private var clickCount: UInt8 = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        setUpGestures()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private func setUpGestures() {
        let move = UIPanGestureRecognizer(target: self, action: #selector(handleMove(_:)))
        move.minimumNumberOfTouches = 1
        move.maximumNumberOfTouches = 1

        let scroll = UIPanGestureRecognizer(target: self, action: #selector(handleScroll(_:)))
        scroll.minimumNumberOfTouches = 2
        scroll.maximumNumberOfTouches = 2

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.numberOfTouchesRequired = 1

        let rightTap = UITapGestureRecognizer(target: self, action: #selector(handleRightTap(_:)))
        rightTap.numberOfTouchesRequired = 2

        let drag = UILongPressGestureRecognizer(target: self, action: #selector(handleDrag(_:)))
        drag.minimumPressDuration = 0.3
        drag.allowableMovement = 8

        [move, scroll, tap, rightTap, drag].forEach(addGestureRecognizer)
    }

    @objc private func handleMove(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began:
            lastPanTimestamp = CACurrentMediaTime()
            gesture.setTranslation(.zero, in: self)
        case .changed:
            let now = CACurrentMediaTime()
            let t = gesture.translation(in: self)
            gesture.setTranslation(.zero, in: self)
            let accelerated = acceleration.apply(dx: t.x, dy: t.y, elapsedSeconds: now - lastPanTimestamp)
            lastPanTimestamp = now
            onEvent?(.mouseMove(dx: Float(accelerated.dx * pointerScale), dy: Float(accelerated.dy * pointerScale)))
        default:
            break
        }
    }

    @objc private func handleScroll(_ gesture: UIPanGestureRecognizer) {
        let t = gesture.translation(in: self)
        gesture.setTranslation(.zero, in: self)
        let phase: PocketMacProtocol.ScrollPhase
        switch gesture.state {
        case .began: phase = .began
        case .changed: phase = .changed
        case .ended, .cancelled, .failed: phase = .ended
        default: return
        }
        onEvent?(.scroll(dx: Float(t.x * 2), dy: Float(t.y * 2), phase: phase))
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended else { return }
        let now = CACurrentMediaTime()
        clickCount = (now - lastClickTime < 0.35 && clickCount < 3) ? clickCount + 1 : 1
        lastClickTime = now
        onEvent?(.mouseButton(.left, isDown: true, clickCount: clickCount))
        onEvent?(.mouseButton(.left, isDown: false, clickCount: clickCount))
    }

    @objc private func handleRightTap(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended else { return }
        onEvent?(.mouseButton(.right, isDown: true, clickCount: 1))
        onEvent?(.mouseButton(.right, isDown: false, clickCount: 1))
    }

    @objc private func handleDrag(_ gesture: UILongPressGestureRecognizer) {
        let location = gesture.location(in: self)
        switch gesture.state {
        case .began:
            lastDragLocation = location
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            onEvent?(.mouseButton(.left, isDown: true, clickCount: 1))
        case .changed:
            let dx = (location.x - lastDragLocation.x) * pointerScale
            let dy = (location.y - lastDragLocation.y) * pointerScale
            lastDragLocation = location
            onEvent?(.mouseMove(dx: Float(dx), dy: Float(dy)))
        case .ended, .cancelled, .failed:
            onEvent?(.mouseButton(.left, isDown: false, clickCount: 1))
        default:
            break
        }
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
}
