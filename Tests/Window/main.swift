// Renders the app's windows with made-up targets and uses the sheet that adds
// one, against fake targets on this Mac. No driver, no Keychain, no user files.
//
// usage: window DIR LANGUAGE HELPER PORT CHAP_PORT   (PNGs go to DIR)
import SwiftUI

@MainActor func tree(_ v: NSView, _ d: Int = 0) -> [(Int, NSView)] { [(d, v)] + v.subviews.flatMap { tree($0, d + 1) } }
@MainActor func pump(_ s: Double) { RunLoop.main.run(until: Date() + s) }
@MainActor func shot(_ w: NSWindow, _ name: String) {
    let v = w.contentView!; v.layoutSubtreeIfNeeded()
    let r = v.bitmapImageRepForCachingDisplay(in: v.bounds)!; v.cacheDisplay(in: v.bounds, to: r)
    try! r.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1] + "/\(name).png"))
}
@MainActor func window(_ v: some View, _ look: NSAppearance.Name, _ size: NSSize) -> NSWindow {
    let w = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
    w.appearance = NSAppearance(named: look)
    w.contentView = NSHostingView(rootView: v.background(Color(nsColor: .windowBackgroundColor))); w.contentView!.layoutSubtreeIfNeeded(); pump(1)
    for _ in 0..<10 where ax(w.contentView!).allSatisfy({ label($0.1).isEmpty }) { askForAccessibility(); pump(0.5) }
    return w
}
@MainActor func type(_ w: NSWindow, _ f: NSTextField, _ s: String, enter: Bool = false) {
    w.makeFirstResponder(f); let e = f.currentEditor() as! NSTextView; e.selectAll(nil); e.insertText(s, replacementRange: e.selectedRange()); pump(0.3)
    if enter { e.insertNewline(nil) }
}
@MainActor func get(_ o: NSObject, _ name: String) -> Any? {
    let k = NSSelectorFromString(name); return o.responds(to: k) ? o.perform(k)?.takeUnretainedValue() : nil
}
@MainActor func ax(_ e: Any, _ d: Int = 0) -> [(Int, NSObject)] {
    guard let o = e as? NSObject, d < 40 else { return [] }
    var inside = (get(o, "accessibilityChildren") as? [Any]) ?? []
    // Rows of a List: the table leaves them out while it is not on screen.
    if let table = o as? NSTableView { inside += (0..<table.numberOfRows).compactMap { table.view(atColumn: 0, row: $0, makeIfNecessary: true) } }
    if inside.isEmpty, let view = o as? NSView { inside = view.subviews }
    return [(d, o)] + inside.flatMap { ax($0, d + 1) }
}
@MainActor func label(_ o: NSObject) -> String {
    ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"].compactMap { get(o, $0).map { "\($0)" } }.joined(separator: "|")
}
@MainActor func press(_ w: NSWindow, _ text: String) {
    let k = NSSelectorFromString("accessibilityPerformPress")
    for (_, o) in ax(w.contentView!) where label(o).contains(text) && o.responds(to: k) {
        typealias F = @convention(c) (NSObject, Selector) -> Bool
        if unsafeBitCast(o.method(for: k), to: F.self)(o, k) { print("pressed", text); pump(0.5); return }
    }
    print("FAIL cannot press \(text): \(windowText())"); Result.failures += 1
}
@MainActor func shows(_ w: NSWindow, _ text: String) -> Bool { ax(w.contentView!).contains { label($0.1).contains(text) } }
@MainActor func windowText() -> String {
    NSApp.windows.last.map { ax($0.contentView!).map { label($0.1) }.filter { !$0.isEmpty }.joined(separator: " / ") } ?? ""
}
/// SwiftUI builds the accessibility tree only for somebody who asks, and a window may miss it.
@MainActor func askForAccessibility() {
    for value in [false, true] {
        _ = NSApplication.shared.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: value, with: "AXEnhancedUserInterface")
    }
}
@MainActor func until(_ what: String, _ condition: () -> Bool) {
    let end = Date() + 15
    while Date() < end { if condition() { return }; pump(0.1) }
    print("FAIL \(what): \(windowText())"); Result.failures += 1
}
@MainActor enum Result { static var failures = 0 }
@MainActor func fields(_ w: NSWindow) -> [NSTextField] { tree(w.contentView!).compactMap { $0.1 as? NSTextField }.filter(\.isEditable) }
MainActor.assumeIsolated {
    setvbuf(stdout, nil, _IONBF, 0)
    for (new, old, newer) in [("0.7.0", "0.6.0", true), ("0.10.0", "0.9.9", true), ("1.0", "0.9.9", true), ("0.6.0", "0.6.0", false), ("0.6.0", "0.10.0", false)] {
        precondition(Updates.isNewer(new, than: old) == newer, "\(new) \(old)")
    }
    precondition(Updates.version(in: Data(#"{"tag_name":"v1.2.3","body":"x"}"#.utf8)) == "1.2.3")
    for tag in ["1.2.3", "v1.2.3/../../x", "v1", "v1.2-beta", ""] { precondition(Updates.version(in: Data(#"{"tag_name":"\#(tag)"}"#.utf8)) == nil, tag) }
    precondition(Diagnostics.clean("at iscsi://me%a@b/c@nas/iqn.x:y/0\n/Users/me/Library", home: "/Users/me") == "at iscsi://…@nas/iqn.x:y/0\n~/Library")
    let log = FileManager.default.temporaryDirectory.appendingPathComponent("iskui-\(getpid()).log"); try! (String(repeating: "x", count: 600_000) + "\nthe end").write(to: log, atomically: true, encoding: .utf8)
    let report = Diagnostics.collect(reply: Control.Reply(), logs: [log, URL(fileURLWithPath: "/nonexistent.log")]); try! FileManager.default.removeItem(at: log)
    precondition(report.contains("the end") && report.contains("== nonexistent.log\nnone") && report.utf8.count < 540_000, "diagnostics")
    // Without the window server, as in some sandboxes, NSApplication aborts.
    guard CGSessionCopyCurrentDictionary() != nil else { print("no access to the window server"); exit(77) }
    let app = NSApplication.shared; app.setActivationPolicy(.prohibited)
    askForAccessibility()
    let lang = CommandLine.arguments[2], helper = CommandLine.arguments[3], port = CommandLine.arguments[4]
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("iskui-\(getpid())"), path = dir.appendingPathComponent("targets.json")
    let suite = "iskui-\(getpid())", d = UserDefaults(suiteName: suite)!
    let secrets = SecretStore(save: { _, _ in }, load: { _ in nil }, delete: { _ in })
    let store = TargetStore(path: path, defaults: d, secrets: secrets)
    _ = store.add(name: "Backup", url: "iscsi://nas.example:3260/iqn.2026-01.com.example:storage.backup-volume-with-a-long-name/0")
    _ = store.add(name: "Media", url: "iscsi://nas.example/iqn.2026-01.com.example:media/1"); store.setAllowsWrites(true, for: store.targets[1])
    for n in ["Photos","Archive","Scratch"] { _ = store.add(name: n, url: "iscsi://nas.example/iqn.2026-01.com.example:\(n.lowercased())/0") }
    func t(_ k: String, _ s: Control.State, _ p: String? = nil, _ w: Bool = false, _ v: [String] = []) -> Control.Target { var x = Control.Target(key: "iqn.2026-01.com.example:" + k, state: s, problem: p); x.writable = w; x.volumes = v; x.disk = "disk4"; return x }
    var reply = Control.Reply(targets: [t("storage.backup-volume-with-a-long-name/0", .connected, "A file or program is using the disk. Close it and try again.", true, ["/Volumes/Backup"]), t("media/1", .disconnected), t("photos/0", .failed, "The target does not accept the connection. Check that it is on, its address and port, and the user and password."), t("archive/0", .reconnecting), t("scratch/0", .connected)])
    var k = KnownDisks(); _ = k.recognize(1, size: 2_000_000_000_000, at: "iqn.2026-01.com.example:media/1"); _ = k.recognize(2, size: 4_000_000_000_000, at: "iqn.2026-01.com.example:media/1")
    try! k.save(to: KnownDisks.path(besides: path)); store.reloadKnownDisks()
    let busy = "iqn.2026-01.com.example:storage.backup-volume-with-a-long-name/0", now = Date()
    var activity = Control.Activity(since: now.addingTimeInterval(-7200), time: 0), samples: [DaemonController.Sample] = []
    for i in 0..<240 {
        let before = activity; activity.time += 1_000_000
        activity.read.bytes += i > 60 && i < 150 ? UInt64(80_000_000 + i % 7 * 3_000_000) : 0; activity.write.bytes += i > 120 ? UInt64(30_000_000 + i % 5 * 4_000_000) : 0
        activity.read.commands += 90; activity.read.waited += 400_000
        samples.append(.init(time: activity.time, date: now.addingTimeInterval(Double(i - 239)), speed: Control.Speed(from: before, to: activity)!))
    }
    activity.reconnections = 2
    reply.targets[0].activity = activity
    reply.targets[0].allVolumes = [.init(id: 1, name: "Backup", format: "apfs", mountPoint: "/Volumes/Backup", size: 4_000_000_000_000, free: 1_200_000_000_000),
                                   .init(id: 2, name: "Old projects", format: "hfs")]
    reply.targets[0].volumeProblem = "A file or program is using the volume. Close it and try again."
    reply.targets[4].allVolumes = [.init(id: 3, name: "Backup", format: "apfs", mountPoint: "/Volumes/Backup 1")]
    precondition(VolumeRow.detail(reply.targets[4].allVolumes![0]) == "APFS", "no usage data")
    _ = store.add(name: "Lab", url: "iscsi://10.0.0.7:3260/iqn.2026-01.com.example:scratch/1")
    _ = store.add(name: "Raw", url: "iscsi://10.0.0.7:3260/iqn.2026-01.com.example:scratch/2")
    let daemon = DaemonController(config: path, daemonPath: helper, preview: reply, history: [busy: samples])
    let ext = ExtensionManager(); pump(0.5); ext.status = .activated
    let ud = UserDefaults(suiteName: suite + "u")!, updates = Updates(current: "0.7.0", defaults: ud) { Data(#"{"tag_name":"v0.10.0"}"#.utf8) }
    let quiet = Updates(current: "0.7.0", defaults: UserDefaults(suiteName: suite + "q")!) { throw URLError(.notConnectedToInternet) }
    Task { await updates.checkIfDue(); await quiet.check() }; pump(0.5)
    let es = lang == "es"
    let installer = UpdateInstaller(app: dir.appendingPathComponent("iSCSIKit.app"), current: "0.7.0", defaults: ud)
    precondition(!installer.canInstall)
    try! FileManager.default.createDirectory(at: dir.appendingPathComponent("iSCSIKit.app"), withIntermediateDirectories: true)
    precondition(installer.canInstall)
    for (file, id) in [(URL(fileURLWithPath: helper), nil), (URL(fileURLWithPath: "/System/Applications/Calculator.app"), "com.apple.calculator")] as [(URL, String?)] {
        do { try UpdateInstaller.check(file, identifier: id); fatalError("accepted \(file.path)") } catch {}
    }
    for (address, ok) in [("nas", true), ("10.0.0.2:3260", true), ("[fe80::1%en0]:3260", true), ("a/b", false), ("me@nas", false), ("", false), ("nas:", false)] { precondition(NetworkPath.isValid(address) == ok, address) }
    // The command, in a folder of ours and with nobody to ask for a password.
    let files = FileManager.default, bin = dir.appendingPathComponent("bin/iscsikitd"), copy = "/Contents/Library/iSCSIKitDaemon.app/Contents/MacOS/iSCSIKitDaemon"
    let mine = dir.path + "/with space's \"/iSCSIKit.app" + copy
    final class Asked: @unchecked Sendable { var times = 0; var answer = CommandLink.Result.cancelled }
    let asked = Asked()
    let link = CommandLink(link: bin, daemon: mine, brewed: [dir.path + "/brew"]) { _, _ in asked.times += 1; return asked.answer }
    @MainActor func wait(_ body: @escaping @MainActor () async -> Void) { var done = false; Task { await body(); done = true }; while !done { pump(0.05) } }
    func target() -> String? { try? files.destinationOfSymbolicLink(atPath: bin.path) }
    precondition(link.state == .missing && link.homebrew == nil)
    wait { await link.install() }; precondition(asked.times == 1 && link.state == .missing && link.problem == nil, "cancelled: nothing changes")
    asked.answer = .failed("no"); wait { await link.install() }; precondition(link.problem == "no")
    try! files.createDirectory(at: bin.deletingLastPathComponent(), withIntermediateDirectories: true)
    wait { await link.install() }; precondition(target() == mine && link.state == .installed && link.problem == nil, link.problem ?? "")
    wait { await link.remove() }; precondition(target() == nil && link.state == .missing)
    try! files.createSymbolicLink(atPath: bin.path, withDestinationPath: "/gone/iSCSIKit.app" + copy)
    wait { await link.remove() }; precondition(target() == "/gone/iSCSIKit.app" + copy, "not ours to remove")
    wait { await link.install() }; precondition(target() == mine, "a stale one is replaced")
    try! files.removeItem(at: bin)
    for make in [{ try! Data("x".utf8).write(to: bin) }, { try! files.createSymbolicLink(atPath: bin.path, withDestinationPath: "/usr/bin/true") }] {
        make(); wait { await link.install() }; wait { await link.remove() }
        precondition(link.state == .foreign && link.problem != nil && files.fileExists(atPath: bin.path)); try! files.removeItem(at: bin)
    }
    try! files.createSymbolicLink(atPath: dir.path + "/brew", withDestinationPath: mine); link.refresh(); precondition(link.homebrew != nil && link.problem == nil)
    try! files.removeItem(atPath: dir.path + "/brew"); link.refresh(); precondition(asked.times == 2)
    let here = dir.appendingPathComponent("iSCSIKit.app"), second = dir.appendingPathComponent("b/iSCSIKit.app"); try! files.createDirectory(at: second, withIntermediateDirectories: true)
    precondition(AppCopies.others(than: here, found: [here, second, second, dir.appendingPathComponent("gone.app")]) == [second])
    // Removing: the order, and where it stops.
    var did: [String] = [], isBusy = true, driverEnds = ExtensionManager.Status.failed("driver")
    let steps = Removal.Steps(pause: { did.append("pause"); return isBusy ? nil : .init() }, resume: { _ in did.append("resume") },
                              removeLink: { did.append("link"); return true }, removeDriver: { did.append("driver"); return driverEnds },
                              deleteData: { did.append("data"); return nil }, reason: { "busy" })
    let removal = Removal()
    wait { await removal.run(steps, deletesData: true) }; precondition(did == ["pause"] && removal.problem == "busy" && removal.phase == nil)
    (did, isBusy) = ([], false)
    wait { await removal.run(steps, deletesData: true) }; precondition(did == ["pause", "link", "driver", "resume"] && removal.problem == "driver" && removal.phase == nil, "\(did)")
    (did, driverEnds) = ([], .removalPendingReboot)
    wait { await removal.run(steps, deletesData: false) }; precondition(did == ["pause", "link", "driver"] && removal.phase == .done(needsRestart: true) && removal.problem == nil)
    let all = Removal(); did = []
    wait { await all.run(steps, deletesData: true) }; precondition(did == ["pause", "link", "driver", "data"])
    @MainActor func has(_ w: NSWindow, _ name: String, _ texts: String...) {
        for text in texts where !shows(w, text) { print("FAIL \(name) does not show \(text): \(windowText())"); Result.failures += 1 }
        shot(w, "\(lang)-\(name)")
    }
    @MainActor func main(_ store: TargetStore, _ daemon: DaemonController, _ updates: Updates, _ ext: ExtensionManager, _ look: NSAppearance.Name = .aqua,
                         _ size: NSSize = NSSize(width: 760, height: 520), details: UUID? = nil) -> NSWindow {
        window(ContentView(store: store, daemon: daemon, updates: updates, details: details).environmentObject(ext).environmentObject(installer).environmentObject(link), look, size)
    }
    for (n, look) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
        has(main(store, daemon, updates, ext, look, NSSize(width: 760, height: 720)), "main-\(n)", "46 MB/s", es ? "Dejar de reintentar" : "Stop Trying", es ? "Lectura y escritura" : "Read and write", "0.10.0", "Old projects", es ? "Sin montar" : "Not mounted", "10.0.0.7")
        has(main(store, daemon, quiet, ext, look, NSSize(width: 1080, height: 900), details: store.targets[0].id), "details-\(n)", es ? "Desde que se conectó" : "Since it was connected")
        has(window(ActivityView(key: busy, store: store, daemon: daemon), look, NSSize(width: 640, height: 380)), "activity-\(n)", "46 MB/s")
    }
    has(main(store, daemon, quiet, ext, .aqua, NSSize(width: 640, height: 480)), "narrow", "46 MB/s")
    has(window(ActivityView(key: busy, store: store, daemon: daemon), .aqua, NSSize(width: 440, height: 600)), "activity-narrow", "46 MB/s")
    store.setInterface("en99", for: store.targets[0]); store.setPaths([.init(address: "10.0.8.2:3260", interface: nil)], for: store.targets[0])
    reply.targets[0].paths = [true, false]
    let pathsDaemon = DaemonController(config: path, daemonPath: helper, preview: reply, history: [busy: samples])
    has(window(DiskDetails(target: store.targets[0], store: store, daemon: pathsDaemon) { _ in }, .aqua, NSSize(width: 316, height: 1240)), "panel-paths", es ? "no funciona" : "not working", es ? "en99, no disponible" : "en99, not available")
    store.setInterface(nil, for: store.targets[0]); store.setPaths([], for: store.targets[0])
    for (i, name) in ["connected", "changed", "failed", "reconnecting", "read-only"].enumerated() {
        let w = window(DiskDetails(target: store.targets[i], store: store, daemon: daemon) { _ in }, .aqua, NSSize(width: 316, height: 840))
        has(w, "panel-\(name)", es ? "Permitir escritura" : "Allow writing")
    }
    precondition(store.sizes(of: store.targets[1]) == (es ? "Antes: 2 TB. Ahora: 4 TB." : "Before: 2 TB. Now: 4 TB."), store.sizes(of: store.targets[1]) ?? "nil")
    precondition(store.sizes(of: store.targets[0]) == nil)
    for (size, now, text) in [(nil, 4_000_000_000_000, es ? "no se guardó" : "was not saved"), (4_000_000_000_000, 4_000_000_000_000, es ? "no se identifica" : "does not identify"),
                              (4_000_000_000_000, 4_000_000_000_512, "512")] as [(UInt64?, UInt64, String)] {
        var other = KnownDisks(); _ = other.recognize(1, size: size, at: "iqn.2026-01.com.example:media/1"); _ = other.recognize(2, size: now, at: "iqn.2026-01.com.example:media/1")
        try! other.save(to: KnownDisks.path(besides: path)); store.reloadKnownDisks()
        precondition(store.sizes(of: store.targets[1])!.contains(text), store.sizes(of: store.targets[1])!)
    }
    let empty = TargetStore(path: dir.appendingPathComponent("e/targets.json"), defaults: UserDefaults(suiteName: suite + "e")!, secrets: secrets)
    let ext2 = ExtensionManager(); pump(0.5)
    let off = DaemonController(config: path, daemonPath: helper, preview: Control.Reply())
    // A daemon of its own would answer nothing: the driver can be changed only then.
    for (name, status, text) in [("missing", .unknown, es ? "Controlador sin instalar" : "Driver not installed"), ("installing", .activating, es ? "Instalando" : "Installing"),
                                 ("approve", .needsApproval, es ? "Abrir Ajustes" : "Open System"), ("failed", .failed("OSSystemExtensionErrorDomain 8"), "ErrorDomain 8"),
                                 ("removed", .removalPendingReboot, es ? "próximo reinicio" : "next restart")] as [(String, ExtensionManager.Status, String)] {
        ext2.status = status
        has(main(store, off, quiet, ext2), "driver-\(name)", text)
    }
    ext2.status = .unknown
    has(main(empty, off, quiet, ext2), "setup", es ? "Después añade" : "Then add a LUN", es ? "Instalar controlador" : "Install Driver")
    for (name, status, text) in [("approve", .needsApproval, es ? "vuelve aquí" : "come back here"), ("done", .activated, "iscsikitd")] as [(String, ExtensionManager.Status, String)] {
        ext2.status = status
        has(window(SetupView(daemon: off, link: link, copies: name == "done" ? [second] : [], isInApplications: name == "done").environmentObject(ext2).padding(20).frame(width: 560), .aqua, NSSize(width: 560, height: 460)), "setup-\(name)", text)
    }
    ext2.status = .unknown
    has(window(RemovalView(removal: Removal(), steps: steps), .aqua, NSSize(width: 520, height: 240)), "removal", es ? "no se tocan" : "is not touched")
    has(window(RemovalView(removal: removal, steps: steps), .aqua, NSSize(width: 520, height: 240)), "removal-done", es ? "próximo reinicio" : "next restart")
    has(main(empty, off, quiet, ext), "empty", es ? "Sin discos" : "No Disks")
    has(main(store, DaemonController(config: path, daemonPath: helper, preview: Control.Reply(error: "macOS is still working with the disk. Try again.")), quiet, ext), "problem", es ? "sigue trabajando" : "still working")
    let pd = UserDefaults(suiteName: suite + "p")!, presence = Presence(defaults: pd)
    precondition(presence.showsMenu && presence.showsDock)
    presence.showsDock = false; precondition(!Presence(defaults: pd).showsDock)
    presence.showsMenu = false; precondition(presence.showsDock && Presence(defaults: pd).showsDock, "never unreachable")
    has(window(EditTargetView(target: store.targets[0], store: store, daemon: daemon), .aqua, NSSize(width: 520, height: 420)), "edit-connected", es ? "más que su nombre" : "more than its name")
    let moving = window(EditTargetView(target: store.targets[1], store: store, daemon: daemon), .aqua, NSSize(width: 520, height: 420))
    type(moving, fields(moving)[1], "other.example")
    until("another address is read only") { shows(moving, es ? "será de solo lectura" : "will be read only") }
    shot(moving, "\(lang)-edit-moved")
    let menu = DiskMenu(store: store, daemon: daemon, extensionManager: ext)
    precondition(menu.line(store.targets[4]) == (es ? "Scratch: Conectado" : "Scratch: Connected"), menu.line(store.targets[4]))
    has(window(VStack(alignment: .leading) { menu }, .aqua, NSSize(width: 420, height: 420)), "menu", es ? "Salir de iSCSIKit" : "Quit iSCSIKit")
    for (n, u) in [("", updates), ("-offline", quiet)] {
        shot(window(SettingsView(daemon: daemon, updates: u, removal: Removal(), removalSteps: steps).environmentObject(ext).environmentObject(installer).environmentObject(link), .aqua, NSSize(width: 560, height: 880)), "\(lang)-settings\(n)")
    }
    let size = NSSize(width: 520, height: 600)
    @MainActor func sheet() -> NSWindow { window(AddTargetView(store: empty, daemon: daemon), .aqua, size) }

    let a = sheet()
    type(a, fields(a)[0], "127.0.0.1:\(port)", enter: true)
    until("targets listed") { shows(a, "iqn.test:b.last") }
    press(a, "iqn.test:t")
    until("disk shown") { shows(a, "FAKE TARGET") }
    shot(a, "\(lang)-add")
    press(a, es ? "Añadir" : "Add")
    until("target added") { empty.targets.map(\.url) == ["iscsi://127.0.0.1:\(port)/iqn.test:t/0"] && empty.targets[0].name == "t" }

    let b = sheet()
    type(b, fields(b)[0], "127.0.0.1:\(CommandLine.arguments[5])"); press(b, es ? "Buscar" : "Find")
    until("targets listed without a password") { shows(b, "iqn.test:b.last") }
    press(b, "iqn.test:t")
    until("asked for a password") { fields(b).count == 3 }
    guard fields(b).count == 3 else { exit(1) }
    type(b, fields(b)[1], "me"); type(b, fields(b)[2], "another-pass1", enter: true)
    until("wrong password refused") { shows(b, es ? "ha rechazado" : "refused the user") }
    shot(b, "\(lang)-refused")
    type(b, fields(b)[2], "made-up-pass1"); press(b, es ? "Iniciar" : "Log In")
    until("same LUN not added twice") { shows(b, es ? "ya está en tu lista" : "already in your list") }

    let c = sheet()
    type(c, fields(c)[0], "iscsi://127.0.0.1:\(port)/iqn.test:other/3")
    press(c, es ? "Añadir" : "Add")
    until("full address added") { empty.targets.last?.url == "iscsi://127.0.0.1:\(port)/iqn.test:other/3" }

    let e = sheet()
    type(e, fields(e)[0], "127.0.0.1:1", enter: true)
    until("nobody there") { shows(e, es ? "no acepta la conexión" : "does not accept") }
    shot(e, "\(lang)-unreachable")
    d.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: dir)
    for x in ["e", "u", "q", "p"] { UserDefaults(suiteName: suite + x)?.removePersistentDomain(forName: suite + x) }
    exit(Result.failures == 0 ? 0 : 1)
}
