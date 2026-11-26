# Zwischenablage für die lokale Xfce-Sitzung

Kopiere `mactools-clipboard.c` auf den Ubuntu-Server. Kompiliere und installiere den Helfer dort.

```sh
sudo apt install build-essential pkg-config libgtk-3-dev
cc -O2 -Wall -Wextra mactools-clipboard.c -o mactools-clipboard $(pkg-config --cflags --libs gtk+-3.0)
sudo install -m 755 mactools-clipboard /usr/local/bin/mactools-clipboard
```

Verwende im Bildschirmprofil das SSH-Konto, unter dem die physische Xfce-Sitzung läuft. Bei einem separaten Admin-Konto kann ein zweites Profil die SSH-Shell öffnen. Der Helfer verwendet das lokale Xorg-Display `:0` und die X11-Anmeldedaten dieses Kontos. Falls deine Sitzung ein anderes Display oder eine abweichende Xauthority-Datei nutzt, exportiere `DISPLAY` und `XAUTHORITY` in einem Startskript am erwarteten Pfad und starte daraus den Helfer.

MacTools ruft den Helfer bei einer Zwischenablage-Aktion über die vorhandene SSH-Verbindung auf. Die Zielanwendung muss das kopierte Format unterstützen. Eine Übertragung umfasst einen Zwischenablage-Eintrag mit bis zu 32 Formatvarianten und insgesamt 16 MiB. Dateiverweise aus Finder oder Thunar enthalten die Dateiinhalte nicht.

Ohne Helfer verwendet MacTools die VNC-Zwischenablage für Text, soweit der VNC-Server Text in der jeweiligen Richtung unterstützt.
