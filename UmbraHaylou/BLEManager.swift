import Foundation
import Combine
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
    @Published var battery: Int? = nil { didSet { record("Bateria (%)", battery); updateBatteryEstimate(battery) } }
    @Published var heartRate: Int? = nil { didSet { record("BPM", heartRate) } }
    @Published var steps: Int? = nil { didSet { record("Passos", steps) } }
    @Published var logLines: [String] = []
    @Published var liveLogOn = true
    @Published var liveLogStatus = "log ao vivo: ligando"

    @Published var healthHistory: [String] = []
    @Published var batteryEstimateText = "Estimativa: coletando leituras"
    @Published var pushBusy = false
    private var manualDisconnect = false
    private var retry: DispatchWorkItem?
    private var retryDelay = 1
    private var pushWaiters: [Int: ([UInt8]?) -> Void] = [:]

    private func record(_ label: String, _ value: Int?) {
        guard let value = value else { return }
        healthHistory.insert("\(Date().formatted(date: .omitted, time: .standard))  \(label)  \(value)", at: 0)
        healthHistory = Array(healthHistory.prefix(60))
    }

    func refreshHealth() {
        guard writeChar != nil, connected?.state == .connected, !pushBusy else { return }
        let probes: [(UInt8, [UInt8])] = [(0x08, [1, 0]), (0x54, [2, 0, 0]), (0x62, [1, 0])]
        for (idx, probe) in probes.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(idx) * 0.7) { [weak self] in
                self?.sendRequest(subject: probe.0, payload: probe.1)
            }
        }
    }


    // Estimativa de bateria (port de bateria_estimativa.py): trecho apos ultima
    // recarga (subida >2pp), taxa ponta a ponta, sem chute sem queda observada.
    private func updateBatteryEstimate(_ value: Int?) {
        guard let value = value, (0...100).contains(value) else { return }
        let key = "umbraBatteryReadings"
        var readings: [[Double]] = []
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([[Double]].self, from: data) { readings = decoded }
        let now = Date().timeIntervalSince1970
        if let last = readings.last, Int(last[1]) == value, now - last[0] < 3600 {
            // mesma leitura recente: nao grava de novo
        } else {
            readings.append([now, Double(value)])
            readings = Array(readings.suffix(500))
            if let data = try? JSONEncoder().encode(readings) {
                UserDefaults.standard.set(data, forKey: key)
            }
        }
        var trecho: [[Double]] = [readings[0]]
        var minimo = readings[0][1]
        var carregando = false
        var pico: [Double]? = nil
        var anterior = readings[0]
        for ponto in readings.dropFirst() {
            if ponto[1] > anterior[1] {
                if ponto[1] - minimo > 2 {
                    carregando = true; trecho = [ponto]; minimo = ponto[1]
                }
                if carregando, pico == nil || ponto[1] >= pico![1] { pico = ponto }
            } else {
                if carregando, let p = pico { trecho = [p]; minimo = p[1] }
                carregando = false; pico = nil
                trecho.append(ponto); minimo = min(minimo, ponto[1])
            }
            anterior = ponto
        }
        if carregando, let p = pico { trecho = [p] }
        let alerta = value < 20 ? " — bateria baixa!" : ""
        guard trecho.count >= 2 else {
            batteryEstimateText = "Estimativa: coletando leituras" + alerta; return
        }
        let duracaoH = (trecho.last![0] - trecho.first![0]) / 3600
        let queda = trecho.first![1] - trecho.last![1]
        guard duracaoH > 0, queda > 0 else {
            batteryEstimateText = "Estimativa: sem queda observada ainda" + alerta; return
        }
        let taxa = queda / (duracaoH / 24)
        let dias = Double(value) / taxa
        let confianca = (duracaoH >= 72 && queda >= 10) ? "alta" : (duracaoH >= 24 && queda >= 3) ? "média" : "baixa"
        batteryEstimateText = String(format: "Estimativa: ~%.1f dias restantes (%.1f%%/dia, confiança %@)%@",
                                     dias, taxa, confianca, alerta)
    }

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
        central = CBCentralManager(delegate: self, queue: nil, options: [CBCentralManagerOptionRestoreIdentifierKey: "br.sugyua.umbrahaylou.central"])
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
        manualDisconnect = false
        retry?.cancel()
        guard connected == nil || connected?.state == .disconnected else { return }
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

    // Relogio ja conectado no iOS nao aparece no scan: buscar conectado/salvo e reconectar.
    func autoReconnectOrScan() {
        guard central.state == .poweredOn, !manualDisconnect else { return }
        if let p = connected {
            if p.state == .connected {
                if connectedName == nil { centralManager(central, didConnect: p) }
                return
            }
            if p.state != .disconnected { return }
        }
        let already = central.retrieveConnectedPeripherals(withServices: [CBUUID(string: "6006")])
        if let p = already.first(where: { $0.identifier.uuidString == UserDefaults.standard.string(forKey: "umbraWatchUUID") }) ?? (UserDefaults.standard.string(forKey: "umbraWatchUUID") == nil ? already.first : nil) {
            log("Relogio ja conectado no iOS: \(p.name ?? "?") — reconectando sem scan")
            connected = p; p.delegate = self
            central.connect(p, options: nil)
            return
        }
        if let saved = UserDefaults.standard.string(forKey: "umbraWatchUUID"),
           let uuid = UUID(uuidString: saved),
           let p = central.retrievePeripherals(withIdentifiers: [uuid]).first {
            log("Reconectando no relogio salvo: \(p.name ?? saved)")
            connected = p; p.delegate = self
            central.connect(p, options: nil)
            return
        }
        if !central.isScanning { startScan() }
    }

    private func lostConnection(_ peripheral: CBPeripheral) {
        guard connected?.identifier == peripheral.identifier else { return }
        connected = nil
        writeChar = nil
        connectedName = nil
        battery = nil
        heartRate = nil
        steps = nil
        for waiter in Array(pushWaiters.values) { waiter(nil) }
        pushWaiters.removeAll()
        retry?.cancel()
        guard !manualDisconnect, central.state == .poweredOn else { return }
        let work = DispatchWorkItem { [weak self] in self?.autoReconnectOrScan() }
        retry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(retryDelay), execute: work)
        retryDelay = min(30, retryDelay * 2)
    }

    func disconnect() {
        manualDisconnect = true
        retry?.cancel()
        if let p = connected { central.cancelPeripheralConnection(p) }
    }
}

