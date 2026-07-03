##############################################################################
# 74_WhatsAppMCP.pm
#
# FHEM Modul fuer WhatsApp-Integration via whatsapp-mcp REST API
#
# Beschreibung:
#   Verbindet FHEM mit einem laufenden whatsapp-mcp Container.
#   Nachrichten koennen gesendet, Chats gelesen und Kontakte gesucht werden.
#   Eingehende Nachrichten werden per Polling als Readings gespeichert
#   und loesen FHEM-Events aus.
#
# Voraussetzungen:
#   - Laufender whatsapp-mcp Container (https://github.com/michael171185-coder/whatsapp-mcp)
#   - WhatsApp muss per QR-Code eingeloggt sein
#
# Define:
#   define <name> WhatsAppMCP <url>
#   Beispiel: define WhatsApp WhatsAppMCP http://whatsapp-mcp:8000
#
# Attribute:
#   pollInterval      - Intervall fuer eingehende Nachrichten in Sekunden (Standard: 60, 0=deaktiviert)
#   defaultRecipient  - Standard-Empfaenger fuer set msg (JID oder Nummer)
#   maxMessages       - Maximale Anzahl abgerufener Nachrichten beim Poll (Standard: 10)
#   timeout           - HTTP Timeout in Sekunden (Standard: 10)
#   disable           - Modul deaktivieren (0/1)
#
# Set-Befehle:
#   msg <empfaenger> <text>   - Nachricht an Nummer/JID senden
#   msg <text>                - Nachricht an defaultRecipient senden
#   group <jid> <text>        - Nachricht an Gruppe senden
#   pollNow                   - Sofort nach neuen Nachrichten suchen
#   clearReadings             - Readings loeschen
#
# Get-Befehle:
#   chats                     - Liste der letzten Chats
#   messages <jid> [limit]    - Nachrichten eines Chats
#   contacts <suche>          - Kontakte suchen
#
# Readings:
#   state                     - Verbindungsstatus
#   lastMsg_sender            - Absender der letzten eingegangenen Nachricht
#   lastMsg_text              - Text der letzten eingegangenen Nachricht
#   lastMsg_time              - Zeitstempel der letzten Nachricht
#   lastMsg_chat              - Chat-Name der letzten Nachricht
#   lastSent                  - Letzte gesendete Nachricht
#   lastSent_recipient        - Empfaenger der letzten Nachricht
#   lastError                 - Letzter Fehler
#
##############################################################################

# Versionshistorie:
# 1.0.0 - 2026-07-03  Initiale Version
#                     - Nachrichten senden (set msg, set group)
#                     - Kontakte suchen (get contacts)
#                     - Chats auflisten (get chats)
#                     - Nachrichten lesen (get messages)
#                     - Polling fuer eingehende Nachrichten
#                     - NonBlocking HTTP fuer alle Operationen

package main;

use strict;
use warnings;
use HttpUtils;
use JSON;
use POSIX qw(strftime);

my $WhatsAppMCP_VERSION = '1.0.0';

sub WhatsAppMCP_Initialize {
    my ($hash) = @_;

    $hash->{DefFn}    = 'WhatsAppMCP_Define';
    $hash->{UndefFn}  = 'WhatsAppMCP_Undefine';
    $hash->{SetFn}    = 'WhatsAppMCP_Set';
    $hash->{GetFn}    = 'WhatsAppMCP_Get';
    $hash->{AttrFn}   = 'WhatsAppMCP_Attr';
    $hash->{AttrList} =
        'pollInterval ' .
        'defaultRecipient ' .
        'maxMessages:5,10,20,50 ' .
        'timeout ' .
        'disable:0,1 ' .
        $readingFnAttributes;

    return undef;
}

