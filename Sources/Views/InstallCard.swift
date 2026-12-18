import SwiftUI
import UniformTypeIdentifiers

/// Choisir un système (IPSW) et l'installer sur les Mac des ports cochés, comme Apple Configurator.
struct InstallCard: View {
    @Bindable var model: AppModel
    /// IPSW pris ailleurs que dans le dossier de l'app.
    @State private var other: LocalFile?
    @State private var selection = ""
    @State private var importing = false
    /// Ports à effacer, en attente de confirmation : figés, pour qu'un Mac branché entre-temps ne soit pas ajouté.
    @State private var confirming: [MacDFU.Port]?

    private var files: [LocalFile] { (other.map { [$0] } ?? []) + model.library.macIPSWs.filter { $0.path.hasSuffix(".ipsw") && $0.path != other?.path } }
    private var file: LocalFile? { files.first { $0.path == selection } ?? files.first }

    var body: some View {
        let dfu = model.dfu
        Card(title: "Installer macOS", icon: "arrow.down.to.line.compact",
             subtitle: "Comme Apple Configurator : le Mac passe en DFU, est effacé, puis reçoit le système. Environ 5 minutes par Mac.") {
            space
        } content: {
            if Configurator.tool == nil {
                HStack {
                    Banner(text: "Il faut l'app gratuite Apple Configurator : c'est elle qui sait installer un système.")
                    Link("Ouvrir l'App Store", destination: Configurator.store).buttonStyle(.bordered)
                }
            } else {
                HStack(spacing: 10) {
                    if let file {
                        Picker("Système", selection: Binding(get: { file.path }, set: { selection = $0 })) {
                            ForEach(files) { Text("macOS \($0.version ?? "?") · \($0.size.fileSize)").tag($0.path) }
                        }
                        .fixedSize()
                        certification(file)
                        signedPill(signed(file))
                    } else {
                        Text("Aucun IPSW de Mac sur ce Mac.").foregroundStyle(.secondary)
                        Button("Télécharger…") { model.page = .ipsw }
                    }
                    Spacer()
                    Button("Autre fichier…") { importing = true }
                }
                HStack(spacing: 12) {
                    Button { confirming = dfu.targets } label: {
                        HStack(spacing: 10) {
                            Label("Effacer et installer…", systemImage: "arrow.down.to.line.compact")
                            Text("⌥⇧R").opacity(0.7)
                        }
                        .frame(minWidth: 200)
                    }
                    .keyboardShortcut("r", modifiers: [.option, .shift])   // ouvre la confirmation, comme un clic
                    .buttonStyle(.borderedProminent).tint(.red).controlSize(.extraLarge)
                    .disabled(obstacle != nil)
                    Text(obstacle ?? "Pour \(MacDFU.list(dfu.targets))" + slower)
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if !dfu.installing.isEmpty {
                    Label(Self.ethernet, systemImage: "cable.connector")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 10) {
                    Toggle("Jouer un son quand un Mac est prêt", isOn: $model.settings.macReadySound)
                        .onChange(of: model.settings.macReadySound) { _, isOn in if isOn { preview() } }   // pour l'entendre tout de suite
                    Slider(value: Binding(get: { Double(model.settings.macReadyVolume) }, set: { model.settings.macReadyVolume = Int($0) }),
                           in: 0...100, step: 5) { editing in if !editing { preview() } }
                        .frame(width: 140).disabled(!model.settings.macReadySound)
                        .accessibilityLabel("Volume du son")
                    Text("\(model.settings.macReadyVolume) %").monospacedDigit().foregroundStyle(.secondary)
                }
                .help("Par les haut-parleurs de ce Mac, à ce volume même si le sien est baissé ou coupé : il est réglé le temps du son, puis remis comme avant.")
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [UTType(filenameExtension: "ipsw") ?? .data]) { result in
            guard case let .success(url) = result else { return }
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            other = LocalFile(path: url.path, size: Int64(values?.fileSize ?? 0), date: values?.contentModificationDate ?? .distantPast)
            selection = url.path
        }
        .confirmationDialog(question, isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }), presenting: confirming) { ports in
            if let file {
                Button("Effacer et installer", role: .destructive) { Task { await dfu.install(file, on: ports) } }
            }
        } message: { ports in
            Text("Tout ce \(ports.count > 1 ? "qu'ils contiennent" : "qu'il contient") sera perdu : documents, apps et comptes. Laissez \(ports.count > 1 ? "les câbles branchés" : "le câble branché") jusqu'à la fin."
                 + (pace(ports.count).map { "\n\nFaute de place sur ce Mac, ils seront installés \($0). Les suivants démarreront tout seuls." } ?? "")
                 + "\n\n" + Self.ethernet)
        }
    }

