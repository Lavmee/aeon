import SwiftUI

struct NoticeView: View {
    let notice: Notice

    var body: some View {
        Text(notice.text)
            .textStyle(.footnote, weight: .medium)
            .foregroundStyle(.inkMuted)
            .multilineTextAlignment(.center)
            .lineLimit(2)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
    }
}
