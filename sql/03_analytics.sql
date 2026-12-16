-- =====================================================================
-- 03_analytics.sql: Widoki, Materialized View, Progresja i Predykcja szans
-- =====================================================================

-- 1. Zwykły widok (VIEW): Aktualna kolejka podejść na pomoście (reguły IPF)
CREATE OR REPLACE VIEW v_lifting_order AS
SELECT
    c.competition_id,
    c.name AS competition_name,
    att.attempt_id,
    a.first_name || ' ' || a.last_name AS athlete_name,
    wc.name AS weight_class,
    att.lift_type,
    att.attempt_number,
    att.weight_kg,
    reg.lot_number,
    att.status
FROM attempts att
JOIN registrations reg ON reg.registration_id = att.registration_id
JOIN competitions c ON c.competition_id = reg.competition_id
JOIN athletes a ON a.athlete_id = reg.athlete_id
LEFT JOIN weight_classes wc ON wc.weight_class_id = COALESCE(reg.actual_weight_class_id, reg.declared_weight_class_id)
WHERE att.status = 'planned'
  AND att.weight_kg IS NOT NULL
  AND reg.status = 'weighed_in'
ORDER BY
    c.competition_id,
    CASE att.lift_type WHEN 'SQ' THEN 1 WHEN 'BP' THEN 2 WHEN 'DL' THEN 3 END,
    att.attempt_number ASC,
    att.weight_kg ASC,
    reg.lot_number ASC;


-- 2. Widok zmaterializowany (MATERIALIZED VIEW): Tabela wyników na żywo + medale + Open
DROP MATERIALIZED VIEW IF EXISTS mv_live_leaderboard;
CREATE MATERIALIZED VIEW mv_live_leaderboard AS
SELECT
    reg.registration_id,
    c.competition_id,
    c.name AS competition_name,
    a.athlete_id,
    a.first_name || ' ' || a.last_name AS athlete_name,
    a.gender,
    a.club_name,
    wc.weight_class_id,
    wc.name AS weight_class,
    reg.weighed_bodyweight_kg,
    res.best_sq_kg,
    res.best_bp_kg,
    res.best_dl_kg,
    res.total_kg,
    res.ipf_gl_points,
    res.is_bombed_out,
    -- Miejsce w kategorii wagowej (przy remisie Totalu wygrywa lżejszy zawodnik)
    CASE
        WHEN res.is_bombed_out THEN NULL
        ELSE RANK() OVER (
            PARTITION BY c.competition_id, wc.weight_class_id
            ORDER BY res.is_bombed_out ASC, res.total_kg DESC, reg.weighed_bodyweight_kg ASC
        )
    END AS class_rank,
    -- Miejsce w klasyfikacji Open wg płci (po punktach IPF GL)
    CASE
        WHEN res.is_bombed_out THEN NULL
        ELSE RANK() OVER (
            PARTITION BY c.competition_id, a.gender
            ORDER BY res.is_bombed_out ASC, res.ipf_gl_points DESC
        )
    END AS open_gl_rank
FROM results res
JOIN registrations reg ON reg.registration_id = res.registration_id
JOIN competitions c ON c.competition_id = reg.competition_id
JOIN athletes a ON a.athlete_id = reg.athlete_id
LEFT JOIN weight_classes wc ON wc.weight_class_id = COALESCE(reg.actual_weight_class_id, reg.declared_weight_class_id)
WHERE reg.status = 'weighed_in';

CREATE UNIQUE INDEX idx_mv_live_leaderboard_pk ON mv_live_leaderboard (registration_id);


