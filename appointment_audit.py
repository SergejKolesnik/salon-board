"""Append-only journal of committed changes and deduplicated sync conflicts.

Source identifies the server API route, not a verified device. A master profile
or shared administrator session likewise does not identify a natural person.
"""

from html import escape


_CONTEXT_COLUMNS = (
    ("audit_source", "TEXT"),
    ("audit_actor_role", "TEXT"),
    ("audit_actor_profile_id", "INTEGER"),
)


def install_appointment_audit(read, execute):
    columns = {row["name"] for row in read("PRAGMA table_info(appointments)")}
    for name, column_type in _CONTEXT_COLUMNS:
        if name not in columns:
            try:
                execute(f"ALTER TABLE appointments ADD COLUMN {name} {column_type}")
            except Exception:
                # Autoscaling/restart can race between PRAGMA and ALTER. Only
                # tolerate a failure if the other instance applied this column.
                if name not in {row["name"] for row in read("PRAGMA table_info(appointments)")}:
                    raise
    execute("""
        CREATE TABLE IF NOT EXISTS appointment_audit (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            recorded_at_utc TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
            appointment_id INTEGER NOT NULL,
            action TEXT NOT NULL CHECK (action IN ('create', 'update', 'move', 'cancel', 'delete')),
            source TEXT NOT NULL CHECK (source IN ('web', 'mobile', 'system')),
            actor_role TEXT NOT NULL CHECK (actor_role IN ('admin', 'master', 'system')),
            actor_profile_id INTEGER,
            previous_version INTEGER,
            new_version INTEGER,
            outcome TEXT NOT NULL DEFAULT 'committed' CHECK (outcome IN ('committed','rejected')),
            reason_code INTEGER,
            operation_id TEXT,
            CHECK (operation_id IS NULL OR (source='mobile' AND outcome='committed')),
            CHECK (
                (outcome='committed' AND reason_code IS NULL)
                OR (outcome='rejected' AND reason_code IS NOT NULL AND reason_code=409)
            )
        )
    """)
    execute("""
        CREATE UNIQUE INDEX IF NOT EXISTS appointment_audit_rejected_once
        ON appointment_audit(appointment_id, action, source, actor_role,
                             COALESCE(actor_profile_id,-1), previous_version, reason_code)
        WHERE outcome='rejected'
    """)
    # A statement failure in either table rolls back both sides of the write.
    # Versionless bootstrap/backfill SQL intentionally does not create history.
    write_context = """
        CASE WHEN NEW.audit_source IN ('web','mobile') THEN NEW.audit_source ELSE 'system' END,
        CASE WHEN NEW.audit_actor_role IN ('master','admin') THEN NEW.audit_actor_role ELSE 'system' END,
        CASE WHEN NEW.audit_actor_role='master' THEN NEW.audit_actor_profile_id END
    """
    # The shared phone/server correlation key is an opaque UUID only. Older
    # clients may use arbitrary local IDs; those must never enter the journal.
    mobile_operation = """
        CASE WHEN NEW.audit_source='mobile'
            AND length(CAST(NEW.last_mutation_id AS BLOB))=36
            AND substr(NEW.last_mutation_id,9,1)='-'
            AND substr(NEW.last_mutation_id,14,1)='-'
            AND substr(NEW.last_mutation_id,19,1)='-'
            AND substr(NEW.last_mutation_id,24,1)='-'
            AND length(replace(NEW.last_mutation_id,'-',''))=32
            AND lower(replace(NEW.last_mutation_id,'-','')) NOT GLOB '*[^0-9a-f]*'
        THEN lower(NEW.last_mutation_id) END
    """
    execute(f"""
        CREATE TRIGGER IF NOT EXISTS appointment_audit_created
        AFTER INSERT ON appointments
        BEGIN
            INSERT INTO appointment_audit
                (appointment_id, action, source, actor_role, actor_profile_id, new_version, operation_id)
            VALUES (NEW.id, 'create', {write_context}, COALESCE(NEW.version,1), {mobile_operation});
        END
    """)
    execute(f"""
        CREATE TRIGGER IF NOT EXISTS appointment_audit_changed
        AFTER UPDATE OF version ON appointments
        WHEN COALESCE(NEW.version,1) > COALESCE(OLD.version,1)
        BEGIN
            INSERT INTO appointment_audit
                (appointment_id, action, source, actor_role, actor_profile_id, previous_version, new_version,
                 operation_id)
            VALUES (
                NEW.id,
                CASE
                    WHEN OLD.deleted_at IS NULL AND NEW.deleted_at IS NOT NULL THEN 'delete'
                    WHEN NEW.status IN ('cancelled','canceled')
                      AND COALESCE(OLD.status,'') NOT IN ('cancelled','canceled') THEN 'cancel'
                    WHEN NEW.appt_date IS NOT OLD.appt_date OR NEW.start_time IS NOT OLD.start_time THEN 'move'
                    ELSE 'update'
                END,
                {write_context}, COALESCE(OLD.version,1), COALESCE(NEW.version,1), {mobile_operation}
            );
        END
    """)
    execute("""
        CREATE TRIGGER IF NOT EXISTS appointment_audit_removed
        AFTER DELETE ON appointments
        WHEN OLD.deleted_at IS NULL
        BEGIN
            INSERT INTO appointment_audit
                (appointment_id, action, source, actor_role, previous_version)
            VALUES (OLD.id, 'delete', 'system', 'system', COALESCE(OLD.version,1));
        END
    """)


