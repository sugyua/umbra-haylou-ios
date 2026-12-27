# Umbra Haylou (iPhone) — nosso "Hello Haylou"

O Hello Haylou só existe para Android. Este é o app nosso para iPhone,
para falar com o Haylou Solar Ultra (LS23) e, na fase 2, enviar a
watch face UMBRA-01 (Umbrella / ECG / DNA do T-Virus).

## Fase 1 — 0.1.0 (esta versão)
- Aba **Relogio**: busca BLE, conecta no LS23, lista todos os serviços e
  características, liga notify, lê o que for legível e grava log com
  hora e hex de tudo. Bateria (2A19) e batimento (2A37) padrão BLE já
  aparecem na tela se o relógio expuser.
- Aba **Mostrador**: prévia animada da UMBRA-01 desenhada no app
  (hora real, ECG andando, DNA girando, bateria/BPM reais quando lidos).
- Botões Copiar/Enviar do log: é esse log que revela o protocolo.

## Fase 2 — envio do mostrador
Depende do log da fase 1: identificar a característica de escrita e o
formato dos pacotes do LS23 (família JieLi/UTE, como outros Haylou
recentes). Sem isso, qualquer "enviar" seria chute e pode travar o relógio.

## Como compilar/instalar (mesmo padrão dos outros apps)
1. Criar repo vazio `umbra-haylou-ios` no GitHub (o PAT não cria repo).
2. Subir este código; o workflow gera o IPA não assinado nas Actions.
3. Baixar o IPA e instalar via LiveContainer/SideStore.
4. No iPhone: fechar o Haylou Fun (ele segura o Bluetooth), abrir o
   Umbra Haylou, permitir Bluetooth, tocar no relógio na lista e
   mandar o log (Copiar/Enviar).

Bundle: `br.sugyua.umbrahaylou` · iOS 16+ · SwiftUI + CoreBluetooth.
