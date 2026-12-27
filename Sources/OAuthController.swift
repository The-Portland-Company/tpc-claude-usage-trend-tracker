import Foundation
import CryptoKit

/// "Sign in with Claude" — Authorization Code + PKCE against Claude Code's
/// public OAuth client, using the **manual copy-paste** flow.
///
/// The public client does NOT accept a custom `claudetracker://` redirect (the
/// authorize page rejects it: "Redirect URI … is not supported by client"), so
/// we use the same redirect Claude Code's CLI uses for headless sign-in:
/// `https://console.anthropic.com/oauth/code/callback`, which displays the
/// authorization code for the user to copy. We show the authorize page in an
/// `ASWebAuthenticationSession` window, they approve and copy the shown
/// `code#state`, and paste it back. The session only presents the page: with no
/// custom redirect, its callback never fires. See docs/auth-and-pairing-spec.md §1(b).
///
/// The token this produces is the app's OWN token set (separate from any Claude
/// Code install), so refreshing it later is safe and it works inside the App
/// Store sandbox (stored in our own Keychain).
@MainActor
final class OAuthController: ObservableObject {
    /// True after the sign-in window has been opened and we're waiting for the user
    /// to paste the code. Drives the paste field in the UI.
    @Published private(set) var isAwaitingCode = false
    /// True while the pasted code is being exchanged for tokens.
    @Published private(set) var isExchanging = false
    @Published var errorMessage: String?
    /// What the user has typed into the paste field. Kept here so it survives the
    /// popover closing.
    @Published var pastedCode = ""

    static let clientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
    static let redirectURI = "https://console.anthropic.com/oauth/code/callback"
    static let authorizeURL = URL(string: "https://claude.ai/oauth/authorize")!
    static let tokenURL = URL(string: "https://console.anthropic.com/v1/oauth/token")!
    static let scope = "user:profile user:inference"

    private var codeVerifier: String?
    private var state: String?
    private var webSession: WebSignInSession?
    /// Changes whenever a sign-in starts or ends, so anything that finishes late can
    /// tell it belongs to an earlier one.
    private var attempt = 0

    typealias MakeWebSession = @MainActor (URL, @escaping @MainActor (WebSignInEnd) -> Void) -> WebSignInSession
    private let session: URLSession
    private let makeWebSession: MakeWebSession

    init(session: URLSession = .shared,
         makeWebSession: @escaping MakeWebSession = { SystemWebSignInSession(url: $0, onEnd: $1) }) {
        self.session = session
        self.makeWebSession = makeWebSession
    }

    struct TokenResult {
        let accessToken: String
        let refreshToken: String?
        let expiresAt: Date?
    }

    /// Opens the Claude sign-in page in its own window and switches the UI into
    /// "paste the code" mode, or sets `errorMessage` if it couldn't be opened.
    func beginSignIn() {
        reset()

        let verifier = Self.randomBase64URL(byteCount: 64)
        let challenge = Self.codeChallenge(for: verifier)
        let generatedState = Self.randomBase64URL(byteCount: 32)
        codeVerifier = verifier
        state = generatedState

        var components = URLComponents(url: Self.authorizeURL, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "code", value: "true"),
            URLQueryItem(name: "client_id", value: Self.clientID),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: Self.redirectURI),
            URLQueryItem(name: "scope", value: Self.scope),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: generatedState),
        ]
        guard let url = components.url else {
            reset()
            errorMessage = "Couldn't build the sign-in URL."
            return
        }
        let attempt = attempt
        let webSession = makeWebSession(url) { [weak self] end in
            guard let self, self.attempt == attempt else { return }
            self.webSessionEnded(end)
        }
        self.webSession = webSession
        guard webSession.start() else { return failToOpen() }
        isAwaitingCode = true
    }

    /// Closing the window keeps the sign-in going: the user may already have copied the
    /// code.
    private func webSessionEnded(_ end: WebSignInEnd) {
        switch end {
        case .closed: closeWebSession()
        case .notShown: failToOpen()
        }
    }

    private func failToOpen() {
        reset()
        errorMessage = "Couldn't open the sign-in window. Try again."
    }

    private func closeWebSession() {
        webSession?.cancel()
        webSession = nil
    }

    /// Drops the sign-in under way, if any, and closes its window.
    func cancel() { reset() }

    private func reset() {
        attempt += 1
        closeWebSession()
        isAwaitingCode = false
        isExchanging = false
        errorMessage = nil
        pastedCode = ""
        codeVerifier = nil
        state = nil
    }

    /// The user pastes the code shown on the sign-in page. Accepts either
    /// `CODE#STATE` (Claude shows both, separated by `#`) or a bare `CODE`
    /// (we then trust the state we generated). Exchanges for tokens.
    func completeManualEntry(pasted: String) async -> TokenResult? {
        // Return can be pressed twice; the code works only once. `exchange` sets the flag
        // before its first suspension, so a second call always sees it.
        guard !isExchanging else { return nil }
        let trimmed = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorMessage = "Paste the code from the sign-in page first."
            return nil
        }
        let parts = trimmed.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard let code = parts.first, !code.isEmpty else {   // nothing before the separator
            errorMessage = "Paste the code from the sign-in page first."
            return nil
        }
        let returnedState = parts.count == 2 && !parts[1].isEmpty ? parts[1] : (state ?? "")
        return await exchange(code: code, returnedState: returnedState)
    }

    private func exchange(code: String, returnedState: String) async -> TokenResult? {
        let attempt = attempt
        defer {
            if self.attempt == attempt {
                isExchanging = false
                pastedCode = ""
            }
        }
        guard let expectedState = state, returnedState == expectedState else {
            errorMessage = "Sign-in code didn't match this session. Start sign-in again."
            return nil
        }
        guard let verifier = codeVerifier else {
            errorMessage = "Missing PKCE verifier. Start sign-in again."
            return nil
        }

        var request = URLRequest(url: Self.tokenURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: String] = [
            "grant_type": "authorization_code",
            "client_id": Self.clientID,
            "code": code,
            "redirect_uri": Self.redirectURI,
            "code_verifier": verifier,
            "state": returnedState,
        ]
        guard let payload = try? JSONSerialization.data(withJSONObject: body) else {
            errorMessage = "Couldn't build the token request."
            return nil
        }
        request.httpBody = payload

        isExchanging = true
        do {
            let (data, response) = try await session.data(for: request)
            guard self.attempt == attempt else { return nil }
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            guard (200..<300).contains(status) else {
                errorMessage = "Sign-in failed (the code may have expired). Try again."
                return nil
            }
            struct R: Decodable {
                let access_token: String
                let refresh_token: String?
                let expires_in: Double?
            }
            let r = try JSONDecoder().decode(R.self, from: data)
            let expiresAt = r.expires_in.map { Date().addingTimeInterval($0) }
            reset()
            return TokenResult(accessToken: r.access_token, refreshToken: r.refresh_token, expiresAt: expiresAt)
        } catch {
            guard self.attempt == attempt else { return nil }
            errorMessage = "Sign-in failed. Please try again."
            return nil
        }
    }

    // MARK: PKCE helpers

    static func randomBase64URL(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return base64URLEncode(Data(bytes))
    }

    static func codeChallenge(for verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return base64URLEncode(Data(digest))
    }

    private static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
