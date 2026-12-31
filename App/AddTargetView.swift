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
    @State private var message: Problem?
    @State private var work: Work?
    @State private var attempt = 0  // answers to an earlier question are dropped
    @FocusState private var isAddressFocused: Bool

    private enum Work { case finding, reading }

    /// Shown beside what has to be corrected.
    private struct Problem {
        enum Place { case address, target, login, end }
        var place: Place
        var mark = Mark.error
        var text: String
    }

    var body: some View {
        VStack(spacing: 0) {
            content
            Divider()
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Add", action: add)
                    .keyboardShortcut(url == nil ? nil : .defaultAction)
                    .disabled(!canAdd)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 520)
        .onAppear { isAddressFocused = true }
        .onChange(of: address) {
            attempt += 1
            (found, target, luns, lun, message) = (nil, nil, nil, nil, nil)
            (work, asksForLogin) = (nil, false)
            if let typedURL { name = Probe.shortName(typedURL.split(separator: "/").dropLast().last.map(String.init) ?? "") }
        }
        .onChange(of: target) {
            guard let target else { return }
            name = Probe.shortName(target)
            asksForLogin = false
            listLUNs()
        }
        .onChange(of: [user, password, mutualUser, mutualPassword]) {
            guard asksForLogin else { return }
            // Only a login that has been tried is added.
            attempt += 1
            (luns, lun, work, message) = (nil, nil, nil, nil)
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Add a disk").font(.title3.bold())
            VStack(alignment: .leading, spacing: 8) {
                Text("NAS address").font(.headline)
                HStack {
                    TextField("NAS address", text: $address, prompt: Text(verbatim: "192.168.1.10"))
                        .labelsHidden()
                        .focused($isAddressFocused)
                        .onSubmit(find)
                        .overlay { errorBorder(message?.place == .address && message?.mark == .error) }
                    Button("Find Targets", action: find)
                        .disabled(portal.isEmpty || typedURL != nil || work != nil)
                }
                Text("The name or IP address of the NAS, or a full iscsi:// address.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if work == .finding { Message(.busy, String(localized: "Looking for targets on \(portal)…")) }
            problem(at: .address)
            if let found, typedURL == nil {
                choice("Targets", $target, found) { iqn in
                    VStack(alignment: .leading) {
                        Text(Probe.shortName(iqn))
                        Text(iqn).font(.subheadline).foregroundStyle(.secondary)
                    }
                    .tag(Optional(iqn))
                }
            }
            problem(at: .target)
            if asksForLogin || typedURL != nil { login }
            if work == .reading { Message(.busy, String(localized: "Reading the disks of this target…")) }
            if let luns, luns.count > 1 {
                choice("Disk (LUN)", $lun, luns) { lun in
                    Text(verbatim: "\(lun.number): \(lun.model), \(size(lun))").tag(Optional(lun.number))
                }
            } else if let only = luns?.first {
                field("Disk") { Text(verbatim: "\(only.model), \(size(only))") }
            }
            if isListed {
                Message(.attention, String(localized: "This LUN is already in your list."))
            } else if url != nil {
                field("Name") { TextField("Name", text: $name).labelsHidden() }
                Label("It is added as read only. You can allow writing later, in its details.", systemImage: "lock.fill")
                    .fixedSize(horizontal: false, vertical: true)
            }
            problem(at: .end)
        }
        .textFieldStyle(.roundedBorder)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
    }

    private var login: some View {
        VStack(alignment: .leading, spacing: 8) {
            Group {
                if typedURL == nil {
                    Text("This target asks for a user and password (CHAP)")
                } else {
                    Text("CHAP user and password (optional)")
                }
            }
            .font(.headline)
            field("User") {
                TextField("User", text: $user).labelsHidden().overlay { errorBorder(message?.place == .login) }
            }
            field("Password") {
                SecureField("Password", text: $password)
                    .labelsHidden()
                    .overlay { errorBorder(message?.place == .login) }
                    .onSubmit { if typedURL == nil, canLogIn { listLUNs() } }
            }
            DisclosureGroup("The target also identifies itself (mutual CHAP)") {
                VStack(spacing: 8) {
                    field("Target user") { TextField("Target user", text: $mutualUser).labelsHidden() }
                    field("Target password") { SecureField("Target password", text: $mutualPassword).labelsHidden() }
                }
                .padding(.top, 8)
            }
            problem(at: .login)
            if typedURL == nil, luns == nil {
                Button("Log In", action: listLUNs)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canLogIn)
            }
        }
    }

    private func choice<Item: Hashable, Value: Hashable>(
        _ title: LocalizedStringKey, _ selection: Binding<Value?>, _ items: [Item],
        @ViewBuilder label: @escaping (Item) -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            let options = Picker(title, selection: selection) {
                ForEach(items, id: \.self) { label($0) }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            // What comes after a long list, and the buttons, stay in sight.
            Group {
                if items.count > 5 { ScrollView { options }.frame(height: 176) } else { options }
            }
            .background(.quinary, in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private func field(_ title: LocalizedStringKey, @ViewBuilder content: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title).frame(width: 168, alignment: .leading)
            content().frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func problem(at place: Problem.Place) -> some View {
        if let message, message.place == place { Message(message.mark, message.text) }
    }

    @ViewBuilder
    private func errorBorder(_ isShown: Bool) -> some View {
        if isShown { RoundedRectangle(cornerRadius: 6).strokeBorder(Color.statusError).allowsHitTesting(false) }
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

    private var canLogIn: Bool { !user.isEmpty && !password.isEmpty && work == nil }

    private var canAdd: Bool {
        url != nil && !name.isEmpty && !isListed && work == nil
            && user.isEmpty == password.isEmpty && mutualUser.isEmpty == mutualPassword.isEmpty
    }

    private func size(_ lun: Probe.LUN) -> String {
        Int64(clamping: lun.bytes).formatted(.byteCount(style: .file))
    }

    private func find() {
        guard !portal.isEmpty, typedURL == nil else { return }
        (found, target, luns, lun, asksForLogin) = (nil, nil, nil, nil, false)
        ask(Probe.Request(portal: portal), .finding, .address) { reply in
            found = reply.targets.isEmpty ? nil : reply.targets
            if reply.refused {
                message = Problem(place: .address, mark: .attention, text: String(localized: "The NAS asks for a password to list its targets. Enter the full iscsi:// address instead."))
            } else if reply.targets.isEmpty && reply.error == nil {
                message = Problem(place: .address, mark: .attention, text: String(localized: "That NAS offers no targets to this Mac."))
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
        ask(request, .reading, asksForLogin ? .login : .target) { reply in
            if reply.refused {
                message = asksForLogin
                    ? Problem(place: .login, text: String(localized: "The target refused the user or password.")) : nil
                asksForLogin = true
            } else if reply.luns.isEmpty && reply.error == nil {
                message = Problem(place: .target, mark: .attention, text: String(localized: "This target has no disk that is ready."))
            }
            luns = reply.luns.isEmpty ? nil : reply.luns
            lun = reply.luns.first?.number
        }
    }

    private func ask(_ request: Probe.Request, _ work: Work, _ place: Problem.Place,
                     then use: @escaping (Probe.Reply) -> Void) {
        attempt += 1
        let mine = attempt
        self.work = work
        message = nil
        Task {
            let reply = await daemon.probe(request)
            guard mine == attempt else { return }
            self.work = nil
            message = reply.error.map { error in
                var text = DaemonController.localized(error)
                if error == "The NAS did not answer." {
                    text += " " + String(localized: "Check the address, and that the NAS is on.")
                }
                return Problem(place: place, text: text)
            }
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
            message = store.problem.map { Problem(place: .end, text: $0) }
        }
    }
}