def audit_context(source, session):
    """Never accept audit source, role, or profile ID from request data."""
    role = session["role"]
    role = role if role in ("master", "admin") else "system"
    profile = session.get("master_id") if role == "master" else None
    return [source, role, profile]


def record_sync_conflict(execute, appointment_id, action, session):
    # Only called after the existing server handler has rejected an update/delete
    # with 409; do not store raw request data, messages or mutation keys.
    if not appointment_id or action not in ("update", "delete"):
        return
    execute("""
        INSERT INTO appointment_audit (appointment_id, action, source, actor_role, actor_profile_id,
                                       previous_version, outcome, reason_code)
        SELECT id, ?, ?, ?, ?, COALESCE(version,1), 'rejected', 409 FROM appointments WHERE id=?
        ON CONFLICT DO NOTHING
    """, [action, *audit_context("mobile", session), appointment_id])


def public_appointment(row):
    """Keep internal journal context out of master/mobile/backup payloads."""
    return {
        key: value
        for key, value in row.items()
        if key not in ("audit_source", "audit_actor_role", "audit_actor_profile_id")
    }


def get_audit_page(read, before_id, limit):
    params = [before_id, limit + 1] if before_id is not None else [limit + 1]
    where = "WHERE id < ?" if before_id is not None else ""
    rows = read(f"""
        SELECT id, recorded_at_utc, appointment_id, action, source, actor_role,
               actor_profile_id, previous_version, new_version, outcome, reason_code, operation_id
        FROM appointment_audit {where} ORDER BY id DESC LIMIT ?
    """, params)
    fields = ("id", "appointment_id", "actor_profile_id", "previous_version", "new_version", "reason_code")
    for row in rows:
        for field in fields:
            if row[field] is not None:
                row[field] = int(row[field])
    events = rows[:limit]
    return {
        "events": events,
        "next_before_id": events[-1]["id"] if len(rows) > limit else None,
    }


_ACTION = {"create": "Створення", "update": "Редагування", "move": "Перенесення",
           "cancel": "Скасування", "delete": "Видалення"}
_SOURCE = {"web": "Веб", "mobile": "Мобільна синхронізація", "system": "Система"}
_ROLE = {"master": "Профіль майстра", "admin": "Адмінська сесія", "system": "Система"}


def render_audit_page(page):
    trs = []
    for event in page["events"]:
        profile = _ROLE[event["actor_role"]]
        if event["actor_profile_id"] is not None:
            profile += f" №{event['actor_profile_id']}"
        prev = event["previous_version"]
        new = event["new_version"]
        cells = (
            event["recorded_at_utc"], f"№{event['appointment_id']}", _ACTION[event["action"]],
            _SOURCE[event["source"]], profile,
            f"{prev if prev is not None else '—'} → {new if new is not None else '—'}",
            ("Збережено" if event["outcome"] == "committed"
             else f"Відхилено ({event['reason_code']})"),
            event["operation_id"] or "—",
        )
        trs.append("<tr>" + "".join(f"<td>{escape(str(cell))}</td>" for cell in cells) + "</tr>")
    if not trs:
        trs.append('<tr><td colspan="8">Записів ще немає.</td></tr>')
    older = ""
    if page["next_before_id"] is not None:
        older = f'<a href="?before_id={page["next_before_id"]}">Старіші події →</a>'
    return f"""<!doctype html>
<html lang="uk"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Журнал записів · Body Balance</title>
<style>
 *{{box-sizing:border-box}} body{{margin:0;padding:24px;background:#121214;color:#f0f0f3;font:15px system-ui,sans-serif}}
 main{{max-width:1040px;margin:auto}} a{{color:#62e3d5}} .muted{{color:#b8b8bf;line-height:1.5}}
 .scroll{{overflow-x:auto}} table{{width:100%;border-collapse:collapse;text-align:left;background:#1e1e22}}
 th,td{{padding:11px;border-bottom:1px solid #34343b}} td:last-child{{font-family:monospace}} th{{color:#62e3d5}} nav{{display:flex;gap:20px;margin-top:16px}}
</style></head><body><main>
<a href="/">← Панель адміністратора</a><h1>Журнал записів</h1>
<p class="muted">Збережені зміни й зафіксовані конфлікти мобільної синхронізації з моменту ввімкнення журналу.
 Час подій на сервері наведено в UTC. Для офлайн-змін це не час дії на телефоні.
 Конфлікт 409 не змінює запис; повтори для тієї самої версії об’єднано. Профіль і джерело не підтверджують особу.</p>
<div class="scroll"><table>
<thead><tr><th scope="col">Час (UTC)</th><th scope="col">Запис</th><th scope="col">Дія</th>
<th scope="col">Джерело</th><th scope="col">Профіль</th><th scope="col">Версія</th><th scope="col">Результат</th><th scope="col">№ операції</th></tr></thead>
<tbody>{''.join(trs)}</tbody></table></div>
<nav aria-label="Сторінки журналу"><a href="/admin/appointment-audit">Найновіші події</a>{older}</nav>
</main></body></html>"""
