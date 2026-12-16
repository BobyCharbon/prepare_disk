import CryptoKit
import Foundation
import Network
import Observation

/// Un téléchargement de la file d'attente.
@MainActor
@Observable
final class DownloadJob: Identifiable {
    enum Kind {
        case macOS(Installer)
        case ipsw(Firmware, destination: String)
    }
    enum State: Equatable {
        case queued, running, verifying, done, failed(String), cancelled
    }

    let id = UUID()
    let created = Date()
    let kind: Kind
    let title: String
    var state: State = .queued
    var progress: Double = 0
    var totalBytes: Int64
    var speed: Double = 0          // octets / seconde
    var startedAt: Date?
    /// Essai en cours (un téléchargement raté est relancé tout seul, jusqu'à `maxAttempts`).
    var attempt = 1
    static let maxAttempts = 3
    /// Raison du dernier échec, affichée pendant l'attente du nouvel essai.
    var retryReason: String?
    /// Le dernier échec vient d'une coupure réseau : on attend le retour de la connexion, sans compter d'essai.
    var networkLost = false
    /// L'autre processus (l'app ou l'icône) télécharge déjà ce fichier : on attend qu'il finisse.
    var waitingForOther = false
    /// Dernière mesure (date, octets reçus) pour calculer la vitesse actuelle.
    var sample: (date: Date, bytes: Double)?

    var cancel: (() -> Void)?

    init(kind: Kind) {
        self.kind = kind
        switch kind {
        case let .macOS(i):
            title = "macOS \(i.name) \(i.version)"
            totalBytes = i.sizeBytes
        case let .ipsw(f, destination):
            title = "IPSW \((destination as NSString).deletingLastPathComponent.split(separator: "/").last.map(String.init) ?? f.identifier) \(f.version)"
            totalBytes = f.filesize
        }
    }

    var isFinished: Bool {
        switch state { case .done, .failed, .cancelled: return true; default: return false }
    }
    var eta: TimeInterval? {
        guard state == .running, speed > 0 else { return nil }
        return Double(totalBytes) * (1 - progress) / speed
    }
    /// Clé pour ne pas mettre deux fois la même chose en file.
    var key: String {
        switch kind {
        case let .macOS(i): return "macos-" + i.version
        case let .ipsw(f, d): return "ipsw-" + f.id + d
        }
    }
    /// Rang habituel dans la file, le plus grand d'abord (comparaison `.numeric`), du plus récent au moins récent :
    /// les Mac (pour chaque version, l'IPSW puis l'installateur), puis les iPad, en commençant par l'A16 (iPad15,7).
    var rank: String {
        switch kind {
        case let .macOS(i): return "2 \(i.version) 1 \(key)"
        case let .ipsw(f, _) where f.identifier.hasPrefix("iPad"): return "1 \(f.identifier) \(f.version) \(key)"
        case let .ipsw(f, _): return "2 \(f.version) 2 \(key)"
        }
    }
}

/// Suit la connexion réseau (Wi-Fi coupé, câble débranché…).
final class NetworkWatcher: @unchecked Sendable {
    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var online = true

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            self?.lock.lock(); self?.online = path.status == .satisfied; self?.lock.unlock()
        }
        monitor.start(queue: DispatchQueue(label: "reseau"))
    }

    var isOnline: Bool { lock.lock(); defer { lock.unlock() }; return online }

    /// Erreurs dues à la connexion (et non au fichier ou au serveur).
    static func isConnectionError(_ error: Error) -> Bool {
        let codes: [URLError.Code] = [.notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotFindHost,
                                      .cannotConnectToHost, .dnsLookupFailed, .dataNotAllowed, .internationalRoamingOff,
                                      .secureConnectionFailed, .cannotLoadFromNetwork]
        return (error as? URLError).map { codes.contains($0.code) } ?? false
    }
}

/// Un téléchargement vu par un autre processus (l'icône de la barre des menus voit ceux de l'app, et inversement).
struct SharedDownload: Codable, Identifiable, Equatable {
    let key: String
    let title: String
    let progress: Double
    let verifying: Bool
    var total: Int64 = 0
    var speed: Double = 0          // octets / seconde
    var eta: TimeInterval?
    var pid: Int32 = 0             // processus qui télécharge (pour lui demander d'annuler)
    var rank: String?              // voir DownloadJob.rank
    var id: String { key }
}

/// État des téléchargements de chaque processus, dans un petit fichier par processus, réécrit chaque seconde.
enum SharedDownloads {
    private static let folder = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support/PrepareDisk/downloads")

    @MainActor
    static func shared(_ job: DownloadJob) -> SharedDownload {
        SharedDownload(key: job.key, title: job.title, progress: job.progress, verifying: job.state == .verifying,
                       total: job.totalBytes, speed: job.speed, eta: job.eta, pid: getpid(), rank: job.rank)
    }

    @MainActor
    static func publish(_ jobs: [DownloadJob]) {
        let file = folder.appendingPathComponent("\(getpid()).json")
        // Un téléchargement qui attend l'autre processus n'est pas annoncé : sinon chacun attendrait l'autre.
        let active = jobs.filter { !$0.isFinished && !$0.waitingForOther }
        if active.isEmpty { try? FileManager.default.removeItem(at: file); return }
        let shared = active.map(shared)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? JSONEncoder().encode(shared).write(to: file, options: .atomic)
    }

