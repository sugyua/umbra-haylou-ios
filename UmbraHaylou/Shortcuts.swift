import AppIntents
import Foundation

private func answer(_ metric: Metric) -> String {
    guard let sample = Readings.shared.last(metric) else { return "Ainda não recebi uma leitura de \(metric.label)." }
    return "\(metric.label): \(sample.value). Recebido em \(sample.date.formatted(date: .abbreviated, time: .shortened))."
}

struct StepsIntent: AppIntent {
    static var title: LocalizedStringResource = "Quantos passos dei"
    func perform() async throws -> some IntentResult & ProvidesDialog {
        .result(dialog: "\(answer(.steps))")
    }
}

struct BatteryIntent: AppIntent {
    static var title: LocalizedStringResource = "Bateria do relógio"
    func perform() async throws -> some IntentResult & ProvidesDialog {
        .result(dialog: "\(answer(.battery))")
    }
}

struct PulseIntent: AppIntent {
    static var title: LocalizedStringResource = "Batimento"
    func perform() async throws -> some IntentResult & ProvidesDialog {
        .result(dialog: "\(answer(.bpm))")
    }
}

struct HaylouShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: StepsIntent(), phrases: ["Quantos passos dei no \(.applicationName)"], shortTitle: "Quantos passos dei", systemImageName: "clock")
        AppShortcut(intent: BatteryIntent(), phrases: ["Bateria do relógio no \(.applicationName)"], shortTitle: "Bateria do relógio", systemImageName: "clock")
        AppShortcut(intent: PulseIntent(), phrases: ["Batimento no \(.applicationName)"], shortTitle: "Batimento", systemImageName: "clock")
    }
}
