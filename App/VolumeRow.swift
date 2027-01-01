import SwiftUI

/// One volume of a disk: mounted or not, and what can be done with it.
struct VolumeRow: View {
    let volume: Control.Volume
    /// Another action on a volume of this disk is going on.
    let isBusy: Bool
    let canChange: Bool
    let setMounted: (Bool) -> Void

    private var isMounted: Bool { volume.mountPoint != nil }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: isMounted ? "internaldrive.fill" : "internaldrive")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(volume.name).lineLimit(1).truncationMode(.middle).help(volume.name)
                Text(verbatim: Self.detail(volume)).font(.subheadline).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let point = volume.mountPoint {
                Button { NSWorkspace.shared.open(URL(fileURLWithPath: point)) } label: { Image(systemName: "folder") }
                    .buttonStyle(.borderless)
                    .help("Show in Finder")
                    .accessibilityLabel("Show \(volume.name) in Finder")
            }
            Button(isMounted ? "Unmount" : "Mount") { setMounted(!isMounted) }
                .controlSize(.small)
                .disabled(isBusy || !canChange)
                .accessibilityLabel(isMounted ? "Unmount \(volume.name)" : "Mount \(volume.name)")
        }
    }

    static func detail(_ volume: Control.Volume) -> String {
        let format = volume.format.map { ["apfs": "APFS", "hfs": "Mac OS Extended", "ntfs": "NTFS", "msdos": "FAT", "exfat": "ExFAT"][$0] ?? $0 }
        func bytes(_ count: UInt64) -> String { Int64(clamping: count).formatted(.byteCount(style: .file)) }
        let space: String? = if volume.mountPoint == nil {
            String(localized: "Not mounted")
        } else if let size = volume.size, let free = volume.free {
            String(localized: "\(bytes(free)) free of \(bytes(size))")
        } else { nil }
        return [format, space].compactMap { $0 }.joined(separator: ", ")
    }
}
