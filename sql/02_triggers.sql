-- =====================================================================
-- 02_triggers.sql: Triggery PL/pgSQL i funkcja punktów IPF GL
-- =====================================================================

-- Funkcja pomocnicza: Oficjalny wzór IPF GL (Classic / Raw Powerlifting)
CREATE OR REPLACE FUNCTION calc_ipf_gl_points(
    p_total_kg DECIMAL,
    p_bodyweight_kg DECIMAL,
    p_gender CHAR(1)
) RETURNS DECIMAL(6,2) AS $$
DECLARE
    v_a DOUBLE PRECISION;
    v_b DOUBLE PRECISION;
    v_c DOUBLE PRECISION;
    v_denom DOUBLE PRECISION;
BEGIN
    IF p_total_kg IS NULL OR p_total_kg <= 0 OR p_bodyweight_kg IS NULL OR p_bodyweight_kg <= 0 THEN
        RETURN 0.00;
    END IF;

    IF p_gender = 'M' THEN
        v_a := 1199.72839;
        v_b := 1025.18162;
        v_c := 0.009210;
    ELSE
        v_a := 610.32796;
        v_b := 1045.59282;
        v_c := 0.03048;
    END IF;

    v_denom := v_a - v_b * EXP(-v_c * p_bodyweight_kg::DOUBLE PRECISION);
    IF v_denom <= 0 THEN
        RETURN 0.00;
    END IF;

    RETURN ROUND((p_total_kg::DOUBLE PRECISION * (100.0 / v_denom))::NUMERIC, 2);
END;
$$ LANGUAGE plpgsql IMMUTABLE;


-- ---------------------------------------------------------------------
-- TRIGGER 1: Walidacja rejestracji (deadline + zgodność płci z kategorią)
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION trg_validate_registration()
RETURNS TRIGGER AS $$
DECLARE
    v_deadline       TIMESTAMP;
    v_comp_status    VARCHAR(20);
    v_athlete_gender CHAR(1);
    v_class_gender   CHAR(1);
BEGIN
    -- Podczas zasilania danych historycznych seed.py ustawia SET LOCAL app.seeding = 'on'
    IF current_setting('app.seeding', true) IS DISTINCT FROM 'on' THEN
        SELECT registration_deadline, status
        INTO v_deadline, v_comp_status
        FROM competitions
        WHERE competition_id = NEW.competition_id;

        IF v_comp_status <> 'registration_open' THEN
            RAISE EXCEPTION 'Rejestracja na te zawody nie jest otwarta (aktualny status: %).', v_comp_status;
        END IF;

        IF NOW() > v_deadline THEN
            RAISE EXCEPTION 'Termin zapisów minął (%). Brak możliwości rejestracji.', v_deadline;
        END IF;
    END IF;

    SELECT gender INTO v_athlete_gender FROM athletes WHERE athlete_id = NEW.athlete_id;
    SELECT gender INTO v_class_gender FROM weight_classes WHERE weight_class_id = NEW.declared_weight_class_id;

    IF v_athlete_gender <> v_class_gender THEN
        RAISE EXCEPTION 'Niezgodność płci: zawodnik (%) nie może zapisać się do kategorii dla płci (%).',
            v_athlete_gender, v_class_gender;
    END IF;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS before_registration_insert ON registrations;
CREATE TRIGGER before_registration_insert
BEFORE INSERT ON registrations
FOR EACH ROW
EXECUTE FUNCTION trg_validate_registration();


-- ---------------------------------------------------------------------
-- TRIGGER 2: Ważenie zawodnika -> automatyczne dobranie kategorii wagowej
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION trg_assign_actual_weight_class()
RETURNS TRIGGER AS $$
DECLARE
    v_gender CHAR(1);
    v_matched_class_id INT;
BEGIN
    IF NEW.weighed_bodyweight_kg IS NOT NULL
       AND (OLD.weighed_bodyweight_kg IS DISTINCT FROM NEW.weighed_bodyweight_kg
            OR NEW.actual_weight_class_id IS NULL) THEN

        SELECT gender INTO v_gender FROM athletes WHERE athlete_id = NEW.athlete_id;

        -- Szuka najniższej kategorii mieszczącej masę ciała; NULL (open) wpada na końcu
        SELECT weight_class_id
        INTO v_matched_class_id
        FROM weight_classes
        WHERE gender = v_gender
          AND (max_weight_kg >= NEW.weighed_bodyweight_kg OR max_weight_kg IS NULL)
        ORDER BY max_weight_kg ASC NULLS LAST
        LIMIT 1;

        IF v_matched_class_id IS NULL THEN
            RAISE EXCEPTION 'Brak zdefiniowanej kategorii wagowej dla płci % i wagi % kg.',
                v_gender, NEW.weighed_bodyweight_kg;
        END IF;

        NEW.actual_weight_class_id := v_matched_class_id;

        IF NEW.status = 'registered' THEN
            NEW.status := 'weighed_in';
        END IF;
    END IF;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS before_registration_weigh_in ON registrations;