-- 3. Widok analityczny: PROGRESJA ZAWODNIKA w czasie (Window Functions)
CREATE OR REPLACE VIEW v_athlete_progression AS
WITH attempt_efficiency AS (
    SELECT
        registration_id,
        ROUND(
            100.0 * COUNT(*) FILTER (WHERE status = 'good_lift')
            / NULLIF(COUNT(*) FILTER (WHERE status IN ('good_lift', 'no_lift')), 0),
            1
        ) AS success_rate_pct
    FROM attempts
    GROUP BY registration_id
)
SELECT
    a.athlete_id,
    a.first_name || ' ' || a.last_name AS athlete_name,
    a.gender,
    c.competition_id,
    c.name AS competition_name,
    c.start_date,
    wc.name AS weight_class,
    reg.weighed_bodyweight_kg,
    res.best_sq_kg,
    res.best_bp_kg,
    res.best_dl_kg,
    res.total_kg,
    res.ipf_gl_points,
    res.is_bombed_out,
    -- Przyrost względem poprzednich zawodów (LAG)
    res.total_kg - LAG(res.total_kg) OVER w_chron AS delta_total_kg,
    ROUND((res.ipf_gl_points - LAG(res.ipf_gl_points) OVER w_chron)::NUMERIC, 2) AS delta_gl_points,
    -- Rekord życiowy (PR) na moment danego startu
    MAX(res.total_kg) OVER (
        PARTITION BY a.athlete_id
        ORDER BY c.start_date
        ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
    ) AS running_pr_total_kg,
    -- Średnia krocząca z ostatnich 3 startów
    ROUND(
        AVG(res.total_kg) OVER (
            PARTITION BY a.athlete_id
            ORDER BY c.start_date
            ROWS BETWEEN 2 PRECEDING AND CURRENT ROW
        )::NUMERIC, 2
    ) AS moving_avg_3_meets,
    -- Profil siły (% udziału bojów w Totalu)
    ROUND((100.0 * res.best_sq_kg / NULLIF(res.total_kg, 0))::NUMERIC, 1) AS sq_share_pct,
    ROUND((100.0 * res.best_bp_kg / NULLIF(res.total_kg, 0))::NUMERIC, 1) AS bp_share_pct,
    ROUND((100.0 * res.best_dl_kg / NULLIF(res.total_kg, 0))::NUMERIC, 1) AS dl_share_pct,
    COALESCE(ae.success_rate_pct, 0.0) AS attempt_success_rate_pct
FROM results res
JOIN registrations reg ON reg.registration_id = res.registration_id
JOIN competitions c ON c.competition_id = reg.competition_id
JOIN athletes a ON a.athlete_id = reg.athlete_id
LEFT JOIN weight_classes wc ON wc.weight_class_id = COALESCE(reg.actual_weight_class_id, reg.declared_weight_class_id)
LEFT JOIN attempt_efficiency ae ON ae.registration_id = reg.registration_id
WHERE c.status IN ('finished', 'in_progress')
  AND reg.status = 'weighed_in'
WINDOW w_chron AS (PARTITION BY a.athlete_id ORDER BY c.start_date);


