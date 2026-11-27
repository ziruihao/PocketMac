import AVFoundation
import PocketMacProtocol
import SwiftUI
import UIKit

/// Portrait = laptop mode (desktop on top, keyboard + trackpad below).
/// Landscape = plain desktop view where the whole screen is a trackpad.
/// Orientation is inferred from the available size rather than a posture API,
/// so this also works if a hinge/posture API replaces the trigger later.
struct StreamScreen: View {
    @ObservedObject var session: ClientSession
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
                        LaptopDeck(send: session.send)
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
        .ignoresSafeArea(.container, edges: .all)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        // Otherwise iOS holds back touches near screen edges to check for system swipes.
        .defersSystemGestures(on: .all)
    }

    private func desktop(trackpadOverlay: Bool) -> some View {
        ZStack(alignment: .topTrailing) {
            VideoDisplayView(renderer: session.renderer)
            if trackpadOverlay {
                TrackpadView(onEvent: session.send)
            }
            SessionBadge(session: session)
                .padding(8)
        }
        .clipped()
    }
}

/// Bottom half in laptop mode: keyboard above a trackpad, like a MacBook deck.
private struct LaptopDeck: View {
    let send: (InputEvent) -> Void

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 8) {
                KeyboardView(send: send)
                    .padding(.horizontal, 4)
                    .frame(height: geo.size.height * 0.62)
                    .zIndex(1) // key popups draw above the desktop and trackpad
                TrackpadView(onEvent: send)
                    .background(
                        RoundedRectangle(cornerRadius: 12)
                            .fill(Color(white: 0.16))
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal, geo.size.width * 0.18)
                    .padding(.bottom, 8)
            }
            .padding(.top, 8)
        }
        .background(Color(white: 0.08))
    }
}

private struct SessionBadge: View {
    @ObservedObject var session: ClientSession
    @State private var expanded = false

    var body: some View {
        HStack(spacing: 6) {
            if expanded {
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.statsText)
                    Text(session.connectionText)
                        .foregroundStyle(.white.opacity(0.7))
                }
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.white)
                Button("Disconnect") { session.disconnect() }
                    .font(.system(size: 12, weight: .semibold))
            }
            Button {
                expanded.toggle()
            } label: {
                Image(systemName: expanded ? "xmark.circle.fill" : "ellipsis.circle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(.white.opacity(0.8))
            }
        }
        .padding(6)
        .background(.black.opacity(expanded ? 0.6 : 0.25), in: Capsule())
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
