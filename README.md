# FHEM-WhatsApp-MCP

FHEM Modul zur WhatsApp-Integration via [whatsapp-mcp](https://github.com/michael171185-coder/whatsapp-mcp) REST API.

## Features

- 📤 **Nachrichten senden** an Kontakte und Gruppen
- 📥 **Eingehende Nachrichten** per Polling als FHEM-Readings
- 👥 **Kontakte suchen**
- 💬 **Chats auflisten** und Nachrichten lesen
- 🔔 **FHEM-Events** bei neuen Nachrichten → Integration mit NOTIFY, Doif, etc.
- ⚡ **NonBlocking HTTP** – blockiert FHEM nicht

## Voraussetzungen

1. Laufender [whatsapp-mcp](https://github.com/michael171185-coder/whatsapp-mcp) Container
2. WhatsApp per QR-Code eingeloggt
3. FHEM mit Netzwerkzugriff auf den Container

## Installation

### Variante 1: Über FHEM Update (controls-Datei)

In FHEM:
```
update add https://raw.githubusercontent.com/michael171185-coder/FHEM-WhatsApp-MCP/main/controls_WhatsAppMCP.txt
update
```

### Variante 2: Manuell

```bash
cp FHEM/74_WhatsAppMCP.pm /opt/fhem/FHEM/
chown fhem:fhem /opt/fhem/FHEM/74_WhatsAppMCP.pm
```

In FHEM:
```
reload 74_WhatsAppMCP
```

## Konfiguration

### Docker-Setup (empfohlen)

Wenn FHEM und whatsapp-mcp im gleichen Docker-Netzwerk laufen:

```fhem
define WhatsApp WhatsAppMCP http://whatsapp-mcp:8000
```

### Externe URL

```fhem
define WhatsApp WhatsAppMCP http://192.168.1.100:8092
```

### Attribute setzen

```fhem
# Standard-Empfaenger (optional)
attr WhatsApp defaultRecipient 491751234567@s.whatsapp.net

# Polling-Intervall in Sekunden (Standard: 60)
attr WhatsApp pollInterval 30

# Max. abgerufene Nachrichten pro Poll
attr WhatsApp maxMessages 10
```

## Verwendung

### Nachrichten senden

```fhem
# An Nummer senden
set WhatsApp msg 491751234567 Hallo von FHEM!

# An defaultRecipient
set WhatsApp msg Die Heizung ist ausgefallen!

# An Gruppe (JID)
set WhatsApp group 491234567890-1552982127@g.us Alarm: Tuer wurde geoeffnet!
```

### Kontakte & Chats

```fhem
# Kontakt suchen
get WhatsApp contacts Maike

# Chats auflisten
get WhatsApp chats

# Nachrichten eines Chats lesen
get WhatsApp messages 491234567890@s.whatsapp.net 20
```

## Automatisierungen

### Alarm bei Bewegungserkennung

```fhem
define AlarmWA notify BewegungsSensor:motion:.* \
  set WhatsApp msg 491751234567 Bewegung erkannt um [{ FmtDateTime(time) }]
```

### Taeglich Statusbericht

```fhem
define MorgenWA at *07:00:00 \
  set WhatsApp msg Guten Morgen! Temp: [Thermometer:temperature]° Heizung: [Heizung:state]
```

### Auf eingehende Nachrichten reagieren

```fhem
# Wenn jemand FHEM eine WhatsApp schickt, an Gemini weiterleiten
define WA_to_Gemini notify WhatsApp:lastMsg_text:.* \
  set GeminiAI chat [WhatsApp:lastMsg_text]

# Gemini-Antwort zurueck per WhatsApp senden
define Gemini_to_WA notify GeminiAI:responsePlain:.* \
  set WhatsApp msg [WhatsApp:lastMsg_sender] [GeminiAI:responsePlain]
```

### Integration mit FHEM `msg`-Befehl

```fhem
# WhatsApp als Notifier fuer den msg-Befehl nutzen
attr WhatsApp msgContactName WhatsApp
msg WhatsApp Testnachricht
```

## Readings

| Reading | Beschreibung |
|---|---|
| `state` | ok / error / sending... / message received |
| `lastMsg_sender` | Absender der letzten eingegangenen Nachricht |
| `lastMsg_text` | Text der letzten eingegangenen Nachricht |
| `lastMsg_time` | Zeitstempel |
| `lastMsg_chat` | Chat-Name |
| `lastSent` | Letzter gesendeter Text |
| `lastSent_recipient` | Letzter Empfaenger |
| `lastError` | Letzter Fehler |

## whatsapp-mcp Container

Der Container basiert auf [lharries/whatsapp-mcp](https://github.com/lharries/whatsapp-mcp) und wurde fuer aktuelle whatsmeow API (Go 1.25) gepatcht:

→ **[michael171185-coder/whatsapp-mcp](https://github.com/michael171185-coder/whatsapp-mcp)**

### Docker Compose Beispiel

```yaml
services:
  whatsapp-mcp:
    image: whatsapp-mcp:latest
    build:
      context: .
    ports:
      - "8092:8000"
      - "8093:8080"
    volumes:
      - ./store:/app/whatsapp-bridge/store
    restart: unless-stopped
    networks:
      - fhem-net

networks:
  fhem-net:
    external: true
```

## Lizenz

MIT License

## Autor

Michael Ahlers – basierend auf der FHEM-Gemini Modulstruktur
