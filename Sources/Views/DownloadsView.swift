import SwiftUI

/// File d'attente des téléchargements.
struct DownloadsView: View {
    @Bindable var model: AppModel

    var body: some View {
        let downloads = model.downloads, queue = downloads.queue, finished = downloads.jobs.filter(\.isFinished)
        List {
            if !queue.isEmpty {
                Section { TotalRow(downloads: downloads) }
                Section {
                    ForEach(queue, id: \.self) { key in
                        QueueRow(model: model, key: key).padding(.vertical, 4)
                            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }   // sinon le trait part des boutons
                    }
                    .onMove { from, to in
                        var keys = downloads.queue
                        keys.move(fromOffsets: from, toOffset: to)
                        downloads.setOrder(keys)
                    }
                } header: {
                    HStack {
                        Text("\(DownloadManager.maxParallel) à la fois, dans cet ordre. Glissez une ligne pour le changer.")
                        Spacer()
                        if downloads.manualOrder.contains(where: queue.contains) {
                            Button("Ordre habituel") { downloads.setOrder([]) }
                                .controlSize(.small)
                                .help("Du plus récent au moins récent : les Mac, puis les iPad, en commençant par l'A16")
                        }
                    }
                }
            }
            if !finished.isEmpty {
                Section("Terminés") {
                    ForEach(finished.reversed()) { DownloadRow(model: model, job: $0, compact: false).padding(.vertical, 4) }
                }
            }
        }
        .overlay {
            if queue.isEmpty && finished.isEmpty {
                ContentUnavailableView("Aucun téléchargement", systemImage: "arrow.down.circle",
                                       description: Text("Les installateurs macOS et les IPSW téléchargés apparaissent ici."))
            }
        }
        .toolbar {
            ToolbarItem {
                Button("Effacer les terminés") { model.downloads.clearFinished() }
                    .disabled(!model.downloads.jobs.contains { $0.isFinished })
            }
        }
    }
}

/// Le temps restant pour tout : octets restants (en cours et en attente) ÷ vitesse totale actuelle.
/// Plus juste que la somme des temps de chaque fichier, puisqu'ils se partagent la connexion.
private struct TotalRow: View {
    let downloads: DownloadManager

    var body: some View {
        let rows = downloads.rows.filter { !downloads.pausedKeys.contains($0.key) }
        let remaining = rows.reduce(0.0) { $0 + Double($1.total) * (1 - $1.progress) }
        let speed = rows.reduce(0.0) { $0 + $1.speed }
        Label(rows.isEmpty ? "Tout est en pause"
              : "\(Int64(remaining).fileSize) restants" + (speed > 0 ? " · \(Int64(speed).fileSize)/s · fin dans \(formatDuration(remaining / speed))" : ""),
              systemImage: "clock")
            .font(.callout.monospacedDigit())
    }
}

/// Une ligne de la file, que le téléchargement soit fait par l'app ou par l'icône de la barre des menus.
private struct QueueRow: View {
    @Bindable var model: AppModel
    let key: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary).help("Glisser pour changer l'ordre")
            if let job = model.downloads.mine(key) {
                DownloadRow(model: model, job: job, compact: false)
            } else if let other = model.downloads.external.first(where: { $0.key == key }) {
                ExternalDownloadRow(downloads: model.downloads, download: other)
            }
        }
    }
}

extension DownloadManager {
    /// « En pause » ou « En attente » (pas encore son tour), nil s'il avance.
    func holdText(_ key: String) -> String? {
        pausedKeys.contains(key) ? "En pause" : mustWait(key) ? "En attente" : nil
    }
}

/// Place dans la file et pause d'un téléchargement, d'ici ou de l'autre processus (les choix sont partagés).
struct DownloadControls: View {
    let downloads: DownloadManager
    let key: String

    var body: some View {
        let paused = downloads.pausedKeys.contains(key)
        HStack(spacing: 6) {
            if downloads.queue.first != key {
                Button { downloads.putFirst(key) } label: { Label("En premier", systemImage: "arrow.up.to.line") }
                    .help("Le télécharger avant tous les autres")
            }
            Button { downloads.setPaused(key, !paused) } label: {
                Label(paused ? "Reprendre" : "Pause", systemImage: paused ? "play.fill" : "pause.fill")
            }
            .help(paused ? "Reprendre où il en était" : "Mettre ce téléchargement en pause, jusqu'à ce que vous le repreniez")
        }
        .controlSize(.small)
    }
}