-- 4. Funkcja analityczna: SZACOWANIE WYNIKU I SZANS NA MIEJSCE / PODIUM
--    Regresja liniowa (REGR_SLOPE / REGR_INTERCEPT) + 1000 symulacji Monte Carlo w SQL
CREATE OR REPLACE FUNCTION predict_meet_outcome(p_competition_id INT)
RETURNS TABLE (
    weight_class        VARCHAR(20),
    athlete_id          INT,
    athlete_name        TEXT,
    past_meets          INT,
    last_total_kg       DECIMAL(6,2),
    projected_total_kg  DECIMAL(6,2),
    uncertainty_sd_kg   DECIMAL(5,2),
    expected_rank       DECIMAL(4,2),
    win_prob_pct        DECIMAL(5,1),
    podium_prob_pct     DECIMAL(5,1)
) AS $$
WITH target_comp AS (
    SELECT competition_id, start_date
    FROM competitions
    WHERE competition_id = p_competition_id
),
entrants AS (
    SELECT
        reg.registration_id,
        reg.athlete_id,
        a.first_name || ' ' || a.last_name AS athlete_name,
        COALESCE(reg.actual_weight_class_id, reg.declared_weight_class_id) AS wc_id,
        wc.name AS wc_name
    FROM registrations reg
    JOIN athletes a ON a.athlete_id = reg.athlete_id
    JOIN weight_classes wc ON wc.weight_class_id = COALESCE(reg.actual_weight_class_id, reg.declared_weight_class_id)
    WHERE reg.competition_id = p_competition_id
      AND reg.status IN ('registered', 'weighed_in')
),
hist AS (
    SELECT
        reg.athlete_id,
        c.start_date,
        (c.start_date - DATE '2020-01-01')::DOUBLE PRECISION AS day_x,
        res.total_kg::DOUBLE PRECISION AS total_y
    FROM results res
    JOIN registrations reg ON reg.registration_id = res.registration_id
    JOIN competitions c ON c.competition_id = reg.competition_id
    WHERE c.status = 'finished'
      AND c.competition_id <> p_competition_id
      AND res.is_bombed_out = FALSE
      AND res.total_kg > 0
),
athlete_stats AS (
    SELECT
        h.athlete_id,
        COUNT(*)::INT AS past_meets,
        (ARRAY_AGG(h.total_y ORDER BY h.start_date DESC))[1] AS last_total,
        REGR_SLOPE(h.total_y, h.day_x) AS slope,
        REGR_INTERCEPT(h.total_y, h.day_x) AS intercept,
        -- Minimalne odchylenie 7.5 kg (naturalna zmienność dyspozycji dnia startowego)
        GREATEST(COALESCE(STDDEV_SAMP(h.total_y), 15.0), 7.5) AS sd_total
    FROM hist h
    GROUP BY h.athlete_id
),
opener_sums AS (
    SELECT
        registration_id,
        SUM(weight_kg)::DOUBLE PRECISION AS sum_openers
    FROM attempts
    WHERE attempt_number = 1 AND weight_kg IS NOT NULL
    GROUP BY registration_id
),
projections AS (
    SELECT
        e.wc_id,
        e.wc_name,
        e.athlete_id,
        e.athlete_name,
        COALESCE(s.past_meets, 0) AS past_meets,
        ROUND(COALESCE(s.last_total, 0)::NUMERIC, 2) AS last_total_kg,
        -- Prognoza Totalu: regresja ograniczona do realistycznego zakresu [-8%, +15%] względem ostatniego startu
        CASE
            WHEN s.past_meets >= 2 AND s.slope IS NOT NULL THEN
                LEAST(
                    s.last_total * 1.15,
                    GREATEST(
                        s.last_total * 0.92,
                        s.intercept + s.slope * (tc.start_date - DATE '2020-01-01')::DOUBLE PRECISION
                    )
                )
            WHEN s.past_meets = 1 THEN
                s.last_total * 1.025
            WHEN os.sum_openers IS NOT NULL AND os.sum_openers > 0 THEN
                os.sum_openers * 1.08
            ELSE
                450.0
        END AS proj_total,
        COALESCE(s.sd_total, 20.0) AS sd_total
    FROM entrants e
    CROSS JOIN target_comp tc
    LEFT JOIN athlete_stats s ON s.athlete_id = e.athlete_id
    LEFT JOIN opener_sums os ON os.registration_id = e.registration_id
),
-- 1000 symulacji Monte Carlo z rozkładem normalnym (transformacja Boxa-Mullera)
sim_runs AS (
    SELECT
        p.wc_id,
        p.wc_name,
        p.athlete_id,
        p.athlete_name,
        p.past_meets,
        p.last_total_kg,
        p.proj_total,
        p.sd_total,
        g.sim_id,
        GREATEST(
            0.0,
            p.proj_total + p.sd_total
                * SQRT(-2.0 * LN(GREATEST(random(), 1e-9)))
                * COS(2.0 * PI() * random())
        ) AS sim_total
    FROM projections p
    CROSS JOIN generate_series(1, 1000) AS g(sim_id)
),
sim_ranked AS (
    SELECT
        *,
        RANK() OVER (PARTITION BY wc_id, sim_id ORDER BY sim_total DESC) AS sim_rank
    FROM sim_runs
)
SELECT
    sr.wc_name AS weight_class,
    sr.athlete_id,
    sr.athlete_name,
    sr.past_meets,
    sr.last_total_kg,
    ROUND(sr.proj_total::NUMERIC, 2) AS projected_total_kg,
    ROUND(sr.sd_total::NUMERIC, 2) AS uncertainty_sd_kg,
    ROUND(AVG(sr.sim_rank)::NUMERIC, 2) AS expected_rank,
    ROUND((100.0 * COUNT(*) FILTER (WHERE sr.sim_rank = 1) / 1000.0)::NUMERIC, 1) AS win_prob_pct,
    ROUND((100.0 * COUNT(*) FILTER (WHERE sr.sim_rank <= 3) / 1000.0)::NUMERIC, 1) AS podium_prob_pct
FROM sim_ranked sr
GROUP BY
    sr.wc_id, sr.wc_name, sr.athlete_id, sr.athlete_name,
    sr.past_meets, sr.last_total_kg, sr.proj_total, sr.sd_total
ORDER BY sr.wc_id, expected_rank ASC, projected_total_kg DESC;
$$ LANGUAGE sql;
