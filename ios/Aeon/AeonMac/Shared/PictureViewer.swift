import AeonCore
import SwiftUI

/// A picture of the Mac's in a sheet, at its own size up to the window's, with Close.
struct PictureViewer: View {
    let key: PictureKey
    let host: RemoteHost
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        PictureView(key: key, host: host, fill: false)
            .frame(minWidth: 480, maxWidth: 1200, minHeight: 320, maxHeight: 900)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
    }
}