CREATE TRIGGER before_registration_weigh_in
BEFORE INSERT OR UPDATE ON registrations
FOR EACH ROW
EXECUTE FUNCTION trg_assign_actual_weight_class();


-- ---------------------------------------------------------------------
-- TRIGGER 3: Po ważeniu -> generuje 9 rekordów podejść i pusty rekord results
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION trg_init_attempts_after_weigh_in()
RETURNS TRIGGER AS $$
BEGIN
    IF NEW.status = 'weighed_in' AND (TG_OP = 'INSERT' OR OLD.status IS DISTINCT FROM 'weighed_in') THEN
        INSERT INTO attempts (registration_id, lift_type, attempt_number, weight_kg, status)
        SELECT NEW.registration_id, l.lift_type, n.attempt_number, NULL, 'planned'
        FROM (VALUES ('SQ'), ('BP'), ('DL')) AS l(lift_type)
        CROSS JOIN (VALUES (1), (2), (3)) AS n(attempt_number)
        ON CONFLICT (registration_id, lift_type, attempt_number) DO NOTHING;

        INSERT INTO results (registration_id)
        VALUES (NEW.registration_id)
        ON CONFLICT (registration_id) DO NOTHING;
    END IF;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS after_registration_weigh_in ON registrations;
CREATE TRIGGER after_registration_weigh_in
AFTER INSERT OR UPDATE ON registrations
FOR EACH ROW
EXECUTE FUNCTION trg_init_attempts_after_weigh_in();


-- ---------------------------------------------------------------------
-- TRIGGER 4: Reguły IPF przy zmianie podejścia (brak cofania ciężaru i blokada edycji)
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION trg_validate_attempt_update()
RETURNS TRIGGER AS $$
DECLARE
    v_prev_weight DECIMAL(5,2);
    v_prev_status VARCHAR(20);
    v_is_jury     BOOLEAN;
BEGIN
    -- Blokada zmiany już ocenionego podejścia (chyba że edytuje organizator / superuser)
    v_is_jury := (current_setting('is_superuser') = 'on')
                 OR pg_has_role(CURRENT_USER, 'organizer', 'member');

    IF OLD.status IN ('good_lift', 'no_lift')
       AND (OLD.status IS DISTINCT FROM NEW.status OR OLD.weight_kg IS DISTINCT FROM NEW.weight_kg)
       AND NOT v_is_jury THEN
        RAISE EXCEPTION 'Nie można edytować ocenionego podejścia (%) bez uprawnień sędziego głównego (organizer).',
            OLD.attempt_id;
    END IF;

    -- Reguła IPF: kolejne podejście nie może być lżejsze niż poprzednie w tym samym boju
    IF NEW.attempt_number > 1 AND NEW.weight_kg IS NOT NULL THEN
        SELECT weight_kg, status
        INTO v_prev_weight, v_prev_status
        FROM attempts
        WHERE registration_id = NEW.registration_id
          AND lift_type = NEW.lift_type
          AND attempt_number = NEW.attempt_number - 1;

        IF v_prev_weight IS NOT NULL AND NEW.weight_kg < v_prev_weight THEN
            RAISE EXCEPTION 'Reguła IPF: Podejście % w % (% kg) nie może być mniejsze niż podejście % (% kg).',
                NEW.attempt_number, NEW.lift_type, NEW.weight_kg, NEW.attempt_number - 1, v_prev_weight;
        END IF;

        IF v_prev_status = 'good_lift' AND v_prev_weight IS NOT NULL AND NEW.weight_kg = v_prev_weight THEN
            RAISE EXCEPTION 'Reguła IPF: Po zaliczonym podejściu (% kg) kolejne podejście musi być cięższe.',
                v_prev_weight;
        END IF;
    END IF;

    -- Jeśli zatwierdzane jest podejście, ciężar musi być podany
    IF NEW.status IN ('good_lift', 'no_lift') AND NEW.weight_kg IS NULL THEN
        RAISE EXCEPTION 'Nie można ocenić podejścia bez zadeklarowanego ciężaru.';
    END IF;

    NEW.updated_at := NOW();
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS before_attempt_update ON attempts;
CREATE TRIGGER before_attempt_update
BEFORE UPDATE ON attempts
FOR EACH ROW
EXECUTE FUNCTION trg_validate_attempt_update();


