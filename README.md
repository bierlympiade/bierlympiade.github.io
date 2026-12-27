# Bierlympiade.iO

Live: https://bierlympiade.github.io (Kopie dieses Repos in der Organisation `bierlympiade`, aktualisiert über „Sync fork“). Die alte Adresse leitet dorthin weiter.

Startseite mit Teams, Spielplan und Live-Tabelle, dazu das Quiz.

Zwei Teams treten auf zwei Geräten gleichzeitig gegeneinander an: 20 Fragen, je 20 Sekunden, Punkte für Richtigkeit und Tempo.

- `index.html`, `app.js`, `style.css`: die Website (ohne Build-Schritt, läuft auf GitHub Pages)
- `config.js`: Adresse und öffentlicher Schlüssel des Supabase-Projekts
- `supabase/schema.sql`, danach `supabase/002_turnier_und_schaetzfragen.sql`: Tabellen und Spiellogik

Fragen, Lösungen, Teams und die PIN der Spielleitung liegen nur in der Datenbank. Von aussen sind ausschliesslich die `bq_*`-Funktionen erreichbar.

## Punkte
Richtig: 1.000 Punkte bei sofortiger Antwort, linear fallend auf 500 nach 20 Sekunden. Falsch oder keine Antwort: 0. Bei Schätzfragen punktet nur das Team, das näher dran ist (bei gleichem Abstand beide).

Turnier: Sieg 2, Niederlage 0, dazu bis zu 3 Extrapunkte fürs Trichtern.

## Neu aufsetzen
1. `supabase/schema.sql` und `supabase/002_turnier_und_schaetzfragen.sql` im SQL-Editor ausführen.
2. PIN setzen: `insert into quiz.settings values ('pin', '…');`
3. Fragen in `quiz.questions` importieren oder über „Fragen verwalten“ anlegen.
4. Projekt-URL und Publishable Key in `config.js` eintragen.
