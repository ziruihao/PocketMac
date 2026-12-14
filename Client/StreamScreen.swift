import AVFoundation
import PocketMacProtocol
import SwiftUI
import UIKit

/// Portrait keeps the trackpad visible until the user requests the keyboard.
/// Landscape = plain desktop view where the whole screen is a trackpad, not laptop mode.
/// Orientation is inferred from the available size rather than a posture API,
/// so this also works if a hinge/posture API replaces the trigger later.
struct StreamScreen: View {
    @ObservedObject var session: ClientSession
    @State private var showKeyboard = false
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        GeometryReader { geo in
            let isLaptopMode = geo.size.height > geo.size.width
            let desktopSize = isLaptopMode ? CGSize(width: geo.size.width, height: geo.size.height / 2) : geo.size
            Group {
                if isLaptopMode {
                    VStack(spacing: 0) {
                        desktop(trackpadOverlay: false)
                            .frame(height: desktopSize.height)
                        LaptopDeck(session: session, showKeyboard: $showKeyboard)
                            .frame(height: geo.size.height / 2)
                            .zIndex(1)
                    }
                } else {
                    desktop(trackpadOverlay: true)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            // The Mac sizes its virtual display to exactly this area.
            .onChange(of: desktopSize, initial: true) { _, size in
                session.updateViewport(size: size, scale: displayScale)
            }
        }
        .background(Color.black)
        .ignoresSafeArea(.all, edges: .all)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        // Otherwise iOS holds back touches near screen edges to check for system swipes.
        .defersSystemGestures(on: .all)
    }

    private func desktop(trackpadOverlay: Bool) -> some View {
        ZStack(alignment: .topTrailing) {
            VideoDisplayView(renderer: session.renderer)
            if trackpadOverlay {
                TrackpadView(onEvent: session.send, disconnect: session.disconnect, overVideo: true)
            }
            if !trackpadOverlay && showKeyboard {
                // Dismiss locally without sending a Mac click.
                Button { showKeyboard = false } label: {
                    Color.clear.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss keyboard")
            }
        }
        .clipped()
    }
}

/// Field focus reveals dictation tools without taking over the trackpad.
private struct LaptopDeck: View {
    @ObservedObject var session: ClientSession
    @Binding var showKeyboard: Bool
    @State private var useInlineTrackpad = false
    @StateObject private var speech = Dictation()
    @Environment(\.scenePhase) private var scenePhase

    private var tools: TrackpadTools? {
        guard session.textInputFocused, session.textToolsAvailable else { return nil }
        let generation = session.textFocusGeneration
        return TrackpadTools(speech: speech, generation: generation, canClear: session.canClearText,
                             send: session.send) { text, submit in
            guard session.textInputFocused, session.textFocusGeneration == generation,
                  session.textToolsAvailable else { return }
            NativeTyping.dictation(text, generation: generation, submit: submit).forEach(session.send)
        }
    }

    private func openKeyboard() {
        speech.cancel()
        showKeyboard = true
    }

    private func trackpadEvent(_ event: InputEvent) {
        if case .mouseButton(_, true, _) = event, speech.phase != .idle { speech.cancel() }
        session.send(event)
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black
            if showKeyboard {
                NativeKeyboard(send: session.send, dismiss: { showKeyboard = false })
                    .id(session.textFocusGeneration)
            } else if useInlineTrackpad {
                TrackpadView(onEvent: trackpadEvent, disconnect: session.disconnect, tools: tools, message: speech.message)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background { TrackpadSheet() }
                Button(action: openKeyboard) {
                    Image(systemName: "keyboard")
                        .frame(width: 44, height: 44)
                        .background(.white.opacity(0.12), in: Circle())
                }
                .foregroundStyle(.white)
                .accessibilityLabel("Show keyboard")
                .padding(10)
            } else {
                TrackpadInput(send: trackpadEvent, disconnect: session.disconnect,
                              showKeyboard: openKeyboard,
                              unavailable: { useInlineTrackpad = true }, tools: tools, message: speech.message)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: session.textFocusGeneration) { _, _ in speech.cancel() }
        .onChange(of: session.textInputFocused) { _, focused in
            if !focused { speech.cancel(); showKeyboard = false }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background || (phase == .inactive && speech.phase == .listening) { speech.cancel() }
        }
        .onDisappear { speech.cancel(); showKeyboard = false }
    }
}

/// Match the dark keyboard over black. The upper corners belong to the
/// sheet, while the lower pair follows the device's display corners.
private struct TrackpadSheet: View {
    @Environment(\.displayScale) private var scale

    var body: some View {
        corners
            .fill(Color(white: 32.0 / 255.0))
            .overlay {
                corners.stroke(
                    LinearGradient(colors: [.white.opacity(0.13), .clear],
                                   startPoint: .top, endPoint: .center),
                    lineWidth: 6 / scale
                )
            }
            .clipShape(corners)
            .allowsHitTesting(false)
    }

    private var corners: AnyShape {
        if #available(iOS 26, *) {
            return AnyShape(ConcentricRectangle(topLeadingCorner: .fixed(28), topTrailingCorner: .fixed(28)))
        }
        return AnyShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
    }
}

struct VideoDisplayView: UIViewRepresentable {
    let renderer: VideoRenderer

    func makeUIView(context: Context) -> VideoLayerHostView {
        let view = VideoLayerHostView()
        view.backgroundColor = .black
        view.isUserInteractionEnabled = false
        view.host(renderer.displayLayer)
        return view
    }

    func updateUIView(_ view: VideoLayerHostView, context: Context) {
        view.host(renderer.displayLayer)
    }
}

/// Hosts the renderer's single display layer; re-parenting it when the layout
/// switches between portrait and landscape keeps the decoder state alive.
final class VideoLayerHostView: UIView {
    private weak var hostedLayer: CALayer?

    func host(_ layer: CALayer) {
        guard layer.superlayer !== self.layer else { return }
        layer.removeFromSuperlayer()
        self.layer.addSublayer(layer)
        hostedLayer = layer
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hostedLayer?.frame = bounds
        CATransaction.commit()
    }
}
