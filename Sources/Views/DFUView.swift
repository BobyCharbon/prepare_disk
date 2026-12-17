import AppKit
import SwiftUI
import USBCPorts

/// Les Mac branchés en USB-C : choisir les ports, les mettre en DFU, les redémarrer, leur installer macOS.
struct DFUView: View {
    @Bindable var model: AppModel

    var body: some View {
        let dfu = model.dfu
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Card(title: "Mac branchés en USB-C", icon: "cable.connector",
                     subtitle: "Cochez les ports à commander. Le Mac peut être allumé, figé ou éteint : il redémarre aussitôt, sans enregistrer ce qui est ouvert.") {
                    if dfu.ports.isEmpty {
                        Banner(text: "Ce Mac ne peut pas en mettre un autre en DFU : il faut un Mac Apple Silicon.")
                    } else {
                        PortBoard(dfu: dfu)
                        actions
                    }
                    ForEach(dfu.problems, id: \.self) { OutcomeBanner(outcome: $0) }
                }
                InstallCard(model: model)
                PortGuide()
                ShortcutCard(model: model)
            }
            .padding(24)
            .frame(maxWidth: 900, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .task {
            while !Task.isCancelled {
                dfu.refresh()
                await dfu.readSpace()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private var actions: some View {
        VStack(spacing: 8) {
            HStack(spacing: 12) {
                Button { Task { await model.dfu.run(.dfu) } } label: {
                    HStack(spacing: 10) {
                        Label("Mettre en DFU", systemImage: "bolt.fill")
                        Text(model.settings.dfuShortcut.label).opacity(0.7)
                    }
                    .frame(minWidth: 200)
                }
                .buttonStyle(.borderedProminent)
                Button { Task { await model.dfu.run(.restart) } } label: {
                    Label("Redémarrer", systemImage: "arrow.clockwise").frame(minWidth: 130)
                }
            }
            .controlSize(.extraLarge)
            Text(model.dfu.nobody ?? "Pour \(MacDFU.list(model.dfu.targets))").font(.callout).foregroundStyle(.secondary).contentTransition(.opacity)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 6)
    }
}

extension MacDFU {
    /// « le Mac du port 2 », « les Mac des ports 1 et 3 »
    static func list(_ ports: [Port]) -> String {
        let numbers = ports.map { String($0.id) }.formatted(.list(type: .and))
        return ports.count > 1 ? "les Mac des ports \(numbers)" : "le Mac du port \(numbers)"
    }
    /// Pourquoi aucun Mac ne peut recevoir d'ordre, ou nil.
    var nobody: String? {
        guard targets.isEmpty else { return nil }
        return macs.contains { !unchecked.contains($0.id) } ? "Les Mac des ports cochés sont déjà occupés." : "Cochez un port où un Mac est branché."
    }
    /// Une opération avance sur ce port (et n'attend pas son tour).
    func isWorking(_ port: Port) -> Bool { steps[port.id] != nil && !waiting.contains(port.id) }
    /// Ce qui n'a pas marché ou mérite une explication, en entier.
    var problems: [Outcome] {
        ([notice].compactMap { $0 } + ports.compactMap { outcomes[$0.id] }.filter { !$0.ok })
            .reduce(into: []) { if !$0.contains($1) { $0.append($1) } }   // le même problème sur trois ports : dit une fois
    }

    /// Dernier résultat, s'il vaut encore : une réussite ne veut plus rien dire dès que le Mac repart en DFU ou en installation.
    private func result(_ port: Port) -> Outcome? {
        outcomes[port.id].flatMap { !$0.ok || port.partner == PartnerMaybeMac ? $0 : nil }
    }

    /// Ce qui se passe sur ce port, en une ligne.
    func status(_ port: Port) -> String {
        if let step = steps[port.id] { return step }
        if let outcome = result(port) { return outcome.title }
        let mac = port.name.ifEmpty("Mac")
        switch port.partner {
        case PartnerNone: return "Rien de branché"
        case PartnerDFU: return "\(mac) en DFU" + (port.hidden ? ", pas encore visible dans Configurator" : "")
        case PartnerBusy: return "\(mac) en " + (port.inRecovery ? "récupération" : "cours d'installation")
        case PartnerOther: return port.name.ifEmpty("Autre appareil") + " : pas un Mac"
        default: return port.unauthorized ? "Cliquez « Autoriser » dans la fenêtre de macOS" : "\(mac) branché"
        }
    }
    func color(_ port: Port) -> Color {
        if waiting.contains(port.id) { return .secondary }
        if steps[port.id] != nil { return .accentColor }
        if let outcome = result(port) { return outcome.ok ? .green : .red }
        switch port.partner {
        case PartnerNone: return .secondary
        case PartnerDFU: return port.hidden ? .orange : .green
        case PartnerBusy, PartnerOther: return .orange
        default: return port.unauthorized ? .orange : .accentColor
        }
    }
}

/// Ce Mac à gauche, un câble par port, et ce qui est branché au bout.
private struct PortBoard: View {
    let dfu: MacDFU
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    fileprivate static let row: CGFloat = 64
    private static let gap: CGFloat = 8

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 6) {
                Image(systemName: "laptopcomputer").font(.system(size: 46, weight: .light))
                Text("Ce Mac").font(.caption)
            }
            .foregroundStyle(.secondary)
            .frame(width: 96)
            TimelineView(.animation(paused: !dfu.ports.contains(where: dfu.isWorking) || reduceMotion)) { context in
                Canvas { canvas, size in
                    for (index, port) in dfu.ports.enumerated() { draw(port, index, &canvas, size, context.date) }
                }
            }
            .frame(width: 76)
            .accessibilityHidden(true)
            VStack(spacing: Self.gap) {
                ForEach(dfu.ports) { PortRow(dfu: dfu, port: $0) }
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: dfu.ports)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: dfu.unchecked)
    }