sub WhatsAppMCP_Define {
    my ($hash, $def) = @_;
    my @args = split('[ \t]+', $def);

    return "Usage: define <name> WhatsAppMCP <url>" if @args < 3;

    my $name = $args[0];
    my $url  = $args[2];

    # Trailing Slash entfernen
    $url =~ s|/$||;

    $hash->{NAME}    = $name;
    $hash->{URL}     = $url;
    $hash->{VERSION} = $WhatsAppMCP_VERSION;

    readingsBeginUpdate($hash);
    readingsBulkUpdate($hash, 'state',             'initialized');
    readingsBulkUpdate($hash, 'lastError',         '-');
    readingsBulkUpdate($hash, 'lastMsg_sender',    '-');
    readingsBulkUpdate($hash, 'lastMsg_text',      '-');
    readingsBulkUpdate($hash, 'lastMsg_time',      '-');
    readingsBulkUpdate($hash, 'lastMsg_chat',      '-');
    readingsBulkUpdate($hash, 'lastSent',          '-');
    readingsBulkUpdate($hash, 'lastSent_recipient','-');
    readingsEndUpdate($hash, 1);

    # Polling starten
    WhatsAppMCP_SchedulePoll($hash);

    Log3 $name, 3, "WhatsAppMCP ($name): Defined, URL=$url";
    return undef;
}

sub WhatsAppMCP_Undefine {
    my ($hash, $name) = @_;
    RemoveInternalTimer($hash);
    return undef;
}

sub WhatsAppMCP_Attr {
    my ($cmd, $name, $attr, $value) = @_;
    my $hash = $main::defs{$name};

    if ($attr eq 'pollInterval') {
        return "pollInterval must be >= 0" unless ($value =~ /^\d+$/);
        RemoveInternalTimer($hash);
        WhatsAppMCP_SchedulePoll($hash) if $value > 0;
    }
    if ($attr eq 'timeout') {
        return "timeout must be a positive number" unless ($value =~ /^\d+$/ && $value > 0);
    }
    if ($attr eq 'disable' && $value == 1) {
        RemoveInternalTimer($hash);
        readingsSingleUpdate($hash, 'state', 'disabled', 1);
    } elsif ($attr eq 'disable' && $value == 0) {
        WhatsAppMCP_SchedulePoll($hash);
    }
    return undef;
}

##############################################################################
# Polling Timer
##############################################################################
sub WhatsAppMCP_SchedulePoll {
    my ($hash) = @_;
    my $name     = $hash->{NAME};
    my $interval = AttrVal($name, 'pollInterval', 60);
    return if $interval <= 0;
    return if AttrVal($name, 'disable', 0);
    RemoveInternalTimer($hash);
    InternalTimer(gettimeofday() + $interval, 'WhatsAppMCP_Poll', $hash, 0);
    return undef;
}

sub WhatsAppMCP_Poll {
    my ($hash) = @_;
    my $name = $hash->{NAME};
    return if AttrVal($name, 'disable', 0);

    Log3 $name, 5, "WhatsAppMCP ($name): Polling fuer neue Nachrichten";

    my $limit   = AttrVal($name, 'maxMessages', 10);
    my $timeout = AttrVal($name, 'timeout', 10);
    my $url     = $hash->{URL} . '/list_messages';

    # Zeitfenster: letzte 2x pollInterval Sekunden
    my $interval = AttrVal($name, 'pollInterval', 60);
    my $after    = strftime('%Y-%m-%dT%H:%M:%S', gmtime(time() - $interval * 2));

    my $body = encode_json({
        limit           => $limit,
        include_context => JSON::false,
        after           => $after,
    });

    HttpUtils_NonblockingGet({
        url      => $url,
        timeout  => $timeout,
        method   => 'POST',
        header   => "Content-Type: application/json\r\nAccept: application/json",
        data     => $body,
        hash     => $hash,
        callback => \&WhatsAppMCP_PollCallback,
    });

    WhatsAppMCP_SchedulePoll($hash);
    return undef;
}

