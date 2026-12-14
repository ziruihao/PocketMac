import PocketMacProtocol
import SwiftUI
import UIKit

/// On-screen Mac keyboard. Modifier keys latch: tap ⌘ then C sends ⌘C and
/// releases ⌘. Tap a latched modifier again to release it without typing.
/// Caps lock toggles. Key codes assume an ANSI (US) layout on the Mac.
struct KeyboardView: UIViewRepresentable {
    let send: (InputEvent) -> Void
    var onSwipeUp: () -> Void = {}

    func makeUIView(context: Context) -> KeyboardSurfaceView {
        let view = KeyboardSurfaceView()
        view.onEvent = send
        view.onSwipeUp = onSwipeUp
        return view
    }

    func updateUIView(_ view: KeyboardSurfaceView, context: Context) {
        view.onEvent = send
        view.onSwipeUp = onSwipeUp
    }

    static func dismantleUIView(_ uiView: KeyboardSurfaceView, coordinator: ()) {
        uiView.endInteraction()
    }
}

/// One multi-touch view for the whole keyboard. Raw `touchesBegan` gives the
/// key-down on first contact for every finger independently, which per-key
/// SwiftUI gestures cannot do: they recognize exclusively and drop or delay
/// a second finger landing while the first is still down.
final class KeyboardSurfaceView: UIView {
    var onEvent: ((InputEvent) -> Void)?

    private let spacing: CGFloat = 4
    private let specs: [String: KeySpec]
    private var keyViews: [String: KeyCapView] = [:]
    private var popups: [String: KeyPopupView] = [:]
    private var geometry: KeyboardGeometry?
    private var pressedKeyByTouch: [UITouch: String] = [:]
    private var originByTouch: [UITouch: CGPoint] = [:]
    private var didSwipeUp = false
    var onSwipeUp: (() -> Void)?
    private var latched: ModifierFlags = []
    private var capsLock = false
    private let haptics = UIImpactFeedbackGenerator(style: .light)

    override init(frame: CGRect) {
        specs = Dictionary(uniqueKeysWithValues: KeyboardLayout.laptop.flatMap { $0 }.map { ($0.id, $0) })
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        isExclusiveTouch = false
        clipsToBounds = false
        backgroundColor = .clear
        for key in specs.values {
            let view = KeyCapView(isCharacterKey: key.isCharacterKey)
            keyViews[key.id] = view
            addSubview(view)
        }
        refreshKeys()
        haptics.prepare()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let geometry = KeyboardGeometry(
            width: Double(bounds.width), height: Double(bounds.height), spacing: Double(spacing)
        )
        self.geometry = geometry
        for (r, row) in geometry.rows.enumerated() {
            for (c, key) in row.enumerated() {
                // bounds/center rather than frame: a pressed key may be mid scale transform.
                let rect = CGRect(geometry.frames[r][c])
                keyViews[key.id]?.bounds = CGRect(origin: .zero, size: rect.size)
                keyViews[key.id]?.center = CGPoint(x: rect.midX, y: rect.midY)
            }
        }
    }

    // MARK: - Touches

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            let point = touch.location(in: self)
            originByTouch[touch] = point
            guard let key = geometry?.key(atX: Double(point.x), y: Double(point.y)) else { continue }
            // Fast double letters can land before the previous touch on the same key lifts.
            if let previous = pressedKeyByTouch.first(where: { $0.value == key.id })?.key {
                release(touch: previous)
            }
            pressedKeyByTouch[touch] = key.id
            press(key)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        // A key stays bound to the touch that pressed it, like a physical key.
        guard !didSwipeUp else { return }
        for touch in touches {
            guard let origin = originByTouch[touch] else { continue }
            let point = touch.location(in: self)
            let dx = Double(point.x - origin.x)
            let dy = Double(point.y - origin.y)
            guard KeyboardDismissGesture.isSwipeUp(dx: dx, dy: dy) else { continue }
            didSwipeUp = true
            endInteraction()
            onSwipeUp?()
            return
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        touches.forEach { originByTouch[$0] = nil }
        if !didSwipeUp { touches.forEach(release(touch:)) }
        if originByTouch.isEmpty { didSwipeUp = false }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        touches.forEach { originByTouch[$0] = nil }
        if !didSwipeUp { touches.forEach(release(touch:)) }
        if originByTouch.isEmpty { didSwipeUp = false }
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil { endInteraction() }
    }

