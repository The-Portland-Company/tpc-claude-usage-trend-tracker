import SwiftUI

/// Manage the accounts the tracker reads usage for: list, remove added ones,
/// and add a new account by pasting an access token from another machine.
struct SettingsView: View {
    let model: UsageModel
    let oauth: OAuthController

    @State private var label = ""
    @State private var accessToken = ""
    @State private var refreshToken = ""
    @State private var isValidating = false
    @State private var errorText: String?
    @State private var showPairingSheet = false
    @State private var editingID: String?
    @State private var editAccess = ""
    @State private var editRefresh = ""
    @State private var isSaving = false
    @State private var editError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if model.isDemo { DemoNotice(model: model) }

            menuBarSection

            Divider()

            Text("Accounts")
                .font(.system(size: 15, weight: .semibold))

            // The demo has no account to edit, remove or pair.
            if !model.isDemo { accountList }

            signInSection

            if !model.isDemo { pairingSection }

            Divider()

            addForm
        }
        .padding(18)
        .frame(width: 460, height: 600)
        .sheet(isPresented: $showPairingSheet) {
            PairingQRSheet(model: model)
        }
    }

    // MARK: Sign in with Claude (OAuth)

    private var signInSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            ClaudeSignInView(model: model, oauth: oauth)
            if model.isSignedOut { DemoButton(model: model) }
        }
        .padding(.top, 2)
    }

    // MARK: Pairing

    private var pairingSection: some View {
        HStack {
            Button {
                showPairingSheet = true
            } label: {
                Label("Set up on your phone", systemImage: "qrcode")
                    .font(.system(size: 12))
            }
            Spacer()
        }
        .padding(.top, 2)
    }

    // MARK: Menu bar

    private var menuBarSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Menu bar")
                .font(.system(size: 15, weight: .semibold))
            Text("Pick which percentages appear in the menu bar, and drag to reorder them.")
                .font(.system(size: 11)).foregroundStyle(.secondary)

            if model.buckets.isEmpty {
                Text("Waiting for the first reading…")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            } else {
                // Selected buckets, in menu-bar order — drag the handle to reorder.
                let selected = model.menuBarBucketIDs.compactMap { id in
                    model.buckets.first(where: { $0.id == id })
                }
                if !selected.isEmpty {
                    List {
                        ForEach(selected) { b in
                            HStack(spacing: 6) {
                                Image(systemName: "line.3.horizontal")
                                    .font(.system(size: 11)).foregroundStyle(.tertiary)
                                Toggle(isOn: Binding(
                                    get: { true },
                                    set: { _ in model.toggleMenuBar(b.id) })) {
                                    bucketRow(b)
                                }
                                .toggleStyle(.checkbox)
                            }
                            .listRowSeparator(.hidden)
                        }
                        .onMove { model.moveMenuBarItems(from: $0, to: $1) }
                    }
                    .listStyle(.plain)
                    .scrollDisabled(true)
                    .frame(height: CGFloat(selected.count) * 28 + 8)
                }

                // Remaining buckets not yet shown in the menu bar.
                ForEach(model.buckets.filter { !model.isInMenuBar($0.id) }) { b in
                    Toggle(isOn: Binding(
                        get: { false },
                        set: { _ in model.toggleMenuBar(b.id) })) {
                        bucketRow(b)
                    }
                    .toggleStyle(.checkbox)
                }
            }

            HStack(spacing: 10) {
                Text("Style").font(.system(size: 12))
                Picker("", selection: Binding(
                    get: { model.menuBarStyle },
                    set: { model.setMenuBarStyle($0) })) {
                    ForEach(MenuBarStyle.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            .padding(.top, 2)
            Text("Icons shows a symbol per limit. Colored text drops the icons and tints the number by how close you are to the limit.")
                .font(.system(size: 10)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func bucketRow(_ b: BucketView) -> some View {
        HStack(spacing: 6) {
            Image(systemName: b.menuIcon).frame(width: 16)
            Text(b.title).font(.system(size: 12))
            Spacer()
            Text("\(Int(b.percent.rounded()))%")
                .font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }

    // MARK: Account list

    private var accountList: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(model.accounts) { account in
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            Text(account.label).font(.system(size: 12, weight: .medium))
                            if account.isPrimary {
                                Text("Claude Code")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 5).padding(.vertical, 1)
                                    .background(Color.secondary.opacity(0.15), in: Capsule())
                            }
                        }
                        if let email = model.email(for: account.id) {
                            Text(email).font(.system(size: 10)).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if account.isPrimary {
                        Text("Not removable")
                            .font(.system(size: 10)).foregroundStyle(.secondary)
                    } else {
                        Button {
                            startEditing(account.id)
                        } label: {
                            Image(systemName: "pencil").font(.system(size: 11))
                        }
                        .buttonStyle(.borderless)
                        .help("Edit this account's tokens")
                        Button(role: .destructive) {
                            model.removeAccount(id: account.id)
                        } label: {
                            Image(systemName: "trash").font(.system(size: 11))
                        }
                        .buttonStyle(.borderless)
                        .help("Remove this account")
                    }
                }
                .padding(.vertical, 3)
                if editingID == account.id {
                    editForm(for: account.id)
                }
                Divider()
            }
        }
    }

    // MARK: Edit tokens

    private func editForm(for id: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("Access token", text: $editAccess)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11).monospaced())
            TextField("Refresh token", text: $editRefresh)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11).monospaced())
            Text("Paste either or both. A refresh token alone gets a new access token. Leave refresh blank to keep the current one.")
                .font(.system(size: 10)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let editError {
                Text(editError).font(.system(size: 11)).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel") { editingID = nil }
                Button {
                    saveEdit(id)
                } label: {
                    if isSaving { ProgressView().controlSize(.small) } else { Text("Save") }
                }
                .disabled(isSaving || (editAccess.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                       && editRefresh.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            }
        }
        .padding(.bottom, 4)
    }

    private func startEditing(_ id: String) {
        editAccess = ""; editRefresh = ""; editError = nil
        editingID = editingID == id ? nil : id
    }

    private func saveEdit(_ id: String) {
        isSaving = true
        editError = nil
        let at = editAccess, rt = editRefresh
        Task {
            let result = await model.updateTokens(id: id, accessToken: at, refreshToken: rt)
            await MainActor.run {
                isSaving = false
                if let result {
                    editError = result
                } else {
                    editingID = nil; editAccess = ""; editRefresh = ""
                }
            }
        }
    }

    // MARK: Add form

    private var addForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Add account")
                .font(.system(size: 13, weight: .semibold))

            TextField("Label (e.g. Work Mac)", text: $label)
                .textFieldStyle(.roundedBorder)
            TextField("Access token", text: $accessToken)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11).monospaced())
            TextField("Refresh token (optional)", text: $refreshToken)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11).monospaced())

            #if !APPSTORE
            Text("Get the access token from the other machine's Claude Code Keychain item “Claude Code-credentials” (field claudeAiOauth.accessToken).")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            #endif

            if let errorText {
                Text(errorText).font(.system(size: 11)).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button {
                    validate()
                } label: {
                    if isValidating {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Validate & Add")
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(isValidating || accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private func validate() {
        isValidating = true
        errorText = nil
        let l = label, at = accessToken, rt = refreshToken
        Task {
            let result = await model.validateAndAdd(label: l, accessToken: at, refreshToken: rt.isEmpty ? nil : rt)
            await MainActor.run {
                isValidating = false
                if let result {
                    errorText = result
                } else {
                    label = ""; accessToken = ""; refreshToken = ""
                }
            }
        }
    }
}