    /// Demande au processus qui télécharge d'annuler ce téléchargement.
    static func requestCancel(_ download: SharedDownload) {
        let folder = folder.appendingPathComponent("cancel-\(download.pid)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = Data(download.key.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_")
        FileManager.default.createFile(atPath: folder.appendingPathComponent(name).path, contents: nil)
    }

    /// Annulations demandées à ce processus par un autre (lues puis effacées).
    static func takeCancelRequests() -> Set<String> {
        let folder = folder.appendingPathComponent("cancel-\(getpid())")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        try? FileManager.default.removeItem(at: folder)
        return Set(names.compactMap { Data(base64Encoded: $0.replacingOccurrences(of: "_", with: "/")).map { String(decoding: $0, as: UTF8.self) } })
    }

    /// Un seul processus à la fois écrit un fichier : deux l'abîmeraient. Le verrou tient tant que le fichier renvoyé
    /// est ouvert ; macOS le libère d'office si le processus s'arrête. nil : l'autre processus l'a déjà.
    /// `shared` : pour seulement regarder s'il est pris ; plusieurs peuvent regarder à la fois.
    static func lock(_ key: String, shared: Bool = false) -> FileHandle? {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = Insecure.SHA1.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined() + ".lock"
        let file = open(folder.appendingPathComponent(name).path, O_CREAT | O_RDWR | (shared ? O_SHLOCK : O_EXLOCK) | O_NONBLOCK | O_CLOEXEC, 0o644)
        if file < 0 { return errno == EWOULDBLOCK ? nil : .nullDevice }   // dossier inaccessible : on télécharge quand même
        return FileHandle(fileDescriptor: file, closeOnDealloc: true)
    }

    /// Les téléchargements des autres processus encore en vie (fichier récent).
    static func others() -> [SharedDownload] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { $0.hasSuffix(".json") }.flatMap { name -> [SharedDownload] in
            let url = folder.appendingPathComponent(name)
            guard let pid = Int32((name as NSString).deletingPathExtension), pid != getpid() else { return [] }
            let fresh = ((try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate)
                .map { Date().timeIntervalSince($0) < 10 } ?? false
            guard kill(pid, 0) == 0, fresh else { try? FileManager.default.removeItem(at: url); return [] }
            return (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([SharedDownload].self, from: $0) } ?? []
        }
    }
}

/// File d'attente des téléchargements : les premiers de la file (voir `queue`) se téléchargent en même temps.
@MainActor
@Observable
final class DownloadManager {
    private let settings: AppSettings
    private let library: Library
    private let notifier: Notifier
    var jobs: [DownloadJob] = []
    /// Téléchargements faits par un autre processus (l'icône de la barre des menus), relus toutes les 2 secondes.
    var external: [SharedDownload] = []
    /// Pour trouver le paquet officiel d'un macOS dans le catalogue d'Apple.
    weak var catalog: Catalog?
    /// Appelé quand la file est vide après au moins un téléchargement réussi (nettoyage des anciennes versions).
    var onFinished: (() async -> Void)?
    /// Téléchargements simultanés, app et icône ensemble.
    static let maxParallel = 3
    private var runningCount = 0
    /// Téléchargements déjà lancés : « en attente » pendant une pause avant un nouvel essai, ils ne doivent pas
    /// être relancés une seconde fois.
    private var started: Set<UUID> = []
    /// Empêche la mise en veille tant qu'un téléchargement tourne.
    private var awake: NSObjectProtocol?
    private var succeededSinceIdle = false

    init(settings: AppSettings, library: Library, notifier: Notifier) {
        self.settings = settings
        self.library = library
        self.notifier = notifier
    }

    var active: [DownloadJob] { jobs.filter { !$0.isFinished } }
    var current: DownloadJob? { jobs.first { $0.state == .running || $0.state == .verifying } }

    // MARK: Ordre et pause

    /// Choix de l'utilisateur, partagés avec l'autre processus (voir AppSettings) et relus par `refresh()`.
    private(set) var pausedKeys = AppSettings.pausedDownloads
    private(set) var manualOrder = AppSettings.downloadOrder

    private var ranks: [String: String] {
        Dictionary(active.map { ($0.key, $0.rank) } + external.map { ($0.key, $0.rank ?? "") }, uniquingKeysWith: { mine, _ in mine })
    }
    private static func isBefore(_ a: String?, _ b: String?) -> Bool {
        (a ?? "").compare(b ?? "", options: .numeric) == .orderedDescending
    }

    /// Toute la file, d'ici et de l'autre processus, dans l'ordre de téléchargement : ce qui a été placé à la main,
    /// puis le reste dans l'ordre habituel.
    var queue: [String] {
        let ranks = ranks, placed = manualOrder.filter { ranks[$0] != nil }
        return placed + ranks.keys.filter { !placed.contains($0) }.sorted { Self.isBefore(ranks[$0], ranks[$1]) }
    }

    /// Mon téléchargement pour cette clé, s'il avance ou si l'autre processus n'a pas le même.
    func mine(_ key: String) -> DownloadJob? {
        active.first { job in
            job.key == key && (job.state == .running || job.state == .verifying || !external.contains { $0.key == key })
        }
    }

