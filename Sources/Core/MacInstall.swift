import AppKit
import Foundation
import USBCPorts

/// Apple Configurator : il reconnaît les Mac en DFU, et son outil en ligne de commande installe les IPSW.
@MainActor
enum Configurator {
    struct Mac: Decodable { let ECID: String; let deviceType: String?; let locationID: Int? }

    static let store = URL(string: "macappstore://apps.apple.com/app/id1037126344")!

    /// nil si Apple Configurator n'est pas installé sur ce Mac.
    static var tool: String? {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.configurator.ui") else { return nil }
        let tool = app.path + "/Contents/MacOS/cfgutil"
        return FileManager.default.isExecutableFile(atPath: tool) ? tool : nil
    }

    /// Les appareils qu'Apple Configurator voit en ce moment (≈ 1 s).
    static func attached() async -> [Mac] {
        struct List: Decodable { let Output: [String: Mac]? }
        guard let tool else { return [] }
        return await Shell.run(tool, ["--format", "JSON", "list"]).output.split(separator: "\n")
            .compactMap { try? JSONDecoder().decode(List.self, from: Data($0.utf8)) }.flatMap { ($0.Output ?? [:]).map(\.value) }
    }

    // MARK: Moteur (« DeviceService »), partagé par la fenêtre de Configurator et cfgutil

    private static var lastRestart = Date.distantPast
    private static func engines() async -> [pid_t] {
        await Shell.run("/usr/bin/pgrep", ["-f", "MacOS/com.apple.configurator.xpc.DeviceService( |$)"]).output.split(separator: "\n").compactMap { pid_t($0) }
    }

    /// Relance le moteur quand il est devenu sourd : faute d'activité, macOS ferme le service qui annonce les Mac récents en DFU
    /// (« deviceinterfaced ») ; il revient à la demande, mais le moteur déjà ouvert ne s'y réinscrit pas et ne voit plus aucun de
    /// ces Mac. Refusé s'il travaille : il installe peut-être un autre appareil.
    static func restartEngine() async -> Bool {
        guard Date().timeIntervalSince(lastRestart) > 15 else { return false }
        lastRestart = Date()
        let engines = await engines(), before = engines.map(diskUse)
        try? await Task.sleep(for: .seconds(2))
        guard !engines.isEmpty, zip(engines, before).allSatisfy({ diskUse($0) == $1 }) else { return false }
        engines.forEach { kill($0, SIGTERM) }   // il se relance à la prochaine demande
        return true
    }

    /// Arrête le moteur en plein travail, et supprime les copies décompressées qu'il laisse derrière lui.
    static func stopEngine() async {
        await engines().forEach { kill($0, SIGTERM) }
        for _ in 0..<20 where await !engines().isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
        await removeLeftovers()
    }

    /// Supprime les copies décompressées abandonnées, 27 Go chacune. Le moteur efface la sienne à la fin d'une installation, mais
    /// pas s'il a été coupé en route (plantage, Mac éteint), et il ne le rattrape jamais. On ne touche qu'à celles d'avant son
    /// lancement : les autres servent peut-être en ce moment. Renvoie la place rendue.
    @discardableResult
    static func removeLeftovers() async -> Int64 {
        guard AppModel.checkFullDiskAccess() else { return 0 }   // sinon, macOS poserait une question à chaque lancement
        let folder = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Containers/com.apple.configurator.xpc.DeviceService/Data/tmp")
        let copies = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.creationDateKey])) ?? []
        // Cherché après la liste : un moteur lancé entre-temps n'utilise aucune de ces copies. Date inconnue : on ne supprime rien.
        let launched = await engines().map { launchDate($0) ?? .distantPast }.min() ?? .distantFuture
        return await Task.detached {
            var freed: Int64 = 0
            for copy in copies where copy.lastPathComponent.hasPrefix("restore_bundle_") {
                guard let created = try? copy.resourceValues(forKeys: [.creationDateKey]).creationDate, created < launched else { continue }
                let size = itemSize(copy.path)
                if (try? FileManager.default.removeItem(at: copy)) != nil { freed += size }
            }
            return freed
        }.value
    }

    private static func launchDate(_ pid: pid_t) -> Date? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Date(timeIntervalSince1970: Double(info.pbi_start_tvsec))
    }

    /// Octets lus et écrits sur le disque par ce programme depuis son lancement.
    private static func diskUse(_ pid: pid_t) -> UInt64 {
        var use = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &use) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) } }
        return status == 0 ? use.ri_diskio_bytesread + use.ri_diskio_byteswritten : 0
    }
}

