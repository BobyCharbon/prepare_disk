import SwiftUI

/// Le port DFU de chaque Mac, d'après Apple (support.apple.com/120694) : une carte par famille, avec les ports dans leur sens
/// réel, couchés sur les portables et debout sur les Mac de bureau.
struct PortGuide: View {
    private enum Look { case laptop, iMac, mini, studio, tower }
    private struct Entry: Identifiable {
        let id: String
        let place: String
        var more: String?
        let look: Look
        let ports: Int
        let dfu: Int
    }
    private static let laptops = [
        Entry(id: "MacBook Neo, MacBook Air M1 à M3", place: "Le port le plus près de l'écran",
              more: "Aussi : MacBook Pro Apple Silicon, sauf ceux de la carte d'à côté", look: .laptop, ports: 2, dfu: 0),
        Entry(id: "MacBook Air depuis 2025", place: "Le port le plus loin de l'écran",
              more: "Aussi : MacBook Pro 14 pouces M4, M5 ou M6 (sauf Pro et Max), et portables avec puce T2", look: .laptop, ports: 2, dfu: 1),
    ]
    private static let desktops = [
        Entry(id: "iMac", place: "Le plus près du pied", look: .iMac, ports: 4, dfu: 3),
        Entry(id: "Mac Studio", place: "Le plus près de l'Ethernet", look: .studio, ports: 4, dfu: 3),
        Entry(id: "Mac Pro", place: "Dessus, le plus loin du bouton", more: "En rack : à l'avant, le plus près du bouton", look: .tower, ports: 2, dfu: 1),
        Entry(id: "Mac mini depuis 2025", place: "Celui du milieu", look: .mini, ports: 3, dfu: 1),
        Entry(id: "Mac mini Apple Silicon plus ancien", place: "Le plus à gauche", look: .mini, ports: 2, dfu: 0),
        Entry(id: "Mac mini avec puce T2", place: "Le plus à droite", look: .mini, ports: 4, dfu: 3),
    ]

    var body: some View {
        Card(title: "Où brancher le câble", icon: "questionmark.circle",
             subtitle: "Sur l'autre Mac, seul le port DFU marche : il est en bleu. Sur celui-ci, n'importe quel port USB-C convient.") {
            Link("Page d'Apple", destination: URL(string: "https://support.apple.com/fr-fr/120694")!).font(.callout)
        } content: {
            family("Portables, vus du côté gauche", Self.laptops, columns: 2)
            family("Mac de bureau, vus de dos", Self.desktops, columns: 3)
            Text("Câble : celui de charge USB-C d'Apple convient. Thunderbolt 3 et les hubs, non.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func family(_ title: String, _ entries: [Entry], columns: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.callout).foregroundStyle(.secondary)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: columns), spacing: 10) {
                ForEach(entries) { card($0) }
            }
        }
    }

    private func card(_ entry: Entry) -> some View {
        VStack(spacing: 10) {
            drawing(entry).frame(height: 66).accessibilityHidden(true)
            VStack(spacing: 2) {
                Text(entry.id).fontWeight(.medium)
                Text(entry.place).foregroundStyle(.tint)
                if let more = entry.more { Text(more).font(.caption).foregroundStyle(.secondary).padding(.top, 2) }
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
    }

    // MARK: Dessins

    private static let line = Color.secondary.opacity(0.6)

    @ViewBuilder private func drawing(_ entry: Entry) -> some View {
        switch entry.look {
        case .laptop:   // l'écran est à gauche quand on fait face au côté gauche
            ZStack(alignment: .bottomLeading) {
                RoundedRectangle(cornerRadius: 3).strokeBorder(Self.line, lineWidth: 1.5).frame(width: 9, height: 62)
                UnevenRoundedRectangle(topLeadingRadius: 2, bottomLeadingRadius: 12, bottomTrailingRadius: 12, topTrailingRadius: 2)
                    .strokeBorder(Self.line, lineWidth: 1.5).frame(width: 218, height: 32).padding(.leading, 12)
                ports(entry).padding(.leading, 36).padding(.bottom, 12)
                HStack { Text("écran"); Spacer(); Text("avant") }
                    .font(.caption2).foregroundStyle(.secondary).padding(.leading, 16).padding(.bottom, 36)
            }
            .frame(width: 230)
        case .iMac:     // le bas de l'écran et son pied
            ZStack(alignment: .topLeading) {
                UnevenRoundedRectangle(bottomLeadingRadius: 12).strokeBorder(Self.line, lineWidth: 1.5).frame(width: 130, height: 46)
                Rectangle().strokeBorder(Self.line, lineWidth: 1.5).frame(width: 46, height: 64).padding(.leading, 128.5)
                ports(entry).padding(.leading, 34).padding(.top, 13)
            }
        case .mini:
            ports(entry).frame(width: 160, height: 46).overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Self.line, lineWidth: 1.5))
        case .studio:   // la prise Ethernet touche le port DFU
            HStack(spacing: 13) {
                ports(entry)
                RoundedRectangle(cornerRadius: 2).strokeBorder(Self.line, lineWidth: 1.5).frame(width: 18, height: 16)
                    .overlay(Image(systemName: "ellipsis").font(.system(size: 8)).foregroundStyle(.secondary))
            }
            .padding(.leading, 18).padding(.bottom, 11).frame(width: 160, height: 64, alignment: .bottomLeading)
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Self.line, lineWidth: 1.5))
        case .tower:    // vu du dessus
            HStack(spacing: 24) {
                Image(systemName: "power.circle").font(.system(size: 24, weight: .light)).foregroundStyle(.secondary)
                ports(entry)
            }
            .frame(width: 160, height: 56).overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Self.line, lineWidth: 1.5))
        }
    }

    private func ports(_ entry: Entry) -> some View {
        let lying = entry.look == .laptop
        return HStack(spacing: 13) {
            ForEach(0..<entry.ports, id: \.self) { index in
                let isDFU = index == entry.dfu
                Capsule().fill(isDFU ? Color.accentColor : .clear)
                    .overlay(Capsule().strokeBorder(isDFU ? Color.accentColor : .secondary, lineWidth: 1.5))
                    .frame(width: lying ? 22 : 8, height: lying ? 8 : 20)
                    .overlay { if isDFU { Capsule().strokeBorder(Color.accentColor, lineWidth: 2).padding(-5) } }
            }
        }
    }
}
