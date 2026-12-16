import random
from datetime import date, datetime, timedelta
from db import get_connection

random.seed(42)

WEIGHT_CLASSES = [
    ("M", "-59 kg", 59.00), ("M", "-66 kg", 66.00), ("M", "-74 kg", 74.00),
    ("M", "-83 kg", 83.00), ("M", "-93 kg", 93.00), ("M", "-105 kg", 105.00),
    ("M", "-120 kg", 120.00), ("M", "+120 kg", None),
    ("F", "-47 kg", 47.00), ("F", "-52 kg", 52.00), ("F", "-57 kg", 57.00),
    ("F", "-63 kg", 63.00), ("F", "-69 kg", 69.00), ("F", "-76 kg", 76.00),
    ("F", "-84 kg", 84.00), ("F", "+84 kg", None),
]

# (imię, nazwisko, data_ur, płeć, klub, bazowa_waga, baza_sq, baza_bp, baza_dl, progres_na_start)
ATHLETES_SEED = [
    ("Jan", "Kowalski", "2004-03-14", "M", "AZS AGH Kraków", 82.1, 210, 130, 235, 10.0),
    ("Marek", "Nowak", "2002-07-21", "M", "Tytan Warszawa", 82.6, 225, 145, 240, 5.0),
    ("Piotr", "Wiśniewski", "2003-11-05", "M", "Kuźnia Katowice", 81.8, 195, 135, 225, 12.5),
    ("Tomasz", "Zieliński", "2001-01-19", "M", "Wiking Rzeszów", 82.9, 230, 140, 250, 3.0),
    ("Kacper", "Wójcik", "2005-05-09", "M", "AZS AGH Kraków", 80.5, 180, 115, 210, 15.0),
    ("Michał", "Kamiński", "2000-09-30", "M", "Herkules Gdańsk", 91.8, 245, 160, 275, 7.5),
    ("Dawid", "Lewandowski", "2002-04-12", "M", "Tytan Warszawa", 92.4, 250, 155, 265, 6.0),
    ("Jakub", "Dąbrowski", "2003-08-18", "M", "Kuźnia Katowice", 90.9, 230, 150, 260, 10.0),
    ("Anna", "Szymańska", "2003-02-22", "F", "AZS AGH Kraków", 62.3, 125, 72.5, 150, 6.0),
    ("Karolina", "Woźniak", "2001-12-03", "F", "Wiking Rzeszów", 62.8, 132.5, 77.5, 155, 4.0),
    ("Julia", "Kozłowska", "2004-06-15", "F", "Herkules Gdańsk", 61.5, 115, 67.5, 140, 8.5),
    ("Natalia", "Jankowska", "2002-10-27", "F", "Tytan Warszawa", 62.1, 127.5, 75, 147.5, 5.0),
]

PAST_COMPETITIONS = [
    ("Puchar Wiosny 2024", "Kraków", date(2024, 4, 14)),
    ("Mistrzostwa Jesieni 2024", "Katowice", date(2024, 10, 20)),
    ("Akademickie MP 2025", "Warszawa", date(2025, 5, 18)),
    ("Puchar Polski 2025", "Wrocław", date(2025, 11, 16)),
    ("Akademickie MP 2026", "Kraków", date(2026, 5, 24)),
]


def round_to_2_5(val):
    return round(val / 2.5) * 2.5


