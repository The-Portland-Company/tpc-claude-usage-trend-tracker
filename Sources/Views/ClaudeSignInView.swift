import SwiftUI

/// The "Sign in with Claude" control: opens the sign-in window, then takes the
/// code the page shows and pastes it back (Claude's client doesn't accept a
/// custom-scheme redirect, so this is the manual copy-paste flow). Shared by the
/// popover empty state and Settings, which show the same sign-in.
struct ClaudeSignInView: View {
    let model: UsageModel
    @ObservedObject var oauth: OAuthController
    /// Compact styling for the menu-bar popover; roomier in Settings.
    var compact: Bool = false
    var title = "Sign in with Claude"

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !oauth.isAwaitingCode {
                Button {
                    oauth.beginSignIn()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "person.crop.circle.badge.plus")
                        Text(title)
                    }
                    .font(.system(size: compact ? 12 : 13))
                }
            } else {
                Text("Approve in the sign-in window, then paste the code it shows here:")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                TextField("code#state", text: $oauth.pastedCode)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11).monospaced())
                    .onSubmit { complete() }
                HStack(spacing: 8) {
                    Button {
                        complete()
                    } label: {
                        if oauth.isExchanging { ProgressView().controlSize(.small) } else { Text("Complete sign-in") }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(oauth.isExchanging || oauth.pastedCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("Cancel") { oauth.cancel() }
                        .buttonStyle(.borderless)
                    Spacer()
                }
                .font(.system(size: 11))
            }
            if let e = oauth.errorMessage {
                Text(e).font(.system(size: 11)).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func complete() {
        Task {
            if let result = await oauth.completeManualEntry(pasted: oauth.pastedCode) {
                await model.finishOAuthSignIn(result)
            }
        }
    }
}
