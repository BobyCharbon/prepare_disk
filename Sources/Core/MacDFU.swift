import AppKit
import Foundation
import Observation
import USBCPorts

/// Les Mac branchés en USB-C : mise en DFU et redémarrage. Le travail est fait par PrepareDiskDFU (DFU/Outil), lancé en
/// administrateur par l'assistant système ; ici, on choisit les ports, on suit ses étapes et on traduit son résultat.
/// L'installation d'un système est dans MacInstall.swift.
@MainActor
@Observable
final class MacDFU {
    enum Action: String { case dfu, restart = "redemarrer", show = "montrer" }

    /// Un port USB-C de ce Mac, et ce qui y est branché.
    struct Port: Identifiable, Equatable {
        let id: Int
        var partner: Partner
        var unauthorized = false
        /// Modèle du Mac s'il est connu, ou nom de l'appareil.
        var name = ""
        /// Emplacement USB, le même que dans Apple Configurator.
        var location = 0
        /// En DFU, mais Apple Configurator ne le voit pas (encore).
        var hidden = false
        /// Occupé, mais pas en train de recevoir un système : au début d'une installation, ou après un échec.
        var inRecovery = false
        /// Mac récent en DFU : il passe par l'appareil « Debug USB » jusqu'à la fin d'une installation.
        var viaDebugUSB = false
        /// Change à chaque fois que l'appareil USB disparaît et revient.
        var session: UInt64 = 0
        /// Change dès que le câble est débranché : ce n'est peut-être plus le même Mac.
        var connection = 0
        /// Numéro de série du Mac, s'il l'a déjà donné.
        var serialNumber: String?
        /// Système installé, vu depuis que le Mac est branché : « 27.3 » et « 26C62 ».
        var system: System?
        /// En récupération ou en cours d'installation : on ne l'interrompt pas sans confirmation.
        var isBusy: Bool { partner == PartnerBusy }
        var isMac: Bool { partner == PartnerMaybeMac || partner == PartnerDFU || isBusy }
    }
    struct System: Equatable { let version, build: String }
    struct Outcome: Hashable {
        let ok: Bool
        let title: String
        let advice: String
    }

    private(set) var ports: [Port] = []
    /// Étape en cours et dernier résultat de chaque port.
    var steps: [Int: String] = [:]
    var outcomes: [Int: Outcome] = [:]
    /// Ports dont le Mac reçoit un système, et avancement de 0 à 1 quand il est connu (MacInstall.swift).
    var installing: Set<Int> = []
    var progress: [Int: Double] = [:]
    var tools: [Int: Process] = [:]
    /// Début de la restauration de chaque port, puis sa durée une fois finie : affichée jusqu'à ce qu'on débranche le Mac.
    var restoreStart: [Int: Date] = [:]
    var restoreTime: [Int: TimeInterval] = [:]
    /// Installations qui attendent leur tour, celles qu'on arrête, et la place que chacune va prendre.
    var waiting: [Int] = []
    var stopped: Set<Int> = []
    var reserved: [Int: Int64] = [:]
    var lastRelease = Date.distantPast
    /// Place libre sur ce Mac : vraiment libre, et avec ce que macOS peut effacer de lui-même (voir `freeSpace`).
    var free: Int64 = 0
    var reclaimable: Int64 = 0
    /// Ports où l'on installe un Mac récent : s'il ne réapparaît pas à la fin, on le lui demande (voir `wake`).
    var viaDebugUSB: Set<Int> = []
    /// Pourquoi rien n'a été fait : aucun Mac, aucun port coché, configuration manquante…
    var notice: Outcome?
    /// Ports décochés : aucun ordre ne leur est envoyé.
    private(set) var unchecked = AppSettings.dfuUncheckedPorts

    var macs: [Port] { ports.filter(\.isMac) }
    /// Les Mac qui recevront l'ordre : sur un port coché, sans installation ni ordre en cours.
    var targets: [Port] { macs.filter { !unchecked.contains($0.id) && !$0.isBusy && steps[$0.id] == nil && !installing.contains($0.id) } }

