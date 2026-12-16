from tabulate import tabulate
from db import get_connection, fetch_all


def print_table(rows, empty_msg="Brak danych."):
    if not rows:
        print(f"\n[INFO] {empty_msg}\n")
        return
    print("\n" + tabulate(rows, headers="keys", tablefmt="psql") + "\n")


def list_competitions():
    rows = fetch_all(
        """
        SELECT competition_id, name, location, start_date, registration_deadline, status
        FROM competitions
        ORDER BY start_date DESC;
        """
    )
    print_table(rows)


def create_competition():
    print("\n--- Nowe zawody ---")
    name = input("Nazwa zawodów: ").strip()
    location = input("Miejsce: ").strip()
    start_date = input("Data startu (RRRR-MM-DD): ").strip()
    end_date = input("Data końca (RRRR-MM-DD): ").strip()
    deadline = input("Deadline zapisów (RRRR-MM-DD GG:MM): ").strip()

    with get_connection() as conn:
        with conn.cursor() as cur:
            cur.execute(
                """
                INSERT INTO competitions (name, location, start_date, end_date, registration_deadline, status)
                VALUES (%s, %s, %s, %s, %s, 'registration_open')
                RETURNING competition_id;
                """,
                (name, location, start_date, end_date, deadline),
            )
            cid = cur.fetchone()[0]
            conn.commit()
            print(f"[OK] Utworzono zawody o ID = {cid}.")


def register_athlete():
    list_competitions()
    athletes = fetch_all("SELECT athlete_id, first_name, last_name, gender, club_name FROM athletes ORDER BY athlete_id;")
    print_table(athletes)
    wcs = fetch_all("SELECT weight_class_id, gender, name, max_weight_kg FROM weight_classes ORDER BY gender, max_weight_kg NULLS LAST;")
    print_table(wcs)

    aid = int(input("ID zawodnika: "))
    cid = int(input("ID zawodów: "))
    wcid = int(input("ID deklarowanej kategorii wagowej: "))

    try:
        with get_connection() as conn:
            with conn.cursor() as cur:
                cur.execute(
                    """
                    INSERT INTO registrations (athlete_id, competition_id, declared_weight_class_id)
                    VALUES (%s, %s, %s)
                    RETURNING registration_id;
                    """,
                    (aid, cid, wcid),
                )
                rid = cur.fetchone()[0]
                conn.commit()
                print(f"[OK] Zarejestrowano zawodnika (registration_id = {rid}).")
    except Exception as e:
        print(f"[BLOKADA TRIGGERA / BŁĄD] {e}")


def weigh_in_athlete():
    list_competitions()
    cid = int(input("Podaj ID zawodów: "))
    regs = fetch_all(
        """
        SELECT r.registration_id, a.first_name || ' ' || a.last_name AS zawodnik,
               wc.name AS deklarowana_kat, r.weighed_bodyweight_kg, r.status
        FROM registrations r
        JOIN athletes a ON a.athlete_id = r.athlete_id
        JOIN weight_classes wc ON wc.weight_class_id = r.declared_weight_class_id
        WHERE r.competition_id = %s
        ORDER BY r.registration_id;
        """,
        (cid,),
    )
    print_table(regs)
    rid = int(input("ID zgłoszenia (registration_id) do ważenia: "))
    bw = float(input("Waga z ważenia [kg] (np. 84.2): "))
    lot = int(input("Numer losowania (lot_number): "))
    sq_open = float(input("1. podejście Przysiad [kg]: "))
    bp_open = float(input("1. podejście Wyciskanie [kg]: "))
    dl_open = float(input("1. podejście Martwy ciąg [kg]: "))

    try:
        with get_connection() as conn:
            with conn.cursor() as cur:
                # 1. Aktualizacja wagi -> triggery dobierają rzeczywistą kategorię i generują 9 podejść
                cur.execute(
                    """
                    UPDATE registrations
                    SET weighed_bodyweight_kg = %s, lot_number = %s, status = 'weighed_in'
                    WHERE registration_id = %s
                    RETURNING actual_weight_class_id;
                    """,
                    (bw, lot, rid),
                )
                actual_wc_id = cur.fetchone()[0]

                # 2. Wpisanie zadeklarowanych podejść otwierających w tej samej transakcji
                for lift, w in [("SQ", sq_open), ("BP", bp_open), ("DL", dl_open)]:
                    cur.execute(
                        """
                        UPDATE attempts
                        SET weight_kg = %s
                        WHERE registration_id = %s AND lift_type = %s AND attempt_number = 1;
                        """,
                        (w, rid, lift),
                    )

                cur.execute("SELECT name FROM weight_classes WHERE weight_class_id = %s;", (actual_wc_id,))
                actual_name = cur.fetchone()[0]
                conn.commit()
                print(f"[OK] Zważono! Przypisana rzeczywista kategoria: {actual_name}. Utworzono 9 podejść.")
    except Exception as e:
        print(f"[BŁĄD] {e}")