    private func preview() { Chime.play(level: Float32(model.settings.macReadyVolume) / 100) }

    /// Mesuré le 17 décembre : branché après coup, le Mac ne la relance plus, même redémarré ; seule une nouvelle installation le fait.
    private static let ethernet = "Inscription automatique : branchez le câble Ethernet de chaque Mac avant la fin de la restauration. Elle ne se lance qu'à son premier démarrage."

    private var question: String {
        "Effacer \(MacDFU.list(confirming ?? [])) et installer macOS \(file?.version ?? "") ?"
    }

    /// Ce qui empêche de lancer l'installation, ou nil.
    private var obstacle: String? {
        guard let file else { return "Choisissez un système." }
        if file.build == nil { return "Ce fichier est illisible : ce n'est pas un IPSW complet." }
        if model.library.certification(file.path) == .corrupted { return "Ce fichier est abîmé : téléchargez-le à nouveau." }
        if signed(file) == false { return "Apple ne signe plus cette version : elle ne peut plus être installée." }
        let needed = MacDFU.spaceNeeded(for: file)
        // Pendant une installation, la place va se libérer : le Mac attendra son tour.
        if dfu.installing.isEmpty, dfu.capacity(needed) == 0 { return "Il faut \(needed.fileSize) libres sur ce Mac le temps de l'installation, il en reste \(dfu.reclaimable.fileSize)." }
        return model.dfu.nobody
    }

    /// Place libre sur ce Mac, et combien de Mac elle permet d'installer à la fois : vert pour 3 (ou tous les ports, s'il en a moins),
    /// orange pour moins, rouge pour aucun.
    @ViewBuilder
    private var space: some View {
        if let file, !dfu.ports.isEmpty {
            let needed = MacDFU.spaceNeeded(for: file), together = min(dfu.capacity(needed), dfu.ports.count)
            // Trop juste sans le ménage de macOS : on montre la place qui compte, celle qu'annonce aussi le Finder.
            let free = dfu.reserved.isEmpty && dfu.free < needed ? dfu.reclaimable : dfu.free
            Pill(text: "\(free.fileSize) libres · " + (together == 0 ? "pas assez de place" : "\(together) Mac à la fois"),
                 color: together == 0 ? .red : together < min(3, dfu.ports.count) ? .orange : .green, icon: "internaldrive")
                .fixedSize()
                .help("Il faut \(needed.fileSize) par Mac pour ce système. Vert : 3 Mac à la fois. Orange : 1 ou 2, les autres attendent leur tour. Rouge : aucun.")
        } else {
            Pill(text: "\(dfu.free.fileSize) libres", icon: "internaldrive").fixedSize()
        }
    }

    /// Combien de Mac à la fois, quand la place manque pour tous ; nil s'ils s'installent tous ensemble.
    private func pace(_ count: Int) -> String? {
        guard let file else { return nil }
        let room = max(1, dfu.capacity(MacDFU.spaceNeeded(for: file)) - dfu.reserved.count)
        return room < count ? (room == 1 ? "un" : String(room)) + " à la fois" : nil
    }
    /// Explique pourquoi ce sera plus long, et la place qu'il faudrait.
    private var slower: String {
        guard let file, dfu.installing.isEmpty, let pace = pace(dfu.targets.count) else { return "" }
        let all = MacDFU.spaceNeeded(for: file) * Int64(dfu.targets.count)
        return ", \(pace) : ce sera plus long. Il faudrait \(all.fileSize) libres pour les installer tous ensemble."
    }
    private var dfu: MacDFU { model.dfu }

    private func signed(_ file: LocalFile) -> Bool? {
        model.catalog.firmwares[model.settings.macIdentifier]?.first(where: file.matches)?.signed
    }

    @ViewBuilder
    private func certification(_ file: LocalFile) -> some View {
        switch model.library.certification(file.path) {
        case .certified: Pill(text: "Intact", color: .green, icon: "checkmark.circle")
        case .corrupted: Pill(text: "Abîmé", color: .red, icon: "xmark.octagon")
        case .checking: Pill(text: "Vérification…")
        case .unknown: EmptyView()
        }
    }
}