    /// Avancement de toute la file, dans l'ordre ; une seule fois ce que l'app et l'icône ont toutes les deux.
    var rows: [SharedDownload] {
        queue.compactMap { key in mine(key).map(SharedDownloads.shared) ?? external.first { $0.key == key } }
    }

    /// Change l'ordre de la file. Seul le début est retenu, jusqu'au dernier déplacé : la suite garde l'ordre
    /// habituel, et ce qui s'ajoutera plus tard y prendra sa place. Vide : tout redevient habituel.
    func setOrder(_ keys: [String]) {
        let ranks = ranks
        var end = keys.count
        while end > 1, Self.isBefore(ranks[keys[end - 2]], ranks[keys[end - 1]]) { end -= 1 }
        AppSettings.downloadOrder = Array(keys.prefix(max(end - 1, 0)))
        refresh()
    }

    /// Place ce téléchargement en tête de la file (et le sort de pause).
    func putFirst(_ key: String) {
        AppSettings.pausedDownloads.remove(key)
        setOrder([key] + queue.filter { $0 != key })
    }

    /// Il reste quelque chose à télécharger : ce qui est en pause n'empêche pas de mettre l'app à jour.
    var isBusy: Bool { active.contains { !pausedKeys.contains($0.key) } }

    /// Met un téléchargement en pause, ou le reprend où il en était.
    func setPaused(_ key: String, _ paused: Bool) {
        if paused { AppSettings.pausedDownloads.insert(key) } else { AppSettings.pausedDownloads.remove(key) }
        refresh()
    }

    /// En pause, ou pas encore son tour. Une pause ou une vérification laisse sa place au suivant.
    func mustWait(_ key: String) -> Bool {
        if pausedKeys.contains(key) { return true }
        let verifying = active.filter { $0.state == .verifying }.map(\.key) + external.filter(\.verifying).map(\.key)
        if verifying.contains(key) { return false }
        return !queue.filter { !pausedKeys.contains($0) && !verifying.contains($0) }.prefix(Self.maxParallel).contains(key)
    }

    /// Appelé toutes les 1 à 2 secondes : lit ce que fait et demande l'autre processus, applique les pauses et
    /// l'ordre, et partage l'avancement.
    func refresh() {
        // Écrits seulement s'ils ont changé : sinon la page se redessinerait chaque seconde, même pendant qu'on y glisse
        // une ligne.
        let (others, paused, order) = (SharedDownloads.others(), AppSettings.pausedDownloads, AppSettings.downloadOrder)
        if external != others { external = others }
        if pausedKeys != paused { pausedKeys = paused }
        if manualOrder != order { manualOrder = order }
        // Annulations demandées depuis l'app (ou depuis l'icône).
        let cancels = SharedDownloads.takeCancelRequests()
        for job in active where cancels.contains(job.key) { cancel(job) }
        stopForPause()
        // Pas annulé : il retourne dans la file et reprendra où il en était.
        for job in jobs where job.state == .running && mustWait(job.key) {
            job.state = .queued
            job.speed = 0
            job.cancel?()
        }
        schedule()
        SharedDownloads.publish(jobs)
    }

    /// Ajoute un téléchargement (ou renvoie celui déjà en cours pour la même chose).
    /// Demandé à la main, il sort de pause ; relancé automatiquement, il y reste.
    @discardableResult
    func enqueue(_ kind: DownloadJob.Kind, automatic: Bool = false) -> DownloadJob {
        let job = DownloadJob(kind: kind)
        if !automatic && AppSettings.pausedDownloads.contains(job.key) { setPaused(job.key, false) }
        if let existing = jobs.first(where: { $0.key == job.key && !$0.isFinished }) { return existing }
        jobs.append(job)
        schedule()
        return job
    }

    func retry(_ job: DownloadJob) { enqueue(job.kind) }

    func clearFinished() { jobs.removeAll { $0.isFinished } }

    /// Attend la fin des téléchargements donnés ; true s'ils ont tous réussi.
    func wait(for jobs: [DownloadJob]) async -> Bool {
        while jobs.contains(where: { !$0.isFinished }) {
            try? await Task.sleep(for: .milliseconds(500))
        }
        return jobs.allSatisfy { $0.state == .done }
    }