def manage_live_attempt():
    list_competitions()
    cid = int(input("Podaj ID zawodów: "))
    queue = fetch_all(
        "SELECT * FROM v_lifting_order WHERE competition_id = %s LIMIT 25;",
        (cid,),
    )
    print_table(queue, "Brak zaplanowanych podejść z wpisanym ciężarem. Pokażę wszystkie podejścia dla tych zawodów.")

    all_att = fetch_all(
        """
        SELECT att.attempt_id, a.first_name || ' ' || a.last_name AS zawodnik,
               att.lift_type, att.attempt_number, att.weight_kg, att.status
        FROM attempts att
        JOIN registrations reg ON reg.registration_id = att.registration_id
        JOIN athletes a ON a.athlete_id = reg.athlete_id
        WHERE reg.competition_id = %s
        ORDER BY a.last_name, att.lift_type, att.attempt_number
        LIMIT 30;
        """,
        (cid,),
    )
    print_table(all_att)

    att_id = int(input("Podaj attempt_id do edycji/oceny: "))
    new_w = input("Nowy ciężar [kg] (Enter = bez zmian): ").strip()
    new_st = input("Nowy status ('planned' / 'good_lift' / 'no_lift', Enter = bez zmian): ").strip()

    try:
        with get_connection() as conn:
            with conn.cursor() as cur:
                cur.execute("SELECT weight_kg, status FROM attempts WHERE attempt_id = %s;", (att_id,))
                row = cur.fetchone()
                if not row:
                    print("[BŁĄD] Nie znaleziono podejścia.")
                    return

                weight_val = float(new_w) if new_w else row[0]
                status_val = new_st if new_st else row[1]

                cur.execute(
                    """
                    UPDATE attempts
                    SET weight_kg = %s, status = %s
                    WHERE attempt_id = %s;
                    """,
                    (weight_val, status_val, att_id),
                )
                cur.execute("REFRESH MATERIALIZED VIEW CONCURRENTLY mv_live_leaderboard;")
                conn.commit()
                print("[OK] Zaktualizowano podejście, zapisano audyt i przeliczono wyniki + IPF GL.")
    except Exception as e:
        print(f"[BLOKADA TRIGGERA IPF / BŁĄD] {e}")


def show_leaderboard():
    list_competitions()
    cid = int(input("Podaj ID zawodów: "))
    with get_connection() as conn:
        with conn.cursor() as cur:
            cur.execute("REFRESH MATERIALIZED VIEW CONCURRENTLY mv_live_leaderboard;")
            conn.commit()

    rows = fetch_all(
        """
        SELECT weight_class, class_rank, open_gl_rank, athlete_name, club_name,
               weighed_bodyweight_kg AS bw, best_sq_kg AS sq, best_bp_kg AS bp,
               best_dl_kg AS dl, total_kg, ipf_gl_points AS gl_pts, is_bombed_out AS bombed
        FROM mv_live_leaderboard
        WHERE competition_id = %s
        ORDER BY gender, weight_class_id, class_rank NULLS LAST;
        """,
        (cid,),
    )
    print_table(rows)


