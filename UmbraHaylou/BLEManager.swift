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
    @Published var steps: Int? = nil
    @Published var logLines: [String] = []
    @Published var liveLogOn = true
    @Published var liveLogStatus = "log ao vivo: ligando"

    private var central: CBCentralManager!
    private var connected: CBPeripheral?
    private var writeChar: CBCharacteristic?
    // Log ao vivo: vai para o PC do Marcio via Tailscale, o Ultron le de la.
    private let liveURL = "http://100.108.92.19:8791/log"
    private var pendingLines: [String] = []
    private var flushTimer: Timer?
    private var commandTimer: Timer?

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: nil)
        DispatchQueue.main.async {
            self.flushTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
                self?.flushLiveLog()
            }
            self.commandTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
                self?.pollCommands()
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
              let url = URL(string: liveURL) else { return }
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

    // Protocolo Haylou/ZeTime: 6F + assunto + tipo(70=pedido) + tamanho(2 LE) + payload + 8F
    func sendRequest(subject: UInt8, payload: [UInt8]) {
        guard let p = connected, let ch = writeChar else {
            log("Pedido \(String(format: "%02X", subject)): sem conexao/8001"); return
        }
        var msg: [UInt8] = [0x6F, subject, 0x70,
                            UInt8(payload.count & 0xFF), UInt8(payload.count >> 8)]
        msg += payload + [0x8F]
        let hex = msg.map { String(format: "%02X", $0) }.joined(separator: " ")
        log("Pedido -> 8001: \(hex)")
        // protocolo pede pedacos de 20 bytes
        var i = 0
        while i < msg.count {
            let chunk = Array(msg[i..<min(i + 20, msg.count)])
            p.writeValue(Data(chunk), for: ch, type: .withoutResponse)
            i += 20
        }
    }

    func requestWatchData() {
        // assuntos conhecidos (ZeTime/Gadgetbridge) + sondas de leitura p/ bateria
        let probes: [(UInt8, [UInt8])] = [
            (0x08, [0x01, 0x00]),               // bateria (confirmado)
            (0x54, [0x02, 0x00, 0x00]),         // atividade/passos
            (0xBE, [0x01, 0x00]),               // historico de BPM
            (0x62, [0x01, 0x00]),               // BPM mais recente (confirmado)
            (0x03, [0x01, 0x00]),               // modelo
        ]
        for (idx, probe) in probes.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(idx) * 0.7) { [weak self] in
                self?.sendRequest(subject: probe.0, payload: probe.1)
            }
        }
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
            if ch.uuid == CBUUID(string: "8001") { self.writeChar = ch }
            if ch.uuid.uuidString.hasSuffix("6473-5F696C666973") {
                log("  (notify SiFli nao ligado nesta versao: inunda o log)")
            } else if ch.properties.contains(.notify) || ch.properties.contains(.indicate) {
                peripheral.setNotifyValue(true, for: ch)
            }
            if ch.properties.contains(.read) {
                peripheral.readValue(for: ch)
            }
        }
        if service.uuid == CBUUID(string: "6006") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                self?.log("Pedindo dados ao relogio (bateria/BPM/passos)...")
                self?.requestWatchData()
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
        parseHaylouPacket(data)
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


