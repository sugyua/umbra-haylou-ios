import Foundation
import CoreBluetooth

struct FoundDevice: Identifiable {
    let id: UUID
    var name: String
    var rssi: Int
    var peripheral: CBPeripheral
}

final class BLEManager: NSObject, ObservableObject {
    @Published var stateText = "Bluetooth: aguardando"
    @Published var scanning = false
    @Published var devices: [FoundDevice] = []
    @Published var connectedName: String? = nil
    @Published var battery: Int? = nil
    @Published var heartRate: Int? = nil
    @Published var logLines: [String] = []
    @Published var liveLogOn = true
    @Published var liveLogStatus = "log ao vivo: ligando"

    private var central: CBCentralManager!
    private var connected: CBPeripheral?
    // Canal do log ao vivo (ntfy): o Ultron le daqui em tempo real.
    private let liveTopic = "umbra-haylou-a41d485f4062"
    private var pendingLines: [String] = []
    private var flushTimer: Timer?

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: nil)
        DispatchQueue.main.async {
            self.flushTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
                self?.flushLiveLog()
            }
        }
    }

    var logText: String { logLines.joined(separator: "\n") }

    func log(_ msg: String) {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"
        let line = "[\(f.string(from: Date()))] \(msg)"
        DispatchQueue.main.async {
            self.logLines.append(line)
            if self.liveLogOn { self.pendingLines.append(line) }
        }
    }

    func flushLiveLog() {
        guard liveLogOn, !pendingLines.isEmpty,
              let url = URL(string: "https://ntfy.sh/\(liveTopic)") else { return }
        let batch = pendingLines.joined(separator: "\n")
        pendingLines.removeAll()
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Umbra Haylou log", forHTTPHeaderField: "Title")
        req.httpBody = batch.data(using: .utf8)
        URLSession.shared.dataTask(with: req) { [weak self] _, response, error in
            DispatchQueue.main.async {
                if let error = error {
                    self?.liveLogStatus = "log ao vivo: erro \(error.localizedDescription)"
                } else if let http = response as? HTTPURLResponse, http.statusCode == 200 {
                    let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
                    self?.liveLogStatus = "log ao vivo: enviado \(f.string(from: Date()))"
                } else {
                    self?.liveLogStatus = "log ao vivo: resposta inesperada"
                }
            }
        }.resume()
    }

    func startScan() {
        guard central.state == .poweredOn else {
            log("Scan pedido mas Bluetooth nao esta ligado (estado \(central.state.rawValue))")
            return
        }
        devices.removeAll()
        scanning = true
        log("Procurando dispositivos BLE...")
        central.scanForPeripherals(withServices: nil,
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
    }

    func stopScan() {
        scanning = false
        central.stopScan()
        log("Scan parado. \(devices.count) dispositivo(s) na lista.")
    }

    func connect(_ device: FoundDevice) {
        stopScan()
        connected = device.peripheral
        device.peripheral.delegate = self
        log("Conectando em \(device.name) (\(device.id.uuidString))...")
        central.connect(device.peripheral, options: nil)
    }

    func disconnect() {
        if let p = connected { central.cancelPeripheralConnection(p) }
    }
}

extension BLEManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let names = ["desconhecido", "resetando", "nao suportado", "sem permissao", "desligado", "ligado"]
        let s = names[min(central.state.rawValue, names.count - 1)]
        DispatchQueue.main.async { self.stateText = "Bluetooth: \(s)" }
        log("Estado do Bluetooth: \(s)")
        if central.state == .poweredOn { startScan() }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = peripheral.name
            ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
            ?? "(sem nome)"
        let services = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID])?
            .map { $0.uuidString }.joined(separator: ",") ?? "-"
        log("Achou: \(name) RSSI \(RSSI.intValue) servicos anunciados: \(services)")
        DispatchQueue.main.async {
            if let i = self.devices.firstIndex(where: { $0.id == peripheral.identifier }) {
                self.devices[i].rssi = RSSI.intValue
                self.devices[i].name = name
            } else {
                self.devices.append(FoundDevice(id: peripheral.identifier, name: name,
                                                rssi: RSSI.intValue, peripheral: peripheral))
                self.devices.sort { $0.rssi > $1.rssi }
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        log("Conectado em \(peripheral.name ?? "?"). MTU max escrita: \(peripheral.maximumWriteValueLength(for: .withoutResponse)) bytes")
        DispatchQueue.main.async { self.connectedName = peripheral.name ?? "Relogio" }
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        log("Falha ao conectar: \(error?.localizedDescription ?? "sem detalhe")")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        log("Desconectado. \(error?.localizedDescription ?? "")")
        DispatchQueue.main.async { self.connectedName = nil }
    }
}

extension BLEManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error = error { log("Erro servicos: \(error.localizedDescription)"); return }
        for service in peripheral.services ?? [] {
            log("Servico: \(service.uuid.uuidString)")
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error = error { log("Erro caracteristicas \(service.uuid): \(error.localizedDescription)"); return }
        for ch in service.characteristics ?? [] {
            var props: [String] = []
            if ch.properties.contains(.read) { props.append("read") }
            if ch.properties.contains(.write) { props.append("write") }
            if ch.properties.contains(.writeWithoutResponse) { props.append("writeNoResp") }
            if ch.properties.contains(.notify) { props.append("notify") }
            if ch.properties.contains(.indicate) { props.append("indicate") }
            log("  Caracteristica \(ch.uuid.uuidString) [\(props.joined(separator: ","))]")
            if ch.properties.contains(.notify) || ch.properties.contains(.indicate) {
                peripheral.setNotifyValue(true, for: ch)
            }
            if ch.properties.contains(.read) {
                peripheral.readValue(for: ch)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error = error {
            log("Erro leitura \(characteristic.uuid): \(error.localizedDescription)")
            return
        }
        guard let data = characteristic.value else { return }
        let hex = data.map { String(format: "%02X", $0) }.joined(separator: " ")
        let text = String(data: data, encoding: .utf8) ?? ""
        log("Valor \(characteristic.uuid.uuidString): \(hex)\(text.isEmpty ? "" : "  \"\(text)\"")")
        // Servicos padrao BLE: bateria 2A19, batimento 2A37
        if characteristic.uuid == CBUUID(string: "2A19"), let first = data.first {
            DispatchQueue.main.async { self.battery = Int(first) }
        }
        if characteristic.uuid == CBUUID(string: "2A37"), data.count >= 2 {
            let flags = data[0]
            let bpm = (flags & 0x01) == 0 ? Int(data[1])
                : (data.count >= 3 ? Int(data[1]) | (Int(data[2]) << 8) : Int(data[1]))
            DispatchQueue.main.async { self.heartRate = bpm }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        log("Notify \(characteristic.uuid.uuidString): \(characteristic.isNotifying ? "ligado" : "desligado")\(error.map { " erro: \($0.localizedDescription)" } ?? "")")
    }
}
