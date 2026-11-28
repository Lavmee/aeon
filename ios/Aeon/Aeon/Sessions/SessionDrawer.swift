import SwiftUI

/// The open chat over the list of sessions, as in NewChat and ChatGPT: a sideways drag or the menu
/// button moves the chat aside, and a tap on what is left of it, or a drag back, brings it back.
/// The keyboard goes down as the list opens. The other way, a session's own panel: a drag to the
/// left or the button in the chat's bar.
///
/// The drag lives in an object only the sliding layers read: while it moves, the list, the panel
/// and the chat are moved, not drawn again.
struct SessionDrawer: View {
    @Binding var chat: OpenChat
    @Environment(AppModel.self) private var app
    @State private var drawer = DrawerState()

    var body: some View {
        GeometryReader { screen in
            let width = screen.size.width * 0.75
            let panelWidth = screen.size.width * 0.82
            let session = chat.route.flatMap { app.sessionModel(for: $0) }
            ZStack(alignment: .leading) {
                DrawerList(drawer: drawer, width: width) {
                    NavigationStack {
                        SessionListMenu(current: chat, open: open, isVisible: drawer.isOpen)
                    }
                }
                if let session {
                    DrawerPanel(drawer: drawer, width: panelWidth) {
                        NavigationStack {
                            SessionPanel(model: session, isShown: drawer.side == .session) {
                                drawer.show(nil)
                                session.showsChanges = true
                            }
                        }
                    }
                    .id(chat.id)
                }
                DrawerChat(drawer: drawer, width: width) {
                    NavigationStack {
                        OpenChatView(chat: $chat)
                            .toolbar {
                                ToolbarItem(placement: .topBarLeading) {
                                    Button("Sessions", systemImage: "line.3.horizontal") { drawer.setOpen(true) }
                                }
                            }
                    }
                    .environment(\.openSessionPanel, session == nil ? nil : OpenSessionPanel { drawer.show(.session) })
                    .id(chat.id)
                }
            }
            .gesture(DrawerPan(drawer: drawer))
            // Opened from elsewhere (a push): the chat comes back over the list.
            .onChange(of: chat.id) { drawer.show(nil) }
            .onChange(of: width, initial: true) { _, width in drawer.width = width }
            .onChange(of: panelWidth, initial: true) { _, width in drawer.panelWidth = width }
            .onChange(of: session != nil, initial: true) { _, has in drawer.hasPanel = has }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: drawer.side)
    }

    private func open(_ chat: OpenChat) {
        self.chat = chat
        drawer.setOpen(false)
    }
}

/// Opens the open session's panel, for the button in the chat's bar; absent where there is none.
struct OpenSessionPanel {
    let action: @MainActor () -> Void

    @MainActor func callAsFunction() { action() }
}

extension EnvironmentValues {
    @Entry var openSessionPanel: OpenSessionPanel?
}

/// Where the drawer stands: the sessions out on the left, the session's panel on the right, or
/// neither.
@Observable
@MainActor
final class DrawerState {
    enum Side: Hashable {
        /// The list of sessions, on the left.
        case sessions
        /// The open session's panel, on the right.
        case session
    }

    private(set) var side: Side?
    var drag: CGFloat = 0
    /// How far the chat moves aside for the list, and for the panel.
    var width: CGFloat = 0
    var panelWidth: CGFloat = 0
    /// A session is open, with a panel to show.
    var hasPanel = false

    /// The list of sessions is out.
    var isOpen: Bool { side == .sessions }

    /// How far the chat stands from its place: to the right for the list, to the left for the panel.
    var offset: CGFloat {
        let resting: CGFloat = switch side {
        case .sessions: width
        case .session: -panelWidth
        case nil: 0
        }
        return min(max(resting + drag, hasPanel ? -panelWidth : 0), width)
    }

    /// How far out the list is, from 0 to 1.
    var progress: CGFloat {
        width > 0 ? max(offset, 0) / width : 0
    }

    /// How far out the panel is, from 0 to 1.
    var panelProgress: CGFloat {
        panelWidth > 0 ? max(-offset, 0) / panelWidth : 0
    }

    func setOpen(_ open: Bool) {
        show(open ? .sessions : nil)
    }

    func show(_ side: Side?) {
        if side != nil { Self.endEditing() }
        withAnimation(.smooth(duration: 0.35)) { self.side = side }
    }

    func began() {
        if side == nil { Self.endEditing() }
    }

    /// `translation` is where the drag would come to rest with its speed.
    func ended(_ translation: CGFloat) {
        let next: Side? = switch side {
        case .sessions: translation > -100 ? .sessions : nil
        case .session: translation < 100 ? .session : nil
        case nil: translation > 100 ? .sessions : translation < -100 && hasPanel ? .session : nil
        }
        withAnimation(.smooth(duration: 0.35)) {
            side = next
            drag = 0
        }
    }

    /// Which ways a drag may move the drawer from where it stands.
    func accepts(rightward: Bool) -> Bool {
        switch side {
        case .sessions: !rightward
        case .session: rightward
        case nil: rightward || hasPanel
        }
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

/// The session's panel under the chat, on the right: it comes out of the page's background as the
/// chat moves left, and is not there at all while the list is out on the left.
private struct DrawerPanel<Content: View>: View {
    let drawer: DrawerState
    let width: CGFloat
    @ViewBuilder let content: Content

    var body: some View {
        content
            .frame(width: width)
            .overlay {
                Color(.systemBackground)
                    .opacity(1 - min(drawer.panelProgress / 0.6, 1))
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .opacity(drawer.offset < 0 ? 1 : 0)
    }
}

/// The chat, moved aside with its corners rounding; a tap on what is left of it brings it back.
private struct DrawerChat<Content: View>: View {
    let drawer: DrawerState
    let width: CGFloat
    @ViewBuilder let content: Content

    var body: some View {
        let offset = drawer.offset
        let progress = max(drawer.progress, drawer.panelProgress)
        content
            .overlay {
                Color.primary.opacity(0.1 * progress)
                    .allowsHitTesting(drawer.side != nil)
                    .onTapGesture { drawer.show(nil) }
            }
            .clipShape(.rect(cornerRadius: 48 * progress, style: .continuous))
            .ignoresSafeArea()
            .offset(x: offset)
    }
}

/// The drawer's drag. It starts only sideways and a way the drawer can go, and leaves code,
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
            return abs(velocity.x) > abs(velocity.y) && drawer?.accepts(rightward: velocity.x > 0) == true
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