extension BLEManager {
    // Pacote: 6F assunto tipo tamanho(2 LE) payload 8F
    func parseHaylouPacket(_ data: Data) {
        let b = [UInt8](data)
        guard b.count >= 6, b[0] == 0x6F, b[b.count - 1] == 0x8F else { return }
        let subject = b[1], type = b[2]
        let payload = Array(b[5..<(b.count - 1)])
        func u32(_ o: Int) -> Int? {
            guard payload.count >= o + 4 else { return nil }
            return Int(payload[o]) | Int(payload[o+1]) << 8 | Int(payload[o+2]) << 16 | Int(payload[o+3]) << 24
        }
        switch (subject, type) {
        case (0x61, 0x80): // batimento: ultimo byte do payload
            if let bpm = payload.last, bpm > 0 {
                log("BPM interpretado: \(bpm)")
                DispatchQueue.main.async { self.heartRate = Int(bpm) }
            }
        case (0x54, 0x80): // atividade: pacote(2) epoch(4) passos(4) calorias(4) metros(4)
            if let steps = u32(6) {
                log("Passos interpretados: \(steps)")
                DispatchQueue.main.async { self.steps = steps }
            }
        case (0x01, 0x81): // dump de configuracao na conexao (sequencia fixa): NAO e BPM
            break
        case (0x08, 0x80): // bateria confirmada 27/12: payload 00 <pct> 00 (0x33 = 51%)
            if payload.count >= 2 {
                let pct = Int(payload[1])
                log("Bateria interpretada: \(pct)%")
                DispatchQueue.main.async { self.battery = pct }
            }
        case (0x62, 0x80): // BPM mais recente confirmado 27/12: payload 01 05 <epoch4> <bpm> (0x5D=93)
            if let bpm = payload.last, (35...210).contains(Int(bpm)) {
                log("BPM interpretado (62): \(bpm)")
                DispatchQueue.main.async { self.heartRate = Int(bpm) }
            }
        case (0xBE, 0x80): // historico de BPM: registros 07 <bpm> ...; fica o ultimo
            var last: Int? = nil
            var i = 0
            while i + 1 < payload.count {
                if payload[i] == 0x07, (35...210).contains(Int(payload[i + 1])) {
                    last = Int(payload[i + 1]); i += 2
                } else { i += 1 }
            }
            if let bpm = last {
                log("BPM do historico (BE): \(bpm)")
                DispatchQueue.main.async { if self.heartRate == nil { self.heartRate = bpm } }
            }
        default:
            break
        }
    }
}


extension BLEManager {
    // Canal de ordens: o Ultron escreve comandos no PC e o app executa sem reinstalar.
    // GET http://PC:8791/commands -> [{"id":1,"action":"request","subject":97,"payload":[2,0,0]},
    //                                {"id":2,"action":"write","uuid":"8001","hex":"6F 61 70 02 00 02 00 00 8F"},
    //                                {"id":3,"action":"notify","uuid":"8002","on":true}]
    func pollCommands() {
        guard let url = URL(string: "http://100.108.92.19:8791/commands") else { return }
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let self = self, let data = data,
                  let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
            else { return }
            let doneKey = "umbraDoneCommandIDs"
            var done = Set(UserDefaults.standard.array(forKey: doneKey) as? [Int] ?? [])
            for cmd in list {
                guard let id = cmd["id"] as? Int, !done.contains(id) else { continue }
                done.insert(id)
                DispatchQueue.main.async { self.executeCommand(cmd) }
            }
            UserDefaults.standard.set(Array(done.suffix(200)), forKey: doneKey)
        }.resume()
    }

    func executeCommand(_ cmd: [String: Any]) {
        let action = cmd["action"] as? String ?? "?"
        log("Ordem do Ultron #\(cmd["id"] ?? "?"): \(action)")
        switch action {
        case "request":
            if let subject = cmd["subject"] as? Int {
                let payload = (cmd["payload"] as? [Int] ?? []).map { UInt8($0 & 0xFF) }
                sendRequest(subject: UInt8(subject & 0xFF), payload: payload)
            }
        case "write":
            guard let p = connected,
                  let uuidStr = cmd["uuid"] as? String,
                  let hex = cmd["hex"] as? String else { log("Ordem write incompleta"); return }
            let bytes = hex.split(separator: " ").compactMap { UInt8($0, radix: 16) }
            for service in p.services ?? [] {
                for ch in service.characteristics ?? [] where ch.uuid == CBUUID(string: uuidStr) {
                    var i = 0
                    while i < bytes.count {
                        let chunk = Array(bytes[i..<min(i + 20, bytes.count)])
                        p.writeValue(Data(chunk), for: ch, type: .withoutResponse)
                        i += 20
                    }
                    log("Escrevi \(bytes.count) bytes em \(uuidStr): \(hex)")
                    return
                }
            }
            log("Caracteristica \(uuidStr) nao encontrada (conectado?)")
        case "notify":
            guard let p = connected, let uuidStr = cmd["uuid"] as? String else { return }
            let on = cmd["on"] as? Bool ?? true
            for service in p.services ?? [] {
                for ch in service.characteristics ?? [] where ch.uuid == CBUUID(string: uuidStr) {
                    p.setNotifyValue(on, for: ch)
                    log("Notify \(uuidStr): \(on ? "ligar" : "desligar")")
                    return
                }
            }
        case "probe":
            requestWatchData()
        default:
            log("Ordem desconhecida: \(action)")
        }
    }
}