sub WhatsAppMCP_PollCallback {
    my ($param, $err, $data) = @_;
    my $hash = $param->{hash};
    my $name = $hash->{NAME};

    if ($err) {
        readingsSingleUpdate($hash, 'lastError', "Poll-Fehler: $err", 1);
        readingsSingleUpdate($hash, 'state', 'error', 1);
        Log3 $name, 2, "WhatsAppMCP ($name): Poll-Fehler: $err";
        return;
    }

    my $result = eval { decode_json($data) };
    if ($@ || ref($result) ne 'ARRAY') {
        Log3 $name, 4, "WhatsAppMCP ($name): Keine neuen Nachrichten oder Parse-Fehler";
        readingsSingleUpdate($hash, 'state', 'ok', 1);
        return;
    }

    # Nur Nachrichten die NICHT von mir sind
    my @incoming = grep { !$_->{is_from_me} } @$result;
    return unless @incoming;

    # Neueste Nachricht
    my $msg    = $incoming[-1];
    my $sender = $msg->{sender}  // '-';
    my $text   = $msg->{content} // '';
    my $chat   = $msg->{chat_name} // $msg->{chat_jid} // '-';
    my $ts     = $msg->{timestamp} // '-';

    # Encoding
    utf8::encode($text)   if utf8::is_utf8($text);
    utf8::encode($sender) if utf8::is_utf8($sender);
    utf8::encode($chat)   if utf8::is_utf8($chat);

    # Nur updaten wenn neue Nachricht
    my $lastTime = ReadingsVal($name, 'lastMsg_time', '');
    if ($ts ne $lastTime) {
        readingsBeginUpdate($hash);
        readingsBulkUpdate($hash, 'lastMsg_sender', $sender);
        readingsBulkUpdate($hash, 'lastMsg_text',   $text);
        readingsBulkUpdate($hash, 'lastMsg_time',   $ts);
        readingsBulkUpdate($hash, 'lastMsg_chat',   $chat);
        readingsBulkUpdate($hash, 'state',          'message received');
        readingsBulkUpdate($hash, 'lastError',      '-');
        readingsEndUpdate($hash, 1);

        Log3 $name, 3, "WhatsAppMCP ($name): Neue Nachricht von $sender: $text";
    } else {
        readingsSingleUpdate($hash, 'state', 'ok', 0);
    }

    return undef;
}

##############################################################################
# Set
##############################################################################
sub WhatsAppMCP_Set {
    my ($hash, $name, $cmd, @args) = @_;

    return "\"set $name\" needs at least one argument" unless defined $cmd;

    if ($cmd eq 'msg') {
        return "Usage: set $name msg [<empfaenger>] <text>" unless @args >= 1;

        my ($recipient, $text);
        my $defaultRecipient = AttrVal($name, 'defaultRecipient', '');

        # Pruefen ob erstes Argument eine Nummer/JID ist
        if (@args >= 2 && ($args[0] =~ /^\+?\d+/ || $args[0] =~ /@/)) {
            $recipient = shift @args;
            $text      = join(' ', @args);
        } elsif ($defaultRecipient) {
            $recipient = $defaultRecipient;
            $text      = join(' ', @args);
        } else {
            return "Kein Empfaenger angegeben und kein defaultRecipient gesetzt";
        }

        WhatsAppMCP_SendMessage($hash, $recipient, $text);
        return undef;

    } elsif ($cmd eq 'group') {
        return "Usage: set $name group <jid> <text>" unless @args >= 2;
        my $jid  = shift @args;
        my $text = join(' ', @args);
        WhatsAppMCP_SendMessage($hash, $jid, $text);
        return undef;

    } elsif ($cmd eq 'pollNow') {
        RemoveInternalTimer($hash);
        WhatsAppMCP_Poll($hash);
        return undef;

    } elsif ($cmd eq 'clearReadings') {
        readingsBeginUpdate($hash);
        readingsBulkUpdate($hash, 'lastMsg_sender',    '-');
        readingsBulkUpdate($hash, 'lastMsg_text',      '-');
        readingsBulkUpdate($hash, 'lastMsg_time',      '-');
        readingsBulkUpdate($hash, 'lastMsg_chat',      '-');
        readingsBulkUpdate($hash, 'lastSent',          '-');
        readingsBulkUpdate($hash, 'lastSent_recipient','-');
        readingsBulkUpdate($hash, 'lastError',         '-');
        readingsBulkUpdate($hash, 'state',             'ok');
        readingsEndUpdate($hash, 1);
        return undef;

    } else {
        return "Unknown argument $cmd, choose one of msg group pollNow:noArg clearReadings:noArg";
    }
}

