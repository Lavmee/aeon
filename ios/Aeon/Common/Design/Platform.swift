import AeonCore
import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// What the iPhone and the Mac do each their own way, under one name for the views both show.
extension View {
    /// A title in the middle of the navigation bar, small; a Mac's window has one kind of title.
    func inlineNavigationTitle() -> some View {
        #if os(iOS)
        navigationBarTitleDisplayMode(.inline)
        #else
        self
        #endif
    }

    /// A large title that shrinks into the bar as the page scrolls; on the Mac, the window's.
    func inlineLargeToolbarTitle() -> some View {
        #if os(iOS)
        toolbarTitleDisplayMode(.inlineLarge)
        #else
        self
        #endif
    }

    /// A key that does it on the Mac, as the design's cards have them: ↩ allows, ⌘⌫ denies, esc
    /// explains. The iPhone keeps its taps alone.
    func macShortcut(_ key: KeyEquivalent, modifiers: EventModifiers = []) -> some View {
        #if os(macOS)
        keyboardShortcut(key, modifiers: modifiers)
        #else
        self
        #endif
    }

    /// A path or a name, as typed: no capital letter put in, no word corrected.
    func typedAsIs() -> some View {
        #if os(iOS)
        textInputAutocapitalization(.never).autocorrectionDisabled()
        #else
        autocorrectionDisabled()
        #endif
    }

    /// A picture of the Mac's over everything, to look at closely: the whole screen on the
    /// iPhone, a sheet on the Mac. It pages through `pictures`, those it came with.
    func pictureViewer(_ key: Binding<PictureKey?>, among pictures: [PictureItem] = [], host: RemoteHost) -> some View {
        #if os(iOS)
        fullScreenCover(item: key) { PictureViewer(key: $0, host: host, among: pictures) }
        #else
        sheet(item: key) { PictureViewer(key: $0, host: host, among: pictures) }
        #endif
    }
}

/// The system's clipboard.
enum Pasteboard {
    static func copy(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}
