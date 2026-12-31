import SwiftUI
import SystemConfiguration

/// An interface of this Mac with an address.
struct NetworkInterface: Identifiable, Hashable {
    let id: String  // BSD name
    let name: String

    static func all() -> [NetworkInterface] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var inUse: Set<String> = []
        for entry in sequence(first: list, next: { $0?.pointee.ifa_next }) {
            guard let entry = entry?.pointee, let address = entry.ifa_addr,
                  [AF_INET, AF_INET6].contains(Int32(address.pointee.sa_family)),
                  Int32(entry.ifa_flags) & (IFF_UP | IFF_LOOPBACK) == IFF_UP else { continue }
            inUse.insert(String(cString: entry.ifa_name))
        }
        return (SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? []).compactMap {
            guard let id = SCNetworkInterfaceGetBSDName($0) as String?, inUse.contains(id) else { return nil }
            return .init(id: id, name: SCNetworkInterfaceGetLocalizedDisplayName($0) as String? ?? id)
        }
    }
}

/// How a disk reaches its LUN: the addresses of the NAS and the interfaces of
/// this Mac. With more than one, all are used at the same time.
struct NetworkPathsView: View {
    let target: ISCSITarget
    @ObservedObject var store: TargetStore
    let status: Control.Target?
    let canEdit: Bool
    @State private var interfaces = NetworkInterface.all()
    @State private var adding = false
    @State private var address = ""
    @State private var interface: String?

    private var others: [NetworkPath] { target.paths ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(others.isEmpty ? "Network" : "Network paths").font(.headline)
            path(0, target.portal, Binding(get: { target.interface }, set: { store.setInterface($0, for: target) }))
            ForEach(Array(others.enumerated()), id: \.offset) { index, other in
                HStack(alignment: .top) {
                    path(index + 1, other.address, Binding(get: { other.interface }, set: { new in
                        var paths = others
                        paths[index].interface = new
                        store.setPaths(paths, for: target)
                    }))
                    Button {
                        var paths = others
                        paths.remove(at: index)
                        store.setPaths(paths, for: target)
                    } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                        .disabled(!canEdit)
                        .help("Remove This Path")
                        .accessibilityLabel("Remove the path \(other.address)")
                }
            }
            if adding { form } else if others.count < 3 {
                Button("Add Path…") {
                    (interfaces, address, interface, adding) = (NetworkInterface.all(), "", nil, true)
                }
                .disabled(!canEdit)
            }
            Group {
                if canEdit {
                    Text("With another address of the NAS or another interface of this Mac, the disk goes on working if one of them fails.")
                } else {
                    Text("Disconnect the disk to change its network.")
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        .onChange(of: canEdit) { if !canEdit { adding = false } }
    }

    private func path(_ index: Int, _ address: String, _ interface: Binding<String?>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if !others.isEmpty, let works = status?.paths, index < works.count, status?.state == .connected {
                Message(works[index] ? .ok : .attention, works[index] ? address
                        : String(localized: "\(address), not working"))
            } else {
                Text(address).textSelection(.enabled)
            }
            picker(interface).disabled(!canEdit)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func picker(_ selection: Binding<String?>) -> some View {
        Picker("Interface", selection: selection) {
            Text("Automatic").tag(String?.none)
            ForEach(interfaces) { Text(verbatim: "\($0.name) (\($0.id))").tag(Optional($0.id)) }
            if let missing = selection.wrappedValue, !interfaces.contains(where: { $0.id == missing }) {
                Text("\(missing), not available").tag(Optional(missing))
            }
        }
    }

    private var new: NetworkPath? {
        let text = address.trimmingCharacters(in: .whitespaces)
        guard NetworkPath.isValid(text) else { return nil }
        let new = NetworkPath(address: text, interface: interface)
        let first = NetworkPath(address: target.portal, interface: target.interface)
        return others.contains(new) || first == new ? nil : new
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("NAS address", text: $address, prompt: Text(verbatim: "192.168.2.10"))
                .textFieldStyle(.roundedBorder)
                .onSubmit(add)
            picker($interface)
            HStack {
                Button("Add Path", action: add).disabled(new == nil)
                Button("Cancel") { adding = false }
            }
        }
        .padding(12)
        .background(.quinary, in: RoundedRectangle(cornerRadius: 12))
    }

    private func add() {
        guard let new else { return }
        store.setPaths(others + [new], for: target)
        adding = false
    }
}

extension NetworkPath {
    /// host, host:port or [IPv6]:port.
    static func isValid(_ text: String) -> Bool {
        text.wholeMatch(of: /(\[[0-9A-Fa-f:.%a-z]+\]|[A-Za-z0-9._\-]+)(:\d{1,5})?/) != nil
    }
}
