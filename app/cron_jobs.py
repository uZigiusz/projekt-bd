import os
import smtplib
from email.message import EmailMessage
from db import get_connection


def close_expired_registrations_and_notify(send_real_email=False):
    with get_connection() as conn:
        with conn.cursor() as cur:
            # 1. Automatyczne zamykanie rejestracji po przekroczeniu terminu
            cur.execute(
                """
                UPDATE competitions
                SET status = 'in_progress'
                WHERE status = 'registration_open'
                  AND registration_deadline < NOW()
                RETURNING competition_id, name;
                """
            )
            closed = cur.fetchall()
            for cid, cname in closed:
                print(f"[CRON] Zamknięto rejestrację na zawody: {cname} (ID={cid}).")

            # 2. Przygotowanie podsumowania list startowych dla nadchodzących zawodów
            cur.execute(
                """
                SELECT c.name, a.email, a.first_name, wc.name AS weight_class, c.start_date
                FROM registrations r
                JOIN competitions c ON c.competition_id = r.competition_id
                JOIN athletes a ON a.athlete_id = r.athlete_id
                JOIN weight_classes wc ON wc.weight_class_id = r.declared_weight_class_id
                WHERE c.status IN ('registration_open', 'in_progress')
                  AND c.start_date >= CURRENT_DATE
                ORDER BY c.start_date, a.last_name;
                """
            )
            recipients = cur.fetchall()
            conn.commit()

    print(f"[CRON] Znaleziono {len(recipients)} zawodników do powiadomienia:")
    for cname, email, fname, wclass, sdate in recipients:
        body = (
            f"Cześć {fname},\n"
            f"Przypomnienie o starcie w zawodach: {cname} ({sdate}).\n"
            f"Twoja zadeklarowana kategoria wagowa: {wclass}.\n"
            f"Powodzenia na pomoście!"
        )
        if send_real_email:
            msg = EmailMessage()
            msg["Subject"] = f"Lista startowa — {cname}"
            msg["From"] = os.getenv("SMTP_FROM", "noreply@powerlifting.pl")
            msg["To"] = email
            msg.set_content(body)
            with smtplib.SMTP(os.getenv("SMTP_HOST", "localhost"), int(os.getenv("SMTP_PORT", "25"))) as s:
                s.send_message(msg)
        else:
            print(f"  -> [DRY-RUN EMAIL] Do: {email} | Temat: Lista startowa — {cname} ({wclass})")


if __name__ == "__main__":
    close_expired_registrations_and_notify(send_real_email=False)