/// Installer un système sur les Mac branchés, comme Apple Configurator : c'est son outil qui travaille.
extension MacDFU {
    /// Place nécessaire pour chaque Mac : Configurator décompresse l'IPSW une fois par Mac (27 Go pour un fichier de 26).
    static func spaceNeeded(for file: LocalFile) -> Int64 { max(1, file.size + file.size / 10) }
    /// `purgeable` : avec ce que macOS libère de lui-même quand un disque se remplit (instantanés Time Machine, caches). Celui pris
    /// pendant une installation retient les 27 Go de la copie, même supprimée.
    nonisolated static func freeSpace(purgeable: Bool) -> Int64 {
        let values = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey])
        return (purgeable ? values?.volumeAvailableCapacityForImportantUsage : values?.volumeAvailableCapacity.map(Int64.init)) ?? 0
    }
    /// Relit la place libre, à 0,1 Go près pour ne redessiner que si elle change. macOS met jusqu'à 30 ms à répondre : hors du fil principal.
    func readSpace() async {
        let now = await Task.detached { [false, true].map { Self.freeSpace(purgeable: $0) / 100_000_000 * 100_000_000 } }.value
        if free != now[0] { free = now[0] }
        if reclaimable != now[1] { reclaimable = now[1] }
    }
    /// Combien de Mac peuvent s'installer en même temps, ceux en cours compris, s'il faut `needed` par Mac.
    func capacity(_ needed: Int64) -> Int {
        // Ce que les décompressions en cours vont encore prendre.
        let coming = reserved.filter { progress[$0.key] ?? 0 <= Self.unpacked }.map(\.value).reduce(0, +)
        let more = Int(max(0, free - coming) / needed)
        // À deux, l'écriture irait plus vite que le ménage de macOS : ce qu'il peut libérer ne compte que pour un Mac seul.
        return more == 0 && reserved.isEmpty && reclaimable >= needed ? 1 : reserved.count + more
    }
    /// Au-delà, l'IPSW est décompressé et le Mac commence à être effacé.
    private static let unpacked = 0.05

    /// Efface ces Mac et leur installe ce système : autant à la fois que la place le permet, les autres à la suite.
    func install(_ file: LocalFile, on chosen: [Port]) async {
        guard let tool = Configurator.tool else { return }
        let macs = chosen.filter { steps[$0.id] == nil && !installing.contains($0.id) }
        notice = nil
        waiting += macs.map(\.id)
        installing.formUnion(macs.map(\.id))
        let activity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated], reason: "Installation de macOS")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        await removeLeftovers()
        await readSpace()
        await withTaskGroup(of: Void.self) { group in
            for mac in macs { group.addTask { await self.install(file, on: mac, with: tool) } }
        }
        await removeLeftovers()
    }

    /// Rend la place prise par des installations interrompues (au lancement de l'app, et avant et après chaque installation).
    func removeLeftovers() async {
        let freed = await Configurator.removeLeftovers()
        if freed > 0 { log.add("Copies de systèmes abandonnées par Apple Configurator supprimées : \(freed.fileSize) rendus") }
    }

    private func install(_ file: LocalFile, on chosen: Port, with tool: String) async {
        let port = chosen.id, system = "macOS \(file.version ?? "")"
        outcomes[port] = nil
        // Verrou visible de l'icône de la barre des menus : elle ne touche pas à ce port.
        let lock = Self.takeInstallLock(port)
        defer {
            try? lock?.close()
            waiting.removeAll { $0 == port }
            if reserved[port] != nil { lastRelease = Date() }
            (steps[port], progress[port], tools[port], reserved[port]) = (nil, nil, nil, nil)
            installing.remove(port)
            viaDebugUSB.remove(port)
            stopped.remove(port)
            refresh()
        }
        guard await waitForRoom(chosen, Self.spaceNeeded(for: file)), let mac = await prepare(chosen, for: file) else { return }
        guard !stopped.contains(port) else { return await stop(port, erased: false) }

        steps[port] = "Préparation de \(system)…"
        log.add("==> Installation de \(system) sur \(mac.deviceType ?? "Mac"), port USB-C \(port)")
        var output = ""
        // NSUnbufferedIO : sans lui, l'outil garde sa progression pour lui jusqu'à la fin.
        let status = await Shell.stream("/usr/bin/env", ["NSUnbufferedIO=YES", tool, "--format", "JSON", "--progress", "-e", mac.ECID, "restore", "-I", file.path],
                                        onStart: { process in Task { @MainActor in
                                            self.tools[port] = process
                                            if self.stopped.contains(port) { process.terminate() }   // arrêt demandé à l'instant
                                        } }) { text in
            output += text
            if let event = Self.events(output.suffix(1000)).last { Task { @MainActor in self.follow(event, port, system) } }
        }
        Self.trace("installation \(file.name) port \(port) : code \(status)", output)
        lastBusy[port] = nil
        guard status == 0 || !stopped.contains(port) else { return await stop(port, erased: progress[port] ?? 0 > Self.unpacked) }

        let error = Self.events(output).last { $0.Type == "Error" }
        let outcome = status == 0
            ? Outcome(ok: true, title: "\(system) installé", advice: "\(Self.names[mac.deviceType ?? ""] ?? "Le Mac") du port \(port) est prêt à être configuré.")
            : Self.failure(error, system)
        if status != 0 { log.add("Échec (code \(status)) : \(outcome.advice)") }
        if status == 0, let version = file.version { systems[port] = System(version: version, build: file.build ?? "") }
        outcomes[port] = outcome
        notifier.notify(outcome.title, outcome.advice, isError: !outcome.ok, sound: true)
    }

    /// Chacun son tour, dans l'ordre. false : arrêté, débranché, ou pas assez de place même pour un seul Mac.
    private func waitForRoom(_ chosen: Port, _ needed: Int64) async -> Bool {
        let port = chosen.id
        while true {
            if stopped.contains(port) { return false }
            // Celui qui est branché maintenant n'est peut-être pas celui qu'on a accepté d'effacer.
            refresh()
            guard ports.first(where: { $0.id == port })?.connection == chosen.connection else {
                outcomes[port] = Outcome(ok: false, title: "Le Mac du port \(port) a été débranché ou a redémarré", advice: "Rien n'a été effacé : c'est peut-être un autre Mac. Si c'est le bon, relancez l'installation.")
                return false
            }
            if waiting.first == port {
                if capacity(needed) > reserved.count { break }
                // Après une installation, le moteur met un moment à supprimer sa copie.
                if reserved.isEmpty, Date().timeIntervalSince(lastRelease) > 60 {
                    outcomes[port] = Outcome(ok: false, title: "Pas assez de place sur ce Mac", advice: "Il faut \(needed.fileSize) libres le temps de l'installation, il en reste \(reclaimable.fileSize).")
                    return false
                }
            }
            steps[port] = "En attente de place sur ce Mac : démarrera tout seul"
            try? await Task.sleep(for: .seconds(1))
            await readSpace()
        }
        waiting.removeFirst()
        reserved[port] = needed
        steps[port] = nil
        return true
    }

    /// Met le Mac en DFU, le retrouve dans Configurator et vérifie que le système lui convient. nil : impossible, et c'est expliqué.
    private func prepare(_ chosen: Port, for file: LocalFile) async -> Configurator.Mac? {
        let port = chosen.id
        guard await send(.dfu, to: port)?.ok == true else { return nil }
        steps[port] = "Lecture du modèle…"
        refresh()
        for attempt in 0..<15 {
            if attempt == 3 { await wakeConfigurator() }
            // Le Mac de ce port et pas un autre : il va être effacé.
            if let location = ports.first(where: { $0.id == port })?.location, location != 0,
               let mac = await Configurator.attached().first(where: { $0.locationID == location }) {
                guard isSame(chosen, as: mac.ECID) else {
                    outcomes[port] = Outcome(ok: false, title: "Ce n'est plus le même Mac sur le port \(port)", advice: "Rien n'a été effacé : vous aviez choisi celui qui a le numéro de série \(chosen.serialNumber ?? ""). Redémarrez celui-ci, ou relancez l'installation.")
                    return nil
                }
                learn(port, serial: nil, chip: mac.ECID)
                let model = mac.deviceType.map { Self.names[$0] ?? $0 } ?? "ce Mac"
                guard let type = mac.deviceType, !file.productTypes.isEmpty, !file.productTypes.contains(type) else {
                    if ports.first(where: { $0.id == port })?.viaDebugUSB == true { viaDebugUSB.insert(port) }
                    return mac
                }
                outcomes[port] = Outcome(ok: false, title: "Ce système ne convient pas au \(model)", advice: "\(file.name) n'est pas prévu pour ce modèle. Rien n'a été effacé : choisissez un autre système, ou redémarrez le Mac.")
                return nil
            }
            try? await Task.sleep(for: .seconds(1))
            refresh()
        }
        outcomes[port] = Outcome(ok: false, title: "Apple Configurator ne voit pas le Mac du port \(port)", advice: "Rien n'a été effacé. Quittez Apple Configurator, puis réessayez.")
        return nil
    }

    /// Configurator ne voit pas un Mac pourtant prêt : son moteur est sans doute sourd. On le relance, sauf si un Mac est en
    /// cours d'installation, par cette app ou par Configurator.
    func wakeConfigurator() async {
        guard tools.isEmpty, !isInstallingElsewhere, !(Agent.isAgent && Agent.appIsOpen) else { return }
        let done = await Configurator.restartEngine()
        Self.trace("configurator", done ? "moteur relancé\n" : "moteur occupé ou relancé à l'instant : laissé tranquille\n")
        guard done, !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.configurator.ui").isEmpty else { return }
        notice = Outcome(ok: true, title: "Apple Configurator remis en marche", advice: "Il ne voyait plus les Mac en DFU. Si sa fenêtre affiche un message, cliquez « Réessayer ».")
    }
    private var isInstallingElsewhere: Bool { ports.contains { $0.isBusy && !installing.contains($0.id) } }

    // MARK: Arrêt

    /// Arrête l'installation de ce port, ou la retire de la file d'attente.
    func stopInstall(_ port: Int) {
        guard installing.contains(port) else { return }
        stopped.insert(port)
        tools[port]?.terminate()
    }

    /// Sans cfgutil, le moteur de Configurator continuerait tout seul : on redémarre le Mac, ce qui fait échouer la suite, et on
    /// arrête le moteur s'il ne travaille que pour lui. Pas encore effacé, le Mac retrouve son système.
    private func stop(_ port: Int, erased: Bool) async {
        steps[port] = "Arrêt…"
        if tools.keys.allSatisfy({ $0 == port }), !isInstallingElsewhere { await Configurator.stopEngine() }
        steps[port] = nil
        await send(.restart, to: port, force: true)
        outcomes[port] = Outcome(ok: false, title: "Installation arrêtée", advice: erased ? "Le Mac du port \(port) n'a plus de système complet : relancez l'installation."
                                                                                         : "Le Mac du port \(port) n'avait pas encore été effacé : il redémarre avec son système.")
    }

    // MARK: Réponses de cfgutil

    /// Une ligne de cfgutil, avec ses noms d'origine. La progression va de 0 à 1 ; -1 : durée inconnue.
    struct Event: Decodable { let `Type`: String; let Progress: Double?; let Message, Detail, FailureReason: String? }

    nonisolated static func events(_ text: any StringProtocol) -> [Event] {
        text.split(separator: "\n").compactMap { try? JSONDecoder().decode(Event.self, from: Data($0.utf8)) }
    }

    private func follow(_ event: Event, _ port: Int, _ system: String) {
        guard event.Type == "Progress", let value = event.Progress, tools[port] != nil, !stopped.contains(port) else { return }
        if value > 0 {
            // L'étape « téléchargement » compte pour la moitié ; avec un IPSW déjà là, la barre de cfgutil s'arrête à 0,5.
            progress[port] = value > 0.5 ? value : value * 2
            steps[port] = "Installation de \(system)… \(Int(progress[port]! * 100)) %"
        } else if progress[port] ?? 0 > Self.unpacked {
            progress[port] = 1
            steps[port] = "Le Mac redémarre sur \(system)…"
        }
        refresh()
    }

    private static func failure(_ error: Event?, _ system: String) -> Outcome {
        let reason = [error?.Message, error?.FailureReason].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
        return Outcome(ok: false, title: "\(system) n'a pas pu être installé", advice: reason.ifEmpty("Le détail est dans le Journal.") + " Vérifiez le câble et la connexion à Internet (Apple autorise chaque installation), puis relancez.")
    }

    // MARK: Verrou partagé avec l'icône

    /// Un système est en train d'être installé sur ce port, par l'app.
    static func isInstalling(_ port: Int) -> Bool { SharedDownloads.lock("installation-\(port)", shared: true) == nil }
    /// Le contrôle ci-dessus tient le verrou un instant : on insiste.
    private static func takeInstallLock(_ port: Int) -> FileHandle? {
        for _ in 0..<10 {
            if let lock = SharedDownloads.lock("installation-\(port)") { return lock }
            usleep(10_000)
        }
        return nil
    }
}