##############################################################################
# Get
##############################################################################
sub WhatsAppMCP_Get {
    my ($hash, $name, $cmd, @args) = @_;

    return "\"get $name\" needs at least one argument" unless defined $cmd;

    if ($cmd eq 'chats') {
        WhatsAppMCP_GetChats($hash);
        return undef;

    } elsif ($cmd eq 'messages') {
        return "Usage: get $name messages <jid> [limit]" unless @args >= 1;
        my $jid   = $args[0];
        my $limit = $args[1] // 20;
        WhatsAppMCP_GetMessages($hash, $jid, $limit);
        return undef;

    } elsif ($cmd eq 'contacts') {
        return "Usage: get $name contacts <suche>" unless @args >= 1;
        my $query = join(' ', @args);
        WhatsAppMCP_SearchContacts($hash, $query);
        return undef;

    } else {
        return "Unknown argument $cmd, choose one of chats:noArg messages contacts";
    }
}

##############################################################################
# Nachricht senden
##############################################################################
sub WhatsAppMCP_SendMessage {
    my ($hash, $recipient, $text) = @_;
    my $name    = $hash->{NAME};
    my $timeout = AttrVal($name, 'timeout', 10);

    return if AttrVal($name, 'disable', 0);

    # Nummer normalisieren: +49... -> 49...
    $recipient =~ s/^\+//;
    # Nummer ohne @: JID ergaenzen
    $recipient .= '@s.whatsapp.net' if $recipient =~ /^\d+$/ && $recipient !~ /@/;

    my $body = encode_json({
        recipient => $recipient,
        message   => $text,
    });

    my $textForLog = $text;
    utf8::encode($textForLog) if utf8::is_utf8($textForLog);

    Log3 $name, 3, "WhatsAppMCP ($name): Sende an $recipient: $textForLog";
    readingsSingleUpdate($hash, 'state', 'sending...', 1);

    HttpUtils_NonblockingGet({
        url      => $hash->{URL} . '/send_message',
        timeout  => $timeout,
        method   => 'POST',
        header   => "Content-Type: application/json\r\nAccept: application/json",
        data     => $body,
        hash     => $hash,
        recipient => $recipient,
        msgtext   => $textForLog,
        callback => \&WhatsAppMCP_SendCallback,
    });

    return undef;
}

sub WhatsAppMCP_SendCallback {
    my ($param, $err, $data) = @_;
    my $hash      = $param->{hash};
    my $name      = $hash->{NAME};
    my $recipient = $param->{recipient} // '-';
    my $msgtext   = $param->{msgtext}   // '-';

    if ($err) {
        readingsSingleUpdate($hash, 'lastError', "Send-Fehler: $err", 1);
        readingsSingleUpdate($hash, 'state', 'error', 1);
        Log3 $name, 1, "WhatsAppMCP ($name): Send-Fehler: $err";
        return;
    }

    my $result = eval { decode_json($data) };
    if ($@ || !$result->{success}) {
        my $errMsg = $result->{message} // $data // 'Unbekannter Fehler';
        utf8::encode($errMsg) if utf8::is_utf8($errMsg);
        readingsSingleUpdate($hash, 'lastError', "API-Fehler: $errMsg", 1);
        readingsSingleUpdate($hash, 'state', 'error', 1);
        Log3 $name, 1, "WhatsAppMCP ($name): API-Fehler beim Senden: $errMsg";
        return;
    }

    readingsBeginUpdate($hash);
    readingsBulkUpdate($hash, 'lastSent',           $msgtext);
    readingsBulkUpdate($hash, 'lastSent_recipient', $recipient);
    readingsBulkUpdate($hash, 'state',              'ok');
    readingsBulkUpdate($hash, 'lastError',          '-');
    readingsEndUpdate($hash, 1);

    Log3 $name, 3, "WhatsAppMCP ($name): Nachricht erfolgreich gesendet an $recipient";
    return undef;
}

