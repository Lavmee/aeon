import SwiftUI

struct ErrorBanner: View {
    let message: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.danger)
                .accessibilityHidden(true)
            Text(message)
                .textStyle(.callout)
                .foregroundStyle(.errorInk)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Скрыть", systemImage: "xmark", action: onDismiss)
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .foregroundStyle(.inkMuted)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(.rect)
        }
        .padding(12)
        // Solid: it lies over the chat's words, which would show through a tint alone.
        .background {
            let shape = RoundedRectangle(cornerRadius: Radius.tile, style: .continuous)
            shape.fill(Color.chatPage)
                .overlay(shape.fill(Color.dangerSoft))
                .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
        }
        .padding(.horizontal)
    }
}