    /// Lance les téléchargements dont c'est le tour.
    private func schedule() {
        while let job = nextJob() {
            if awake == nil {
                awake = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated],
                                                              reason: "Téléchargement des versions validées")
                // Partage l'avancement chaque seconde (l'icône de la barre des menus l'affiche en direct).
                let session = awake
                Task {
                    while awake === session {
                        refresh()
                        try? await Task.sleep(for: .seconds(1))
                    }
                    SharedDownloads.publish(jobs)   // ceux en pause restent visibles dans l'autre processus
                }
            }
            runningCount += 1
            started.insert(job.id)
            job.state = .running
            Task {
                await run(job)
                started.remove(job.id)
                runningCount -= 1
                if job.state == .done { forget(job.key) }
                schedule()
                if runningCount == 0 {
                    if let awake { ProcessInfo.processInfo.endActivity(awake); self.awake = nil }
                    notifier.setDockProgress(nil)
                    await library.scan()
                    if succeededSinceIdle { succeededSinceIdle = false; await onFinished?() }
                }
            }
        }
    }

    private func nextJob() -> DownloadJob? {
        // softwareupdate ne sait pas télécharger deux macOS à la fois (les paquets d'Apple, si).
        func needsSoftwareUpdate(_ job: DownloadJob) -> Bool {
            if case let .macOS(installer) = job.kind { return catalog?.packages[installer.build] == nil }
            return false
        }
        let busy = jobs.contains { needsSoftwareUpdate($0) && ($0.state == .running || $0.state == .verifying) }
        return jobs.first {
            $0.state == .queued && !started.contains($0.id) && !mustWait($0.key) && !(busy && needsSoftwareUpdate($0))
        }
    }

    /// Un téléchargement, relancé tout seul en cas d'échec (jusqu'à `maxAttempts` essais).
    private func run(_ job: DownloadJob) async {
        // Deux processus qui écrivent le même fichier partiel l'abîment : on laisse l'autre finir. Le verrou départage
        // deux départs au même moment (fin d'une pause, tour qui arrive).
        func takeLock() -> FileHandle? {
            SharedDownloads.others().contains { $0.key == job.key } ? nil : SharedDownloads.lock(job.key)
        }
        var lock = takeLock()
        defer { try? lock?.close() }
        if lock == nil {
            job.waitingForOther = true
            job.state = .queued
            while lock == nil && job.state != .cancelled && !mustWait(job.key) {
                try? await Task.sleep(for: .seconds(2))
                lock = takeLock()
            }
            job.waitingForOther = false
            if job.state == .cancelled || mustWait(job.key) { return }
            await library.scan()
            if isAlreadyThere(job) {
                job.progress = 1
                job.state = .done
                return
            }
        }
        while true {
            // Annulé, mis en pause ou doublé avant le départ ou pendant une attente (réseau, nouvel essai).
            if job.state == .cancelled { return }
            if mustWait(job.key) { job.state = .queued; return }
            job.state = .running
            job.startedAt = Date()
            job.sample = nil
            job.speed = 0
            switch job.kind {
            case let .macOS(installer): await runMacOS(job, installer)
            case let .ipsw(firmware, destination): await runIPSW(job, firmware, destination)
            }
            // Coupure réseau : ce n'est pas un échec. On attend que la connexion revienne, puis on reprend
            // où on en était (fichier partiel), aussi longtemps qu'il faut.
            if case .failed = job.state, job.networkLost {
                job.networkLost = false
                job.retryReason = "connexion perdue : reprise dès le retour du réseau"
                job.speed = 0
                job.state = .queued
                while !network.isOnline && job.state != .cancelled { try? await Task.sleep(for: .seconds(2)) }
                if job.state == .cancelled { return }
                try? await Task.sleep(for: .seconds(3))   // laisse la connexion se stabiliser
                continue
            }
            // Vraie erreur : on recommence (après une pause), sauf au dernier essai.
            guard case let .failed(reason) = job.state, job.attempt < DownloadJob.maxAttempts else { break }
            job.attempt += 1
            job.retryReason = reason
            job.progress = 0
            job.speed = 0
            job.state = .queued        // reste « en cours » pour ceux qui attendent ce téléchargement
            try? await Task.sleep(for: .seconds(10 * (job.attempt - 1)))
            if job.state == .cancelled { return }
        }
        switch job.state {
        case .done:
            succeededSinceIdle = true
            notifier.notify("Téléchargement terminé", job.title)
        case let .failed(reason): notifier.notify("Téléchargement échoué", "\(job.title) : \(reason)", isError: true)
        default: break
        }
    }

    /// Le fichier est arrivé (téléchargé par l'autre processus).
    private func isAlreadyThere(_ job: DownloadJob) -> Bool {
        switch job.kind {
        case let .macOS(installer): return library.installer(matching: installer)?.path.hasPrefix(settings.intelFolder + "/") == true
        case let .ipsw(_, destination): return FileManager.default.fileExists(atPath: destination)
        }
    }

    /// État du réseau, suivi en continu.
    private let network = NetworkWatcher()

    /// Échec d'un téléchargement : coupure réseau (on attendra) ou vraie erreur (comptée).
    private func fail(_ job: DownloadJob, _ error: Error) {
        guard job.state == .running else { return }   // arrêté exprès (pause, ordre changé) : il attend dans la file
        job.networkLost = NetworkWatcher.isConnectionError(error) || !network.isOnline
        job.state = .failed(error.localizedDescription)
    }

    private func update(_ job: DownloadJob, progress: Double) {
        guard job.state == .running, progress > job.progress else { return }
        job.progress = min(progress, 1)
        // Vitesse actuelle : octets reçus depuis la dernière mesure, lissée sur quelques secondes. (Une moyenne
        // depuis le début se trompe après une reprise et quand les téléchargements se partagent la connexion.)
        let bytes = Double(job.totalBytes) * job.progress, now = Date()
        if let sample = job.sample {
            let elapsed = now.timeIntervalSince(sample.date)
            if elapsed >= 1 {
                let current = max(0, (bytes - sample.bytes) / elapsed)
                job.speed = job.speed == 0 ? current : job.speed * 0.85 + current * 0.15
                job.sample = (now, bytes)
            }
        } else {
            job.sample = (now, bytes)
        }
        // Progression globale de tous les téléchargements en cours, dans le Dock.
        let running = jobs.filter { $0.state == .running }
        let total = running.reduce(0) { $0 + Double($1.totalBytes) }
        if total > 0 { notifier.setDockProgress(running.reduce(0) { $0 + Double($1.totalBytes) * $1.progress } / total) }
    }

    // MARK: macOS (softwareupdate, l'installateur arrive dans /Applications)

    private func runMacOS(_ job: DownloadJob, _ installer: Installer) async {
        if let package = catalog?.packages[installer.build] { return await runPackage(job, installer, package) }
        var process: Process?
        job.cancel = { process?.terminate() }
        job.progress = 0   // softwareupdate ne sait pas reprendre : il recommence à zéro
        let status = await Shell.stream("/usr/sbin/softwareupdate",
                                        ["--fetch-full-installer", "--full-installer-version", installer.version],
                                        onStart: { process = $0 }) { text in
            Task { @MainActor in
                if let m = text.matches(of: #/([\d.]+)%/#).last, let value = Double(m.1) {
                    self.update(job, progress: value / 100)
                }
            }
        }
        job.cancel = nil
        guard job.state == .running else { return }   // annulé, en pause ou doublé
        await library.scan()
        // softwareupdate dépose l'installateur dans /Applications : on le range dans OS/MacOS/Intel.
        if status == 0, let app = library.installers.first(where: { $0.version == installer.version && $0.path.hasPrefix("/Applications/") }) {
            await library.move(app.path, to: settings.installerPath(name: installer.name, version: installer.version))
            await library.scan()
        }
        if status == 0, library.installer(matching: installer) != nil {
            job.progress = 1
            job.state = .done
        } else {
            job.state = .failed(status == 0 ? "installateur introuvable après téléchargement" : "softwareupdate a échoué (code \(status))")
        }
    }

    // MARK: macOS (paquet officiel d'Apple, sans mot de passe)

    /// Télécharge InstallAssistant.pkg (en morceaux parallèles), vérifie la signature d'Apple, puis assemble
    /// « Install macOS ….app » directement dans OS/MacOS/Intel : ni /Applications, ni mot de passe.
    private func runPackage(_ job: DownloadJob, _ installer: Installer, _ package: InstallerPackage) async {
        let fm = FileManager.default
        // Dossier de travail au nom du build : un téléchargement interrompu y reprend.
        let work = URL(fileURLWithPath: settings.intelFolder).appendingPathComponent(".\(package.build).work")
        try? fm.createDirectory(at: work, withIntermediateDirectories: true)
        var keepForResume = true
        defer { if !keepForResume { try? fm.removeItem(at: work) } }
        // Le paquet devient l'image système : il ne faut que sa taille (plus l'app extraite, ≈ 100 Mo).
        let free = (try? work.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage ?? .max
        let already = (try? fm.attributesOfItem(atPath: work.appendingPathComponent("InstallAssistant.pkg").path)[.size] as? Int64) ?? 0
        let needed = package.size + 500_000_000
        guard free + already > needed else {
            job.state = .failed("espace disque insuffisant (\(needed.fileSize) nécessaires)")
            return
        }
        let pkg = work.appendingPathComponent("InstallAssistant.pkg")
        let downloader = SegmentedDownloader()
        job.cancel = { downloader.cancel() }
        job.totalBytes = package.size
        let result = await downloader.download(package.url, size: package.size, to: pkg) { written, total in
            Task { @MainActor in self.update(job, progress: Double(written) / Double(max(total, 1)) * 0.95) }
        }
        job.cancel = nil
        if job.state == .cancelled { return }
        if case let .failure(error) = result { fail(job, error); return }
        keepForResume = false   // téléchargé : quoi qu'il arrive ensuite, on ne réutilisera pas ce dossier

        // Certification : paquet signé par Apple (sa table des matières, signée, contient l'empreinte de chaque
        // fichier, que xar vérifie à l'extraction), puis installateur complet contrôlé (voir certifyInstaller).
        job.state = .verifying
        let signature = await Shell.run("/usr/sbin/pkgutil", ["--check-signature", pkg.path])
        guard signature.status == 0, signature.output.contains("signed Apple Software") else {
            job.state = .failed("paquet non signé par Apple, il sera retéléchargé")
            return
        }
        // Seule l'app (Payload, ≈ 60 Mo) est extraite. Le paquet signé lui-même devient l'image système, comme le
        // fait le script d'Apple : l'image extraite du paquet, elle, n'est pas signée, et l'installateur la
        // refuserait au démarrage (« endommagé »).
        let out = work.appendingPathComponent("out")
        try? fm.removeItem(at: out)
        try? fm.createDirectory(at: out, withIntermediateDirectories: true)
        guard await Shell.run("/usr/bin/xar", ["-xf", pkg.path, "-C", out.path, "Payload"]).status == 0,
              let payload = try? Data(contentsOf: out.appendingPathComponent("Payload")),
              let cpio = decodePBZX(payload),
              (try? cpio.write(to: out.appendingPathComponent("Payload.cpio"))) != nil,
              await Shell.run("/usr/bin/ditto", ["-x", out.appendingPathComponent("Payload.cpio").path, out.path]).status == 0 else {
            job.state = .failed("paquet abîmé, il sera retéléchargé")
            return
        }
        let apps = out.appendingPathComponent("Applications")
        guard let name = (try? fm.contentsOfDirectory(atPath: apps.path))?.first(where: { $0.hasSuffix(".app") }) else {
            job.state = .failed("installateur absent du paquet")
            return
        }
        let app = apps.appendingPathComponent(name)
        let destination = URL(fileURLWithPath: settings.installerPath(name: installer.name, version: installer.version))
        do {
            let shared = app.appendingPathComponent("Contents/SharedSupport")
            try fm.createDirectory(at: shared, withIntermediateDirectories: true)
            try fm.moveItem(at: pkg, to: shared.appendingPathComponent("SharedSupport.dmg"))
            try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: shared.appendingPathComponent("SharedSupport.dmg").path)
            if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
            try fm.moveItem(at: app, to: destination)
        } catch {
            job.state = .failed(error.localizedDescription)
            return
        }
        await library.scan()
        if let local = library.installer(matching: installer), await library.certifyInstaller(local) {
            job.progress = 1
            job.state = .done
        } else {
            try? fm.removeItem(at: destination)
            job.state = .failed("installateur assemblé mais invalide (version, build ou signature)")
        }
    }

    // MARK: IPSW (URLSession, avec contrôle SHA-1)

    private func runIPSW(_ job: DownloadJob, _ firmware: Firmware, _ destination: String) async {
        guard let url = URL(string: firmware.url) else { job.state = .failed("adresse invalide"); return }
        let progress: @Sendable (Int64, Int64) -> Void = { written, total in
            Task { @MainActor in
                if total > 0 { job.totalBytes = total }
                self.update(job, progress: Double(written) / Double(max(total, 1)))
            }
        }
        let result: Result<URL, Error>
        let size = await SegmentedDownloader.size(of: url)
        guard job.state == .running else { return }   // annulé, en pause ou doublé pendant la question au serveur
        if let size {
            // En plusieurs morceaux en parallèle, écrits directement dans le dossier de destination.
            let folder = (destination as NSString).deletingLastPathComponent
            try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            // Nom fixe : un téléchargement interrompu reprend sur ce même fichier partiel.
            let part = URL(fileURLWithPath: folder).appendingPathComponent("." + (destination as NSString).lastPathComponent + ".part")
            let downloader = SegmentedDownloader()
            job.cancel = { downloader.cancel() }
            result = await downloader.download(url, size: size, to: part, onProgress: progress)
        } else {
            let downloader = FileDownloader()
            job.cancel = { downloader.cancel() }
            job.progress = 0   // sans morceaux, pas de reprise : il recommence à zéro
            result = await downloader.download(url, onProgress: progress)
        }
        job.cancel = nil
        if job.state == .cancelled { return }
        switch result {
        case let .failure(error):
            fail(job, error)
        case let .success(temp):
            // Certification obligatoire : l'empreinte SHA-1 doit être celle publiée pour ce firmware.
            job.state = .verifying
            if let expected = firmware.sha1sum {
                let actual = await Task.detached { sha1(of: temp) }.value
                guard actual == expected.lowercased() else {
                    try? FileManager.default.removeItem(at: temp)
                    try? FileManager.default.removeItem(at: SegmentedDownloader.stateURL(for: temp))
                    job.state = .failed("fichier corrompu (SHA-1 différent), il sera retéléchargé")
                    return
                }
            }
            // Et le contenu : bons modèles, bon build.
            let check = LocalFile(path: temp.path, size: itemSize(temp.path), date: Date())
            guard check.matches(firmware) else {
                try? FileManager.default.removeItem(at: temp)
                job.state = .failed("ce n'est pas le bon firmware (modèle ou build différent)")
                return
            }
            do {
                let dest = URL(fileURLWithPath: destination)
                try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                if FileManager.default.fileExists(atPath: dest.path) { try FileManager.default.removeItem(at: dest) }
                try FileManager.default.moveItem(at: temp, to: dest)
                library.markCertified(dest.path)
                job.progress = 1
                job.state = .done
            } catch {
                job.state = .failed(error.localizedDescription)
            }
        }
    }

    /// Téléchargements arrêtés par la pause, relancés à la fin de celle-ci.
    private var paused: [DownloadJob.Kind] = []

    /// Pause demandée depuis l'icône : arrête les téléchargements lancés avant la pause (le fichier partiel reste,
    /// ils reprennent où ils en étaient). Retirés de la liste : ce n'est pas une annulation, ils seront relancés.
    /// Un téléchargement lancé à la main pendant la pause continue.
    func stopForPause() {
        guard let until = AppSettings.autoDownloadPausedUntil else { return }
        let start = until.addingTimeInterval(-AppSettings.pauseDuration)
        for job in active where job.created < start {
            paused.append(job.kind)
            stop(job)
            jobs.removeAll { $0 === job }
        }
    }

    /// Fin de la pause (bouton lecture ou au bout d'une heure) : relance ce qu'elle avait arrêté.
    func resumeAfterPause() {
        guard AppSettings.autoDownloadPausedUntil == nil, !paused.isEmpty else { return }
        let kinds = paused
        paused = []
        for kind in kinds { enqueue(kind, automatic: true) }   // ceux mis en pause un par un le restent
    }

    func cancel(_ job: DownloadJob) {
        stop(job)
        forget(job.key)
    }

    private func stop(_ job: DownloadJob) {
        let wasRunning = job.state == .running || job.state == .verifying
        job.state = .cancelled
        if wasRunning { job.cancel?() }
    }

    /// Téléchargé ou annulé : sa pause et sa place ne valent plus rien. (Après un échec, il les garde pour le
    /// prochain essai ; entre-temps, les autres avancent.)
    private func forget(_ key: String) {
        if AppSettings.pausedDownloads.contains(key) { AppSettings.pausedDownloads.remove(key) }
        if AppSettings.downloadOrder.contains(key) { AppSettings.downloadOrder.removeAll { $0 == key } }
    }
}

