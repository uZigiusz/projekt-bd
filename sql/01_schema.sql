-- =====================================================================
-- 01_schema.sql: Schemat bazy danych (PostgreSQL 17)
-- =====================================================================

DROP TABLE IF EXISTS attempt_audit_log CASCADE;
DROP TABLE IF EXISTS results CASCADE;
DROP TABLE IF EXISTS attempts CASCADE;
DROP TABLE IF EXISTS registrations CASCADE;
DROP TABLE IF EXISTS athletes CASCADE;
DROP TABLE IF EXISTS weight_classes CASCADE;
DROP TABLE IF EXISTS competitions CASCADE;

-- 1. Zawody
CREATE TABLE competitions (
    competition_id        SERIAL PRIMARY KEY,
    name                  VARCHAR(100) NOT NULL,
    location              VARCHAR(150) NOT NULL,
    start_date            DATE NOT NULL,
    end_date              DATE NOT NULL,
    registration_deadline TIMESTAMP NOT NULL,
    status                VARCHAR(20) NOT NULL DEFAULT 'draft'
        CHECK (status IN ('draft', 'registration_open', 'in_progress', 'finished')),
    CHECK (end_date >= start_date)
);

-- 2. Kategorie wagowe (słownik; max_weight_kg = NULL dla kategorii open, np. +120 kg)
CREATE TABLE weight_classes (
    weight_class_id SERIAL PRIMARY KEY,
    gender          CHAR(1) NOT NULL CHECK (gender IN ('M', 'F')),
    name            VARCHAR(20) NOT NULL,
    max_weight_kg   DECIMAL(5,2) CHECK (max_weight_kg IS NULL OR max_weight_kg > 0),
    UNIQUE (gender, name)
);

-- 3. Zawodnicy
CREATE TABLE athletes (
    athlete_id  SERIAL PRIMARY KEY,
    first_name  VARCHAR(50) NOT NULL,
    last_name   VARCHAR(50) NOT NULL,
    birth_date  DATE NOT NULL,
    gender      CHAR(1) NOT NULL CHECK (gender IN ('M', 'F')),
    club_name   VARCHAR(100),
    email       VARCHAR(100) NOT NULL UNIQUE
);

-- 4. Zgłoszenia i ważenie (tabela łącząca N:M między athletes i competitions)
CREATE TABLE registrations (
    registration_id          SERIAL PRIMARY KEY,
    athlete_id               INT NOT NULL REFERENCES athletes(athlete_id) ON DELETE CASCADE,
    competition_id           INT NOT NULL REFERENCES competitions(competition_id) ON DELETE CASCADE,
    declared_weight_class_id INT NOT NULL REFERENCES weight_classes(weight_class_id),
    actual_weight_class_id   INT REFERENCES weight_classes(weight_class_id),
    weighed_bodyweight_kg    DECIMAL(5,2) CHECK (weighed_bodyweight_kg IS NULL OR weighed_bodyweight_kg > 0),
    lot_number               INT CHECK (lot_number IS NULL OR lot_number > 0),
    status                   VARCHAR(20) NOT NULL DEFAULT 'registered'
        CHECK (status IN ('registered', 'weighed_in', 'disqualified', 'withdrawn')),
    CONSTRAINT uq_athlete_competition UNIQUE (athlete_id, competition_id)
);

-- 5. Podejścia na pomoście (3 boje x 3 podejścia = 9 rekordów na zgłoszenie)
CREATE TABLE attempts (
    attempt_id      SERIAL PRIMARY KEY,
    registration_id INT NOT NULL REFERENCES registrations(registration_id) ON DELETE CASCADE,
    lift_type       VARCHAR(3) NOT NULL CHECK (lift_type IN ('SQ', 'BP', 'DL')),
    attempt_number  INT NOT NULL CHECK (attempt_number IN (1, 2, 3)),
    weight_kg       DECIMAL(5,2) CHECK (weight_kg IS NULL OR weight_kg > 0),
    status          VARCHAR(20) NOT NULL DEFAULT 'planned'
        CHECK (status IN ('planned', 'good_lift', 'no_lift')),
    updated_at      TIMESTAMP NOT NULL DEFAULT NOW(),
    CONSTRAINT uq_registration_lift_attempt UNIQUE (registration_id, lift_type, attempt_number)
);

-- 6. Historia zmian podejść (zasilana automatycznie triggerem)
CREATE TABLE attempt_audit_log (
    log_id        SERIAL PRIMARY KEY,
    attempt_id    INT NOT NULL REFERENCES attempts(attempt_id) ON DELETE CASCADE,
    old_weight_kg DECIMAL(5,2),
    new_weight_kg DECIMAL(5,2),
    old_status    VARCHAR(20),
    new_status    VARCHAR(20),
    changed_by    VARCHAR(50) NOT NULL DEFAULT CURRENT_USER,
    changed_at    TIMESTAMP NOT NULL DEFAULT NOW()
);

-- 7. Wyniki końcowe (relacja 1:1 z registrations, przeliczana triggerem)
CREATE TABLE results (
    registration_id INT PRIMARY KEY REFERENCES registrations(registration_id) ON DELETE CASCADE,
    best_sq_kg      DECIMAL(5,2) NOT NULL DEFAULT 0,
    best_bp_kg      DECIMAL(5,2) NOT NULL DEFAULT 0,
    best_dl_kg      DECIMAL(5,2) NOT NULL DEFAULT 0,
    total_kg        DECIMAL(6,2) NOT NULL DEFAULT 0,
    ipf_gl_points   DECIMAL(6,2) NOT NULL DEFAULT 0,
    is_bombed_out   BOOLEAN NOT NULL DEFAULT FALSE
);

-- Indeksy wspomagające zapytania analityczne i kolejkę na pomoście
CREATE INDEX idx_registrations_comp ON registrations(competition_id);
CREATE INDEX idx_registrations_athlete ON registrations(athlete_id);
CREATE INDEX idx_attempts_reg_lift ON attempts(registration_id, lift_type, attempt_number);
CREATE INDEX idx_audit_attempt ON attempt_audit_log(attempt_id);
