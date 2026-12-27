import AppKit
import AuthenticationServices

/// The window that shows Claude's sign-in page. Tests substitute a fake.
@MainActor
protocol WebSignInSession: AnyObject {
    /// Returns false if the window could not be opened.
    func start() -> Bool
    func cancel()
}

/// How a sign-in window went away without `cancel()`.
enum WebSignInEnd {
    /// The user closed it.
    case closed
    /// The system had nowhere to show it, so the user never saw the page.
    case notShown
}

/// `ASWebAuthenticationSession`, used only to present the page: Claude's client rejects
/// custom redirect schemes, so the callback scheme never fires and the user pastes the
/// code instead (see `OAuthController`).
@MainActor
final class SystemWebSignInSession: NSObject, WebSignInSession, ASWebAuthenticationPresentationContextProviding {
    private static let callbackScheme = "com.theportlandcompany.claudemeter"

    private var session: ASWebAuthenticationSession?
    /// A menu bar app may have no window at all, and the popover closes as soon as it loses
    /// focus. So the session is anchored to an invisible window of its own, in the middle
    /// of the screen the user is on.
    private let anchor: NSWindow

    init(url: URL, onEnd: @escaping @MainActor (WebSignInEnd) -> Void) {
        anchor = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1, height: 1),
                          styleMask: .borderless, backing: .buffered, defer: false)
        super.init()
        anchor.isReleasedWhenClosed = false
        anchor.alphaValue = 0
        anchor.ignoresMouseEvents = true
        let session = ASWebAuthenticationSession(url: url, callbackURLScheme: Self.callbackScheme) { @Sendable _, error in
            let code = (error as? ASWebAuthenticationSessionError)?.code
            let end: WebSignInEnd = code == .presentationContextInvalid || code == .presentationContextNotProvided
                ? .notShown : .closed
            Task { @MainActor in onEnd(end) }
        }
        session.presentationContextProvider = self
        self.session = session
    }

    func start() -> Bool {
        if let screen = NSScreen.main {
            anchor.setFrameOrigin(NSPoint(x: screen.frame.midX, y: screen.frame.midY))
        }
        NSApp.activate(ignoringOtherApps: true)
        anchor.orderFrontRegardless()
        let started = session?.start() ?? false
        if !started { anchor.close() }
        return started
    }

    func cancel() {
        session?.cancel()
        session = nil
        anchor.close()
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { anchor }
}