extension BLEManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let names = ["desconhecido", "resetando", "nao suportado", "sem permissao", "desligado", "ligado"]
        let s = names[min(central.state.rawValue, names.count - 1)]
        DispatchQueue.main.async { self.stateText = "Bluetooth: \(s)" }
        log("Estado do Bluetooth: \(s)")
        if central.state == .poweredOn {
            autoReconnectOrScan()
        } else {
            scanning = false
            if let p = connected { lostConnection(p) }
        }
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        if let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral],
           let p = peripherals.first {
            log("Estado BLE restaurado: \(p.name ?? "?")")
            connected = p; p.delegate = self
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = peripheral.name
            ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
            ?? "(sem nome)"
        if !manualDisconnect, connected == nil,
           peripheral.identifier.uuidString == UserDefaults.standard.string(forKey: "umbraWatchUUID") {
            connect(FoundDevice(id: peripheral.identifier, name: name, rssi: RSSI.intValue, peripheral: peripheral))
        }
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
        connectedName = peripheral.name ?? "Relogio"
        retryDelay = 1
        retry?.cancel()
        UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: "umbraWatchUUID")
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        lostConnection(peripheral)
        log("Falha ao conectar: \(error?.localizedDescription ?? "sem detalhe")")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        log("Desconectado. \(error?.localizedDescription ?? "")")
        lostConnection(peripheral)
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
        if characteristic.uuid.uuidString.contains("0200") { handleSiFliNotify(data) }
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
        case "sifli_probe":
            let pt = cmd["phoneType"] as? Int ?? 1
            let tp = cmd["type"] as? Int ?? 5
            let tt = cmd["total"] as? Int ?? 16
            Task { await self.sifliProbe(phoneType: pt, type: tp, total: tt) }
        case "sifli_path_test":
            let pt = cmd["phoneType"] as? Int ?? 1
            let tp = cmd["type"] as? Int ?? 5
            let path = cmd["path"] as? String ?? ""
            let size = cmd["size"] as? Int ?? 0
            Task { await self.sifliPathTest(type: tp, phoneType: pt, path: path, size: size) }
        case "push":
            Task { await self.sifliPush() }
        default:
            log("Ordem desconhecida: \(action)")
        }
    }
}

