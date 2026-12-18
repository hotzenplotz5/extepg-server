# Benutzerhandbuch

*English version: [manual_en.md](manual_en.md)*

Dieses Handbuch beschreibt die Web-Oberfläche des extepg-servers. Installation und Konfiguration stehen in der
[README](../README_de.md), die REST-Schnittstelle in [rest-api.md](rest-api.md).

## Überblick

Der Server sammelt EPG aus mehreren Quellen, führt es zusammen und gibt es an die VDRs weiter:

1. **EPG der VDRs:** Das Plugin `vdr-plugin-extepg` meldet das EPG, das der VDR selbst empfängt.
2. **Externe Quellen:** XMLTV-Dateien externer Grabber und die beiden internen Grabber.
3. **Zusammenführen:** Etwa alle drei Minuten führt der Server die Quellen je VDR-Kanal zusammen, und zwar
   nur für Kanäle, deren EPG oder Zuordnung sich seitdem geändert hat. Welche Quelle zu
   welchem Kanal gehört, legt die [Kanalzuordnung](#kanalzuordnung) fest. Staffel und Folge werden mit den
   Episodenlisten von eplists.de ergänzt.
4. **Suchtimer:** Direkt danach laufen die [Suchtimer](#suchtimer) und legen für passende Sendungen Timer an.
5. **VDR:** Die VDRs holen sich das zusammengeführte EPG und die Timer-Änderungen ab.

Timer werden etwa alle 20 Sekunden mit den VDRs abgeglichen. Änderungen in der Oberfläche kommen also nicht sofort,
aber zeitnah im VDR an.

## Bedienung allgemein

Die Oberfläche ist unter `http://<server>:8080/` erreichbar. Links ist das Menü (über ☰ ein- und ausklappbar), oben die
Knöpfe der jeweiligen Seite.

- **Sprache:** Deutsch oder Englisch. Zu Beginn gilt die Sprache des Browsers, oben rechts lässt sie sich umschalten.
  Die Wahl wird im Browser gespeichert.
- **Suchfelder** (mit Lupe) gibt es in allen Übersichten. Sie durchsuchen alle Spalten, Groß- und Kleinschreibung
  spielt keine Rolle. Bei mehreren Wörtern muss jedes irgendwo vorkommen: `tatort ard` findet Tatort-Timer auf
  ARD-Kanälen.
- **VDR-Auswahl:** In den Übersichten für Timer und Suchtimer zeigt die Auswahl „Alle VDRs“ neben dem Suchfeld auf
  Wunsch nur die Einträge eines VDR. Sie wirkt zusammen mit dem Suchfeld, das ✕ hebt sie wieder auf.
- **Sortieren:** Ein Klick auf einen Spaltenkopf mit Pfeilen sortiert nach dieser Spalte.
- **Aktualisierung:** Die Übersichten für Timer und Suchtimer aktualisieren sich selbst, wenn sich etwas ändert, auch
  durch einen VDR oder einen Suchtimer-Lauf. Bei Kanalzuordnung und Timer-Duplikaten gibt es dafür einen Knopf
  *Aktualisieren*.

## Timer

Die Seite zeigt die Timer aller VDRs.

### Spalten

| Spalte | Inhalt |
|---|---|
| Kanal | Name des Kanals. Hat kein VDR den Kanal gemeldet (z. B. veraltete Kanalliste), steht hier die Kanal-ID |
| ⚙ | Stand des Abgleichs mit dem VDR, siehe unten |
| Whd. | Bei Serientimern die Wochentage als Buchstaben (`MDMDFSS`, `-` = nicht gesetzt) |
| Zeit | Datum und Uhrzeit von–bis, in der Zeitzone des VDR |
| Event | Titel (ohne EPG der Dateiname), darunter Kurztext und – bei Timern eines Suchtimers – 🔍 mit dessen Namen |
| Folge | Staffel und Folge, z.B. `S02E05` |
| VDR | Name des VDR, darunter der Dateiname der Aufnahme |

Rechts in jeder Zeile: ✎ öffnet den Timer zum Bearbeiten, 🗑 löscht ihn.

Ein Klick auf eine Zeile zeigt das EPG der Sendung. Ein Klick auf den Suchtimer-Namen (🔍) öffnet den Suchtimer.

### Abgleich mit dem VDR

Die Spalte ⚙ und die Schrift zeigen, ob der VDR den aktuellen Stand schon hat:

| Anzeige | Bedeutung |
|---|---|
| kein Symbol | Timer ist im VDR so vorhanden |
| ＋ | neu, wird im VDR angelegt |
| ± | geändert, wird im VDR geändert |
| − | gelöscht, wird im VDR gelöscht |
| normale Schrift | Timer aktiv, abgeglichen |
| fett, violett | Timer aktiv, Änderung noch nicht im VDR |
| kursiv, rot | Timer inaktiv, abgeglichen |
| kursiv, violett | Timer inaktiv, Änderung noch nicht im VDR |

### Dubletten

Ein Symbol ⧉ vor dem Titel markiert eine **Dublette**: einen Timer ohne Suchtimer, dessen Sendung ein Suchtimer bereits
an anderer Stelle aufnimmt oder aufgenommen hat. Der Tooltip nennt Suchtimer, Zeit und Kanal. Solche Timer sind meist
überflüssig. Mit *Nur Dubletten* in der Kopfleiste zeigt die Liste nur diese Timer.

### Timer, die nicht mehr zum Suchtimer passen

Wird ein Suchtimer geändert, bleiben seine bereits angelegten Timer erhalten, auch wenn ihre Sendung die neuen Kriterien
nicht mehr erfüllt. *Passt nicht mehr* in der Kopfleiste zeigt nur solche Timer: Timer eines Suchtimers, deren Sendung
kein Treffer seiner Suche mehr ist oder deren Suchtimer inzwischen zu einem anderen VDR gehört. Berücksichtigt werden
künftige Einzeltimer, zu denen eine Sendung im EPG gefunden wird. Hat ein Suchtimer einen ungültigen Suchausdruck,
werden seine Timer nicht geprüft. Mit der Kopfzeilen-Checkbox lassen sich die gefundenen Timer markieren und dann
gesammelt löschen.

### Mehrere Timer bearbeiten

Über die Kästchen links lassen sich Timer auswählen. *löschen*, *aktivieren* und *deaktivieren* in der Kopfleiste
wirken auf alle ausgewählten. *Auswahl umkehren* wählt die sichtbaren, nicht ausgewählten Timer aus und hebt die
Auswahl der übrigen auf. Ändert sich der Filter, wird die Auswahl aufgehoben, damit keine ausgeblendeten Timer
mitbearbeitet werden.

*Nur inaktive* in der Kopfleiste zeigt nur Timer, die im VDR inaktiv sind, z.B. um sie gesammelt wieder zu
aktivieren.

Neben Suchfeld und VDR-Auswahl gibt es eine Suchtimer-Auswahl („Alle Suchtimer“): Sie zeigt nur die Timer eines
Suchtimers, mit *(ohne Suchtimer)* nur die Timer, die zu keinem Suchtimer gehören.

### Timer anlegen und bearbeiten

*Neuer Timer* öffnet einen leeren Dialog, ✎ den Dialog für einen vorhandenen Timer.

| Feld | Bedeutung |
|---|---|
| Aktiv | Timer im VDR aktiv oder inaktiv |
| Kanal | Kanal der Aufnahme. Bei vorhandenen Timern nicht änderbar |
| Titel, Kurztext | Nur zur Anzeige, bei vorhandenen Timern |
| Server | VDR, auf dem aufgenommen wird |
| Verzeichnis | Dateiname der Aufnahme; `~` trennt Verzeichnisse, z.B. `Serien~Tatort` |
| Wochentag | Für Serientimer die Wochentage. Leer = einmalige Aufnahme |
| Datum | Tag der Aufnahme, bei Serientimern der erste Tag |
| Anfang, Ende | Uhrzeit im Format `HH:MM`. Liegt das Ende vor dem Anfang, endet die Aufnahme am Folgetag |
| VPS | Aufnahme über VPS steuern |
| Priorität, Lebensdauer | Werte für den VDR, 0–99 |

Ein einmaliger Timer, der schon vorbei ist, wird nicht gespeichert.

Ändert man die Zeiten eines Timers, den ein Suchtimer angelegt hat, bleiben diese Zeiten fest. Sonst verschiebt der
Server die Zeiten solcher Timer mit, wenn sich die Sendung im EPG verschiebt.

## Suchtimer

Suchtimer durchsuchen das zusammengeführte EPG und legen für jede passende Sendung einen Timer auf ihrem VDR an. Sie
laufen nach jedem Zusammenführen, also etwa alle drei Minuten.

### Übersicht

| Spalte | Inhalt |
|---|---|
| Aktiv | Suchtimer ein- oder ausschalten, direkt per Klick |
| Timer aktiv | Ob neue Timer im VDR aktiv oder inaktiv angelegt werden, direkt per Klick umschaltbar. Bereits angelegte Timer behalten ihren Zustand |
| Name | Name des Suchtimers |
| Suchkriterien | Kurzfassung aller gesetzten Kriterien, vollständig im Tooltip |
| Treffer | Passende Sendungen beim letzten Lauf oder Speichern; `-1` bei einem ungültigen Suchausdruck |
| VDR | VDR, auf dem die Timer angelegt werden |

Rechts: ✎ bearbeiten, ▶ [Testlauf](#testlauf), 🗑 löschen. Beim Löschen eines Suchtimers bleiben die bereits
angelegten Timer erhalten.

### Suchtimer bearbeiten

Oben stehen die allgemeinen Einstellungen, darunter aufklappbare Bereiche für die Kriterien. Ein zugeklappter Bereich
zeigt in einer Zeile, was eingestellt ist, oder *– keine Einschränkung –*. Bereiche mit Einstellungen sind beim Öffnen
aufgeklappt.

**Allgemein**

| Feld | Bedeutung |
|---|---|
| Name | Eindeutiger Name |
| VDR | VDR, auf dem die Timer angelegt werden. Gesucht wird nur auf Kanälen, die dieser VDR kennt |
| Suchtimer aktiv | Abgeschaltet legt der Suchtimer keine neuen Timer an. Bereits angelegte Timer bleiben und werden weiter an verschobene Sendungen angepasst |
| Timer aktiv | Ob die angelegten Timer im VDR aktiv oder inaktiv sind. Nicht zu verwechseln mit *Suchtimer aktiv* |
| VPS | Angelegte Timer nutzen VPS |
| Nur VDR EPG | Nur Sendungen finden, die der VDR selbst im EPG hat, keine reinen XMLTV-Sendungen |
| Priorität, Lebensdauer | Werte für die angelegten Timer, 0–99 |

Alle Kriterien müssen gleichzeitig zutreffen. Ein leeres Kriterium schränkt nicht ein.

**Titel, Kurztext, Beschreibung**

Je Feld ein Suchbegriff (*Suche nach…*) und ein Ausschlussbegriff (*Aber nicht nach…*), jeweils mit Suchart:

| Suchart | Trifft zu, wenn das Feld … |
|---|---|
| Exakt | genau dem Begriff entspricht |
| Beinhaltet | den Begriff enthält |
| Regexp | auf den regulären Ausdruck passt (PostgreSQL-Syntax). Ein ungültiger Ausdruck wird beim Speichern gemeldet |

*Groß-/Kleinschreibung beachten* unterscheidet zwischen `Tatort` und `tatort`.

Beispiel: Titel *beinhaltet* `Tatort`, Kurztext *aber nicht* `Wiederholung`.

**Kanäle, Kanalgruppen**

*Nur für diese …* beschränkt die Suche auf die gewählten Kanäle bzw. Gruppen, *Aber nicht für diese …* schließt Kanäle
bzw. Gruppen aus.

**Kategorien**

| Einstellung | Wirkung |
|---|---|
| Nur diese Kategorien suchen | Die Sendung hat mindestens eine der gewählten Kategorien |
| + Exakt nur diese Kategorien suchen | Die Sendung hat nur Kategorien aus der Auswahl (und mindestens eine) |
| Aber nicht diese Kategorien | Die Sendung hat keine der gewählten Kategorien |
| + Exakt nur diese Kategorien ausschließen | Ausgeschlossen werden nur Sendungen, deren Kategorien alle in der Auswahl liegen |

**Staffel/Episode/FSK**

- *Staffel* und *Episode* nehmen eine Zahl oder einen Bereich: `3`, `1-3`, `3-` (ab 3), `-3` (bis 3). Sendungen ohne
  diese Angabe werden dann nicht gefunden.
- *FSK ab* findet nur Sendungen mit mindestens dieser Altersfreigabe; Sendungen ohne Freigabe werden dann nicht
  gefunden.
- *Nur Sendungen ohne Staffel/Folge* findet nur Sendungen, die zu keiner Serie gehören: weder Staffel noch Folge sind
  bekannt. Staffel und Episode sind dann gesperrt. Daily Soaps mit Folgennummer, aber ohne Staffel, fallen ebenfalls
  heraus.

**Tage/Zeit**

- *Start von/bis* begrenzt den Beginn der Sendung, *Stop von/bis* ihr Ende, jeweils in der Zeitzone des VDR. Liegt der
  Anfang eines Fensters nach seinem Ende, z.B. 23:00 bis 01:00, reicht es über Mitternacht.
- *Tage* beschränkt auf Wochentage. Keine Auswahl bedeutet alle Tage.

**Duplikate**

Mit *Duplikate prüfen* legt der Suchtimer keinen Timer für eine Sendung an, die schon einmal aufgenommen oder geplant
wurde. Verglichen werden die angekreuzten Felder (Titel, Kurztext, Staffel, Episode) mit allen Einträgen der
[Timer-Duplikate](#timer-duplikate) – über alle Suchtimer hinweg. Fehlt bei einer Sendung ein angekreuztes Feld (z.B.
kein Kurztext), passt es nur zu Einträgen, bei denen es ebenfalls fehlt. Mindestens eines der angekreuzten Felder muss
einen Wert haben, sonst wird nicht auf Duplikate geprüft.

Typisch für Serien: *Titel* und *Kurztext*, oder *Titel*, *Staffel* und *Episode*.

Unabhängig davon legt ein Suchtimer für dieselbe Sendung nie zweimal einen Timer an.

**Knöpfe**

*Testen* startet einen [Testlauf](#testlauf) mit den Werten im Dialog, ohne zu speichern. *Speichern* übernimmt den
Suchtimer; er läuft beim nächsten Durchgang. Sind Eingaben fehlerhaft, wird der betroffene Bereich aufgeklappt und das
Feld markiert.

### Was beim Lauf passiert

Für jede gefundene Sendung prüft der Suchtimer der Reihe nach:

1. Liegt der Kanal auf seinem VDR? Wenn nicht, wird die Sendung übersprungen.
2. Ist sie laut Duplikatprüfung schon aufgenommen oder geplant? Dann wird sie übersprungen.
3. Gibt es dafür schon einen Timer ohne Suchtimer, z.B. im VDR von Hand angelegt? Dann übernimmt der Suchtimer
   diesen Timer, statt einen zweiten anzulegen. Dessen Zeiten bleiben unverändert.
4. Sonst legt er einen neuen Timer an. Start und Ende enthalten den Vor- und Nachlauf des VDR, bei VPS die VPS-Zeit.
   Der Dateiname ist `Titel~01x05 - Kurztext` (anpassbar, siehe README).

Jede angelegte oder übernommene Sendung wird in die [Timer-Duplikate](#timer-duplikate) eingetragen.

Verschiebt sich eine Sendung später im EPG, passt der Server die Zeiten des Timers an, solange sie nicht von Hand
geändert wurden.

### Testlauf

▶ in der Übersicht oder *Testen* im Dialog zeigt alle Sendungen, die der Suchtimer jetzt finden würde, mit Kanal,
Zeit, Titel, Kurztext, Folge, FSK und Kategorie. Die Duplikatprüfung wird dabei nicht angewendet; es werden keine
Timer angelegt.

- Ein Klick auf eine Zeile zeigt die Beschreibung.
- *Timer anlegen* öffnet den Timer-Dialog mit den Werten dieser Sendung, z.B. um eine einzelne Folge von Hand
  aufzunehmen.

## Kanalzuordnung

Die Seite legt fest, welche externen EPG-Kanäle zu welchem VDR-Kanal gehören. Ohne Zuordnung erhält ein Kanal nur das
EPG, das der VDR selbst empfängt.

### Übersicht

Je VDR-Kanal: Nummer, Kanalgruppe, Name, Kanal-ID und rechts die Zuordnungen in der Form
`1. Anzeigename, Quelle (Ext-ID)`. ✎ öffnet den Dialog.

### Zuordnung bearbeiten

Oben stehen die aktuellen Zuordnungen, darunter alle Kanäle der externen Quellen mit Logo, Name, Quelle und Ext-ID.

- ＋ in der Liste fügt einen Kanal hinzu, − entfernt eine Zuordnung.
- Das Filterfeld über der Liste sucht in Name, Quelle und Ext-ID.
- Die Nummer vor jeder Zuordnung ist die **Reihenfolge**. Die Nummern müssen eindeutig sein, und die `1` muss vergeben
  sein (oder es gibt gar keine Zuordnung).
- Zuordnungen mit dem Zusatz *[derzeit nicht geliefert]* stammen von Kanälen, die ihre Quelle im Moment nicht liefert.

Die Reihenfolge wirkt so:

- **Quelle 1** liefert das Programmraster. Ihre Sendungen werden mit denen des VDR zusammengeführt, wenn Zeit und Titel
  passen. Kurztext und Beschreibung kommen dann bevorzugt aus dieser Quelle, Titel, Event-ID und VPS vom VDR. Sendungen,
  die nur der VDR oder nur Quelle 1 kennt, werden ebenfalls übernommen.
- **Weitere Quellen** (2, 3, …) ergänzen nur: ihre passenden Sendungen liefern zusätzliche Beschreibungen und Details
  wie Darsteller und Bewertungen.

Die Änderung gilt sofort, beim nächsten Zusammenführen bekommt der Kanal das neue EPG. Die Zuordnung lässt sich als
`channelmap.conf` [exportieren](#export); zum Verhältnis von Datei und Oberfläche siehe die README.

## Timer-Duplikate

Die Liste enthält alle Sendungen, für die ein Suchtimer einen Timer angelegt oder übernommen hat. Sie ist das
Gedächtnis der [Duplikatprüfung](#suchtimer-bearbeiten): Was hier steht, nimmt kein Suchtimer mit passender
Duplikatprüfung noch einmal auf, auch wenn die Aufnahme längst gelöscht ist.

Spalten: VDR, Kanal, Start, Ende, Titel, Untertitel und Folge (`S01E05`, `??` = unbekannt).

Einträge werden nicht automatisch gelöscht. Löschen ist sinnvoll, wenn eine Sendung erneut aufgenommen werden soll,
z.B. weil die Aufnahme misslungen ist: Einträge auswählen, *Ausgewählte löschen*. Beim nächsten Lauf legt der
Suchtimer wieder einen Timer an, sofern die Sendung noch einmal im EPG steht.

## Export

- **EPG exportieren** lädt das komplette zusammengeführte EPG als `epg.data` im Format des VDR herunter.
- **Kanalzuordnung exportieren** lädt die aktuelle Zuordnung als `channelmap.conf` herunter. Abgelegt unter
  `/etc/extepg/channelmap.conf` dient sie als Sicherung, siehe README.