    /// Un câble : plein si un Mac est branché, en pointillés sinon, et qui défile pendant une opération.
    private func draw(_ port: MacDFU.Port, _ index: Int, _ canvas: inout GraphicsContext, _ size: CGSize, _ date: Date) {
        let start = CGPoint(x: 0, y: size.height / 2 - 9)
        let end = CGPoint(x: size.width - 8, y: (CGFloat(index) + 0.5) * Self.row + CGFloat(index) * Self.gap)
        var cable = Path()
        cable.move(to: start)
        cable.addCurve(to: end, control1: CGPoint(x: size.width * 0.55, y: start.y), control2: CGPoint(x: size.width * 0.4, y: end.y))
        let working = dfu.isWorking(port), empty = port.partner == PartnerNone && !working
        let color = dfu.color(port).opacity(empty || dfu.unchecked.contains(port.id) && !working ? 0.35 : 1)
        canvas.stroke(cable, with: .color(color), style: StrokeStyle(
            lineWidth: empty ? 2 : 3.5, lineCap: .round, dash: working || empty ? [2, 8] : [],
            dashPhase: working ? -date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 10) * 40 : 0))
        if !empty { canvas.fill(Path(ellipseIn: CGRect(x: end.x - 4, y: end.y - 4, width: 8, height: 8)), with: .color(color)) }
    }
}

/// Un port : sa case, ce qui y est branché, ce qui s'y passe, et ses propres commandes.
private struct PortRow: View {
    let dfu: MacDFU
    let port: MacDFU.Port
    @State private var forced: MacDFU.Action?
    @State private var stopping = false

