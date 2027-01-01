import SwiftUI
import UIKit

struct ContentView: View {
    @EnvironmentObject var ble: BLEManager
    @Environment(\.scenePhase) private var phase
    var body: some View {
        TabView {
            WatchTab()
                .tabItem { Label("Relogio", systemImage: "applewatch") }
            HealthTab().tabItem { Label("Saúde", systemImage: "heart.fill") }
            FaceTab()
                .tabItem { Label("Mostrador", systemImage: "umbrella.fill") }
        }
        .onChange(of: phase) { if $0 == .active { ble.autoReconnectOrScan() } }
        .tint(.green)
        .preferredColorScheme(.dark)
    }
}

struct WatchTab: View {
    @EnvironmentObject var ble: BLEManager
    @State private var showAll = false

    var shown: [FoundDevice] {
        showAll ? ble.devices : ble.devices.filter {
            let n = $0.name.lowercased()
            return n.contains("haylou") || n.contains("ls23") || n.contains("solar") || n.contains("watch")
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 10) {
                Text(ble.stateText).font(.footnote).foregroundStyle(.secondary)
                if let name = ble.connectedName {
                    Text("Conectado: \(name)").font(.headline).foregroundStyle(.green)
                    HStack {
                        Text("Bateria: \(ble.battery.map { "\($0)%" } ?? "--")")
                        Spacer()
                        Text("BPM: \(ble.heartRate.map { "\($0)" } ?? "--")")
                        Text("Passos: \(ble.steps.map { "\($0)" } ?? "--")")
                    }.font(.subheadline)
                    Button("Pedir bateria/BPM/passos") { ble.requestWatchData() }
                    Button("Desconectar", role: .destructive) { ble.disconnect() }
                } else {
                    HStack {
                        Button(ble.scanning ? "Parar busca" : "Buscar relogio") {
                            ble.scanning ? ble.stopScan() : ble.startScan()
                        }.buttonStyle(.borderedProminent)
                        Toggle("Mostrar tudo", isOn: $showAll).font(.footnote)
                    }
                    List(shown) { device in
                        Button {
                            ble.connect(device)
                        } label: {
                            HStack {
                                Text(device.name)
                                Spacer()
                                Text("\(device.rssi) dBm").foregroundStyle(.secondary)
                            }
                        }
                    }
                    .frame(maxHeight: 220)
                    if shown.isEmpty {
                        Text("Nada ainda. Deixa o Haylou Fun fechado (ele segura o Bluetooth) e o relogio perto.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                HStack {
                    Toggle("Log ao vivo p/ Ultron", isOn: $ble.liveLogOn).font(.footnote)
                    Spacer()
                    Text(ble.liveLogStatus).font(.caption2).foregroundStyle(.secondary)
                }
                HStack {
                    Text("Log do protocolo").font(.headline)
                    Spacer()
                    Button("Copiar") { UIPasteboard.general.string = ble.logText }
                    ShareLink(item: ble.logText) { Text("Enviar") }
                }
                ScrollView {
                    Text(ble.logLines.isEmpty ? "Sem log ainda." : ble.logText)
                        .font(.system(size: 11, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .background(Color(white: 0.08))
                .cornerRadius(10)
            }
            .padding()
            .navigationTitle("Umbra Haylou")
        }
    }
}

// MARK: - Previa animada da UMBRA-01 (desenhada no app, hora real)
struct FaceTab: View {
    @EnvironmentObject var ble: BLEManager
    @State private var selection = "UMBRA-01"
    private var package: URL? {
        Bundle.main.url(forResource: selection, withExtension: "json", subdirectory: "Faces")
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Picker("Mostrador", selection: $selection) {
                    ForEach(["UMBRA-01", "UMBRA-02"], id: \.self) { Text($0) }
                }.pickerStyle(.segmented)
                TimelineView(.periodic(from: .now, by: selection == "UMBRA-01" ? 0.1 : 1)) { timeline in
                    if selection == "UMBRA-01" {
                        Canvas { ctx, size in drawFace(ctx, size, timeline.date.timeIntervalSince1970) }
                    } else {
                        ZStack {
                            Circle().strokeBorder(Color.green, lineWidth: 4)
                            VStack {
                                Image(systemName: "waveform.path.ecg")
                                Text(timeline.date, style: .time).font(.largeTitle.bold())
                                Text("UMBRA-02").font(.caption.monospaced())
                            }.foregroundStyle(.green)
                        }
                    }
                }.aspectRatio(1, contentMode: .fit).accessibilityLabel("Prévia de " + selection)
                Button(ble.pushBusy ? "SiFli ocupado" : "Enviar") {
                    if let package = package { Task { await ble.sifliPush(package: package) } }
                }.buttonStyle(.borderedProminent)
                .disabled(package == nil || ble.connectedName == nil || ble.pushBusy)
                Text("Antes de enviar, deixe outro mostrador ativo no relógio (não sobrescreva o ativo).")
                    .font(.footnote).foregroundStyle(.orange)
                Text(package == nil ? "Pacote ainda indisponível" :
                     (ble.connectedName == nil ? "Conecte o relógio para enviar" : "Acompanhe o envio no log do relógio"))
                    .font(.footnote)
            }.padding()
        }
    }

    func drawFace(_ ctx: GraphicsContext, _ size: CGSize, _ t: Double) {
        let s = size.width / 480.0
        func p(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x * s, y: y * s) }
        let green = Color(red: 0.22, green: 1, blue: 0.55)
        // fundo + anel
        ctx.fill(Path(ellipseIn: CGRect(x: 4*s, y: 4*s, width: 472*s, height: 472*s)),
                 with: .color(Color(red: 0.02, green: 0.04, blue: 0.04)))
        ctx.stroke(Path(ellipseIn: CGRect(x: 10*s, y: 10*s, width: 460*s, height: 460*s)),
                   with: .color(green.opacity(0.7)), lineWidth: 3*s)
        // logo Umbrella: 8 gomos
        for i in 0..<8 {
            var path = Path()
            path.move(to: p(240, 62))
            let a0 = (-90.0 + Double(i) * 45) * .pi / 180
            let a1 = a0 + 45 * .pi / 180
            path.addLine(to: p(240 + 30 * cos(a0), 62 + 30 * sin(a0)))
            path.addLine(to: p(240 + 30 * cos(a1), 62 + 30 * sin(a1)))
            path.closeSubpath()
            ctx.fill(path, with: .color(i % 2 == 0 ? .red : .white))
        }
        ctx.draw(Text("UMBRELLA CORPORATION").font(.system(size: 19*s, weight: .bold, design: .monospaced)).foregroundColor(.white),
                 at: p(240, 110))
        ctx.draw(Text("BIOMETRIC MONITORING SYSTEM").font(.system(size: 12*s, design: .monospaced)).foregroundColor(.red),
                 at: p(240, 130))
        // hora real
        let fmt = DateFormatter(); fmt.dateFormat = "HH:mm"
        ctx.draw(Text(fmt.string(from: Date())).font(.system(size: 76*s, weight: .bold)).foregroundColor(.white),
                 at: p(240, 182))
        let fmt2 = DateFormatter(); fmt2.locale = Locale(identifier: "pt_BR"); fmt2.dateFormat = "EEE dd/MM"
        ctx.draw(Text(fmt2.string(from: Date()).uppercased()).font(.system(size: 17*s, design: .monospaced)).foregroundColor(.gray),
                 at: p(240, 224))
        // ECG andando
        var ecg = Path()
        for i in 0...240 {
            let x = 70.0 + Double(i) / 240 * 340
            let ph = (Double(i) / 240 * 2 + t * 0.55).truncatingRemainder(dividingBy: 1)
            let y = 266.0 + ecgY(ph) * 22
            if i == 0 { ecg.move(to: p(x, y)) } else { ecg.addLine(to: p(x, y)) }
        }
        ctx.stroke(ecg, with: .color(green), style: StrokeStyle(lineWidth: 3*s, lineJoin: .round))
        // caixas de dados
        let boxes: [(String, String)] = [("BPM", ble.heartRate.map { "\($0)" } ?? "--"),
                     ("PASSOS", ble.steps.map { "\($0)" } ?? "--"),
                     ("BATERIA", ble.battery.map { "\($0)%" } ?? "--")]
        for (i, box) in boxes.enumerated() {
            let x = 62.0 + Double(i) * 124
            ctx.stroke(Path(roundedRect: CGRect(x: x*s, y: 306*s, width: 112*s, height: 46*s), cornerRadius: 8*s),
                       with: .color(green.opacity(0.6)), lineWidth: 2*s)
            ctx.draw(Text(box.0).font(.system(size: 12*s, design: .monospaced)).foregroundColor(green),
                     at: p(x + 56, 319))
            ctx.draw(Text(box.1).font(.system(size: 24*s, weight: .bold)).foregroundColor(.white),
                     at: p(x + 56, 340))
        }
        // capsula DNA girando
        ctx.stroke(Path(roundedRect: CGRect(x: 105*s, y: 362*s, width: 270*s, height: 74*s), cornerRadius: 37*s),
                   with: .color(green.opacity(0.7)), lineWidth: 2*s)
        for strand in 0..<2 {
            var dna = Path()
            for i in 0...120 {
                let u = Double(i) / 120
                let x = 119 + u * 242
                let a = t * 2.4 + u * 3 * 2 * .pi + (strand == 0 ? 0 : .pi)
                let y = 399 + 25 * sin(a)
                if i == 0 { dna.move(to: p(x, y)) } else { dna.addLine(to: p(x, y)) }
            }
            ctx.stroke(dna, with: .color(strand == 0 ? green : Color(red: 0.47, green: 1, blue: 0.75)),
                       style: StrokeStyle(lineWidth: 4*s, lineJoin: .round))
        }
        ctx.draw(Text("T-VIRUS // CONTAINMENT").font(.system(size: 13*s, design: .monospaced)).foregroundColor(green.opacity(0.8)),
                 at: p(240, 452))
    }

    func ecgY(_ ph: Double) -> Double {
        let shape: [(Double, Double)] = [(0,0),(0.12,0),(0.16,0.18),(0.20,0),(0.26,0),(0.30,-0.55),(0.34,1),(0.38,-0.35),(0.42,0),(0.52,0.28),(0.62,0),(1,0)]
        for i in 0..<(shape.count - 1) {
            let (ta, ya) = shape[i]; let (tb, yb) = shape[i + 1]
            if ph >= ta && ph <= tb { return ya + (yb - ya) * (ph - ta) / max(tb - ta, 0.000001) }
        }
        return 0
    }
}

struct HealthTab: View {
    @EnvironmentObject var ble: BLEManager
    @Environment(\.scenePhase) private var phase
    var body: some View {
        NavigationStack {
            List {
                Section(ble.connectedName ?? "Relógio desconectado") {
                    metric("BPM", ble.heartRate)
                    metric("Passos", ble.steps)
                    metric("Bateria (%)", ble.battery)
                    Text(ble.batteryEstimateText).font(.footnote).foregroundStyle(.secondary)
                }
                Section("Histórico da sessão") {
                    ForEach(ble.healthHistory.indices, id: \.self) { Text(ble.healthHistory[$0]) }
                }
            }.navigationTitle("Saúde")
        }.task(id: phase) {
            guard phase == .active else { return }
            while !Task.isCancelled {
                ble.refreshHealth()
                do { try await Task.sleep(nanoseconds: 10_000_000_000) } catch { return }
            }
        }
    }

    private func metric(_ label: String, _ value: Int?) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text(value.map { String($0) } ?? "—").font(.largeTitle.monospacedDigit()).foregroundStyle(.green)
        }.accessibilityElement(children: .combine)
    }
}