struct DownloadRow: View {
    @Bindable var model: AppModel
    let job: DownloadJob
    let compact: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: icon).foregroundStyle(color)
                Text(job.title).fontWeight(.medium)
                Spacer()
                Text(stateText).font(.caption).foregroundStyle(color)
                if !job.isFinished {
                    if job.state != .verifying { DownloadControls(downloads: model.downloads, key: job.key) }
                    Button { model.downloads.cancel(job) } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless).help("Annuler")
                } else if job.state != .done {
                    Button { model.downloads.retry(job) } label: { Image(systemName: "arrow.clockwise.circle") }
                        .buttonStyle(.borderless).help("Réessayer")
                }
            }
            // En pause ou en attente, ce qui est déjà téléchargé reste affiché.
            if job.state == .running || job.state == .verifying || (job.state == .queued && job.progress > 0) {
                ProgressView(value: job.state == .verifying ? nil : job.progress).tint(job.state == .queued ? .secondary : nil)
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    HStack {
                        Text("\((Int64(Double(job.totalBytes) * job.progress)).fileSize) sur \(job.totalBytes.fileSize)")
                        if job.speed > 0 { Text("· \(Int64(job.speed).fileSize)/s") }
                        if let eta = job.eta { Text("· reste \(formatDuration(eta))") }
                    }
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
            } else if !compact, case let .ipsw(_, destination) = job.kind, job.state == .done {
                Button("Afficher dans le Finder") { model.library.reveal(destination) }.controlSize(.small)
            }
        }
    }

    private var stateText: String {
        switch job.state {
        case .queued:
            if let hold = model.downloads.holdText(job.key) { return hold }
            if job.waitingForOther { return "Déjà en cours en arrière-plan : en attente" }
            guard let reason = job.retryReason else { return "En attente" }
            return reason.hasPrefix("connexion perdue") ? "Connexion perdue : reprise dès le retour du réseau"
                                                        : "Échec (\(reason)) : nouvel essai \(job.attempt)/\(DownloadJob.maxAttempts)…"
        case .running: return "\(Int(job.progress * 100)) %" + (job.attempt > 1 ? " · essai \(job.attempt)/\(DownloadJob.maxAttempts)" : "")
        case .verifying: return "Vérification SHA-1…"
        case .done: return "Terminé"
        case let .failed(reason): return "Échec : \(reason)" + (job.attempt > 1 ? " (après \(job.attempt) essais)" : "")
        case .cancelled: return "Annulé"
        }
    }

    private var icon: String {
        switch job.state {
        case .queued: return model.downloads.pausedKeys.contains(job.key) ? "pause.circle.fill" : "clock"
        case .running, .verifying: return "arrow.down.circle"
        case .done: return "checkmark.circle.fill"
        case .failed: return "xmark.octagon.fill"
        case .cancelled: return "minus.circle"
        }
    }

    private var color: Color {
        switch job.state {
        case .done: return .green
        case .failed: return .red
        case .running, .verifying: return .accentColor
        default: return .secondary
        }
    }
}

/// Un téléchargement fait par un autre processus : progression, vitesse, temps restant, et annulation à distance.
struct ExternalDownloadRow: View {
    let downloads: DownloadManager
    let download: SharedDownload
    @State private var cancelling = false

    var body: some View {
        let hold = downloads.holdText(download.key)
        let color: Color = hold == nil ? .blue : .secondary
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: downloads.pausedKeys.contains(download.key) ? "pause.circle.fill" : hold == nil ? "arrow.down.circle" : "clock")
                    .foregroundStyle(color)
                Text(download.title).fontWeight(.medium)
                Spacer()
                Text(hold ?? (download.verifying ? "Vérification…" : "\(Int(download.progress * 100)) %"))
                    .font(.caption.monospacedDigit()).foregroundStyle(color)
                if !download.verifying { DownloadControls(downloads: downloads, key: download.key) }
                Button(cancelling ? "Annulation…" : "Annuler", role: .destructive) {
                    cancelling = true
                    SharedDownloads.requestCancel(download)
                }
                .controlSize(.small)
                .disabled(cancelling)
            }
            ProgressView(value: download.verifying ? nil : download.progress).tint(color)
            HStack(spacing: 6) {
                if download.total > 0 {
                    Text("\(Int64(Double(download.total) * download.progress).fileSize) sur \(download.total.fileSize)")
                }
                if download.speed > 0 { Text("· \(Int64(download.speed).fileSize)/s") }
                if let eta = download.eta { Text("· reste \(formatDuration(eta))") }
            }
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
    }
}