    private let helper: Helper
    let log: LogStore
    let notifier: Notifier
    /// Dernière fois qu'un port avait quelque chose de branché, et un Mac en cours d'installation.
    private var lastSeen: [Int: Date] = [:]
    private var locked: Set<Int> = []
    private var isRevealing = false
    /// Depuis quand un Mac branché n'apparaît pas en USB, et ceux à qui on est en train de le demander.
    private var silentSince: [Int: Date] = [:]
    private var waking: Set<Int> = []
    private var wasLocked = false
    /// Réapparitions demandées d'office à chaque port. Chacune coupe son port un instant : on n'insiste pas.
    var wakes: [Int: Int] = [:]
    /// Branchement de chaque port quand sa restauration a passé 90 %. Il change dès que le Mac redémarre. Pris une seule fois :
    /// après ce redémarrage, le Mac peut avoir encore l'air occupé un instant.
    var connectionNearEnd: [Int: Int] = [:]
    var lastBusy: [Int: Date] = [:]
    /// Modèle du Mac de chaque port, une fois connu et jusqu'à ce qu'on le débranche.
    private var models: [Int: String] = [:]
    /// Pareil pour son numéro de série. Un Mac en DFU ne le donne pas, seulement son numéro de puce (ECID) : on retient les deux
    /// ensemble, pour le reconnaître la fois suivante.
    private var serials: [Int: String] = [:]
    private var chips: [Int: String] = [:]
    /// Système installé sur le Mac de chaque port. Oublié dès qu'on le débranche ou l'efface : il aura peut-être changé.
    var systems: [Int: System] = [:]
    private var isReading = false
    private var reads = 0
    private var knownSerials = UserDefaults.app.dictionary(forKey: "macSerials") as? [String: String] ?? [:]
    private var isIdentifying = false
    /// Par port : branchement USB que Configurator a bien vu, ou nombre de fois de suite qu'il ne l'a pas vu.
    private var confirmed: [Int: UInt64] = [:]
    private var unseen: [Int: Int] = [:]
    /// Par port : branchement USB sur lequel on sait que le Mac est démarré. « Debug USB » y reste, et le ferait passer pour un Mac
    /// en DFU dès que le service d'Apple se ferme.
    private var started: [Int: UInt64] = [:]

    init(helper: Helper, log: LogStore, notifier: Notifier) {
        self.helper = helper
        self.log = log
        self.notifier = notifier
    }

    // MARK: Ports

    /// Relit les ports (registre de macOS : rien n'est envoyé aux appareils).
    func refresh() {
        let choice = AppSettings.dfuUncheckedPorts   // l'app et l'icône ont le même choix
        if choice != unchecked { unchecked = choice }
        var raw = [USBCPort](repeating: USBCPort(), count: 8)
        let count = Int(usbc_ports(&raw, 8)), time = Date()
        let now = raw.prefix(count).map { port in
            let serial = withUnsafeBytes(of: port.serial) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            let name = withUnsafeBytes(of: port.name) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            return complete(Port(id: Int(port.number), partner: port.partner, unauthorized: port.unauthorized,
                                 name: name, location: Int(port.location), hidden: port.hidden,
                                 inRecovery: name.contains("Recovery"), viaDebugUSB: name == "Debug USB", session: port.session, connection: Int(port.connection)),
                            serial, started: port.started, at: time)
        }
        if now != ports { ports = now }
        if now.contains(where: { $0.partner == PartnerDFU && !$0.hidden && ($0.name.isEmpty || $0.viaDebugUSB && confirmed[$0.id] != $0.session) }) { identify() }
        if now.contains(where: \.hidden) { reveal() }
        if raw.prefix(count).contains(where: { $0.partner == PartnerMaybeMac && systems[Int($0.number)] == nil }) { readSystems() } else { reads = 0 }
        // Déverrouillé : un Mac qui a fini de s'installer pendant le verrouillage n'a pas de liaison avec ce Mac, et Configurator
        // ne le voit pas démarrer. Une nouvelle connexion suffit (mesuré : 1 s).
        let locked = Self.isScreenLocked
        if wasLocked && !locked { now.filter { tools[$0.id] != nil && hasRestarted($0) }.forEach { wake($0.id, force: true) } }
        wasLocked = locked
    }

