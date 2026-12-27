import SwiftUI

/// Starts the demo. Kept quieter than signing in.
struct DemoButton: View {
    let model: UsageModel

    var body: some View {
        Button("Try the demo") { model.enterDemo() }
            .buttonStyle(.link)
            .font(.system(size: 11))
            .help("See the app with sample data. No account needed.")
    }
}

/// Shown for as long as the demo runs, so its numbers never pass for real ones.
struct DemoNotice: View {
    let model: UsageModel

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "info.circle.fill").foregroundStyle(Color.blue)
            Text("Demo: this is sample data, not a real account.")
                .font(.system(size: 11))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button("Exit demo") { model.exitDemo() }
                .buttonStyle(.borderless)
                .font(.system(size: 11))
        }
        .padding(8)
        .background(Color.blue.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
    }
}