    var body: some View {
        let checked = !dfu.unchecked.contains(port.id), color = dfu.color(port), working = dfu.steps[port.id] != nil
        HStack(spacing: 12) {
            Toggle("Port \(port.id)", isOn: Binding(get: { checked }, set: { _ in dfu.toggle(port.id) }))
                .toggleStyle(.checkbox).labelsHidden()
                .help(checked ? "Ce port reçoit les ordres" : "Ce port est ignoré")
            Image(systemName: port.partner == PartnerNone ? "circle.dashed" : port.partner == PartnerOther ? "externaldrive" : "laptopcomputer")
                .font(.title2).foregroundStyle(color).frame(width: 32)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text("Port \(port.id)").fontWeight(.semibold)
                    if let place = MacDFU.place(port.id) { Text(place).foregroundStyle(.secondary) }
                }
                HStack(spacing: 8) {
                    if let progress = dfu.progress[port.id] { ProgressView(value: progress).controlSize(.small).frame(width: 120) }
                    Text(dfu.status(port)).foregroundStyle(color).lineLimit(1).truncationMode(.middle).contentTransition(.opacity)
                    // Pendant la restauration, puis sa durée jusqu'à ce qu'on débranche le Mac.
                    if let start = dfu.restoreStart[port.id] {
                        Label { Text(start, style: .timer) } icon: { Image(systemName: "timer") }
                            .foregroundStyle(.secondary).monospacedDigit().fixedSize().help("Depuis le début de la restauration")
                    } else if let time = dfu.restoreTime[port.id] {
                        Label(Duration.seconds(time).formatted(.time(pattern: time < 3600 ? .minuteSecond : .hourMinuteSecond)), systemImage: "timer")
                            .foregroundStyle(.secondary).monospacedDigit().fixedSize().help("Durée de la restauration")
                    }
                }
                .font(.callout)
            }
            Spacer(minLength: 8)
            if let system = port.system {
                Text("macOS \(system.version)").font(.callout).foregroundStyle(.secondary).fixedSize()
                    .help("Système installé sur ce Mac : macOS \(system.version) (\(system.build))")
            }
            if let serial = port.serialNumber {
                SerialButton(serial: serial)
            } else if port.partner == PartnerMaybeMac && !port.unauthorized && !working {
                Button("Identifier") { Task { await dfu.recognize(port.id) } }
                    .help("Lit son modèle, son numéro de série et sa version de macOS. Il doit être allumé ; il n'est pas redémarré.")
            }
            if dfu.isWorking(port) && dfu.progress[port.id] == nil { ProgressView().controlSize(.small) }
            if port.isMac && !working { menu }
            if dfu.installing.contains(port.id) && !dfu.stopped.contains(port.id) {
                Button("Arrêter l'installation", systemImage: "xmark.circle") { stopping = true }
                    .labelStyle(.iconOnly).font(.title3).buttonStyle(.borderless).help("Arrêter l'installation")
            }
        }
        .padding(.horizontal, 14)
        .frame(height: PortBoard.row)
        .background(checked && port.isMac ? color.opacity(0.08) : Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(checked && port.isMac ? color.opacity(0.5) : Color.secondary.opacity(0.2)))
        .opacity(checked || working ? 1 : 0.55)
        .contentShape(Rectangle())
        .onTapGesture { dfu.toggle(port.id) }
        .accessibilityElement(children: .contain)
        .confirmationDialog("Interrompre l'installation du port \(port.id) ?", isPresented: Binding(get: { forced != nil }, set: { if !$0 { forced = nil } }), presenting: forced) { action in
            Button(action == .dfu ? "Mettre en DFU quand même" : "Redémarrer quand même", role: .destructive) { Task { await dfu.send(action, to: port.id, force: true) } }
        } message: { _ in
            Text("Ce Mac est en récupération ou en cours d'installation. L'interrompre oblige à tout recommencer.")
        }
        .confirmationDialog("Arrêter l'installation du port \(port.id) ?", isPresented: $stopping) {
            Button("Arrêter l'installation", role: .destructive) { dfu.stopInstall(port.id) }
        } message: {
            Text(dfu.progress[port.id] ?? 0 > 0.05 ? "Il est déjà effacé : il restera sans système jusqu'à la prochaine installation." : "Il n'est pas encore effacé : il gardera son système.")
        }
    }

    private var menu: some View {
        Menu {
            Button("Mettre en DFU\(port.isBusy ? "…" : "")", systemImage: "bolt.fill") { start(.dfu) }.disabled(port.partner == PartnerDFU)
            Button("Redémarrer\(port.isBusy ? "…" : "")", systemImage: "arrow.clockwise") { start(.restart) }
            Divider()
            // Sans effet si le Mac est déjà visible : ne coupe jamais une installation qui avance.
            Button("Faire réapparaître dans Configurator", systemImage: "eye") { Task { await dfu.send(.show, to: port.id) } }
                .disabled(port.partner == PartnerDFU)
        } label: {
            Image(systemName: "ellipsis.circle").font(.title3).accessibilityLabel("Commandes du port \(port.id)")
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help("Commander seulement ce port")
    }

    private func start(_ action: MacDFU.Action) {
        if port.isBusy { forced = action } else { Task { await dfu.send(action, to: port.id) } }
    }
}

/// Numéro de série d'un Mac : un clic le copie.
struct SerialButton: View {
    let serial: String
    @State private var copied = false

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(serial, forType: .string)
            copied = true
            Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
        } label: {
            HStack(spacing: 5) {
                Text(serial).font(.callout.monospaced())
                Image(systemName: copied ? "checkmark" : "doc.on.doc").font(.caption).foregroundStyle(copied ? .green : .secondary)
                    .frame(width: 14).contentTransition(.symbolEffect(.replace))
            }
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(copied ? "Copié" : "Copier le numéro de série")
        .accessibilityLabel("Copier le numéro de série \(serial)")
    }
}