    /// Écran de ce Mac verrouillé.
    static var isScreenLocked: Bool {
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        defer { IOObjectRelease(root) }
        return IORegistryEntryCreateCFProperty(root, "IOConsoleLocked" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool == true
    }

    /// Le Mac de ce port est branché, ou ne l'est plus que depuis un instant (un Mac qui redémarre disparaît aussi).
    func isPlugged(_ port: Int) -> Bool { Date().timeIntervalSince(lastSeen[port] ?? .distantPast) < Self.unplugged }

    /// Lit le modèle, le numéro de série et la version du système des Mac démarrés : macOS les connaît déjà, rien ne leur est envoyé.
    private func readSystems() {
        guard !isReading else { return }
        isReading = true
        reads += 1
        Task {
            await readFacts()
            try? await Task.sleep(for: .seconds(reads < 10 ? 2 : 15))   // un Mac éteint ne répondra pas
            isReading = false
        }
    }
    private func readFacts() async {
        for (port, facts) in await startedMacs() where ports.contains(where: { $0.id == port && $0.isMac && !$0.isBusy }) {
            guard let version = facts["OSVersion"] else { continue }
            systems[port] = System(version: version, build: facts["BuildVersion"] ?? "")
            if let type = facts["ProductType"] { models[port] = Self.names[type] ?? type }
            learn(port, serial: facts["SerialNumber"], chip: facts["UniqueChipID"].flatMap { UInt64($0) }.map { "0x" + String($0, radix: 16, uppercase: true) })
        }
    }

    /// Les Mac démarrés reliés à ce Mac, avec leur port et ce que macOS en sait (remotectl). Rien ne leur est envoyé.
    func startedMacs() async -> [(port: Int, facts: [String: String])] {
        let tool = "/usr/libexec/remotectl"
        let names = await Shell.run(tool, ["list"]).output.split(separator: "\n").compactMap { $0.split(separator: " ").dropFirst().first }
        var macs: [(port: Int, facts: [String: String])] = []
        for name in names {
            let text = await Shell.run(tool, ["show", String(name)]).output
            let facts = Dictionary(text.matches(of: #/(\w+) => (\S+)/#).map { (String($0.1), String($0.2)) }) { first, _ in first }
            guard facts["DeviceClass"] == "Mac", let serial = facts["SerialNumber"] else { continue }
            // Son port : celui de l'interface qui le relie à ce Mac, ou celui où son numéro de série est annoncé en USB.
            let linked = Int(usbc_port_of_interface(facts["InterfaceName"] ?? ""))
            if let port = linked > 0 ? linked : serials.first(where: { $0.value == serial })?.key { macs.append((port, facts)) }
        }
        return macs
    }

    /// Bouton « Identifier » : fait apparaître en USB un Mac allumé, qui met alors de 5 à 10 s à dire qui il est.
    func recognize(_ port: Int) async {
        guard await send(.show, to: port)?.ok == true, steps[port] == nil else { return }
        steps[port] = "Lecture du numéro de série…"
        outcomes[port] = nil
        defer { steps[port] = nil; refresh() }
        for _ in 0..<15 {
            refresh()
            // D'ici là, « Debug USB » le ferait passer pour un Mac en DFU.
            if let mac = ports.first(where: { $0.id == port }), mac.viaDebugUSB { started[port] = mac.session }
            await readFacts()
            if systems[port] != nil { return }
            try? await Task.sleep(for: .seconds(1))
        }
        outcomes[port] = Outcome(ok: false, title: "Le Mac du port \(port) n'a pas répondu", advice: "Il est peut-être éteint ou en veille : allumez-le, puis réessayez.")
    }

    /// Un Mac en DFU ou en installation reste invisible d'Apple Configurator si une autre app (navigateur, Spotify…) a ouvert
    /// l'appareil USB avant lui ; une installation peut alors rester bloquée à la fin, même lancée depuis Configurator.
    /// Rien n'est coupé ni envoyé au Mac.
    private func reveal() {
        guard !isRevealing, !(Agent.isAgent && Agent.appIsOpen) else { return }
        isRevealing = true
        Task.detached {
            try? await Task.sleep(for: .milliseconds(600))   // le temps que le service d'Apple le fasse lui-même, en général
            var raw = [USBCPort](repeating: USBCPort(), count: 8)
            let count = Int(usbc_ports(&raw, 8))
            let fixed = (0..<count).filter { raw[$0].hidden }.map { "port \(raw[$0].number) : \(usbc_reveal(&raw[$0]) ? "corrigé" : "échec")" }
            await MainActor.run {
                self.isRevealing = false
                if !fixed.isEmpty { Self.trace("invisible", fixed.joined(separator: "\n") + "\n") }
            }
        }
    }

    /// À la toute fin d'une installation lancée par l'app, le Mac redémarre et doit réapparaître en USB en 3 ou 4 s. Parfois
    /// il ne le fait pas, et Configurator l'attend sans fin : on le lui demande, sans le redémarrer ni toucher au câble.
    /// `force` : même s'il est visible, pour une nouvelle connexion.
    func wake(_ port: Int, force: Bool = false) {
        guard !waking.contains(port), helper.isReady else { return }
        waking.insert(port)
        Task {
            let output = await helper.run(["mac", Agent.appBundle.bundlePath, "montrer", String(port)] + (force ? ["force"] : [])).output
            Self.trace("montrer port \(port)\(force ? " (nouvelle connexion)" : "")", output)
            waking.remove(port)
            silentSince[port] = nil
        }
    }
    /// Combien de temps attendre avant chaque demande. Après la dernière, on n'y touche plus : un Mac figé sur la pomme ne
    /// réapparaîtrait pas mieux, et l'app couperait son port sans fin (vu le 18 décembre).
    private static let silences: [TimeInterval] = [6, 30, 60]

    /// Le Mac a fini de recevoir son système : cfgutil s'est arrêté, ou le Mac a redémarré depuis. Absent de l'USB sans avoir
    /// redémarré, il travaille peut-être encore, et couper son port casserait sa restauration.
    private func hasRestarted(_ port: Port) -> Bool {
        guard progress[port.id] ?? 0 > 0.9 else { return false }
        return tools[port.id]?.isRunning == false || connectionNearEnd[port.id].map { $0 != port.connection } ?? false
    }

    /// Complète ce que dit macOS avec ce qu'on savait déjà de ce port.
    private func complete(_ port: Port, _ serial: String, started isStarted: Bool, at time: Date) -> Port {
        var port = port
        if isStarted { started[port.id] = port.session }
        // Démarré sur son nouveau système : la restauration est finie, même si Configurator ne l'a pas encore vu.
        if isStarted, progress[port.id] ?? 0 > 0.9, let start = restoreStart.removeValue(forKey: port.id) { restoreTime[port.id] = time.timeIntervalSince(start) }
        if port.partner == PartnerDFU, started[port.id] == port.session { port.partner = PartnerMaybeMac }
        silentSince[port.id] = port.partner == PartnerMaybeMac && port.location == 0 ? silentSince[port.id] ?? time : nil
        if port.partner != PartnerNone || lastSeen[port.id] == nil { lastSeen[port.id] = time }
        if time.timeIntervalSince(lastSeen[port.id]!) > Self.unplugged {   // débranché (un Mac qui redémarre disparaît aussi, un instant)
            lastBusy[port.id] = nil
            (models[port.id], serials[port.id], chips[port.id], systems[port.id]) = (nil, nil, nil, nil)
            if !installing.contains(port.id) { restoreTime[port.id] = nil }
            if steps[port.id] == nil && outcomes[port.id] != nil { outcomes[port.id] = nil }
        }
        // Une installation passe par des moments où le Mac a l'air d'un Mac ordinaire, ou en DFU : il reste protégé.
        let lock = Self.isInstalling(port.id)   // par l'app, vue de l'icône
        if locked.contains(port.id) && !lock { lastBusy[port.id] = nil }
        if lock { locked.insert(port.id) } else { locked.remove(port.id) }
        if port.isBusy { (lastBusy[port.id], systems[port.id]) = (time, nil) }
        let asked = wakes[port.id] ?? 0
        if viaDebugUSB.contains(port.id), hasRestarted(port), asked < Self.silences.count, !waking.contains(port.id),
           let since = silentSince[port.id], time.timeIntervalSince(since) > Self.silences[asked] {
            wakes[port.id] = asked + 1
            wake(port.id)
        }
        if port.isMac, lock || time.timeIntervalSince(lastBusy[port.id] ?? .distantPast) < Self.busyHold { port.partner = PartnerBusy }
        if port.isMac {
            if let model = Self.model(serial) { models[port.id] = model }
            port.name = models[port.id] ?? ""
            learn(port.id, serial: Self.serialNumber(serial), chip: Self.chip(serial))
            port.serialNumber = serials[port.id]
            port.system = systems[port.id]
        }
        return port
    }
    private static let unplugged: TimeInterval = 3
    private static let busyHold: TimeInterval = 90   // mesuré : 11 s au plus entre deux étapes

    /// Complète ce qu'on sait du Mac de ce port, et retient quel numéro de série va avec quelle puce.
    func learn(_ port: Int, serial: String?, chip: String?) {
        if let chip { chips[port] = chip }
        if let serial { serials[port] = serial }
        guard let chip = chips[port] else { return }
        if let serial = serials[port], knownSerials[chip] != serial {
            knownSerials = (UserDefaults.app.dictionary(forKey: "macSerials") as? [String: String] ?? [:]).merging([chip: serial]) { $1 }
            UserDefaults.app.set(knownSerials, forKey: "macSerials")
        }
        serials[port] = serials[port] ?? knownSerials[chip]
    }

    /// Le numéro de série affiché quand on a choisi ce Mac va bien avec cette puce (ou on ne peut pas le savoir).
    func isSame(_ chosen: Port, as chip: String) -> Bool {
        let known = knownSerials.filter { $0.value == chosen.serialNumber }.keys
        return known.isEmpty || known.contains(chip)
    }

    /// Numéro de série, seul (Mac démarré) ou parmi d'autres informations (« … SRNM:[KT6FRHF0Q5] », en récupération).
    private static func serialNumber(_ text: String) -> String? {
        if let match = text.firstMatch(of: #/SRNM:\[([A-Z0-9]+)\]/#) { return String(match.1) }
        return text.wholeMatch(of: #/[A-Z0-9]{8,14}/#) == nil ? nil : text
    }
    /// Numéro unique de la puce, écrit comme dans Apple Configurator : « 0x141CEC0A20201C ».
    private static func chip(_ text: String) -> String? {
        text.firstMatch(of: #/ECID:0*([0-9A-Fa-f]+)/#).map { "0x" + $0.1.uppercased() }
    }

    /// Demande à Apple Configurator, s'il est installé, quels Mac il voit : il connaît leur modèle, et on découvre ainsi qu'il est sourd.
    private func identify() {
        guard !isIdentifying, Configurator.tool != nil else { return }
        isIdentifying = true
        Task {
            let macs = await Configurator.attached()
            for port in ports {
                let mac = macs.first { $0.locationID == port.location }
                if let mac {
                    confirmed[port.id] = port.session
                    learn(port.id, serial: nil, chip: mac.ECID)
                }
                if let type = mac?.deviceType { models[port.id] = Self.names[type] ?? type }
                let missing = mac == nil && port.partner == PartnerDFU && port.viaDebugUSB && !port.hidden
                unseen[port.id] = missing ? (unseen[port.id] ?? 0) + 1 : nil
            }
            if unseen.values.contains(3) { await wakeConfigurator() }   // au bout de 9 s, une seule fois par branchement
            for (port, count) in unseen where count >= 8 { started[port] = ports.first { $0.id == port }?.session }   // pas en DFU, finalement
            try? await Task.sleep(for: .seconds(2))
            isIdentifying = false
        }
    }

    func toggle(_ port: Int) {
        unchecked.formSymmetricDifference([port])
        AppSettings.dfuUncheckedPorts = unchecked
        notice = nil
    }

    /// Où est ce port sur un MacBook ; nil sur les Mac de bureau.
    static func place(_ port: Int) -> String? {
        isMacBook && (1...3).contains(port) ? ["à gauche, au fond", "à gauche, devant", "à droite"][port - 1] : nil
    }
    private static let isMacBook = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery")) != 0

    // MARK: Ordres

    /// Un clic : envoie l'ordre à tous les Mac des ports cochés, en même temps.
    func run(_ action: Action) async {
        refresh()
        let chosen = targets
        guard !chosen.isEmpty else { notice = nothingToDo; return }
        await withTaskGroup(of: Outcome?.self) { group in
            for port in chosen { group.addTask { await self.send(action, to: port.id) } }
            for await outcome in group { if let outcome, !NSApp.isActive { notifier.notify(outcome.title, outcome.advice, isError: !outcome.ok) } }
        }
    }

    /// Aucun Mac à qui envoyer l'ordre : pourquoi.
    private var nothingToDo: Outcome? {
        func list(_ ports: [Port]) -> String { (ports.count > 1 ? "les ports " : "le port ") + ports.map { String($0.id) }.formatted(.list(type: .and)) }
        if macs.isEmpty {
            let other = ports.first { $0.partner == PartnerOther && !unchecked.contains($0.id) }
            return other.map { Outcome(ok: false, title: "Ce n'est pas un Mac : « \($0.name.ifEmpty("appareil")) » (port \($0.id))",
                                       advice: "Par sécurité, l'app n'y touche pas. Branchez le Mac directement, sur son port DFU.") }
                ?? Outcome(ok: false, title: "Aucun Mac branché", advice: "Reliez les deux Mac directement, sans hub, avec un câble USB-C de charge.")
        }
        let free = macs.filter { steps[$0.id] == nil }
        if free.isEmpty { return nil }   // déjà en cours : l'étape est affichée
        let hidden = free.filter { unchecked.contains($0.id) }
        if !hidden.isEmpty { return Outcome(ok: false, title: "Aucun Mac sur les ports choisis", advice: "Il y en a un sur \(list(hidden)) : cochez pour lui envoyer l'ordre.") }
        return Outcome(ok: false, title: "Installation en cours sur \(list(free))",
                       advice: "Rien n'a été envoyé : l'interrompre oblige à tout recommencer. Pour le faire quand même : bouton ⋯ du port, dans Prepare Disk.")
    }

    /// Envoie l'ordre au Mac d'un port et suit ses étapes. `force` : même s'il est en cours d'installation.
    @discardableResult
    func send(_ action: Action, to port: Int, force: Bool = false) async -> Outcome? {
        guard steps[port] == nil else { return nil }
        steps[port] = "Recherche du Mac…"
        outcomes[port] = nil
        notice = nil
        defer { steps[port] = nil; refresh() }
        if !helper.isReady { await helper.check() }
        guard helper.isReady else {
            notice = Outcome(ok: false, title: "Configuration unique à faire",
                             advice: helper.error ?? "Ouvrez Prepare Disk et tapez le mot de passe administrateur une dernière fois (bandeau rouge en haut).")
            return notice
        }
        log.add("==> \(["dfu": "Mise en DFU", "montrer": "Réapparition en USB"][action.rawValue] ?? "Redémarrage") du Mac branché sur le port USB-C \(port)")
        var output = ""
        // Un Mac démarré qui a l'air d'être en DFU : l'outil croirait n'avoir rien à faire.
        let force = force || ports.contains { $0.id == port && $0.viaDebugUSB && $0.session == started[port] }
        _ = await Shell.stream("/usr/bin/sudo", ["-n", Helper.path, "mac", Agent.appBundle.bundlePath, action.rawValue, String(port)] + (force ? ["force"] : [])) { text in
            output += text
            if let line = Self.lines(text).last { Task { @MainActor in self.follow(line, port) } }
        }
        output.split(separator: "\n").forEach { log.add(String($0)) }   // le détail, dans le Journal
        Self.trace("\(action.rawValue) port \(port)", output)
        if action != .show { lastBusy[port] = nil }
        let outcome = Self.outcome(action, Self.lines(output).last, port: port)
        // Un DFU réussi se voit à l'état du port ; « redémarre » n'est vrai qu'un moment.
        if !outcome.ok || action != .dfu { outcomes[port] = outcome }
        if outcome.ok { Task { try? await Task.sleep(for: .seconds(15)); if outcomes[port] == outcome { outcomes[port] = nil } } }
        return outcome
    }

    /// Garde une trace de chaque demande (logs/dfu.log), pour comprendre après coup un Mac qui résiste.
    static func trace(_ title: String, _ output: String) {
        let file = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support/PrepareDisk/logs/dfu.log")
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let before = ((try? String(contentsOf: file, encoding: .utf8)) ?? "").suffix(200_000)
        try? (before + "=== \(Date().formatted(.iso8601)) \(title)\n" + output).write(to: file, atomically: true, encoding: .utf8)
    }

    // MARK: Réponses de PrepareDiskDFU

    private struct Line: Decodable { let etape, resultat, nom, serie: String?; let essai: Int? }

    private nonisolated static func lines(_ text: String) -> [Line] {
        text.split(separator: "\n").compactMap { try? JSONDecoder().decode(Line.self, from: Data($0.utf8)) }
    }

    private func follow(_ line: Line, _ port: Int) {
        guard steps[port] != nil, let name = line.etape else { return }
        let retry = (line.essai ?? 1) > 1 ? " (essai \(line.essai!))" : ""
        switch name {
        case "contact": steps[port] = "Contact avec le Mac…" + retry
        case "envoi": steps[port] = "Envoi de l'ordre…" + retry
        case "montrer": steps[port] = "On lui demande de réapparaître…" + retry
        case "attente": steps[port] = "Le Mac redémarre en DFU…" + retry
        case "invisible": steps[port] = "Une autre app occupe la connexion : correction…"
        case "rebranchement": steps[port] = "Il tarde à apparaître : nouvelle connexion, sans toucher au câble…"
        case "controleur": steps[port] = "Le port USB-C de ce Mac ne répondait plus : réinitialisé…"
        case "autorisation": steps[port] = "Cliquez « Autoriser » dans la fenêtre de macOS"
        default: break
        }
        refresh()
    }

    private static func outcome(_ action: Action, _ line: Line?, port: Int) -> Outcome {
        func problem(_ title: String, _ advice: String) -> Outcome { Outcome(ok: false, title: title, advice: advice) }
        switch line?.resultat {
        case "ok" where action == .dfu:
            return Outcome(ok: true, title: "\(line?.serie.flatMap(model) ?? "Le Mac du port \(port)") est en DFU", advice: "Prêt à recevoir un système, ici ou avec Apple Configurator.")
        case "invisible":
            return problem("Le Mac est en DFU, mais Apple Configurator ne le voit pas", "Une autre app occupe la connexion USB : quittez les navigateurs et Spotify, puis réessayez.")
        case "ok" where action == .show:
            return Outcome(ok: true, title: "Le Mac du port \(port) est visible en USB", advice: "Apple Configurator peut continuer.")
        case "ok":
            return Outcome(ok: true, title: "Le Mac du port \(port) redémarre", advice: "L'ordre a été accepté.")
        case "rien":
            return problem("Aucun Mac branché sur le port \(port)", "Reliez les deux Mac directement, sans hub, avec un câble USB-C de charge.")
        case "pas-un-mac":
            return problem("Ce n'est pas un Mac : « \((line?.nom ?? "").ifEmpty("appareil")) »", "Par sécurité, l'app n'y touche pas. Branchez le Mac directement, sur son port DFU.")
        case "mauvais-port":
            return problem("Mauvais port sur l'autre Mac", "Il répond, mais ce port n'est pas son port DFU : déplacez le câble (voir « Où brancher le câble »).")
        case "sans-reponse":
            return problem("Le Mac ne répond pas", "Vérifiez que le câble est sur son port DFU et qu'il transmet les données. Si sa batterie est vide, branchez-le aussi sur secteur quelques minutes, puis réessayez.")
        case "pas-de-dfu":
            return problem("Le Mac a reçu l'ordre mais n'apparaît pas en DFU", "Débranchez le câble, rebranchez-le et réessayez. Si ça recommence, changez de câble : Thunderbolt 3 ne convient pas.")
        case "autorisation":
            return problem("macOS bloque l'accessoire", "Cliquez « Autoriser » dans la fenêtre de macOS, puis réessayez. Pour ne plus avoir la question : Réglages Système › Confidentialité et sécurité › Accessoires.")
        case "installation":
            return problem("Installation en cours", "Rien n'a été envoyé : interrompre une installation oblige à tout recommencer.")
        case "incompatible":
            return problem("Ce Mac ne peut pas en mettre un autre en DFU", "Il faut un Mac Apple Silicon.")
        case "controleur":
            return problem("Le port USB-C \(port) de ce Mac ne répond pas", "Débranchez le câble, attendez quelques secondes, rebranchez-le et réessayez.")
        case "occupe":
            return problem("Déjà en cours", "Une autre demande est en train d'être faite sur ce port.")
        default:
            return problem("L'opération a échoué", "Le détail est dans le Journal de Prepare Disk.")
        }
    }

    // MARK: Modèle du Mac en DFU

    /// En DFU, un Mac annonce sa puce et sa carte : « CPID:8103 … BDID:26 … ECID:… ».
    private static func model(_ serial: String) -> String? {
        guard let chip = serial.firstMatch(of: #/CPID:([0-9A-Fa-f]+)/#)?.1.lowercased(),
              let board = serial.firstMatch(of: #/BDID:([0-9A-Fa-f]+)/#)?.1.lowercased() else { return nil }
        let number = { (text: String) in Int(text, radix: 16) ?? 0 }
        return names["\(number(chip))-\(number(board))"] ?? (chip == "8012" ? "Mac (puce T2)" : "Mac Apple Silicon")
    }

    static var names = UserDefaults.app.dictionary(forKey: "macBoardNames") as? [String: String] ?? [:]

    /// Noms commerciaux de chaque couple puce-carte et de chaque identifiant (« Mac17,5 »), gardés pour fonctionner sans connexion.
    static func loadNames() async {
        struct Item: Decodable {
            struct Board: Decodable { let cpid, bdid: Int? }
            let name, identifier: String
            let boards: [Board]?
        }
        guard let (data, _) = try? await URLSession.shared.data(from: URL(string: "https://api.ipsw.me/v4/devices")!),
              let items = try? JSONDecoder().decode([Item].self, from: data) else { return }
        for item in items where item.name.contains("Mac") {
            names[item.identifier] = item.name
            for board in item.boards ?? [] { if let chip = board.cpid, let id = board.bdid { names["\(chip)-\(id)"] = item.name } }
        }
        UserDefaults.app.set(names, forKey: "macBoardNames")
    }
}