def seed_database():
    conn = get_connection()
    conn.autocommit = False
    try:
        with conn.cursor() as cur:
            # Zezwól na wstawianie archiwalnych rejestracji mimo minionego deadline'u
            cur.execute("SET LOCAL app.seeding = 'on';")

            # 1. Kategorie wagowe
            wc_map = {}
            for gender, name, max_w in WEIGHT_CLASSES:
                cur.execute(
                    """
                    INSERT INTO weight_classes (gender, name, max_weight_kg)
                    VALUES (%s, %s, %s)
                    ON CONFLICT (gender, name) DO UPDATE SET max_weight_kg = EXCLUDED.max_weight_kg
                    RETURNING weight_class_id;
                    """,
                    (gender, name, max_w),
                )
                wc_map[(gender, name)] = cur.fetchone()[0]

            # 2. Zawodnicy
            athlete_ids = []
            for idx, a in enumerate(ATHLETES_SEED, start=1):
                first, last, dob, gender, club, *_ = a
                email = f"{first.lower()}.{last.lower()}{idx}@powerlifting.pl"
                cur.execute(
                    """
                    INSERT INTO athletes (first_name, last_name, birth_date, gender, club_name, email)
                    VALUES (%s, %s, %s, %s, %s, %s)
                    ON CONFLICT (email) DO UPDATE SET club_name = EXCLUDED.club_name
                    RETURNING athlete_id;
                    """,
                    (first, last, dob, gender, club, email),
                )
                athlete_ids.append((cur.fetchone()[0], a))

            # 3. Archiwalne zawody z realistyczną progresją wyników
            for meet_idx, (cname, loc, sdate) in enumerate(PAST_COMPETITIONS):
                deadline = datetime.combine(sdate - timedelta(days=14), datetime.min.time())
                cur.execute(
                    """
                    INSERT INTO competitions (name, location, start_date, end_date, registration_deadline, status)
                    VALUES (%s, %s, %s, %s, %s, 'finished')
                    RETURNING competition_id;
                    """,
                    (cname, loc, sdate, sdate + timedelta(days=1), deadline),
                )
                comp_id = cur.fetchone()[0]

                for lot, (aid, a_data) in enumerate(athlete_ids, start=1):
                    # Nie każdy startuje na każdych zawodach (ok. 85% frekwencji)
                    if meet_idx == 1 and lot % 5 == 0:
                        continue

                    _, _, _, gender, _, base_bw, b_sq, b_bp, b_dl, prog = a_data
                    bw = round(base_bw + random.uniform(-0.6, 0.3), 2)
                    decl_wc_name = "-83 kg" if gender == "M" and base_bw <= 83 else ("-93 kg" if gender == "M" else "-63 kg")
                    decl_wc_id = wc_map[(gender, decl_wc_name)]

                    cur.execute(
                        """
                        INSERT INTO registrations (
                            athlete_id, competition_id, declared_weight_class_id,
                            weighed_bodyweight_kg, lot_number, status
                        ) VALUES (%s, %s, %s, %s, %s, 'weighed_in')
                        RETURNING registration_id;
                        """,
                        (aid, comp_id, decl_wc_id, bw, lot),
                    )
                    reg_id = cur.fetchone()[0]

                    # Symulacja 3 podejść dla SQ, BP, DL (trigger sam przeliczy results i audit_log!)
                    lifts = [
                        ("SQ", b_sq + meet_idx * (prog * 0.40) + random.uniform(-2.5, 5.0)),
                        ("BP", b_bp + meet_idx * (prog * 0.20) + random.uniform(-2.5, 2.5)),
                        ("DL", b_dl + meet_idx * (prog * 0.40) + random.uniform(-2.5, 5.0)),
                    ]
                    for lift_type, peak in lifts:
                        w1 = round_to_2_5(peak * 0.90)
                        w2 = round_to_2_5(peak * 0.96)
                        w3 = round_to_2_5(peak)
                        if w2 <= w1:
                            w2 = w1 + 2.5
                        if w3 <= w2:
                            w3 = w2 + 2.5

                        # 1. i 2. podejście zwykle zaliczone, 3. z 65% szansą zaliczenia
                        s1 = "good_lift"
                        s2 = "good_lift" if random.random() < 0.88 else "no_lift"
                        s3 = "good_lift" if random.random() < 0.65 else "no_lift"

                        for num, w, st in [(1, w1, s1), (2, w2, s2), (3, w3, s3)]:
                            cur.execute(
                                """
                                UPDATE attempts
                                SET weight_kg = %s, status = %s
                                WHERE registration_id = %s
                                  AND lift_type = %s
                                  AND attempt_number = %s;
                                """,
                                (w, st, reg_id, lift_type, num),
                            )

            # 4. Nadchodzące zawody (otwarte zapisy — idealne do demo i predict_meet_outcome!)
            future_date = date.today() + timedelta(days=45)
            future_deadline = datetime.now() + timedelta(days=30)
            cur.execute(
                """
                INSERT INTO competitions (name, location, start_date, end_date, registration_deadline, status)
                VALUES (%s, %s, %s, %s, %s, 'registration_open')
                RETURNING competition_id;
                """,
                ("Mistrzostwa Polski 2027", "Kraków — Hala AGH", future_date, future_date + timedelta(days=1), future_deadline),
            )
            upcoming_id = cur.fetchone()[0]

            for aid, a_data in athlete_ids:
                _, _, _, gender, _, base_bw, *_ = a_data
                decl_wc_name = "-83 kg" if gender == "M" and base_bw <= 83 else ("-93 kg" if gender == "M" else "-63 kg")
                cur.execute(
                    """
                    INSERT INTO registrations (athlete_id, competition_id, declared_weight_class_id, status)
                    VALUES (%s, %s, %s, 'registered');
                    """,
                    (aid, upcoming_id, wc_map[(gender, decl_wc_name)]),
                )

            # Odśwież widok zmaterializowany
            cur.execute("REFRESH MATERIALIZED VIEW mv_live_leaderboard;")

        conn.commit()
        print("Baza została pomyślnie zasilona danymi (5 zawodów archiwalnych + 1 nadchodzące).")
    except Exception as e:
        conn.rollback()
        print(f"Błąd podczas seedowania: {e}")
        raise
    finally:
        conn.close()


if __name__ == "__main__":
    seed_database()