    /// Releases anything still down when the keyboard is swapped out for the trackpad.
    func endInteraction() {
        for touch in Array(pressedKeyByTouch.keys) {
            release(touch: touch)
        }
        releaseLatchedModifiers()
        if capsLock, let key = specs.values.first(where: { $0.modifier == .capsLock }) {
            capsLock = false
            onEvent?(.key(code: key.code, isDown: false, modifiers: currentModifiers))
            refreshKeys()
        }
    }

    // MARK: - Key semantics

    private var currentModifiers: ModifierFlags {
        capsLock ? latched.union(.capsLock) : latched
    }

    private func press(_ key: KeySpec) {
        haptics.impactOccurred(intensity: 0.7)
        haptics.prepare()
        keyViews[key.id]?.setPressed(true)
        if key.isCharacterKey { showPopup(for: key) }

        if let modifier = key.modifier {
            if modifier == .capsLock {
                capsLock.toggle()
                onEvent?(.key(code: key.code, isDown: capsLock, modifiers: currentModifiers))
            } else if latched.contains(modifier) {
                latched.remove(modifier)
                onEvent?(.key(code: key.code, isDown: false, modifiers: currentModifiers))
            } else {
                latched.insert(modifier)
                onEvent?(.key(code: key.code, isDown: true, modifiers: currentModifiers))
            }
            refreshKeys()
            return
        }
        onEvent?(.key(code: key.code, isDown: true, modifiers: currentModifiers))
    }

    private func release(touch: UITouch) {
        guard let id = pressedKeyByTouch.removeValue(forKey: touch), let key = specs[id] else { return }
        keyViews[id]?.setPressed(false)
        popups[id]?.isHidden = true

        guard key.modifier == nil else { return }
        onEvent?(.key(code: key.code, isDown: false, modifiers: currentModifiers))
        // Keep latched modifiers while other keys are still held (⌘ + fast C, V).
        let otherKeyHeld = pressedKeyByTouch.values.contains { specs[$0]?.modifier == nil }
        if !otherKeyHeld { releaseLatchedModifiers() }
    }

    private func releaseLatchedModifiers() {
        guard !latched.isEmpty else { return }
        for key in specs.values {
            guard let modifier = key.modifier, modifier != .capsLock, latched.contains(modifier) else { continue }
            latched.remove(modifier)
            onEvent?(.key(code: key.code, isDown: false, modifiers: currentModifiers))
        }
        refreshKeys()
    }

    private func refreshKeys() {
        let shifted = latched.contains(.shift) || capsLock
        for (id, view) in keyViews {
            guard let key = specs[id] else { continue }
            let active: Bool
            switch key.modifier {
            case .some(.capsLock): active = capsLock
            case let .some(modifier): active = latched.contains(modifier)
            case .none: active = false
            }
            view.configure(label: key.displayLabel(shift: shifted), isLatched: active)
        }
    }

    // MARK: - Popup preview

    private func showPopup(for key: KeySpec) {
        guard let geometry, let keyFrame = geometry.frame(forKeyID: key.id) else { return }
        let popup = popups[key.id] ?? {
            let view = KeyPopupView()
            popups[key.id] = view
            addSubview(view)
            return view
        }()
        popup.show(
            label: key.displayLabel(shift: latched.contains(.shift) || capsLock),
            keyFrame: CGRect(keyFrame),
            containerWidth: bounds.width
        )
        bringSubviewToFront(popup)
    }
}

private extension CGRect {
    init(_ rect: KeyRect) {
        self.init(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
    }
}

// MARK: - Key cap

final class KeyCapView: UIView {
    private static let normalColor = UIColor(white: 0.24, alpha: 1)
    private static let pressedColor = UIColor(white: 0.46, alpha: 1)
    private static let latchedColor = UIColor.white

    private let label = UILabel()
    private let isCharacterKey: Bool
    private var isPressed = false
    private var isLatched = false

    init(isCharacterKey: Bool) {
        self.isCharacterKey = isCharacterKey
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        layer.cornerRadius = 5
        layer.cornerCurve = .continuous
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.5
        layer.shadowRadius = 0
        layer.shadowOffset = CGSize(width: 0, height: 1)
        label.font = .systemFont(ofSize: isCharacterKey ? 17 : 14, weight: isCharacterKey ? .regular : .medium)
        label.textAlignment = .center
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.5
        addSubview(label)
        applyAppearance()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = bounds.insetBy(dx: 2, dy: 2)
        layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: layer.cornerRadius).cgPath
    }

    func configure(label text: String, isLatched: Bool) {
        if label.text != text { label.text = text }
        guard isLatched != self.isLatched else { return }
        self.isLatched = isLatched
        applyAppearance()
    }