/// Contenu d'un Payload de paquet Apple (format pbzx : morceaux compressés en xz) : une archive cpio.
func decodePBZX(_ data: Data) -> Data? {
    guard data.count > 12, data.prefix(4) == Data("pbzx".utf8) else { return nil }
    func number(_ at: Int) -> Int { data[data.startIndex + at ..< data.startIndex + at + 8].reduce(0) { $0 << 8 | Int($1) } }
    var position = 12, out = Data()
    while position + 16 <= data.count {
        let size = number(position), compressed = number(position + 8)
        position += 16
        guard position + compressed <= data.count else { return nil }
        let chunk = data[data.startIndex + position ..< data.startIndex + position + compressed]
        position += compressed
        if compressed == size {
            out.append(chunk)
        } else {
            guard let plain = try? (Data(chunk) as NSData).decompressed(using: .lzma) as Data, plain.count == size else { return nil }
            out.append(plain)
        }
    }
    return out
}

/// SHA-1 d'un gros fichier, lu par morceaux.
/// Chaque morceau est libéré tout de suite (autoreleasepool) : sans ça, ils restaient en mémoire jusqu'à la fin,
/// soit des Go de RAM par IPSW (14 Go et un Mac planté au premier lancement, quand tout est vérifié).
func sha1(of url: URL) -> String {
    guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
    defer { try? handle.close() }
    var hasher = Insecure.SHA1()
    while autoreleasepool(invoking: {
        guard let chunk = try? handle.read(upToCount: 8 * 1024 * 1024), !chunk.isEmpty else { return false }
        hasher.update(data: chunk)
        return true
    }) {}
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

/// Téléchargement en plusieurs morceaux en parallèle (requêtes Range), chacun écrit directement à sa place
/// dans le fichier. Interrompu (réseau, app quittée, Mac redémarré), il reprend où il en était : l'avancement
/// de chaque morceau est noté dans « fichier.state » à côté du fichier partiel.
final class SegmentedDownloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let parts = 12

    /// Un morceau : de `start` à `end` (inclus), écrit jusqu'à `next`.
    struct Segment: Codable {
        let start: Int64
        let end: Int64
        var next: Int64
        var isDone: Bool { next > end }
    }
    private struct State: Codable {
        let url: String
        let size: Int64
        var segments: [Segment]
    }

    // Tout est manipulé sur la file (série) des délégués de la session.
    private var session: URLSession?
    private var handle: FileHandle?
    private var state: State?
    private var taskSegment: [Int: Int] = [:]   // tâche → numéro du morceau
    private var written: Int64 = 0
    private var remaining = 0
    private var failure: Error?
    private var lastReport = Date.distantPast
    private var lastSave = Date.distantPast
    private var file: URL?
    private var onProgress: ((Int64, Int64) -> Void)?
    private var continuation: CheckedContinuation<Result<URL, Error>, Never>?

    struct DownloadError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Taille du fichier si le serveur accepte les morceaux ; nil sinon (téléchargement simple).
    static func size(of url: URL) async -> Int64? {
        var head = URLRequest(url: url)
        head.httpMethod = "HEAD"
        guard let (_, response) = try? await URLSession.shared.data(for: head),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              (http.value(forHTTPHeaderField: "Accept-Ranges") ?? "").contains("bytes"),
              http.expectedContentLength > 0 else { return nil }
        return http.expectedContentLength
    }

    static func stateURL(for file: URL) -> URL { file.appendingPathExtension("state") }

    func download(_ url: URL, size: Int64, to file: URL, onProgress: @escaping (Int64, Int64) -> Void) async -> Result<URL, Error> {
        self.file = file
        self.onProgress = onProgress
        let fm = FileManager.default
        // Reprise : même adresse, même taille, fichier partiel présent.
        var state = (try? Data(contentsOf: Self.stateURL(for: file))).flatMap { try? JSONDecoder().decode(State.self, from: $0) }
        if state?.url != url.absoluteString || state?.size != size || !fm.fileExists(atPath: file.path) { state = nil }
        if state == nil {
            guard fm.createFile(atPath: file.path, contents: nil) else { return .failure(DownloadError(message: "impossible de créer le fichier")) }
            let chunk = (size + Int64(Self.parts) - 1) / Int64(Self.parts)
            var segments: [Segment] = []
            var start: Int64 = 0
            while start < size {
                let end = min(start + chunk, size) - 1
                segments.append(Segment(start: start, end: end, next: start))
                start = end + 1
            }
            state = State(url: url.absoluteString, size: size, segments: segments)
        }
        guard let state, let handle = try? FileHandle(forWritingTo: file) else {
            return .failure(DownloadError(message: "impossible d'ouvrir le fichier"))
        }
        try? handle.truncate(atOffset: UInt64(size))
        self.handle = handle
        written = state.segments.reduce(0) { $0 + ($1.next - $1.start) }
        let todo = state.segments.indices.filter { !state.segments[$0].isDone }
        self.state = state
        if todo.isEmpty { return finishNow() }

        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = Self.parts
        config.timeoutIntervalForRequest = 60
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        lock.withLock { self.session = session }
        return await withCheckedContinuation { continuation in
            session.delegateQueue.addOperation {
                self.continuation = continuation
                if self.lock.withLock({ self.cancelled }) {   // arrêté avant d'avoir commencé
                    session.invalidateAndCancel()
                    try? self.handle?.close()
                    return self.finish(.failure(URLError(.cancelled)))
                }
                self.onProgress?(self.written, size)
                var tasks: [URLSessionDataTask] = []
                for index in todo {
                    let segment = state.segments[index]
                    var request = URLRequest(url: url)
                    request.setValue("bytes=\(segment.next)-\(segment.end)", forHTTPHeaderField: "Range")
                    let task = session.dataTask(with: request)
                    self.taskSegment[task.taskIdentifier] = index
                    tasks.append(task)
                }
                self.remaining = tasks.count
                tasks.forEach { $0.resume() }
            }
        }
    }

    /// Tous les morceaux étaient déjà là (reprise d'un téléchargement terminé).
    private func finishNow() -> Result<URL, Error> {
        try? handle?.close()
        if let file { try? FileManager.default.removeItem(at: Self.stateURL(for: file)) }
        return file.map { .success($0) } ?? .failure(DownloadError(message: "fichier introuvable"))
    }

    private func saveState() {
        guard let state, let file, let data = try? JSONEncoder().encode(state) else { return }
        try? data.write(to: Self.stateURL(for: file), options: .atomic)
        lastSave = Date()
    }

    /// Peut arriver pendant le démarrage, depuis un autre fil : sans ce verrou, le téléchargement continuait en
    /// cachette (session pas encore créée) ou plantait l'app (morceau lancé dans une session déjà fermée).
    func cancel() {
        lock.withLock {
            cancelled = true
            session?.delegateQueue.addOperation { [session] in session?.invalidateAndCancel() }
        }
    }
    private let lock = NSLock()
    private var cancelled = false

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard (response as? HTTPURLResponse)?.statusCode == 206 else {
            failure = failure ?? DownloadError(message: "le serveur refuse les morceaux")
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let index = taskSegment[dataTask.taskIdentifier], var segment = state?.segments[index], let handle else { return }
        do {
            try handle.seek(toOffset: UInt64(segment.next))
            try handle.write(contentsOf: data)
        } catch {
            failure = failure ?? error
            session.invalidateAndCancel()
            return
        }
        segment.next += Int64(data.count)
        state?.segments[index] = segment
        written += Int64(data.count)
        if Date().timeIntervalSince(lastSave) > 2 { saveState() }
        if Date().timeIntervalSince(lastReport) > 0.25 {
            lastReport = Date()
            onProgress?(written, state?.size ?? 0)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error, failure == nil {
            failure = error
            session.invalidateAndCancel()   // un morceau raté : on arrête, l'essai suivant reprend où on en est
        }
        remaining -= 1
        guard remaining == 0 else { return }
        try? handle?.synchronize()
        try? handle?.close()
        session.finishTasksAndInvalidate()
        let complete = state?.segments.allSatisfy(\.isDone) == true
        if failure == nil && !complete { failure = DownloadError(message: "fichier incomplet") }
        if let failure {
            saveState()   // le fichier partiel est gardé pour reprendre
            finish(.failure(failure))
        } else if let file {
            try? FileManager.default.removeItem(at: Self.stateURL(for: file))
            onProgress?(written, state?.size ?? 0)
            finish(.success(file))
        }
    }

    private func finish(_ result: Result<URL, Error>) {
        continuation?.resume(returning: result)
        continuation = nil
    }
}

/// Téléchargement d'un fichier avec suivi de la progression.
final class FileDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private var continuation: CheckedContinuation<Result<URL, Error>, Never>?
    private var onProgress: ((Int64, Int64) -> Void)?
    private var session: URLSession?
    private var task: URLSessionDownloadTask?

    func download(_ url: URL, onProgress: @escaping (Int64, Int64) -> Void) async -> Result<URL, Error> {
        self.onProgress = onProgress
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
            self.session = session
            task = session.downloadTask(with: url)
            task?.resume()
        }
    }

    func cancel() { task?.cancel() }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        onProgress?(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // Une page d'erreur (404…) n'est pas le fichier demandé.
        if let status = (downloadTask.response as? HTTPURLResponse)?.statusCode, !(200...299).contains(status) {
            return finish(.failure(URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: "erreur \(status) du serveur"])))
        }
        // Le fichier temporaire est supprimé au retour : on le déplace tout de suite.
        let kept = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".ipsw")
        do {
            try FileManager.default.moveItem(at: location, to: kept)
            finish(.success(kept))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { finish(.failure(error)) }
        session.finishTasksAndInvalidate()
    }

    private func finish(_ result: Result<URL, Error>) {
        continuation?.resume(returning: result)
        continuation = nil
    }
}
