import SwiftUI

/// The graphite bar with the buttons of a sheet.
struct SheetFooter<Buttons: View>: View {
    @ViewBuilder let buttons: Buttons

    var body: some View {
        HStack(spacing: 8) {
            Spacer()
            buttons.buttonStyle(TexturedButtonStyle())
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(Theme.graphite)
        .hairline(.top, Theme.graphiteEdge)
    }
}