    /// Press is applied with no animation so it shows on the same frame as
    /// the touch; release eases back like the system keyboard.
    func setPressed(_ pressed: Bool) {
        guard pressed != isPressed else { return }
        isPressed = pressed
        if pressed {
            layer.removeAllAnimations()
            applyAppearance()
        } else {
            UIView.animate(withDuration: 0.12, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.applyAppearance()
            }
        }
    }

    private func applyAppearance() {
        backgroundColor = isLatched ? Self.latchedColor : (isPressed ? Self.pressedColor : Self.normalColor)
        label.textColor = isLatched ? .black : .white
        // Character keys are covered by their popup, so only named keys shrink.
        transform = isPressed && !isCharacterKey ? CGAffineTransform(scaleX: 0.92, y: 0.92) : .identity
    }
}

// MARK: - Popup

/// iOS-style key preview: an enlarged bubble above the key joined to it by a
/// neck, drawn as one shape so it reads as the key growing upward.
final class KeyPopupView: UIView {
    private let shape = CAShapeLayer()
    private let label = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        shape.fillColor = UIColor(white: 0.46, alpha: 1).cgColor
        shape.shadowColor = UIColor.black.cgColor
        shape.shadowOpacity = 0.45
        shape.shadowRadius = 4
        shape.shadowOffset = CGSize(width: 0, height: 2)
        layer.addSublayer(shape)
        label.textAlignment = .center
        label.textColor = .white
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.5
        addSubview(label)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func show(label text: String, keyFrame key: CGRect, containerWidth: CGFloat) {
        let bubbleWidth = max(key.width * 1.5, key.width + 14)
        let bubbleHeight = key.height * 1.15
        let neckHeight = key.height
        let popupX = min(max(key.midX - bubbleWidth / 2, 0), max(containerWidth - bubbleWidth, 0))
        let frame = CGRect(x: popupX, y: key.minY - bubbleHeight, width: bubbleWidth, height: bubbleHeight + neckHeight)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        self.frame = frame
        let path = Self.path(
            size: frame.size,
            bubbleHeight: bubbleHeight,
            keyLeft: key.minX - popupX,
            keyRight: key.maxX - popupX
        )
        shape.path = path
        shape.shadowPath = path
        label.text = text
        label.font = .systemFont(ofSize: min(bubbleHeight * 0.6, 34), weight: .regular)
        label.frame = CGRect(x: 4, y: 0, width: bubbleWidth - 8, height: bubbleHeight)
        isHidden = false
        CATransaction.commit()
    }

    private static func path(size: CGSize, bubbleHeight: CGFloat, keyLeft: CGFloat, keyRight: CGFloat) -> CGPath {
        let w = size.width
        let h = size.height
        let r: CGFloat = 8
        let rk: CGFloat = 5
        let neckTop = bubbleHeight + (h - bubbleHeight) * 0.3

        let p = UIBezierPath()
        p.move(to: CGPoint(x: 0, y: r))
        p.addArc(withCenter: CGPoint(x: r, y: r), radius: r, startAngle: .pi, endAngle: .pi * 1.5, clockwise: true)
        p.addLine(to: CGPoint(x: w - r, y: 0))
        p.addArc(withCenter: CGPoint(x: w - r, y: r), radius: r, startAngle: .pi * 1.5, endAngle: 0, clockwise: true)
        p.addLine(to: CGPoint(x: w, y: bubbleHeight - r))
        p.addCurve(
            to: CGPoint(x: keyRight, y: neckTop),
            controlPoint1: CGPoint(x: w, y: bubbleHeight),
            controlPoint2: CGPoint(x: keyRight, y: bubbleHeight)
        )
        p.addLine(to: CGPoint(x: keyRight, y: h - rk))
        p.addArc(withCenter: CGPoint(x: keyRight - rk, y: h - rk), radius: rk, startAngle: 0, endAngle: .pi / 2, clockwise: true)
        p.addLine(to: CGPoint(x: keyLeft + rk, y: h))
        p.addArc(withCenter: CGPoint(x: keyLeft + rk, y: h - rk), radius: rk, startAngle: .pi / 2, endAngle: .pi, clockwise: true)
        p.addLine(to: CGPoint(x: keyLeft, y: neckTop))
        p.addCurve(
            to: CGPoint(x: 0, y: bubbleHeight - r),
            controlPoint1: CGPoint(x: keyLeft, y: bubbleHeight),
            controlPoint2: CGPoint(x: 0, y: bubbleHeight)
        )
        p.close()
        return p.cgPath
    }
}