private struct OutcomeBanner: View {
    let outcome: MacDFU.Outcome

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: outcome.ok ? "info.circle.fill" : "exclamationmark.triangle.fill").foregroundStyle(outcome.ok ? Color.accentColor : .red).font(.title3)
            VStack(alignment: .leading, spacing: 3) {
                Text(outcome.title).fontWeight(.semibold)
                if !outcome.advice.isEmpty { Text(outcome.advice).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background((outcome.ok ? Color.accentColor : .red).opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }
}

/// Le port DFU de chaque Mac, d'après Apple (support.apple.com/120694).
private struct PortGuide: View {
    private struct Entry: Identifiable {
        let id: String
        let side: String
        let ports: Int
        let dfu: Int
    }
    private static let entries = [
        Entry(id: "MacBook Neo, MacBook Air M1 à M3, autres MacBook Pro Apple Silicon", side: "Côté gauche : le port de gauche", ports: 2, dfu: 0),
        Entry(id: "MacBook Air depuis 2025, MacBook Pro 14 pouces M4, M5 ou M6 (sauf Pro et Max)", side: "Côté gauche : le port de droite", ports: 2, dfu: 1),
        Entry(id: "MacBook Air et MacBook Pro avec puce T2", side: "Côté gauche : le port de droite", ports: 2, dfu: 1),
        Entry(id: "Mac mini depuis 2025", side: "À l'arrière : le port du milieu", ports: 3, dfu: 1),
        Entry(id: "Mac mini Apple Silicon plus ancien", side: "À l'arrière : le port de gauche", ports: 3, dfu: 0),
        Entry(id: "iMac, Mac Studio, Mac mini avec puce T2", side: "À l'arrière : le port de droite", ports: 4, dfu: 3),
    ]

    var body: some View {
        Card(title: "Où brancher le câble", icon: "questionmark.circle",
             subtitle: "Sur l'autre Mac, seul le port DFU marche. Sur celui-ci, n'importe quel port USB-C convient.") {
            Link("Page d'Apple", destination: URL(string: "https://support.apple.com/fr-fr/120694")!).font(.callout)
        } content: {
            ForEach(Self.entries) { entry in
                HStack(spacing: 14) {
                    HStack(spacing: 5) {
                        ForEach(0..<entry.ports, id: \.self) { index in
                            Capsule()
                                .fill(index == entry.dfu ? Color.accentColor : .clear)
                                .overlay(Capsule().strokeBorder(index == entry.dfu ? Color.accentColor : Color.secondary.opacity(0.6), lineWidth: 1.5))
                                .frame(width: 18, height: 8)
                        }
                    }
                    .frame(width: 92)
                    .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(entry.id)
                        Text(entry.side).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
            }
            Text("Câble : celui de charge USB-C d'Apple convient. Thunderbolt 3 et les hubs, non.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }
}

/// Choix du raccourci clavier.
private struct ShortcutCard: View {
    @Bindable var model: AppModel
    @State private var monitor: Any?

    var body: some View {
        let shortcut = model.settings.dfuShortcut
        Card(title: "Raccourci clavier", icon: "keyboard", subtitle: "Pour mettre en DFU sans toucher la souris") {
            HStack {
                Text(monitor == nil ? shortcut.label : "Tapez le raccourci…")
                    .font(.body.monospaced())
                    .padding(.horizontal, 12).padding(.vertical, 5)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(monitor == nil ? Color.clear : Color.accentColor, lineWidth: 2))
                Button(monitor == nil ? "Modifier…" : "Annuler") { monitor == nil ? record() : stop() }
                if shortcut != .standard && monitor == nil {
                    Button("Remettre \(Shortcut.standard.label)") { model.settings.dfuShortcut = .standard; model.updateShortcut() }
                }
                Spacer()
            }
            Toggle("Marche aussi dans les autres apps, même si Prepare Disk est fermé", isOn: Binding(
                get: { model.settings.dfuShortcutEverywhere },
                set: { model.settings.dfuShortcutEverywhere = $0; model.updateShortcut() }))
        }
        .onDisappear(perform: stop)
    }

    private func record() {
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 { stop(); return nil }   // Échap
            guard let shortcut = Shortcut(event) else { NSSound.beep(); return nil }
            model.settings.dfuShortcut = shortcut
            model.updateShortcut()
            stop()
            return nil
        }
    }
    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}
