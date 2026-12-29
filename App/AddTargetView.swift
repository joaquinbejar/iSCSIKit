import SwiftUI

/// Finds the targets of a NAS, asks for a password only if one is needed, and
/// adds the chosen LUN. A full iscsi:// URL is taken as it is.
struct AddTargetView: View {
    @ObservedObject var store: TargetStore
    @ObservedObject var daemon: DaemonController
    @Environment(\.dismiss) private var dismiss

    @State private var address = ""
    @State private var found: [String]?
    @State private var target: String?
    @State private var luns: [Probe.LUN]?
    @State private var lun: Int32?
    @State private var asksForLogin = false
    @State private var user = ""
    @State private var password = ""
    @State private var mutualUser = ""
    @State private var mutualPassword = ""
    @State private var name = ""
    @State private var message: String?
    @State private var working = false
    @State private var attempt = 0  // answers to an earlier question are dropped

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    HStack {
                        TextField("NAS address", text: $address, prompt: Text(verbatim: "192.168.1.10"))
                            .onSubmit(find)
                        Button("Find Targets", action: find)
                            .disabled(portal.isEmpty || typedURL != nil || working)
                    }
                } footer: {
                    Text("The name or IP address of the NAS, or a full iscsi:// address.")
                        .foregroundStyle(.secondary)
                }
                if let found, typedURL == nil {
                    Section("Targets") {
                        Picker("Targets", selection: $target) {
                            ForEach(found, id: \.self) { iqn in
                                VStack(alignment: .leading) {
                                    Text(Probe.shortName(iqn))
                                    Text(iqn).font(.caption).foregroundStyle(.secondary)
                                }
                                .tag(Optional(iqn))
                            }
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    }
                }
                if asksForLogin || typedURL != nil {
                    loginFields
                }
                if let luns, luns.count > 1 {
                    Picker("LUN", selection: $lun) {
                        ForEach(luns, id: \.number) { lun in
                            Text(verbatim: "\(lun.number): \(lun.model), \(size(lun))").tag(Optional(lun.number))
                        }
                    }
                } else if let only = luns?.first {
                    LabeledContent("Disk") { Text(verbatim: "\(only.model), \(size(only))") }
                }
                if url != nil {
                    TextField("Name", text: $name)
                }
            }
            .formStyle(.grouped)
            HStack {
                if working {
                    ProgressView().controlSize(.small)
                } else if let message = isListed ? String(localized: "This LUN is already in your list.") : message {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Add", action: add)
                    .keyboardShortcut(url == nil ? nil : .defaultAction)
                    .disabled(!canAdd)
            }
            .padding()
        }
        .frame(width: 480, height: 540)
        .onChange(of: address) {
            attempt += 1
            (found, target, luns, lun, message) = (nil, nil, nil, nil, nil)
            (working, asksForLogin) = (false, false)
            if let typedURL { name = Probe.shortName(typedURL.split(separator: "/").dropLast().last.map(String.init) ?? "") }
        }
        .onChange(of: target) {
            guard let target else { return }
            name = Probe.shortName(target)
            asksForLogin = false
            listLUNs()
        }
    }

    @ViewBuilder
    private var loginFields: some View {
        Section {
            TextField("User", text: $user)
            SecureField("Password", text: $password)
                .onSubmit { if typedURL == nil, !user.isEmpty, !password.isEmpty, !working { listLUNs() } }
            DisclosureGroup("The target also identifies itself (mutual CHAP)") {
                TextField("Target user", text: $mutualUser)
                SecureField("Target password", text: $mutualPassword)
            }
            if typedURL == nil {
                Button("Log In", action: listLUNs)
                    .disabled(user.isEmpty || password.isEmpty || working)
            }
        } header: {
            typedURL == nil ? Text("This target asks for a user and password (CHAP)") : Text("CHAP user and password (optional)")
        }
    }

    // MARK: -

    private var portal: String { address.trimmingCharacters(in: .whitespaces) }

    private var typedURL: String? {
        portal.hasPrefix("iscsi://") && KnownDisks.key(url: portal) != nil ? portal : nil
    }

    private var url: String? {
        if let typedURL { return typedURL }
        guard let target, let lun else { return nil }
        return "iscsi://\(portal)/\(target)/\(lun)"
    }

    private var isListed: Bool {
        guard let url, let key = KnownDisks.key(url: url) else { return false }
        return store.targets.contains { KnownDisks.key(url: $0.url) == key }
    }

    private var canAdd: Bool {
        url != nil && !name.isEmpty && !isListed && !working
            && user.isEmpty == password.isEmpty && mutualUser.isEmpty == mutualPassword.isEmpty
    }

    private func size(_ lun: Probe.LUN) -> String {
        Int64(clamping: lun.bytes).formatted(.byteCount(style: .file))
    }

    private func find() {
        guard !portal.isEmpty, typedURL == nil else { return }
        (found, target, luns, lun) = (nil, nil, nil, nil)
        ask(Probe.Request(portal: portal)) { reply in
            found = reply.targets.isEmpty ? nil : reply.targets
            if reply.refused {
                message = String(localized: "The NAS asks for a password to list its targets. Enter the full iscsi:// address instead.")
            } else if reply.targets.isEmpty && reply.error == nil {
                message = String(localized: "That NAS offers no targets to this Mac.")
            } else if reply.targets.count == 1 {
                target = reply.targets[0]
            }
        }
    }

    private func listLUNs() {
        guard let target else { return }
        (luns, lun) = (nil, nil)
        var request = Probe.Request(portal: portal, target: target)
        if asksForLogin {
            request.username = user
            request.secrets.password = password
            if !mutualUser.isEmpty {
                request.mutualUsername = mutualUser
                request.secrets.mutualPassword = mutualPassword
            }
        }
        ask(request) { reply in
            if reply.refused {
                message = asksForLogin ? String(localized: "The target refused the user or password.") : nil
                asksForLogin = true
            } else if reply.luns.isEmpty && reply.error == nil {
                message = String(localized: "This target has no disk that is ready.")
            }
            luns = reply.luns.isEmpty ? nil : reply.luns
            lun = reply.luns.first?.number
        }
    }

    private func ask(_ request: Probe.Request, then use: @escaping (Probe.Reply) -> Void) {
        attempt += 1
        let mine = attempt
        working = true
        message = nil
        Task {
            let reply = await daemon.probe(request)
            guard mine == attempt else { return }
            working = false
            message = reply.error.map(DaemonController.localized)
            use(reply)
        }
    }

    private func add() {
        guard canAdd, let url else { return }
        let withLogin = asksForLogin || typedURL != nil
        if store.add(name: name, url: url, username: withLogin ? user : "", password: withLogin ? password : "",
                     mutualUsername: withLogin ? mutualUser : "", mutualPassword: withLogin ? mutualPassword : "") {
            dismiss()
        } else {
            message = store.problem
        }
    }
}
