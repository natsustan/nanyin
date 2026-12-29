import NanyinKit
import SwiftUI

/// Instead of the library while another Nanyin uses Spotify: this one does
/// nothing there until the listener asks for it.
struct ElsewhereView: View {
    let seat: SpotifySeat
    let holder: SpotifySeat.Holder

    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: "hifispeaker.2.fill")
                .font(.system(size: 40))
                .foregroundStyle(Theme.secondaryText)
                .padding(.bottom, 16)
            Text(holder.name.map { "Nanyin is in use in \($0)" } ?? "Nanyin is in use elsewhere")
                .font(AquaFont.bold(16))
                .foregroundStyle(Theme.text)
                .padding(.bottom, 8)
            Text(explanation)
                .font(AquaFont.regular(12))
                .foregroundStyle(Theme.secondaryText)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 340)
                .padding(.bottom, 18)
            Button(seat.isTakingOver ? "One Moment…" : "Use It Here") {
                Task { await seat.takeOver() }
            }
            .buttonStyle(AquaPrimaryButtonStyle())
            .disabled(seat.isTakingOver)
            if let problem = seat.problem {
                Text(problem)
                    .font(AquaFont.regular(11.5))
                    .foregroundStyle(Theme.hex(0xF08B7D))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 340)
                    .padding(.top, 14)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.content)
    }

    private var explanation: String {
        holder.isNanyin
            ? "Only one of them can play at a time. Using it here quits \(holder.name ?? "the other one")."
            : "Only one of them can play at a time. Using it here stops the music there."
    }
}
