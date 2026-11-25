import SwiftUI

/// The open chat over the list of sessions, as in NewChat and ChatGPT: a sideways drag or the menu
/// button moves the chat aside, and a tap on what is left of it, or a drag back, brings it back.
/// The keyboard goes down as the list opens.
///
/// The drag lives in an object only the two sliding layers read: while it moves, the list and the
/// chat are moved, not drawn again.
struct SessionDrawer: View {
    @Binding var chat: OpenChat
    @State private var drawer = DrawerState()

    var body: some View {
        GeometryReader { screen in
            let width = screen.size.width * 0.75
            ZStack(alignment: .leading) {
                DrawerList(drawer: drawer, width: width) {
                    NavigationStack {
                        SessionListMenu(current: chat, open: open, isVisible: drawer.isOpen)
                    }
                }
                DrawerChat(drawer: drawer, width: width) {
                    NavigationStack {
                        OpenChatView(chat: $chat)
                            .toolbar {
                                ToolbarItem(placement: .topBarLeading) {
                                    Button("Сессии", systemImage: "line.3.horizontal") { drawer.setOpen(true) }
                                }
                            }
                    }
                    .id(chat.id)
                }
            }
            .gesture(DrawerPan(drawer: drawer))
            .onChange(of: width, initial: true) { _, width in drawer.width = width }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: drawer.isOpen)
    }

    private func open(_ chat: OpenChat) {
        self.chat = chat
        drawer.setOpen(false)
    }
}

/// Where the drawer stands.
@Observable
@MainActor
final class DrawerState {
    private(set) var isOpen = false
    var drag: CGFloat = 0
    /// How far the chat moves aside when the drawer is open.
    var width: CGFloat = 0

    /// How far open the drawer is, from 0 to 1.
    var progress: CGFloat {
        width > 0 ? offset(width: width) / width : 0
    }

    func setOpen(_ open: Bool) {
        if open { Self.endEditing() }
        withAnimation(.smooth(duration: 0.35)) { isOpen = open }
    }

    func began() {
        if !isOpen { Self.endEditing() }
    }

    /// `translation` is where the drag would come to rest with its speed.
    func ended(_ translation: CGFloat) {
        let open = isOpen ? translation > -100 : translation > 100
        withAnimation(.smooth(duration: 0.35)) {
            isOpen = open
            drag = 0
        }
    }

    func offset(width: CGFloat) -> CGFloat {
        min(max((isOpen ? width : 0) + drag, 0), width)
    }

    private static func endEditing() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}

/// The list under the chat: it comes out of the page's background by the time the drawer is 60%
/// open. A cover rather than opacity: glass and the bars' edge effects don't come back from
/// opacity 0. Not scaled: a scaled list is cut at the safe area, and the rows under the bottom bar
/// go black while the drawer moves.
private struct DrawerList<Content: View>: View {
    let drawer: DrawerState
    let width: CGFloat
    @ViewBuilder let content: Content

    var body: some View {
        content
            .frame(width: width)
            .environment(drawer)
            .overlay {
                Color(.systemBackground)
                    .opacity(1 - min(drawer.progress / 0.6, 1))
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }
    }
}

/// The chat, moved aside with its corners rounding; a tap on what is left of it brings it back.
private struct DrawerChat<Content: View>: View {
    let drawer: DrawerState
    let width: CGFloat
    @ViewBuilder let content: Content

    var body: some View {
        let offset = drawer.offset(width: width)
        let progress = offset / width
        content
            .overlay {
                Color.primary.opacity(0.1 * progress)
                    .allowsHitTesting(drawer.isOpen)
                    .onTapGesture { drawer.setOpen(false) }
            }
            .clipShape(.rect(cornerRadius: 48 * progress, style: .continuous))
            .ignoresSafeArea()
            .offset(x: offset)
    }
}

/// The drawer's drag. It starts only sideways and the way the drawer can go, and leaves code,
/// diffs, the chips and other sideways scrolling to themselves.
private struct DrawerPan: UIGestureRecognizerRepresentable {
    let drawer: DrawerState

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.delegate = context.coordinator
        return pan
    }

    func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
        context.coordinator.drawer = drawer
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        let translation = recognizer.translation(in: recognizer.view).x
        switch recognizer.state {
        case .began: drawer.began()
        case .changed: drawer.drag = translation
        case .ended, .cancelled: drawer.ended(translation + recognizer.velocity(in: recognizer.view).x * 0.2)
        default: break
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var drawer: DrawerState?

        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return false }
            let velocity = pan.velocity(in: pan.view)
            return abs(velocity.x) > abs(velocity.y) && (velocity.x > 0) != (drawer?.isOpen ?? false)
        }

        func gestureRecognizer(
            _ recognizer: UIGestureRecognizer, shouldRequireFailureOf other: UIGestureRecognizer
        ) -> Bool {
            guard let scrollView = other.view as? UIScrollView else { return false }
            return scrollView.contentSize.width > scrollView.bounds.width
        }

        /// The chat or the list under the finger doesn't scroll up and down while the drawer
        /// moves: its scrolling waits until the drag is known not to be the drawer's.
        func gestureRecognizer(
            _ recognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer
        ) -> Bool {
            guard let scrollView = other.view as? UIScrollView, other === scrollView.panGestureRecognizer else { return false }
            return scrollView.contentSize.width <= scrollView.bounds.width
        }
    }
}