-- ---------------------------------------------------------------------
-- TRIGGER 5: Log audytowy + automatyczne przeliczenie results i IPF GL
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION trg_audit_and_recalc_results()
RETURNS TRIGGER AS $$
DECLARE
    v_best_sq      DECIMAL(5,2);
    v_best_bp      DECIMAL(5,2);
    v_best_dl      DECIMAL(5,2);
    v_sq_bombed    BOOLEAN;
    v_bp_bombed    BOOLEAN;
    v_dl_bombed    BOOLEAN;
    v_bombed_out   BOOLEAN;
    v_total        DECIMAL(6,2);
    v_bw           DECIMAL(5,2);
    v_gender       CHAR(1);
    v_ipf_gl       DECIMAL(6,2);
BEGIN
    -- 1. Zapis do logu audytowego (przy zmianie wagi lub statusu)
    IF OLD.weight_kg IS DISTINCT FROM NEW.weight_kg OR OLD.status IS DISTINCT FROM NEW.status THEN
        INSERT INTO attempt_audit_log (
            attempt_id, old_weight_kg, new_weight_kg, old_status, new_status, changed_by, changed_at
        ) VALUES (
            NEW.attempt_id, OLD.weight_kg, NEW.weight_kg, OLD.status, NEW.status, CURRENT_USER, NOW()
        );
    END IF;

    -- 2. Przeliczenie najlepszych zaliczonych bojów
    SELECT
        COALESCE(MAX(weight_kg) FILTER (WHERE lift_type = 'SQ' AND status = 'good_lift'), 0),
        COALESCE(MAX(weight_kg) FILTER (WHERE lift_type = 'BP' AND status = 'good_lift'), 0),
        COALESCE(MAX(weight_kg) FILTER (WHERE lift_type = 'DL' AND status = 'good_lift'), 0),
        (COUNT(*) FILTER (WHERE lift_type = 'SQ' AND status = 'no_lift') = 3),
        (COUNT(*) FILTER (WHERE lift_type = 'BP' AND status = 'no_lift') = 3),
        (COUNT(*) FILTER (WHERE lift_type = 'DL' AND status = 'no_lift') = 3)
    INTO v_best_sq, v_best_bp, v_best_dl, v_sq_bombed, v_bp_bombed, v_dl_bombed
    FROM attempts
    WHERE registration_id = NEW.registration_id;

    v_bombed_out := (v_sq_bombed OR v_bp_bombed OR v_dl_bombed);

    IF v_bombed_out THEN
        v_total := 0;
        v_ipf_gl := 0;
    ELSE
        v_total := v_best_sq + v_best_bp + v_best_dl;

        SELECT r.weighed_bodyweight_kg, a.gender
        INTO v_bw, v_gender
        FROM registrations r
        JOIN athletes a ON a.athlete_id = r.athlete_id
        WHERE r.registration_id = NEW.registration_id;

        v_ipf_gl := calc_ipf_gl_points(v_total, v_bw, v_gender);
    END IF;

    INSERT INTO results (
        registration_id, best_sq_kg, best_bp_kg, best_dl_kg, total_kg, ipf_gl_points, is_bombed_out
    ) VALUES (
        NEW.registration_id, v_best_sq, v_best_bp, v_best_dl, v_total, v_ipf_gl, v_bombed_out
    )
    ON CONFLICT (registration_id) DO UPDATE SET
        best_sq_kg    = EXCLUDED.best_sq_kg,
        best_bp_kg    = EXCLUDED.best_bp_kg,
        best_dl_kg    = EXCLUDED.best_dl_kg,
        total_kg      = EXCLUDED.total_kg,
        ipf_gl_points = EXCLUDED.ipf_gl_points,
        is_bombed_out = EXCLUDED.is_bombed_out;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS after_attempt_update ON attempts;
CREATE TRIGGER after_attempt_update
AFTER UPDATE ON attempts
FOR EACH ROW
EXECUTE FUNCTION trg_audit_and_recalc_results();
