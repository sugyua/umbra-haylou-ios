import SwiftUI
import CoreLocation
import MapKit
import UserNotifications

enum BatteryAlert {
    static func receive(_ level: Int) {
        let prefs = UserDefaults.standard
        let threshold = prefs.object(forKey: "batteryLimit") as? Int ?? 15
        let low = level < threshold
        let alreadyLow = prefs.bool(forKey: "lowEpisode")
        prefs.set(low, forKey: "lowEpisode")
        guard low, !alreadyLow, prefs.bool(forKey: "batteryAlerts") else { return }
        let content = UNMutableNotificationContent()
        content.title = "Bateria baixa no Haylou"
        content.body = "Carga de \(level)% (limite de \(threshold)%)."
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "haylou.low", content: content, trigger: nil)) {
            if let error = $0 { NSLog("Alerta: %@", error.localizedDescription) }
        }
    }
}

struct LossPoint: Codable, Identifiable {
    let latitude: Double
    let longitude: Double
    let date: Date
    var id: Date { date }
    var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
}

final class LossLocation: NSObject, ObservableObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var loss: Date?
    @Published var status = ""
    @Published var point: LossPoint?
    override init() {
        super.init()
        manager.delegate = self
        if let data = UserDefaults.standard.data(forKey: "lossPoint") {
            point = try? JSONDecoder().decode(LossPoint.self, from: data)
        }
    }
    func authorize() {
        if manager.authorizationStatus == .notDetermined { manager.requestWhenInUseAuthorization() }
        else { locationManagerDidChangeAuthorization(manager) }
    }
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse: status = "Localização permitida"
        case .denied, .restricted: status = "Localização indisponível. Verifique os Ajustes do iPhone."
        default: status = ""
        }
    }
    func disconnected() {
        guard [.authorizedWhenInUse, .authorizedAlways].contains(manager.authorizationStatus) else { return }
        loss = Date()
        manager.requestLocation()
    }
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let date = loss else { return }
        loss = nil
        guard let fix = locations.last, fix.horizontalAccuracy >= 0,
              abs(fix.timestamp.timeIntervalSince(date)) <= 30 else {
            status = "Sem posição recente nessa desconexão."
            return
        }
        let saved = LossPoint(latitude: fix.coordinate.latitude, longitude: fix.coordinate.longitude, date: date)
        if let data = try? JSONEncoder().encode(saved) {
            UserDefaults.standard.set(data, forKey: "lossPoint")
            point = saved
            status = ""
        }
    }
    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        loss = nil
        status = "Posição indisponível nessa desconexão."
    }
}

struct HealthExtras: View {
    @ObservedObject var location: LossLocation
    @AppStorage("stride") private var stride = 0.75
    @AppStorage("batteryLimit") private var limit = 15
    @AppStorage("batteryAlerts") private var alerts = false
    @State private var message = ""
    @State private var share: ExportFile?
    struct ExportFile: Identifiable {
        let url: URL
        var id: URL { url }
    }
    var body: some View {
        Section("Leituras recebidas") {
            TimelineView(.periodic(from: .now, by: 10)) { context in
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Metric.allCases, id: \.rawValue) { metric in
                        if let r = Readings.shared.last(metric) {
                            let old = context.date.timeIntervalSince(r.date) >= 300
                            Text("\(metric.label): \(r.value) · \(r.date, style: .relative)\(old ? " · desatualizado" : "")")
                        } else { Text("\(metric.label): —") }
                    }
                    if let r = Readings.shared.last(.steps, since: Calendar.current.startOfDay(for: context.date), until: context.date) {
                        Text("Hoje: \(Double(r.value) * stride / 1000, specifier: "%.2f") km")
                        if let avg = Readings.shared.average(at: r.date) {
                            Text("Às \(r.date, style: .time): \(r.value) passos. Média dos 7 dias: \(Int(avg.rounded())).")
                        } else { Text("Ritmo: faltam leituras no mesmo horário nos 7 dias anteriores.") }
                    } else { Text("Distância e ritmo: sem passos recebidos hoje.") }
                }
            }
            Stepper("Comprimento do passo: \(stride, specifier: "%.2f") m", value: $stride, in: 0.20...2, step: 0.05)
        }
        Section("Alerta de bateria") {
            Toggle("Notificar no iPhone", isOn: Binding(get: { alerts }, set: { enable in
                if enable {
                    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
                        DispatchQueue.main.async {
                            alerts = granted
                            message = granted ? "" : "Permita notificações nos Ajustes do iPhone."
                        }
                    }
                } else { alerts = false }
            }))
            Stepper("Abaixo de \(limit)%", value: $limit, in: 1...100)
            if !message.isEmpty { Text(message) }
        }
        Section("Histórico") {
            Button("Compartilhar CSV") {
                do { share = ExportFile(url: try Readings.shared.export()) }
                catch { message = "Falha ao exportar: \(error.localizedDescription)" }
            }.sheet(item: $share) { file in
                ActivitySheet(url: file.url).onDisappear { try? FileManager.default.removeItem(at: file.url) }
            }
        }
        Section("Local do iPhone na última perda registrada") {
            Button("Permissão de localização") { location.authorize() }
            if !location.status.isEmpty { Text(location.status) }
            if let p = location.point {
                Map(coordinateRegion: .constant(MKCoordinateRegion(center: p.coordinate,
                    latitudinalMeters: 500, longitudinalMeters: 500)), interactionModes: [], annotationItems: [p]) {
                    MapMarker(coordinate: $0.coordinate)
                }.frame(height: 180)
                Text(p.date.formatted())
            } else { Text("Nenhuma posição registrada.") }
        }
    }
}

private struct ActivitySheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
