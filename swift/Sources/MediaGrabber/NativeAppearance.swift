import AppKit
import SwiftUI

enum NativeAppearance: String, CaseIterable {
    case system, light, dark

    init(savedValue: String) {
        self = Self(rawValue: savedValue) ?? .system
    }

    var label: String {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    var appearanceName: NSAppearance.Name? {
        switch self {
        case .system: return nil
        case .light: return .aqua
        case .dark: return .darkAqua
        }
    }

    @MainActor
    func apply() {
        let name = appearanceName
        guard NSApplication.shared.appearance?.name != name else { return }
        NSApplication.shared.appearance = name.flatMap { NSAppearance(named: $0) }
    }
}

struct NativeSettings: View {
    @Binding var appearance: NativeAppearance

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("General").font(.headline)
            Picker("Appearance", selection: $appearance) {
                ForEach(NativeAppearance.allCases, id: \.self) { option in
                    Text(option.label).tag(option)
                }
            }
            .pickerStyle(.segmented)
            Text("System follows your Mac’s appearance. Light and Dark apply only to MediaGrabber.")
                .font(.callout)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
        .frame(width: 400, alignment: .leading)
    }
}
