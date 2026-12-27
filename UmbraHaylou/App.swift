import SwiftUI

// Umbra Haylou — "Hello Haylou" nosso, para iPhone.
// Fase 1 (0.1.0): achar o Solar Ultra (LS23) por Bluetooth, conectar,
// listar servicos/caracteristicas, ler bateria e batimento padrao BLE e
// gravar um log completo. E esse log que revela o protocolo de envio de
// mostrador (fase 2). A aba Mostrador ja mostra a UMBRA-01 animada.
@main
struct UmbraHaylouApp: App {
    @StateObject private var ble = BLEManager()
    var body: some Scene {
        WindowGroup {
            ContentView().environmentObject(ble)
        }
    }
}
