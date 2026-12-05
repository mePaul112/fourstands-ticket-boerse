-- FourStands Ticket-Börse — Migration „Ereignisprotokoll für Zurückstufungen"
-- Stand: 2026-11-23
--
-- Zweck: festhalten, WANN und WARUM ein Gesuch in der Warteschlange zurückgestuft wurde.
-- Bisher gab es nur den Zähler eintraege.defer. Beim Bochum-Heimspiel (21.11.2026) stand ein
-- Gesuch auf defer = 2, und es ließ sich nicht mehr klären, ob das Mitglied verzichtet hatte
-- oder die Frist abgelaufen war.
--
-- Reihenfolge: egal. Die neue index.html ruft die Funktion zurueckstufen() auf; fehlt sie
-- noch, stuft die App wie bisher zurück, nur ohne Protokoll. Die alte App stört die neue
-- Tabelle nicht. Protokolliert wird erst ab dem Zeitpunkt, an dem beides vorhanden ist.
--
-- Idempotent: mehrfaches Ausführen ist unschädlich.

-- ── 1. Tabelle ────────────────────────────────────────────────────────────────
--   eintrag_id   das zurückgestufte Gesuch
--   spiel_id     Spiel des Gesuchs (für Auswertungen je Spiel)
--   art          'verzicht' = Mitglied hat „Verzichten" gedrückt
--                'frist'    = Match-Frist abgelaufen, ohne dass etwas passiert ist
--   defer_neu    Zählerstand NACH dem Ereignis (1 = erste Zurückstufung)
--   angebot_id   Angebot, das dem Gesuch in dem Moment zugeordnet war (kann fehlen)
--   match_since  Beginn der Frist dieses Matches (bei 'frist' immer gesetzt)
-- Keine Namen, keine Signal-Kontakte: Personenbezug nur über eintrag_id.
CREATE TABLE IF NOT EXISTS public.ereignisse (
  id uuid DEFAULT gen_random_uuid() PRIMARY KEY,
  created_at timestamptz NOT NULL DEFAULT now(),
  eintrag_id uuid NOT NULL REFERENCES public.eintraege(id) ON DELETE CASCADE,
  spiel_id uuid REFERENCES public.spiele(id) ON DELETE CASCADE,
  art text NOT NULL CHECK (art IN ('verzicht','frist')),
  defer_neu int NOT NULL,
  angebot_id uuid REFERENCES public.eintraege(id) ON DELETE SET NULL,
  match_since timestamptz
);
CREATE INDEX IF NOT EXISTS ereignisse_eintrag_idx ON public.ereignisse(eintrag_id);
CREATE INDEX IF NOT EXISTS ereignisse_zeit_idx    ON public.ereignisse(created_at);

-- Zugriff: anon darf lesen und anfügen, aber nichts ändern oder löschen (Protokoll).
ALTER TABLE public.ereignisse ENABLE ROW LEVEL SECURITY;
DO $do$ BEGIN
  CREATE POLICY "fs_ev_select" ON public.ereignisse FOR SELECT TO anon USING (true);
EXCEPTION WHEN duplicate_object THEN NULL; END $do$;
DO $do$ BEGIN
  CREATE POLICY "fs_ev_insert" ON public.ereignisse FOR INSERT TO anon WITH CHECK (true);
EXCEPTION WHEN duplicate_object THEN NULL; END $do$;

-- ── 2. Zurückstufen: Zähler und Protokoll in einem Schritt ───────────────────
-- Ersetzt das Einzel-Update der App. „erwartet" ist der Zählerstand, den die App gesehen
-- hat: Haben zwei Geräte gleichzeitig dieselbe abgelaufene Frist bemerkt, greift nur das
-- erste — das zweite trifft keine Zeile mehr und bekommt NULL zurück. Vorher konnte eine
-- einzige abgelaufene Frist so doppelt zählen.
-- Bei 'frist' wird match_since geleert (die Frist beginnt mit dem nächsten Match neu),
-- bei 'verzicht' bleibt es wie bisher unverändert.
CREATE OR REPLACE FUNCTION public.zurueckstufen(e_id uuid, erwartet int, grund text, angebot uuid DEFAULT NULL)
RETURNS int LANGUAGE plpgsql SECURITY INVOKER AS $fn$
DECLARE neu int; ms timestamptz; sp uuid;
BEGIN
  IF grund NOT IN ('verzicht','frist') THEN RAISE EXCEPTION 'grund muss verzicht oder frist sein'; END IF;
  SELECT match_since, spiel_id INTO ms, sp FROM public.eintraege WHERE id = e_id;
  UPDATE public.eintraege
     SET defer = defer + 1,
         match_since = CASE WHEN grund = 'frist' THEN NULL ELSE match_since END
   WHERE id = e_id AND defer = erwartet AND status = 'offen'
  RETURNING defer INTO neu;
  IF neu IS NULL THEN RETURN NULL; END IF;
  INSERT INTO public.ereignisse(eintrag_id, spiel_id, art, defer_neu, angebot_id, match_since)
  VALUES (e_id, sp, grund, neu, angebot, ms);
  RETURN neu;
END $fn$;

-- SECURITY INVOKER: läuft mit den Rechten des Aufrufers, also unter den RLS-Regeln für anon.
GRANT EXECUTE ON FUNCTION public.zurueckstufen(uuid,int,text,uuid) TO anon;
-- PostgREST soll die neue Funktion sofort kennen
NOTIFY pgrst, 'reload schema';

-- ── 3. Bestandsdaten ──────────────────────────────────────────────────────────
-- Bewusst KEIN Backfill: Für bestehende defer-Stände ist weder Zeitpunkt noch Grund bekannt.
-- Ein Gesuch mit defer = 2 und nur einem Ereignis hatte seine erste Zurückstufung vor dem Protokoll.

-- ── 4. Kontrolle ──────────────────────────────────────────────────────────────
-- Zurückstufungen je Spiel und Grund:
--
--   SELECT s.datum, s.gegner,
--          count(*) FILTER (WHERE v.art='verzicht') AS verzicht,
--          count(*) FILTER (WHERE v.art='frist')    AS frist
--     FROM public.ereignisse v JOIN public.spiele s ON s.id = v.spiel_id
--    GROUP BY s.datum, s.gegner ORDER BY s.datum DESC;
--
-- Verlauf eines Gesuchs (wer, wann, warum):
--
--   SELECT v.created_at, e.name, v.art, v.defer_neu, v.match_since
--     FROM public.ereignisse v JOIN public.eintraege e ON e.id = v.eintrag_id
--    ORDER BY v.created_at DESC LIMIT 50;