// MARK: - Push de mostrador SiFli (cateID 4, caracteristica 0200)
// Protocolo: PROTOCOLO-PUSH-EXATO.md (Mosaic Link/HK8). Ordens via canal do PC:
// {"action":"sifli_probe"} sonda ENTIRE_START; {"action":"push"} baixa push.json do PC e envia.
extension BLEManager {
    func sifliChar() -> (CBPeripheral, CBCharacteristic)? {
        guard let p = connected else { return nil }
        for s in p.services ?? [] {
            for ch in s.characteristics ?? [] where ch.uuid.uuidString.contains("0200") {
                return (p, ch)
            }
        }
        return nil
    }

    func handleSiFliNotify(_ data: Data) {
        let b = [UInt8](data)
        guard b.count >= 8, b[0] == 0x04 else { return }
        let payload = Array(b[4...])
        guard payload.count >= 4 else { return }
        let cmd = Int(payload[0]) | Int(payload[1]) << 8
        if let waiter = pushWaiters.removeValue(forKey: cmd) {
            waiter(payload)
        }
    }

    func crc32Mpeg2(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            crc ^= UInt32(byte) << 24
            for _ in 0..<8 {
                crc = (crc & 0x8000_0000) != 0 ? (crc << 1) ^ 0x04C1_1DB7 : crc << 1
            }
        }
        return crc
    }

    func alignCRC(_ bytes: [UInt8], pad: UInt8 = 0) -> [UInt8] {
        var out = bytes
        while out.count % 4 != 0 { out.append(pad) }
        let crc = crc32Mpeg2(out)
        out += [UInt8(crc & 0xFF), UInt8((crc >> 8) & 0xFF),
                UInt8((crc >> 16) & 0xFF), UInt8((crc >> 24) & 0xFF)]
        return out
    }

    func u16le(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)] }
    func u32le(_ v: Int) -> [UInt8] {
        [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)]
    }

    // Fragmenta payload no framing SiFli e escreve sem resposta (MTU cap 247).
    @MainActor func sifliWrite(_ payload: [UInt8]) async {
        guard let (p, ch) = sifliChar() else { log("Push: sem caracteristica 0200"); return }
        let mtu = min(p.maximumWriteValueLength(for: .withoutResponse), 247)
        guard mtu > 7 else { log("MTU inválida"); return }
        var frames: [[UInt8]] = []
        if payload.count <= mtu - 7 {
            frames.append([0x04, 0x00] + u16le(payload.count) + payload)
        } else {
            var offset = 0
            var first = true
            while offset < payload.count {
                let cap = first ? mtu - 7 : mtu - 5
                let take = min(cap, payload.count - offset)
                let last = offset + take >= payload.count
                if first {
                    frames.append([0x04, 0x01] + u16le(payload.count) + Array(payload[offset..<offset + take]))
                } else {
                    frames.append([0x04, last ? 0x03 : 0x02] + Array(payload[offset..<offset + take]))
                }
                offset += take
                first = false
            }
        }
        for frame in frames {
            p.writeValue(Data(frame), for: ch, type: .withoutResponse)
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    @MainActor func sifliSendWait(cmd: Int, data: [UInt8], expect: Int, timeoutSec: Double = 30) async -> [UInt8]? {
        let payload = u16le(cmd) + u16le(data.count) + data
        return await withCheckedContinuation { continuation in
            let timeout = DispatchWorkItem { [weak self] in
                self?.pushWaiters.removeValue(forKey: expect)?(nil)
            }
            pushWaiters[expect] = { response in
                timeout.cancel()
                continuation.resume(returning: response)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSec, execute: timeout)
            Task { await self.sifliWrite(payload) }
        }
    }

    func resultOf(_ resp: [UInt8]?) -> Int? {
        guard let r = resp, r.count >= 4 else { return nil }
        return Int(r[2]) | Int(r[3]) << 8
    }

    // Sonda: ENTIRE_START com total pequeno, le resposta, nao envia arquivo nem ENTIRE_END.
    @MainActor func sifliProbe(phoneType: Int = 1, type: Int = 5, total: Int = 16) async {
        guard !pushBusy else { log("SiFli ocupado"); return }
        pushBusy = true
        defer { pushBusy = false }
        guard let (p, ch) = sifliChar() else { log("Sonda: nao conectado/sem 0200"); return }
        p.setNotifyValue(true, for: ch)
        try? await Task.sleep(nanoseconds: 500_000_000)
        log("Sonda ENTIRE_START (type=\(type) phoneType=\(phoneType) total=\(total))...")
        let data = u16le(type) + [UInt8(phoneType)] + u32le(total)
        let resp = await sifliSendWait(cmd: 0, data: data, expect: 1, timeoutSec: 15)
        if let resp = resp {
            log("Sonda resposta: \(resp.map { String(format: "%02X", $0) }.joined(separator: " ")) result=\(resultOf(resp) ?? -1)")
        } else {
            log("Sonda: SEM resposta em 15s")
        }
    }

    // Push completo: baixa http://PC:8791/push.json {"files":[{"path":"/dyn/...","b64":"..."}]}
    @MainActor func sifliPush(package: URL? = nil) async {
        guard !pushBusy else { log("Push ja em andamento"); return }
        pushBusy = true
        defer { pushBusy = false }
        guard let (p, ch) = sifliChar() else { log("Push: nao conectado/sem 0200"); return }
        let jsonData: Data
        do {
            if let package = package {
                jsonData = try Data(contentsOf: package)
            } else {
                let url = URL(string: "http://100.108.92.19:8791/push.json")!
                (jsonData, _) = try await URLSession.shared.data(from: url)
            }
        } catch { log("Push: " + error.localizedDescription); return }
        guard let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let filesRaw = obj["files"] as? [[String: Any]], !filesRaw.isEmpty,
              UInt8(exactly: obj["pad"] as? Int ?? 0) != nil,
              UInt8(exactly: obj["phoneType"] as? Int ?? 1) != nil,
              package == nil || ((obj["type"] as? Int ?? 5) == 5 && (obj["phoneType"] as? Int ?? 1) == 1)
        else { log("Push: pacote inválido"); return }
        let raw = obj["raw"] as? Bool ?? false
        let pad = UInt8(obj["pad"] as? Int ?? 0)
        var files: [(path: String, bytes: [UInt8])] = []
        for f in filesRaw {
            guard let path = f["path"] as? String, let b64 = f["b64"] as? String,
                  !path.isEmpty, path.utf8.count <= 65529, let d = Data(base64Encoded: b64), !d.isEmpty else { log("Push: arquivo inválido"); return }
            files.append((path, raw ? [UInt8](d) : alignCRC([UInt8](d), pad: pad)))
        }
        if (obj["order"] as? String) != "given" {
            files.sort { $0.bytes.count > $1.bytes.count }
        }
        let total = files.reduce(0) { $0 + $1.bytes.count }
        log("Push: \(files.count) arquivos, total alinhado \(total) bytes")
        p.setNotifyValue(true, for: ch)
        try? await Task.sleep(nanoseconds: 500_000_000)

        let phoneType = obj["phoneType"] as? Int ?? 1
        let pushType = obj["type"] as? Int ?? 5
        let startData = u16le(pushType) + [UInt8(phoneType)] + u32le(total)
        guard let resp = await sifliSendWait(cmd: 0, data: startData, expect: 1),
              resultOf(resp) == 0 else {
            log("Push abortado no ENTIRE_START result=\(resultOf(nil) ?? -1)"); return
        }
        var version = 0, blockLength = 2048, maxData = 2048
        if resp.count >= 14 {
            maxData = Int(resp[4]) | Int(resp[5]) << 8
            version = Int(resp[6]) | Int(resp[7]) << 8
            blockLength = Int(resp[8]) | Int(resp[9]) << 8
        }
        let slice = min(2048, maxData > 0 ? maxData : 2048)
        log("ENTIRE_START ok: version=\(version) blockLength=\(blockLength) slice=\(slice)")
        if version > 0 {
            guard blockLength > 0 else { log("Bloco inválido"); return }
            let blocks = files.reduce(0) { $0 + ($1.bytes.count + blockLength - 1) / blockLength }
            let r = await sifliSendWait(cmd: 13, data: u32le(blocks), expect: 14)
            guard resultOf(r) == 0 else { log("Push abortado no FILE_SPACE"); return }
            log("FILE_SPACE ok (\(blocks) blocos)")
        }
        for (idx, file) in files.enumerated() {
            let pathBytes = [UInt8](file.path.utf8)
            let fsData = u32le(file.bytes.count) + u16le(pathBytes.count) + pathBytes
            let r = await sifliSendWait(cmd: 2, data: fsData, expect: 3)
            guard resultOf(r) == 0 else {
                log("Push abortado FILE_START \(file.path) result=\(resultOf(r) ?? -1)"); return
            }
            var index = 1, offset = 0, guardCount = 0
            while offset < file.bytes.count {
                guardCount += 1
                if guardCount > 10000 { log("Push abortado: loop de fatias"); return }
                let take = min(slice, file.bytes.count - offset)
                let chunk = Array(file.bytes[offset..<offset + take])
                let rd = await sifliSendWait(cmd: 4, data: u32le(index) + chunk, expect: 5)
                if resultOf(rd) == 0 {
                    offset += take; index += 1
                } else if resultOf(rd) == 4, let rd = rd, rd.count >= 8 {
                    let expected = Int(rd[4]) | Int(rd[5]) << 8 | Int(rd[6]) << 16 | Int(rd[7]) << 24
                    log("Retransmitir \(file.path) do indice \(expected)")
                    guard expected >= 1, expected <= index else { log("Índice inválido"); return }
                    index = expected; offset = (index - 1) * slice
                } else {
                    log("Push abortado FILE_DATA \(file.path) idx \(index) result=\(resultOf(rd) ?? -1)")
                    return
                }
            }
            let re = await sifliSendWait(cmd: 6, data: [], expect: 7)
            guard resultOf(re) == 0 else {
                log("Push abortado FILE_END \(file.path) result=\(resultOf(re) ?? -1)"); return
            }
            log("Push arquivo \(idx + 1)/\(files.count) ok: \(file.path)")
        }
        let rend = await sifliSendWait(cmd: 8, data: [], expect: 9, timeoutSec: 60)
        log("Push ENTIRE_END result=\(resultOf(rend) ?? -1) — confira a lista de mostradores")
    }
}


extension BLEManager {
    // Teste de caminho: ENTIRE_START + FILE_SPACE + 1 FILE_START + TERMINATE. Nao envia dado.
    @MainActor func sifliPathTest(type: Int, phoneType: Int, path: String, size: Int) async {
        guard !pushBusy else { log("SiFli ocupado"); return }
        pushBusy = true
        defer { pushBusy = false }
        guard let (p, ch) = sifliChar() else { log("PathTest: nao conectado/sem 0200"); return }
        p.setNotifyValue(true, for: ch)
        try? await Task.sleep(nanoseconds: 500_000_000)
        log("PathTest type=\(type) phone=\(phoneType) path=\(path) size=\(size)")
        let start = u16le(type) + [UInt8(phoneType)] + u32le(size)
        let r1 = await sifliSendWait(cmd: 0, data: start, expect: 1, timeoutSec: 15)
        log("PathTest ENTIRE_START result=\(resultOf(r1) ?? -1)")
        guard resultOf(r1) == 0 else { return }
        var blockLength = 2048
        if let r1 = r1, r1.count >= 14 { blockLength = Int(r1[8]) | Int(r1[9]) << 8 }
        let blocks = (size + blockLength - 1) / blockLength
        let r2 = await sifliSendWait(cmd: 13, data: u32le(blocks), expect: 14, timeoutSec: 15)
        log("PathTest FILE_SPACE result=\(resultOf(r2) ?? -1)")
        let pathBytes = [UInt8](path.utf8)
        let fs = u32le(size) + u16le(pathBytes.count) + pathBytes
        let r3 = await sifliSendWait(cmd: 2, data: fs, expect: 3, timeoutSec: 15)
        log("PathTest FILE_START result=\(resultOf(r3) ?? -1)  <-- caminho \(resultOf(r3) == 0 ? "ACEITO" : "recusado")")
        await sifliWrite(u16le(12) + u16le(0))
        log("PathTest TERMINATE enviado, nada gravado")
    }
}
