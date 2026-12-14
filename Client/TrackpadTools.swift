import PocketMacProtocol
import SwiftUI

/// Mounted inside the same UIKit input view as the trackpad, so the buttons
/// receive touches before the gesture interpreter does.
struct TrackpadTools: View {
    @ObservedObject var speech: Dictation
    let generation: UInt32
    let canClear: Bool
    let send: (InputEvent) -> Void
    let commit: (String, Bool) -> Void

    var body: some View {
        VStack(spacing: 10) {
            Button {
                if speech.phase == .idle { speech.start(completion: commit) }
                else { speech.finish(submit: false) }
            } label: {
                Group {
                    switch speech.phase {
                    case .authorizing, .finishing: ProgressView().tint(.white)
                    case .listening: Image(systemName: "stop.fill")
                    case .idle: Image(systemName: "mic.fill")
                    }
                }
                .font(.system(size: 25, weight: .medium))
                .frame(width: 60, height: 60)
                .contentTransition(.symbolEffect(.replace))
            }
            .tint(speech.phase == .listening ? .red : .blue)
            .buttonBorderShape(.circle)
            .toolStyle(primary: true)
            .disabled(speech.phase == .authorizing || speech.phase == .finishing)
            .accessibilityLabel(speech.phase == .listening ? "Stop and insert dictation" : "Dictate")

            HStack(spacing: 8) {
                Button {
                    if speech.phase != .idle { speech.cancel() }
                    else { send(.clearRecentText(generation: generation)) }
                } label: {
                    Image(systemName: "delete.left").frame(width: 44, height: 44)
                }
                .disabled(speech.phase == .idle && !canClear)
                .accessibilityLabel(speech.phase == .idle ? "Clear recent text" : "Cancel dictation")
                Button {
                    if speech.phase == .listening { speech.finish(submit: true) }
                    else { NativeTyping.press(MacKeyCode.returnKey).forEach(send) }
                } label: {
                    Image(systemName: "return").frame(width: 44, height: 44)
                }
                .disabled(speech.phase == .authorizing || speech.phase == .finishing)
                .accessibilityLabel(speech.phase == .listening ? "Finish dictation and press Enter" : "Enter")
            }
            .buttonBorderShape(.circle)
            .toolStyle(primary: false)

            HStack(spacing: 8) {
                Button {
                    NativeTyping.press(MacKeyCode.c, modifiers: .command).forEach(send)
                } label: {
                    Image(systemName: "doc.on.doc").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Copy")
                Button {
                    NativeTyping.press(MacKeyCode.v, modifiers: .command).forEach(send)
                } label: {
                    Image(systemName: "doc.on.clipboard").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Paste")
            }
            .buttonBorderShape(.circle)
            .toolStyle(primary: false)
        }
        .font(.system(size: 18, weight: .medium))
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }
}

private extension View {
    @ViewBuilder func toolStyle(primary: Bool) -> some View {
        if #available(iOS 26, *) {
            if primary { buttonStyle(.glassProminent) }
            else { buttonStyle(.glass) }
        } else {
            if primary { buttonStyle(.borderedProminent) }
            else { buttonStyle(.bordered) }
        }
    }
}
