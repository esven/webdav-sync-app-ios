# NAS Sync für QNAP

Native SwiftUI-App für iPhone und iPad ab iOS 16. Deutsch und Englisch folgen der App-Sprache in iOS. Das Projekt verwendet Apple-Frameworks und Swift Concurrency mit vollständiger Compiler-Prüfung.

NAS Sync steht unter der [MIT-Lizenz](LICENSE).

## Im Simulator starten

1. `QNAPSync.xcodeproj` in Xcode öffnen. Das gemeinsame Scheme **QNAPSync** und ein iPhone- oder iPad-Gerät mit iOS 16 oder neuer auswählen.
2. Mit **⌘R** starten. Falls Xcode die Ersteinrichtung anzeigt, die Lizenz prüfen und die angebotenen Komponenten installieren.
3. Über **QNAP verbinden** die HTTPS-WebDAV-Adresse, Benutzername und Passwort eingeben. Über **Ordner auswählen** zu einem vorhandenen Ordner navigieren oder mit **Neuer Ordner** einen Unterordner auf dem NAS anlegen. Mit **Diesen Ordner verwenden** das Ziel speichern. Fotos erst bei Bedarf unter **Einstellungen** aktivieren.

CLI-Build und Tests bei aktivem vollständigem Xcode:

```sh
xcodebuild -project QNAPSync.xcodeproj -scheme QNAPSync \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
swift test
```

Wenn `xcode-select` auf die Command Line Tools zeigt, kann `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer` vor den Befehlen gesetzt werden.

## NAS und Synchronisierung

- In QTS bzw. QuTS hero WebDAV aktivieren. Als Einstieg die HTTPS-WebDAV-Adresse oder die URL einer vorhandenen Freigabe angeben, etwa `https://nas.example.net:5006/MobileSync`. Das Anlegen eines Unterordners erfordert Schreibrechte im übergeordneten Ordner. Port und Freigabename richten sich nach der NAS-Konfiguration. iOS prüft das Zertifikat für den eingegebenen Hostnamen. Das NAS-Konto braucht nur die zum gewählten Modus passenden Rechte am Zielordner. Das Passwort liegt im iOS-Schlüsselbund. [QNAP-Anleitung zu WebDAV](https://docs.qnap.com/operating-system/qts/5.2.x/en-us/configuring-webdav-settings-CDDF133D.html)
- Bei einer fehlgeschlagenen Zertifikatsprüfung für ein lokales NAS kann beim Verbinden **Zertifikatsausnahme zulassen** aktiviert werden. Vergleiche den angezeigten SHA-256-Fingerabdruck mit dem Serverzertifikat aus einer vertrauenswürdigen Quelle. Nach der Bestätigung gilt die Ausnahme für den gespeicherten Server und sein konkretes Zertifikat auch im Hintergrund. Unter **Einstellungen → NAS-Verbindung** lässt sich die Ausnahme entfernen. Bei einem Zertifikatswechsel melde dich erneut an und prüfe den neuen Fingerabdruck. Verwende für die Ausnahme die lokale IP-Adresse oder den `.local`-Namen des NAS. Vollständige DNS-Namen können weiterhin ein von iOS anerkanntes Zertifikat erfordern. Der WebDAV-Client setzt HTTPS mit TLS 1.2 oder neuer voraus.
- **Dateien** werden im NAS-Unterordner `Files` abgeglichen. Die Dateien-App zeigt den lokalen Ordner unter **Auf meinem iPhone/iPad → NAS Sync**. Der Bereich **Dateien** zeigt den Kontenordner an und kann einzelne Dateien importieren. Unterordner mit Dateien werden übernommen. Verborgene Einträge und leere Verzeichnisse werden übersprungen.
- **Dateikonflikte** entstehen bei unterschiedlichen Versionen im Erstabgleich oder konkurrierenden Änderungen. Die Standardregel lässt sich ändern. Bei **Jedes Mal fragen** erscheinen offene Konflikte in der App. Eine Auswahl gilt für das angezeigte Versionspaar und wird beim nächsten Lauf angewendet. Dateilöschungen werden erst nach Aktivieren der Option synchronisiert. Zum Ersetzen oder Löschen einer vorhandenen NAS-Datei braucht die App ein starkes WebDAV-ETag.
- **Fotos und Videos** liegen im Originalformat direkt unter `Photos`, wenn sie keinem persönlichen Album angehören. Jedes persönliche Album mit synchronisierten Aufnahmen erhält einen Ordner unter `Photos`. Aufnahmen in mehreren Alben erscheinen in jedem zugehörigen Ordner. Bei Namenskonflikten ergänzt die App den Dateinamen, bei nicht unterstützten Zeichen passt sie den Namen an. Im versteckten Ordner `Photos/.nas-sync` speichert sie die Zuordnung zusammengehöriger Ressourcen wie Live Photos. In Modi mit Download kann sie diese Originale und einzelne Mediendateien aus `Photos` und seinen Albumordnern importieren. Für bestehende Testarchive kann ein frischer Zielordner verwendet werden. Bei **Nur WLAN** müssen iCloud-Originale bereits auf dem Gerät vorliegen. Albumzuordnungen richten sich nach den Alben, auf die iOS der App Zugriff gewährt.
- **NAS-Fotos** zeigt die Albumordner und Fotos direkt vom NAS. Das Raster lädt kleine JPEG-Vorschauen aus der Synchronisation und hält sie im iOS-Cache. Das Original lädt erst beim Öffnen. Bei einzelnen NAS-Dateien ohne Vorschau erscheint bis zum ersten Öffnen ein Platzhalter.
- **Fotospeicher freigeben** prüft die NAS-Ressourcen und ihre SHA-256-Prüfsummen vor der Löschanfrage. Die Löschung erfordert die Bestätigung in iOS. Favoriten, bearbeitete Aufnahmen und Medien ohne verifiziertes Archiv bleiben in der Mediathek. Die App merkt sich bereits importierte Archive auch nach einer Bereinigung. Bei aktiven iCloud-Fotos gelten Löschungen auch in iCloud und auf verbundenen Geräten. [Apple Support zu Fotolöschungen](https://support.apple.com/en-gb/104967)
- **Hintergrundbetrieb** nutzt `BGProcessingTask`. iOS bestimmt den tatsächlichen Ausführungszeitpunkt und kann einen Lauf unterbrechen. Abgeschlossene Dateioperationen werden gespeichert. Ein späterer Lauf gleicht den aktuellen Bestand erneut ab. **Jetzt synchronisieren** startet einen manuellen Lauf. Hintergrundplanung, Foto-Berechtigungen, Live Photos und NAS-Anmeldung lassen sich vollständig mit einem physischen iOS-Gerät und einem QNAP-Testordner prüfen. [Apple-Dokumentation zur Hintergrundverarbeitung](https://developer.apple.com/documentation/backgroundtasks/bgprocessingtask)