##############################################################################
# Chats auflisten
##############################################################################
sub WhatsAppMCP_GetChats {
    my ($hash) = @_;
    my $name    = $hash->{NAME};
    my $timeout = AttrVal($name, 'timeout', 10);

    HttpUtils_NonblockingGet({
        url      => $hash->{URL} . '/list_chats',
        timeout  => $timeout,
        method   => 'POST',
        header   => "Content-Type: application/json\r\nAccept: application/json",
        data     => encode_json({ limit => 20 }),
        hash     => $hash,
        callback => \&WhatsAppMCP_ChatsCallback,
    });
    return undef;
}

sub WhatsAppMCP_ChatsCallback {
    my ($param, $err, $data) = @_;
    my $hash = $param->{hash};
    my $name = $hash->{NAME};

    if ($err) {
        readingsSingleUpdate($hash, 'lastError', "Chats-Fehler: $err", 1);
        Log3 $name, 2, "WhatsAppMCP ($name): Chats-Fehler: $err";
        return;
    }

    my $result = eval { decode_json($data) };
    if ($@ || ref($result) ne 'ARRAY') {
        Log3 $name, 2, "WhatsAppMCP ($name): Chats Parse-Fehler";
        return;
    }

    readingsBeginUpdate($hash);
    my $i = 1;
    for my $chat (@$result) {
        last if $i > 20;
        my $chatName = $chat->{name} // $chat->{jid} // "Chat$i";
        my $jid      = $chat->{jid}  // '';
        my $lastMsg  = $chat->{last_message} // '';
        utf8::encode($chatName) if utf8::is_utf8($chatName);
        utf8::encode($lastMsg)  if utf8::is_utf8($lastMsg);
        readingsBulkUpdate($hash, "chat${i}_name", $chatName);
        readingsBulkUpdate($hash, "chat${i}_jid",  $jid);
        readingsBulkUpdate($hash, "chat${i}_last", $lastMsg) if $lastMsg;
        $i++;
    }
    readingsBulkUpdate($hash, 'state', 'ok');
    readingsEndUpdate($hash, 1);

    Log3 $name, 3, "WhatsAppMCP ($name): " . scalar(@$result) . " Chats geladen";
    return undef;
}

##############################################################################
# Nachrichten eines Chats lesen
##############################################################################
sub WhatsAppMCP_GetMessages {
    my ($hash, $jid, $limit) = @_;
    my $name    = $hash->{NAME};
    my $timeout = AttrVal($name, 'timeout', 10);

    HttpUtils_NonblockingGet({
        url      => $hash->{URL} . '/list_messages',
        timeout  => $timeout,
        method   => 'POST',
        header   => "Content-Type: application/json\r\nAccept: application/json",
        data     => encode_json({
            chat_jid        => $jid,
            limit           => $limit,
            include_context => JSON::false,
        }),
        hash     => $hash,
        jid      => $jid,
        callback => \&WhatsAppMCP_MessagesCallback,
    });
    return undef;
}

sub WhatsAppMCP_MessagesCallback {
    my ($param, $err, $data) = @_;
    my $hash = $param->{hash};
    my $name = $hash->{NAME};
    my $jid  = $param->{jid} // '';

    if ($err) {
        Log3 $name, 2, "WhatsAppMCP ($name): Messages-Fehler fuer $jid: $err";
        readingsSingleUpdate($hash, 'lastError', "Messages-Fehler: $err", 1);
        return;
    }

    my $result = eval { decode_json($data) };
    if ($@ || ref($result) ne 'ARRAY') {
        Log3 $name, 2, "WhatsAppMCP ($name): Messages Parse-Fehler";
        return;
    }

    # Letzten 5 Nachrichten als Readings speichern
    my @msgs = @$result;
    @msgs = @msgs[-5..-1] if scalar(@msgs) > 5;

    readingsBeginUpdate($hash);
    my $i = 1;
    for my $msg (@msgs) {
        my $sender = $msg->{sender}  // '-';
        my $text   = $msg->{content} // '';
        my $ts     = $msg->{timestamp} // '';
        utf8::encode($text)   if utf8::is_utf8($text);
        utf8::encode($sender) if utf8::is_utf8($sender);
        readingsBulkUpdate($hash, "msg${i}_sender", $sender);
        readingsBulkUpdate($hash, "msg${i}_text",   $text);
        readingsBulkUpdate($hash, "msg${i}_time",   $ts);
        $i++;
    }
    readingsBulkUpdate($hash, 'state', 'ok');
    readingsEndUpdate($hash, 1);

    Log3 $name, 3, "WhatsAppMCP ($name): " . scalar(@$result) . " Nachrichten geladen fuer $jid";
    return undef;
}

