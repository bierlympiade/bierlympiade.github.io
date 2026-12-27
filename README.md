# Bierlympiade-Quiz

Zwei Teams treten auf zwei Geräten gleichzeitig gegeneinander an: 20 Fragen, je 20 Sekunden, Punkte für Richtigkeit und Tempo.

- `index.html`, `app.js`, `style.css`: die Website (ohne Build-Schritt, läuft auf GitHub Pages)
- `config.js`: Adresse und öffentlicher Schlüssel des Supabase-Projekts
- `supabase/schema.sql`: Tabellen und Spiellogik

Fragen, Lösungen und die PIN der Spielleitung liegen nur in der Datenbank. Von aussen sind ausschliesslich die `bq_*`-Funktionen erreichbar.

## Punkte
Richtig: 1.000 Punkte bei sofortiger Antwort, linear fallend auf 500 nach 20 Sekunden. Falsch oder keine Antwort: 0.

## Neu aufsetzen
1. `supabase/schema.sql` im SQL-Editor ausführen.
2. PIN setzen: `insert into quiz.settings values ('pin', '…');`
3. Fragen in `quiz.questions` importieren oder über „Fragen verwalten“ anlegen.
4. Projekt-URL und Publishable Key in `config.js` eintragen.
