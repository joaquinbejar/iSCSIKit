import SwiftUI

/// Changes what was entered when the disk was added. Its network paths and
/// whether it is writable are changed in its details.
struct EditTargetView: View {
    let target: ISCSITarget
    @ObservedObject var store: TargetStore
    @ObservedObject var daemon: DaemonController
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var portal: String
    @State private var iqn: String
    @State private var lun: String
    @State private var changesLogin = false
    @State private var login: TargetStore.Login
    @State private var problem: String?

    init(target: ISCSITarget, store: TargetStore, daemon: DaemonController) {
        (self.target, self.store, self.daemon) = (target, store, daemon)
        let parts = target.displayAddress.dropFirst("iscsi://".count).split(separator: "/").map(String.init)
        _name = State(initialValue: target.name)
        _portal = State(initialValue: target.portal)
        _iqn = State(initialValue: parts.count > 1 ? parts[1] : "")
        _lun = State(initialValue: parts.count > 2 ? parts[2] : "0")
        _login = State(initialValue: .init(username: target.username ?? "", mutualUsername: target.mutualUsername ?? ""))
    }

    private var canEdit: Bool { daemon.canEdit(target) }
    private var hasLogin: Bool { target.username != nil || target.mutualUsername != nil }
    private var asksForLogin: Bool { changesLogin || hasLogin && isMoved }
    private var isMoved: Bool { url != nil && url != target.displayAddress }

    private var url: String? {
        let host = portal.trimmingCharacters(in: .whitespaces), name = iqn.trimmingCharacters(in: .whitespaces)
        let number = lun.trimmingCharacters(in: .whitespaces)
        let text = "iscsi://\(host)/\(name)/\(number)"
        guard NetworkPath.isValid(host), name.wholeMatch(of: /[A-Za-z0-9.:_\-]+/) != nil,
              number.wholeMatch(of: /\d{1,5}/) != nil, KnownDisks.key(url: text) != nil else { return nil }
        return text
    }

    private var isListed: Bool { url.map { store.isListed($0, except: target) } ?? false }

    private var canSave: Bool {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        guard canEdit else { return true }  // only the name
        return url != nil && !isListed && (!asksForLogin
            || login.username.isEmpty == login.password.isEmpty
            && login.mutualUsername.isEmpty == login.mutualPassword.isEmpty)
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 16) {
                Text("Edit \(target.name)").font(.title3.bold())
                field("Name") { TextField("Name", text: $name).labelsHidden() }
                Divider()
                Group {
                    field("NAS address") { TextField("NAS address", text: $portal).labelsHidden() }
                    field("Target") { TextField("Target", text: $iqn).labelsHidden() }
                    field("Disk (LUN)") { TextField("Disk (LUN)", text: $lun).labelsHidden().frame(width: 64) }
                    if asksForLogin {
                        loginFields
                    } else {
                        field("Login (CHAP)") {
                            HStack {
                                if let user = target.username {
                                    Text(user)
                                } else {
                                    Text("None").foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Change…") { changesLogin = true }
                            }
                        }
                    }
                }
                .disabled(!canEdit)
                notes
            }
            .textFieldStyle(.roundedBorder)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
            Divider()
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save", action: save).keyboardShortcut(.defaultAction).disabled(!canSave)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 520)
    }

    @ViewBuilder
    private var loginFields: some View {
        field("User") { TextField("User", text: $login.username).labelsHidden() }
        field("Password") { SecureField("Password", text: $login.password).labelsHidden() }
        field("Target user") { TextField("Target user", text: $login.mutualUsername).labelsHidden() }
        field("Target password") { SecureField("Target password", text: $login.mutualPassword).labelsHidden() }
        Text("Enter the passwords again. Without a user, the disk connects without a password.")
            .font(.subheadline)
            .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var notes: some View {
        if !canEdit {
            Message(.info, String(localized: "Disconnect the disk to change more than its name."))
        } else if isListed {
            Message(.attention, String(localized: "This LUN is already in your list."))
        } else if url == nil {
            Message(.attention, String(localized: "The address, the target or the LUN is not valid."))
        } else if isMoved {
            Message(.attention, String(localized: "At another address it can be another disk, so it will be read only. Check that it is the one you expect before you allow writing."))
        }
        if let problem { Message(.error, problem) }
    }

    private func field(_ title: LocalizedStringKey, @ViewBuilder content: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title).frame(width: 168, alignment: .leading)
            content().frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func save() {
        // It may have connected by itself since the sheet was opened.
        let whole = canEdit
        guard canSave else { return }
        if store.update(target, name: name.trimmingCharacters(in: .whitespaces),
                        url: whole && isMoved ? url ?? target.url : target.url,
                        login: whole && asksForLogin ? login : nil) {
            dismiss()
        } else {
            problem = store.problem
        }
    }
}