##############################################################################
# Kontakte suchen
##############################################################################
sub WhatsAppMCP_SearchContacts {
    my ($hash, $query) = @_;
    my $name    = $hash->{NAME};
    my $timeout = AttrVal($name, 'timeout', 10);

    HttpUtils_NonblockingGet({
        url      => $hash->{URL} . '/search_contacts',
        timeout  => $timeout,
        method   => 'POST',
        header   => "Content-Type: application/json\r\nAccept: application/json",
        data     => encode_json({ query => $query }),
        hash     => $hash,
        callback => \&WhatsAppMCP_ContactsCallback,
    });
    return undef;
}

sub WhatsAppMCP_ContactsCallback {
    my ($param, $err, $data) = @_;
    my $hash = $param->{hash};
    my $name = $hash->{NAME};

    if ($err) {
        Log3 $name, 2, "WhatsAppMCP ($name): Contacts-Fehler: $err";
        return;
    }

    my $result = eval { decode_json($data) };
    if ($@) {
        Log3 $name, 2, "WhatsAppMCP ($name): Contacts Parse-Fehler";
        return;
    }

    # Kann ein einzelner Kontakt oder eine Liste sein
    my @contacts = ref($result) eq 'ARRAY' ? @$result : ($result);

    readingsBeginUpdate($hash);
    my $i = 1;
    for my $contact (@contacts) {
        last if $i > 10;
        my $cname  = $contact->{name}         // $contact->{phone_number} // '-';
        my $jid    = $contact->{jid}          // '';
        my $phone  = $contact->{phone_number} // '';
        utf8::encode($cname) if utf8::is_utf8($cname);
        readingsBulkUpdate($hash, "contact${i}_name",  $cname);
        readingsBulkUpdate($hash, "contact${i}_jid",   $jid);
        readingsBulkUpdate($hash, "contact${i}_phone", $phone);
        $i++;
    }
    readingsBulkUpdate($hash, 'state', 'ok');
    readingsEndUpdate($hash, 1);

    Log3 $name, 3, "WhatsAppMCP ($name): " . scalar(@contacts) . " Kontakt(e) gefunden";
    return undef;
}

1;

=pod
=item device
=item summary WhatsApp integration for FHEM via whatsapp-mcp REST API
=item summary_DE WhatsApp Anbindung fuer FHEM via whatsapp-mcp REST API
=begin html

