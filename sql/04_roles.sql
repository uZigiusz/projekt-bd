-- =====================================================================
-- 04_roles.sql: Role bazy danych (organizer, table_official, athlete)
-- =====================================================================

DO $$
BEGIN
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'organizer') THEN
        CREATE ROLE organizer LOGIN PASSWORD 'organizer_pass';
    END IF;
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'table_official') THEN
        CREATE ROLE table_official LOGIN PASSWORD 'official_pass';
    END IF;
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'athlete') THEN
        CREATE ROLE athlete LOGIN PASSWORD 'athlete_pass';
    END IF;
END
$$;

GRANT USAGE ON SCHEMA public TO organizer, table_official, athlete;

-- 1. organizer: pełne zarządzanie zawodami, tabelami, sekwencjami i widokami
GRANT ALL PRIVILEGES ON ALL TABLES IN SCHEMA public TO organizer;
GRANT ALL PRIVILEGES ON ALL SEQUENCES IN SCHEMA public TO organizer;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA public TO organizer;

-- 2. table_official (sędzia stolikowy): ważenie + wpisywanie podejść na żywo
GRANT SELECT ON competitions, weight_classes, athletes, registrations, attempts, results,
                attempt_audit_log, v_lifting_order, mv_live_leaderboard, v_athlete_progression
TO table_official;
GRANT UPDATE (weighed_bodyweight_kg, lot_number, actual_weight_class_id, status)
    ON registrations TO table_official;
GRANT INSERT, UPDATE ON attempts TO table_official;
GRANT INSERT, UPDATE ON results TO table_official;
GRANT INSERT ON attempt_audit_log TO table_official;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO table_official;
GRANT EXECUTE ON FUNCTION calc_ipf_gl_points(DECIMAL, DECIMAL, CHAR) TO table_official;
GRANT EXECUTE ON FUNCTION predict_meet_outcome(INT) TO table_official;

-- 3. athlete (zawodnik): tylko odczyt wyników, kolejki, progresji i prognoz
GRANT SELECT ON competitions, weight_classes, v_lifting_order, mv_live_leaderboard, v_athlete_progression
TO athlete;
GRANT EXECUTE ON FUNCTION predict_meet_outcome(INT) TO athlete;