def show_athlete_progression():
    athletes = fetch_all("SELECT athlete_id, first_name || ' ' || last_name AS zawodnik, club_name FROM athletes ORDER BY athlete_id;")
    print_table(athletes)
    aid = int(input("Podaj ID zawodnika do analizy progresji: "))

    rows = fetch_all(
        """
        SELECT start_date, competition_name, weight_class, weighed_bodyweight_kg AS bw,
               best_sq_kg AS sq, best_bp_kg AS bp, best_dl_kg AS dl,
               total_kg, delta_total_kg AS delta_kg, running_pr_total_kg AS pr_kg,
               moving_avg_3_meets AS avg_3, ipf_gl_points AS gl_pts,
               sq_share_pct AS "sq%%", bp_share_pct AS "bp%%", dl_share_pct AS "dl%%",
               attempt_success_rate_pct AS "skuteczność%%"
        FROM v_athlete_progression
        WHERE athlete_id = %s
        ORDER BY start_date ASC;
        """,
        (aid,),
    )
    print_table(rows, "Zawodnik nie ma jeszcze historii ukończonych startów.")


def show_meet_prediction():
    list_competitions()
    cid = int(input("Podaj ID zawodów do oszacowania wyników i miejsc (np. nadchodzących): "))
    rows = fetch_all(
        """
        SELECT weight_class AS kat, athlete_name AS zawodnik, past_meets AS starty,
               last_total_kg AS ost_total, projected_total_kg AS prognoza_kg,
               uncertainty_sd_kg AS odchylenie_sd, expected_rank AS sr_miejsce,
               win_prob_pct AS "szansa_1m%%", podium_prob_pct AS "szansa_podium%%"
        FROM predict_meet_outcome(%s);
        """,
        (cid,),
    )
    print_table(rows, "Brak zgłoszonych zawodników na te zawody.")


def show_audit_log():
    rows = fetch_all(
        """
        SELECT l.log_id, a.first_name || ' ' || a.last_name AS zawodnik,
               att.lift_type, att.attempt_number,
               l.old_weight_kg, l.new_weight_kg, l.old_status, l.new_status,
               l.changed_by, l.changed_at
        FROM attempt_audit_log l
        JOIN attempts att ON att.attempt_id = l.attempt_id
        JOIN registrations reg ON reg.registration_id = att.registration_id
        JOIN athletes a ON a.athlete_id = reg.athlete_id
        ORDER BY l.changed_at DESC
        LIMIT 20;
        """
    )
    print_table(rows)


def main():
    menu = {
        "1": ("Lista zawodów", list_competitions),
        "2": ("Dodaj nowe zawody (Organizator)", create_competition),
        "3": ("Zarejestruj zawodnika (test triggera deadline/płeć)", register_athlete),
        "4": ("Ważenie zawodnika + otwarcia (transakcja + auto-kategoria)", weigh_in_athlete),
        "5": ("Kolejka na pomoście i ocena podejścia na żywo (reguły IPF)", manage_live_attempt),
        "6": ("Tabela wyników na żywo (MATERIALIZED VIEW)", show_leaderboard),
        "7": ("[ANALITYKA] Progresja zawodnika w czasie", show_athlete_progression),
        "8": ("[ANALITYKA] Prognoza Totalu i szans na miejsca (Monte Carlo SQL)", show_meet_prediction),
        "9": ("Historia zmian podejść (attempt_audit_log)", show_audit_log),
    }

    while True:
        print("=== SYSTEM ZARZĄDZANIA ZAWODAMI TRÓJBOJOWYMI ===")
        for key, (label, _) in menu.items():
            print(f"  {key}. {label}")
        print("  0. Wyjście")

        choice = input("\nWybierz opcję: ").strip()
        if choice == "0":
            break
        action = menu.get(choice)
        if action:
            action[1]()
        else:
            print("[BŁĄD] Nieznana opcja.\n")


if __name__ == "__main__":
    main()