<a name="WhatsAppMCP"></a>
<h3>WhatsAppMCP</h3>
<ul>
  FHEM Modul zur Anbindung von WhatsApp ueber einen laufenden whatsapp-mcp Container.<br>
  Nachrichten koennen gesendet, Chats gelesen und Kontakte gesucht werden.<br>
  Eingehende Nachrichten werden per Polling als Readings gespeichert und loesen FHEM-Events aus.<br><br>

  <b>Voraussetzungen</b><br>
  <ul>
    <li>Laufender <a href="https://github.com/michael171185-coder/whatsapp-mcp">whatsapp-mcp</a> Container</li>
    <li>WhatsApp muss per QR-Code eingeloggt sein</li>
    <li>FHEM muss auf den Container zugreifen koennen (gleicher Docker-Stack oder IP)</li>
  </ul><br>

  <b>Define</b><br>
  <ul><code>define &lt;name&gt; WhatsAppMCP &lt;url&gt;</code><br>
  Beispiel: <code>define WhatsApp WhatsAppMCP http://whatsapp-mcp:8000</code><br>
  Oder extern: <code>define WhatsApp WhatsAppMCP http://192.168.1.100:8092</code></ul><br>

  <b>Attribute</b><br>
  <ul>
    <li><b>pollInterval</b> - Sekunden zwischen Nachrichten-Polls (Standard: 60, 0=deaktiviert)</li>
    <li><b>defaultRecipient</b> - Standard-Empfaenger fuer "set msg" ohne Nummer (JID oder Handynummer)</li>
    <li><b>maxMessages</b> - Max. Nachrichten beim Poll (Standard: 10)</li>
    <li><b>timeout</b> - HTTP Timeout in Sekunden (Standard: 10)</li>
    <li><b>disable</b> - Modul deaktivieren (0/1)</li>
  </ul><br>

  <b>Set</b><br>
  <ul>
    <li><b>msg &lt;empfaenger&gt; &lt;text&gt;</b> - Nachricht senden. Empfaenger kann Handynummer (z.B. 491751234567) oder JID (491751234567@s.whatsapp.net) sein</li>
    <li><b>msg &lt;text&gt;</b> - Nachricht an defaultRecipient senden</li>
    <li><b>group &lt;jid&gt; &lt;text&gt;</b> - Nachricht an Gruppe senden (JID z.B. 491234567890-1552982127@g.us)</li>
    <li><b>pollNow</b> - Sofort nach neuen Nachrichten suchen</li>
    <li><b>clearReadings</b> - Nachrichten-Readings loeschen</li>
  </ul><br>

  <b>Get</b><br>
  <ul>
    <li><b>chats</b> - Liste der letzten 20 Chats als Readings laden</li>
    <li><b>messages &lt;jid&gt; [limit]</b> - Nachrichten eines Chats laden</li>
    <li><b>contacts &lt;suche&gt;</b> - Kontakt suchen (Name oder Nummer)</li>
  </ul><br>

  <b>Readings</b><br>
  <ul>
    <li><b>state</b> - Aktueller Status (ok, error, sending..., message received)</li>
    <li><b>lastMsg_sender</b> - Absender der letzten eingegangenen Nachricht</li>
    <li><b>lastMsg_text</b> - Text der letzten eingegangenen Nachricht</li>
    <li><b>lastMsg_time</b> - Zeitstempel der letzten Nachricht</li>
    <li><b>lastMsg_chat</b> - Chat-Name der letzten Nachricht</li>
    <li><b>lastSent</b> - Text der letzten gesendeten Nachricht</li>
    <li><b>lastSent_recipient</b> - Empfaenger der letzten gesendeten Nachricht</li>
    <li><b>lastError</b> - Letzter Fehler</li>
  </ul><br>

  <b>Beispiele</b><br>
  <ul>
    <li><code>define WhatsApp WhatsAppMCP http://whatsapp-mcp:8000</code></li>
    <li><code>attr WhatsApp defaultRecipient 491751234567@s.whatsapp.net</code></li>
    <li><code>attr WhatsApp pollInterval 30</code></li>
    <li><code>set WhatsApp msg 491751234567 Hallo von FHEM!</code></li>
    <li><code>set WhatsApp msg Heizung ist ausgefallen!</code></li>
    <li><code>set WhatsApp group 491234567890-1552982127@g.us Alarm: Tuer geoeffnet!</code></li>
    <li><code>get WhatsApp contacts Maike</code></li>
    <li><code>get WhatsApp chats</code></li>
  </ul><br>

  <b>Integration mit anderen Modulen</b><br>
  <ul>
    Alarm-Benachrichtigung via NOTIFY:<br>
    <code>define AlarmWhatsApp notify BewegungsSensor:motion.* set WhatsApp msg 491751234567 Bewegung erkannt!</code><br><br>
    Taeglich um 7 Uhr Wetterbericht senden:<br>
    <code>define MorgenInfo at *07:00:00 set WhatsApp msg Guten Morgen! Temperatur: [Thermometer:temperature] Grad</code><br><br>
    Auf eingehende Nachrichten reagieren (Beispiel mit Gemini):<br>
    <code>define WhatsAppNotify notify WhatsApp:lastMsg_text.* set GeminiAI chat [WhatsApp:lastMsg_text]</code>
  </ul>
</ul>

=end html
=cut
