"""
Cosmo — розклад косметологічного кабінету
Запуск: uvicorn main:app --reload
"""

import json, hashlib, logging, secrets, os, re, sqlite3, threading, urllib.request, urllib.error
import uuid as uuid_lib
from datetime import date, datetime, timedelta
from fastapi import FastAPI, HTTPException, Request, Response, Cookie, Depends, Query
from fastapi.responses import HTMLResponse, JSONResponse, RedirectResponse
from fastapi.staticfiles import StaticFiles
from appointment_audit import (audit_context, get_audit_page, install_appointment_audit,
                               public_appointment, record_sync_conflict, render_audit_page)
from body_module import install_body_module
from withings_module import install_withings_module
from pydantic import BaseModel
from typing import Any, Dict, Optional

# ─── TURSO DB ──────────────────────────────────────────────────────────────────

TURSO_URL = os.environ.get('TURSO_URL')
TURSO_TOKEN = os.environ.get('TURSO_TOKEN')
DEMO_MODE = os.environ.get('SALON_BOARD_DEMO') == '1'
_demo_db = None
_demo_lock = threading.Lock()
if not TURSO_URL or not TURSO_TOKEN:
    if DEMO_MODE:
        # Explicit opt-in only: lets the complete salon workflow run locally without cloud secrets.
        _demo_db = sqlite3.connect(os.environ.get('SALON_BOARD_DEMO_DB', 'salon-board-demo.db'), check_same_thread=False)
        _demo_db.row_factory = sqlite3.Row
    else:
        # Production deliberately has no local fallback, so a missing cloud database cannot lose data.
        raise RuntimeError("Set TURSO_URL and TURSO_TOKEN in the hosting environment before starting Salon Board")

if not TURSO_URL or not TURSO_TOKEN:
    TURSO_URL = None
    TURSO_TOKEN = None

if not TURSO_URL and not DEMO_MODE:
    raise RuntimeError("Set TURSO_URL and TURSO_TOKEN in the hosting environment before starting Salon Board")

def turso(sql: str, params=None):
    """Execute single SQL statement, return rows list."""
    if DEMO_MODE:
        with _demo_lock:
            cursor = _demo_db.execute(sql, params or [])
            return [dict(row) for row in cursor.fetchall()]
    stmt = {'sql': sql}
    if params:
        args = []
        for p in params:
            if p is None:
                args.append({'type': 'null'})
            elif isinstance(p, int):
                args.append({'type': 'integer', 'value': str(p)})
            elif isinstance(p, float):
                args.append({'type': 'float', 'value': str(p)})
            else:
                args.append({'type': 'text', 'value': str(p)})
        stmt['args'] = args
    payload = json.dumps({'requests': [{'type': 'execute', 'stmt': stmt}, {'type': 'close'}]}).encode()
    req = urllib.request.Request(
        f'{TURSO_URL}/v2/pipeline', data=payload,
        headers={'Authorization': f'Bearer {TURSO_TOKEN}', 'Content-Type': 'application/json'},
        method='POST'
    )
    with urllib.request.urlopen(req) as r:
        data = json.load(r)
    result = data['results'][0]['response']['result']
    cols = [c['name'] for c in result['cols']]
    return [dict(zip(cols, [v.get('value') for v in row])) for row in result['rows']]

def turso_exec(sql: str, params=None, *, return_rows=False):
    """Execute, returning lastInsertRowid or all explicit RETURNING rows."""
    if DEMO_MODE:
        with _demo_lock, _demo_db:
            cursor = _demo_db.execute(sql, params or [])
            return [dict(row) for row in cursor.fetchall()] if return_rows else cursor.lastrowid
    stmt = {'sql': sql}
    if params:
        args = []
        for p in params:
            if p is None:
                args.append({'type': 'null'})
            elif isinstance(p, int):
                args.append({'type': 'integer', 'value': str(p)})
            elif isinstance(p, float):
                args.append({'type': 'float', 'value': str(p)})
            else:
                args.append({'type': 'text', 'value': str(p)})
        stmt['args'] = args
    payload = json.dumps({'requests': [{'type': 'execute', 'stmt': stmt}, {'type': 'close'}]}).encode()
    req = urllib.request.Request(
        f'{TURSO_URL}/v2/pipeline', data=payload,
        headers={'Authorization': f'Bearer {TURSO_TOKEN}', 'Content-Type': 'application/json'},
        method='POST'
    )
    with urllib.request.urlopen(req) as r:
        data = json.load(r)
    result = data['results'][0]['response']['result']
    if return_rows:
        cols = [c['name'] for c in result['cols']]
        return [dict(zip(cols, [v.get('value') for v in row])) for row in result['rows']]
    return result.get('lastInsertRowid')

def turso_batch(statements):
    """Execute multiple SQL statements in one request."""
    if DEMO_MODE:
        with _demo_lock:
            for statement in statements:
                _demo_db.execute(statement)
            _demo_db.commit()
        return None
    requests = [{'type': 'execute', 'stmt': {'sql': s}} for s in statements]
    requests.append({'type': 'close'})
    payload = json.dumps({'requests': requests}).encode()
    req = urllib.request.Request(
        f'{TURSO_URL}/v2/pipeline', data=payload,
        headers={'Authorization': f'Bearer {TURSO_TOKEN}', 'Content-Type': 'application/json'},
        method='POST'
    )
    with urllib.request.urlopen(req) as r:
        return json.load(r)

def normalize_phone(value: str) -> str:
    """Store recognized Ukrainian numbers in canonical +380XXXXXXXXX form."""
    raw = str(value or "").strip()
    if not raw:
        return ""
    digits = re.sub(r"\D", "", raw)
    if len(digits) == 14 and digits.startswith("00380"):
        digits = digits[2:]
    if len(digits) == 12 and digits.startswith("380"):
        return f"+{digits}"
    if len(digits) == 11 and digits.startswith("80"):
        return f"+3{digits}"
    if len(digits) == 10 and digits.startswith("0"):
        return f"+38{digits}"
    if len(digits) == 9:
        return f"+380{digits}"
    return raw

def init_db():
    turso_batch([
        """CREATE TABLE IF NOT EXISTS masters (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, color TEXT NOT NULL DEFAULT '#7F77DD', initials TEXT NOT NULL DEFAULT '??')""",
        """CREATE TABLE IF NOT EXISTS appointments (id INTEGER PRIMARY KEY AUTOINCREMENT, master_id INTEGER NOT NULL, client_name TEXT NOT NULL, phone TEXT DEFAULT '', service TEXT NOT NULL, appt_date TEXT NOT NULL, start_time TEXT NOT NULL, duration_min INTEGER NOT NULL DEFAULT 60, notes TEXT DEFAULT '', status TEXT DEFAULT 'scheduled', created_at TEXT DEFAULT (datetime('now')))""",
        """CREATE TABLE IF NOT EXISTS breaks (id INTEGER PRIMARY KEY AUTOINCREMENT, master_id INTEGER NOT NULL, break_date TEXT NOT NULL, start_time TEXT NOT NULL, end_time TEXT NOT NULL, label TEXT DEFAULT 'Обід')""",
        """CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value TEXT NOT NULL)""",
        """CREATE TABLE IF NOT EXISTS sessions (token TEXT PRIMARY KEY, role TEXT NOT NULL, master_id INTEGER, created_at TEXT DEFAULT (datetime('now')))""",
        "INSERT OR IGNORE INTO settings (key,value) VALUES ('pwd_admin','admin123')",
        """CREATE TABLE IF NOT EXISTS services (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, sort_order INTEGER DEFAULT 0)""",
        """CREATE TABLE IF NOT EXISTS appointment_services (
            appointment_id INTEGER NOT NULL,
            service_id INTEGER,
            service_name TEXT NOT NULL,
            price_cents INTEGER,
            duration_min INTEGER,
            sort_order INTEGER NOT NULL DEFAULT 0,
            created_at TEXT DEFAULT (datetime('now')),
            PRIMARY KEY (appointment_id, sort_order)
        )""",
        # role_templates: шаблони прав
        """CREATE TABLE IF NOT EXISTS role_templates (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            name TEXT NOT NULL UNIQUE,
            can_view_all INTEGER NOT NULL DEFAULT 0,
            can_add_any INTEGER NOT NULL DEFAULT 0,
            can_edit_others INTEGER NOT NULL DEFAULT 0
        )""",
        # master_roles: прив'язка майстра до шаблону
        """CREATE TABLE IF NOT EXISTS master_roles (
            master_id INTEGER PRIMARY KEY,
            template_id INTEGER NOT NULL
        )""",
        """CREATE TABLE IF NOT EXISTS clients (id INTEGER PRIMARY KEY AUTOINCREMENT, first_name TEXT NOT NULL, last_name TEXT DEFAULT '', phone TEXT DEFAULT '', birthday TEXT DEFAULT '',
       telegram_chat_id TEXT DEFAULT '', notes TEXT DEFAULT '', created_at TEXT DEFAULT (datetime('now')), updated_at TEXT DEFAULT (datetime('now'))
        )""",
    ])
    # Migration: add phone column if not exists
    try:
        turso_exec("ALTER TABLE appointments ADD COLUMN phone TEXT DEFAULT ''", [])
    except Exception:
        pass
    # Migration: add client_id column to appointments
    try:
        turso_exec("ALTER TABLE appointments ADD COLUMN client_id INTEGER", [])
    except Exception:
        pass
    try:
        turso_exec("ALTER TABLE appointments ADD COLUMN status TEXT DEFAULT 'scheduled'", [])
    except Exception:
        pass

    sync_columns = {
        "appointments": [
            "uuid TEXT",
            "updated_at TEXT",
            "deleted_at TEXT",
            "version INTEGER DEFAULT 1",
            "created_by_device_id TEXT",
            "last_mutation_id TEXT",
        ],
        "breaks": [
            "uuid TEXT",
            "updated_at TEXT",
            "deleted_at TEXT",
            "version INTEGER DEFAULT 1",
            "created_by_device_id TEXT",
            "last_mutation_id TEXT",
        ],
        "clients": [
            "uuid TEXT",
            "deleted_at TEXT",
            "version INTEGER DEFAULT 1",
            "created_by_device_id TEXT",
            "last_mutation_id TEXT",
        ],
        "services": [
            "uuid TEXT",
            "updated_at TEXT",
            "deleted_at TEXT",
            "version INTEGER DEFAULT 1",
        ],
        "masters": [
            "uuid TEXT",
            "updated_at TEXT",
            "deleted_at TEXT",
            "version INTEGER DEFAULT 1",
        ],
    }
    for table, columns in sync_columns.items():
        for column_sql in columns:
            try:
                turso_exec(f"ALTER TABLE {table} ADD COLUMN {column_sql}", [])
            except Exception:
                pass

    for table in sync_columns:
        try:
            rows = turso(f"SELECT id FROM {table} WHERE uuid IS NULL OR uuid = ''")
            for row in rows:
                turso_exec(f"UPDATE {table} SET uuid=? WHERE id=?", [str(uuid_lib.uuid4()), int(row["id"])])
        except Exception:
            pass
        try:
            turso_exec(f"UPDATE {table} SET updated_at=datetime('now') WHERE updated_at IS NULL", [])
        except Exception:
            pass
    # Normalize existing client phones once and keep the migration idempotent.
    try:
        client_phones = turso("SELECT id, phone FROM clients WHERE COALESCE(phone, '') <> ''")
        for client in client_phones:
            current_phone = (client.get("phone") or "").strip()
            normalized_phone = normalize_phone(current_phone)
            if normalized_phone != current_phone:
                turso_exec(
                    "UPDATE clients SET phone=?, updated_at=datetime('now'), version=COALESCE(version,1)+1 WHERE id=?",
                    [normalized_phone, int(client["id"])],
                )
    except Exception:
        # Phone cleanup must never prevent the application from starting.
        pass
    # Service catalog metadata is additive and future-ready; existing rows remain valid.
    for column_sql in ["price_cents INTEGER", "duration_min INTEGER"]:
        try:
            turso_exec(f"ALTER TABLE services ADD COLUMN {column_sql}", [])
        except Exception:
            pass

    # Default services
    svc_rows = turso("SELECT COUNT(*) as cnt FROM services")
    if int(svc_rows[0]["cnt"]) == 0:
        for i, name in enumerate(["Чистка шкіри","Пілінг","ГАК","Ботокс / філери","Полінуклеотіди","Догляд","Дерматологія","Псоролайт","Консультація"]):
            turso_exec("INSERT INTO services (name, sort_order) VALUES (?,?)", [name, i])
    # Backfill legacy appointments once. Exact catalog matches get a service_id;
    # unmatched historical text is preserved as a snapshot with service_id=NULL.
    try:
        turso_exec("""
            INSERT INTO appointment_services
                (appointment_id, service_id, service_name, sort_order)
            SELECT a.id, s.id, s.name, 0
            FROM appointments a JOIN services s ON s.name = a.service
            WHERE COALESCE(a.service, '') <> ''
              AND NOT EXISTS (
                  SELECT 1 FROM appointment_services x WHERE x.appointment_id = a.id
              )
        """, [])
        turso_exec("""
            INSERT INTO appointment_services
                (appointment_id, service_id, service_name, sort_order)
            SELECT a.id, NULL, a.service, 0
            FROM appointments a
            WHERE COALESCE(a.service, '') <> ''
              AND NOT EXISTS (
                  SELECT 1 FROM appointment_services x WHERE x.appointment_id = a.id
              )
        """, [])
    except Exception:
        # Do not prevent the application from starting on a partially migrated DB.
        pass
    install_appointment_audit(turso, turso_exec)
    # Default role templates
    tpl_rows = turso("SELECT COUNT(*) as cnt FROM role_templates")
    if int(tpl_rows[0]["cnt"]) == 0:
        turso_batch([
            "INSERT INTO role_templates (name,can_view_all,can_add_any,can_edit_others) VALUES ('Майстер-базовий',0,0,0)",
            "INSERT INTO role_templates (name,can_view_all,can_add_any,can_edit_others) VALUES ('Майстер-старший',1,1,0)",
            "INSERT INTO role_templates (name,can_view_all,can_add_any,can_edit_others) VALUES ('Рецепція',1,1,1)",
        ])




# ─── API MODELS ────────────────────────────────────────────────────────────────

class AppointmentIn(BaseModel):
    master_id: int
    client_name: str
    phone: str = ""
    service: str
    appt_date: str
    start_time: str
    duration_min: int = 60
    notes: str = ""
    client_id: Optional[int] = None
    status: str = "scheduled"
    service_ids: list[int] = []

class AppointmentUpdate(BaseModel):
    client_name: Optional[str] = None
    service: Optional[str] = None
    appt_date: Optional[str] = None
    start_time: Optional[str] = None
    duration_min: Optional[int] = None
    notes: Optional[str] = None
    status: Optional[str] = None
    service_ids: Optional[list[int]] = None

class BreakIn(BaseModel):
    master_id: int
    break_date: str
    start_time: str
    end_time: str
    label: str = "Зайнято"

class MasterIn(BaseModel):
    name: str
    color: str = "#7F77DD"
    initials: str = "??"

class LoginIn(BaseModel):
    password: str
    master_id: Optional[int] = None

class PasswordIn(BaseModel):
    master_id: int
    password: str

class RoleTemplateIn(BaseModel):
    name: str
    can_view_all: bool = False
    can_add_any: bool = False
    can_edit_others: bool = False

class MasterRoleIn(BaseModel):
    master_id: int
    template_id: int

class ClientUpdate(BaseModel):
    first_name: str = ""
    last_name: str = ""
    phone: str = ""
    birthday: str = ""
    notes: str = ""

class ClientCreate(ClientUpdate):
    first_name: str

class SyncBootstrapResponse(BaseModel):
    server_time: str
    masters: list[Dict[str, Any]]
    services: list[Dict[str, Any]]
    clients: list[Dict[str, Any]]
    appointments: list[Dict[str, Any]]
    breaks: list[Dict[str, Any]]

class SyncPullResponse(BaseModel):
    server_time: str
    changes: Dict[str, list[Dict[str, Any]]]

class SyncPushItem(BaseModel):
    local_id: Optional[str] = None
    mutation_id: Optional[str] = None
    id: Optional[int] = None
    server_id: Optional[int] = None
    original_server_id: Optional[int] = None
    action: str
    data: Dict[str, Any] = {}

class SyncPushIn(BaseModel):
    clients: list[SyncPushItem] = []
    appointments: list[SyncPushItem] = []
    breaks: list[SyncPushItem] = []

# ─── APP ───────────────────────────────────────────────────────────────────────

app = FastAPI(title="Cosmo Schedule")
app.mount("/static", StaticFiles(directory="static"), name="static")
init_db()

@app.middleware("http")
async def add_service_worker_scope_header(request: Request, call_next):
    response = await call_next(request)
    if request.url.path == "/static/sw.js":
        response.headers["Service-Worker-Allowed"] = "/"
    return response

# ─── AUTH HELPERS ──────────────────────────────────────────────────────────────

def get_setting(key: str) -> str:
    rows = turso("SELECT value FROM settings WHERE key=?", [key])
    return rows[0]['value'] if rows else ""

def create_session(role: str, master_id: int = None) -> str:
    token = secrets.token_hex(32)
    turso_exec("INSERT INTO sessions (token,role,master_id) VALUES (?,?,?)", [token, role, master_id])
    return token

def get_session(token: str = Cookie(default=None)):
    if not token:
        return None
    rows = turso("SELECT role, master_id FROM sessions WHERE token=?", [token])
    if not rows:
        return None
    r = rows[0]
    return {'role': r['role'], 'master_id': int(r['master_id']) if r['master_id'] else None}

def get_master_perms(master_id: int) -> dict:
    """Повертає права майстра на основі його шаблону."""
    rows = turso("""
        SELECT t.can_view_all, t.can_add_any, t.can_edit_others, t.name as template_name
        FROM master_roles mr JOIN role_templates t ON mr.template_id=t.id
        WHERE mr.master_id=?
    """, [master_id])
    if rows:
        r = rows[0]
        return {
            'can_view_all': bool(int(r['can_view_all'] or 0)),
            'can_add_any': bool(int(r['can_add_any'] or 0)),
            'can_edit_others': bool(int(r['can_edit_others'] or 0)),
            'template_name': r['template_name'],
        }
    # За замовчуванням — базові права
    return {'can_view_all': False, 'can_add_any': False, 'can_edit_others': False, 'template_name': 'Майстер-базовий'}

def require_auth(token: str = Cookie(default=None)):
    sess = get_session(token)
    if not sess:
        raise HTTPException(401, "Не авторизовано")
    return sess

install_body_module(app, turso, turso_exec, get_session)
install_withings_module(app, turso, turso_exec, get_session)

def require_admin(token: str = Cookie(default=None)):
    sess = get_session(token)
    if not sess or sess["role"] != "admin":
        raise HTTPException(403, "Тільки адмін")
    return sess

def require_service_manager(token: str = Cookie(default=None)):
    """Allow admins and authenticated masters to manage the shared catalog."""
    sess = require_auth(token)
    if sess["role"] not in ("admin", "master"):
        raise HTTPException(403, "Недостатньо прав")
    return sess

def appointment_service_rows(appointment_id: int) -> list[dict]:
    rows = turso(
        "SELECT appointment_id, service_id, service_name, price_cents, duration_min, sort_order "
        "FROM appointment_services WHERE appointment_id=? ORDER BY sort_order, service_name",
        [appointment_id],
    )
    return [normalize_appointment_service_row(row) for row in rows]

def normalize_appointment_service_row(row: dict) -> dict:
    """Convert database service values to the appointment API shape."""
    return {
        **row,
        "appointment_id": int(row["appointment_id"]),
        "service_id": int(row["service_id"]) if row.get("service_id") not in (None, "") else None,
        "price_cents": int(row["price_cents"]) if row.get("price_cents") not in (None, "") else None,
        "duration_min": int(row["duration_min"]) if row.get("duration_min") not in (None, "") else None,
        "sort_order": int(row.get("sort_order") or 0),
    }

def appointment_services_by_appointment(appointment_ids: list[int]) -> dict[int, list[dict]]:
    """Load services in bounded batches for a calendar sync response."""
    result: dict[int, list[dict]] = {}
    for start in range(0, len(appointment_ids), 250):
        chunk = appointment_ids[start:start + 250]
        placeholders = ",".join("?" for _ in chunk)
        rows = turso(
            "SELECT appointment_id, service_id, service_name, price_cents, duration_min, sort_order "
            f"FROM appointment_services WHERE appointment_id IN ({placeholders}) "
            "ORDER BY appointment_id, sort_order, service_name",
            chunk,
        )
        for row in rows:
            service = normalize_appointment_service_row(row)
            result.setdefault(service["appointment_id"], []).append(service)
    return result

def appointment_response(r: dict) -> dict:
    data = {
        **public_appointment(r),
        'id': int(r['id']),
        'master_id': int(r['master_id']),
        'duration_min': int(r['duration_min']),
        'status': r.get('status') or 'scheduled',
    }
    data["services"] = appointment_service_rows(data["id"])
    data["service_ids"] = [s["service_id"] for s in data["services"] if s["service_id"] is not None]
    return data

def resolve_services(service_ids: list[int], legacy_name: str = "") -> tuple[list[dict], str]:
    ids = []
    for value in service_ids or []:
        try:
            value = int(value)
        except (TypeError, ValueError):
            continue
        if value > 0 and value not in ids:
            ids.append(value)
    rows = []
    if ids:
        placeholders = ",".join("?" for _ in ids)
        found = turso(f"SELECT id,name,price_cents,duration_min FROM services WHERE deleted_at IS NULL AND id IN ({placeholders})", ids)
        by_id = {int(row["id"]): row for row in found}
        missing = [value for value in ids if value not in by_id]
        if missing:
            raise HTTPException(400, "Одна з вибраних послуг більше не існує")
        rows = [by_id[value] for value in ids]
        return rows, " + ".join(row["name"] for row in rows)
    legacy_name = (legacy_name or "").strip()
    if not legacy_name:
        raise HTTPException(400, "Оберіть хоча б одну послугу")
    exact = turso("SELECT id,name,price_cents,duration_min FROM services WHERE name=? AND deleted_at IS NULL LIMIT 1", [legacy_name])
    return (exact, legacy_name)

def replace_appointment_services(appointment_id: int, service_rows: list[dict], legacy_name: str = ""):
    turso_exec("DELETE FROM appointment_services WHERE appointment_id=?", [appointment_id])
    if not service_rows:
        service_rows = [{"id": None, "name": legacy_name.strip(), "price_cents": None, "duration_min": None}]
    for order, row in enumerate(service_rows):
        if not row.get("name"):
            continue
        turso_exec(
            "INSERT INTO appointment_services (appointment_id,service_id,service_name,price_cents,duration_min,sort_order) VALUES (?,?,?,?,?,?)",
            [appointment_id, row.get("id"), row["name"], row.get("price_cents"), row.get("duration_min"), order],
        )

def server_time_value() -> str:
    return datetime.utcnow().replace(microsecond=0).isoformat() + "Z"

def normalize_sync_since(value: str) -> str:
    try:
        raw = (value or "").strip()
        if raw.endswith("Z"):
            raw = raw[:-1] + "+00:00"
        parsed = datetime.fromisoformat(raw)
    except Exception:
        raise HTTPException(400, "Invalid since timestamp")
    return parsed.strftime("%Y-%m-%d %H:%M:%S")

def sync_visible_master_id(sess: dict):
    if sess["role"] != "master" or not sess.get("master_id"):
        return None
    perms = get_master_perms(sess["master_id"])
    if perms["can_view_all"]:
        return None
    return sess["master_id"]

def sync_row(r: dict, int_fields=None) -> dict:
    data = {**r}
    for field in ["id", "version"] + (int_fields or []):
        if field in data and data[field] not in (None, ""):
            data[field] = int(data[field])
    return data

def sync_masters(where_sql="", params=None):
    rows = turso(f"SELECT * FROM masters {where_sql} ORDER BY id", params or [])
    return [sync_row(r) for r in rows]

def sync_services(where_sql="", params=None):
    rows = turso(f"SELECT * FROM services {where_sql} ORDER BY sort_order, id", params or [])
    return [sync_row(r, ["sort_order"]) for r in rows]

def sync_clients(where_sql="", params=None):
    rows = turso(f"SELECT * FROM clients {where_sql} ORDER BY updated_at DESC, id DESC", params or [])
    return [sync_row(r) for r in rows]

def sync_appointments(where_sql="", params=None, master_id=None):
    filters = []
    values = []
    if where_sql:
        filters.append(where_sql)
        values.extend(params or [])
    if master_id is not None:
        filters.append("master_id=?")
        values.append(master_id)
    where = f"WHERE {' AND '.join(filters)}" if filters else ""
    rows = turso(f"SELECT * FROM appointments {where} ORDER BY appt_date, start_time, id", values)
    services_by_appointment = appointment_services_by_appointment([int(row["id"]) for row in rows])
    result = []
    for row in rows:
        item = sync_row(public_appointment(row), ["master_id", "duration_min", "client_id"])
        item["services"] = services_by_appointment.get(int(row["id"]), [])
        item["service_ids"] = [s["service_id"] for s in item["services"] if s["service_id"] is not None]
        result.append(item)
    return result

def sync_breaks(where_sql="", params=None, master_id=None):
    filters = []
    values = []
    if where_sql:
        filters.append(where_sql)
        values.extend(params or [])
    if master_id is not None:
        filters.append("master_id=?")
        values.append(master_id)
    where = f"WHERE {' AND '.join(filters)}" if filters else ""
    rows = turso(f"SELECT * FROM breaks {where} ORDER BY break_date, start_time, id", values)
    return [sync_row(r, ["master_id"]) for r in rows]

# ─── REST API ──────────────────────────────────────────────────────────────────

@app.get("/api/masters")
def list_masters():
    rows = turso("SELECT * FROM masters WHERE deleted_at IS NULL ORDER BY id")
    result = []
    for r in rows:
        mid = int(r['id'])
        perms = get_master_perms(mid)
        # Знайти пароль
        pwd_row = turso("SELECT value FROM settings WHERE key=?", [f"pwd_master_{mid}"])
        result.append({
            **r, 'id': mid,
            'template_name': perms['template_name'],
            'has_password': bool(pwd_row),
        })
    return result

@app.post("/api/masters", status_code=201)
def create_master(m: MasterIn, sess=Depends(require_admin)):
    rid = turso_exec(
        "INSERT INTO masters (name,color,initials,uuid,updated_at,version) VALUES (?,?,?,?,datetime('now'),1)",
        [m.name, m.color, m.initials, str(uuid_lib.uuid4())],
    )
    try:
        master_id = int(rid) if rid is not None else None
    except (ValueError, TypeError):
        master_id = None
    if not master_id:
        rows = turso("SELECT id FROM masters WHERE name=? ORDER BY id DESC LIMIT 1", [m.name])
        if rows and rows[0].get('id') is not None:
            try: master_id = int(rows[0]['id'])
            except: pass
    if not master_id:
        raise HTTPException(500, "Не вдалося отримати id майстра")
    # Знаходимо або створюємо базовий шаблон
    tpl = turso("SELECT id FROM role_templates WHERE name='Майстер-базовий'")
    if not tpl:
        # Шаблони відсутні — відновлюємо дефолтні
        turso_batch([
            "INSERT OR IGNORE INTO role_templates (name,can_view_all,can_add_any,can_edit_others) VALUES ('Майстер-базовий',0,0,0)",
            "INSERT OR IGNORE INTO role_templates (name,can_view_all,can_add_any,can_edit_others) VALUES ('Майстер-старший',1,1,0)",
            "INSERT OR IGNORE INTO role_templates (name,can_view_all,can_add_any,can_edit_others) VALUES ('Рецепція',1,1,1)",
        ])
        tpl = turso("SELECT id FROM role_templates WHERE name='Майстер-базовий'")
    if tpl:
        tpl_id = tpl[0].get('id')
        if tpl_id is not None:
            turso_exec("INSERT OR REPLACE INTO master_roles (master_id,template_id) VALUES (?,?)", [master_id, int(tpl_id)])
    return {"id": master_id, **m.dict()}

@app.put("/api/masters/{master_id}")
def update_master(master_id: int, m: MasterIn, sess=Depends(require_admin)):
    rows = turso("SELECT id FROM masters WHERE id=?", [master_id])
    if not rows:
        raise HTTPException(404, "Майстра не знайдено")
    turso_exec(
        "UPDATE masters SET name=?,color=?,initials=?,updated_at=datetime('now'),version=COALESCE(version,1)+1 WHERE id=?",
        [m.name, m.color, m.initials, master_id],
    )
    return {"id": master_id, **m.dict()}

@app.delete("/api/masters/{master_id}")
def delete_master(master_id: int, sess=Depends(require_admin)):
    timestamp = "datetime('now')"
    turso_exec(
        f"""UPDATE appointments SET deleted_at={timestamp},updated_at={timestamp},
            version=COALESCE(version,1)+1,last_mutation_id='',
            audit_source=?,audit_actor_role=?,audit_actor_profile_id=?
            WHERE master_id=? AND deleted_at IS NULL""",
        [*audit_context("web", sess), master_id],
    )
    turso_exec(
        f"UPDATE breaks SET deleted_at={timestamp},updated_at={timestamp},version=COALESCE(version,1)+1,last_mutation_id='' WHERE master_id=? AND deleted_at IS NULL",
        [master_id],
    )
    turso_exec("DELETE FROM master_roles WHERE master_id=?", [master_id])
    turso_exec(
        "UPDATE masters SET deleted_at=datetime('now'),updated_at=datetime('now'),version=COALESCE(version,1)+1 WHERE id=?",
        [master_id],
    )
    return {"ok": True}

# ─── ROLE TEMPLATES ────────────────────────────────────────────────────────────

@app.get("/api/role-templates")
def list_role_templates(sess=Depends(require_admin)):
    rows = turso("SELECT * FROM role_templates ORDER BY id")
    if not rows:
        turso_batch([
            "INSERT OR IGNORE INTO role_templates (name,can_view_all,can_add_any,can_edit_others) VALUES ('Майстер-базовий',0,0,0)",
            "INSERT OR IGNORE INTO role_templates (name,can_view_all,can_add_any,can_edit_others) VALUES ('Майстер-старший',1,1,0)",
            "INSERT OR IGNORE INTO role_templates (name,can_view_all,can_add_any,can_edit_others) VALUES ('Рецепція',1,1,1)",
        ])
        rows = turso("SELECT * FROM role_templates ORDER BY id")
    result = []
    for r in rows:
        rid = r.get('id')
        if rid is None: continue
        result.append({'id': int(rid), 'name': r.get('name',''), 'can_view_all': bool(int(r.get('can_view_all') or 0)), 'can_add_any': bool(int(r.get('can_add_any') or 0)), 'can_edit_others': bool(int(r.get('can_edit_others') or 0))})
    return result

@app.post("/api/role-templates", status_code=201)
def create_role_template(t: RoleTemplateIn, sess=Depends(require_admin)):
    rid = turso_exec("INSERT INTO role_templates (name,can_view_all,can_add_any,can_edit_others) VALUES (?,?,?,?)",
                     [t.name, int(t.can_view_all), int(t.can_add_any), int(t.can_edit_others)])
    return {"id": int(rid), **t.dict()}

@app.put("/api/role-templates/{tpl_id}")
def update_role_template(tpl_id: int, t: RoleTemplateIn, sess=Depends(require_admin)):
    turso_exec("UPDATE role_templates SET name=?,can_view_all=?,can_add_any=?,can_edit_others=? WHERE id=?",
               [t.name, int(t.can_view_all), int(t.can_add_any), int(t.can_edit_others), tpl_id])
    return {"id": tpl_id, **t.dict()}

@app.delete("/api/role-templates/{tpl_id}")
def delete_role_template(tpl_id: int, sess=Depends(require_admin)):
    # Не видаляти якщо є майстри з цим шаблоном
    used = turso("SELECT COUNT(*) as cnt FROM master_roles WHERE template_id=?", [tpl_id])
    if int(used[0]['cnt']) > 0:
        raise HTTPException(400, "Шаблон використовується майстрами")
    turso_exec("DELETE FROM role_templates WHERE id=?", [tpl_id])
    return {"ok": True}

@app.put("/api/masters/{master_id}/role")
def set_master_role(master_id: int, data: MasterRoleIn, sess=Depends(require_admin)):
    turso_exec("INSERT OR REPLACE INTO master_roles (master_id,template_id) VALUES (?,?)", [master_id, data.template_id])
    return {"ok": True}

@app.put("/api/masters/{master_id}/password")
def set_master_password(master_id: int, data: PasswordIn, sess=Depends(require_admin)):
    if not data.password:
        raise HTTPException(400, "Пароль не може бути порожнім")
    turso_exec("INSERT OR REPLACE INTO settings (key,value) VALUES (?,?)", [f"pwd_master_{master_id}", data.password])
    return {"ok": True}

# ─── APPOINTMENTS ──────────────────────────────────────────────────────────────

@app.get("/api/appointments")
def list_appointments(date: str = None, token: str = Cookie(default=None)):
    sess = get_session(token)
    if not sess:
        raise HTTPException(401, "Не авторизовано")
    if sess['role'] == 'admin':
        # Адмін бачить всіх
        if date:
            rows = turso("SELECT a.*, m.name as master_name, m.color, m.initials FROM appointments a JOIN masters m ON a.master_id=m.id WHERE a.appt_date=? AND a.deleted_at IS NULL ORDER BY a.start_time", [date])
        else:
            rows = turso("SELECT a.*, m.name as master_name, m.color, m.initials FROM appointments a JOIN masters m ON a.master_id=m.id WHERE a.deleted_at IS NULL ORDER BY a.appt_date, a.start_time")
    elif sess['role'] == 'master' and sess['master_id']:
        perms = get_master_perms(sess['master_id'])
        if perms['can_view_all']:
            if date:
                rows = turso("SELECT a.*, m.name as master_name, m.color, m.initials FROM appointments a JOIN masters m ON a.master_id=m.id WHERE a.appt_date=? AND a.deleted_at IS NULL ORDER BY a.start_time", [date])
            else:
                rows = turso("SELECT a.*, m.name as master_name, m.color, m.initials FROM appointments a JOIN masters m ON a.master_id=m.id WHERE a.deleted_at IS NULL ORDER BY a.appt_date, a.start_time")
        else:
            # Бачить тільки своїх
            if date:
                rows = turso("SELECT a.*, m.name as master_name, m.color, m.initials FROM appointments a JOIN masters m ON a.master_id=m.id WHERE a.master_id=? AND a.appt_date=? AND a.deleted_at IS NULL ORDER BY a.start_time", [sess['master_id'], date])
            else:
                rows = turso("SELECT a.*, m.name as master_name, m.color, m.initials FROM appointments a JOIN masters m ON a.master_id=m.id WHERE a.master_id=? AND a.deleted_at IS NULL ORDER BY a.appt_date, a.start_time", [sess['master_id']])
    else:
        rows = []
    return [appointment_response(r) for r in rows]

def time_to_min(t: str) -> int:
    parts = t.split(":")
    return int(parts[0]) * 60 + int(parts[1])

def overlaps(start_a: int, end_a: int, start_b: int, end_b: int) -> bool:
    return start_a < end_b and end_a > start_b

def ensure_can_write_master(master_id: int, sess: dict):
    if sess['role'] == 'master' and sess['master_id']:
        perms = get_master_perms(sess['master_id'])
        if not perms['can_add_any'] and master_id != sess['master_id']:
            raise HTTPException(403, "Можна додавати записи лише собі")
    elif sess['role'] not in ('admin', 'master'):
        raise HTTPException(403, "Недостатньо прав")

def ensure_can_edit_master(master_id: int, sess: dict):
    if sess['role'] == 'master' and sess['master_id']:
        perms = get_master_perms(sess['master_id'])
        if not perms['can_edit_others'] and master_id != sess['master_id']:
            raise HTTPException(403, "Можна редагувати лише свої записи")
    elif sess['role'] not in ('admin', 'master'):
        raise HTTPException(403, "Недостатньо прав")

def check_appointment_conflicts(master_id: int, appt_date: str, start_time: str, duration_min: int, exclude_appt_id: int = None):
    new_start = time_to_min(start_time)
    new_end = new_start + int(duration_min)
    if exclude_appt_id is None:
        existing = turso("SELECT id, start_time, duration_min FROM appointments WHERE master_id=? AND appt_date=? AND deleted_at IS NULL", [master_id, appt_date])
    else:
        existing = turso("SELECT id, start_time, duration_min FROM appointments WHERE master_id=? AND appt_date=? AND id<>? AND deleted_at IS NULL", [master_id, appt_date, exclude_appt_id])
    for row in existing:
        s = time_to_min(row["start_time"])
        e = s + int(row["duration_min"])
        if overlaps(new_start, new_end, s, e):
            raise HTTPException(400, "Цей час вже зайнятий у майстра")
    existing_breaks = turso("SELECT start_time, end_time FROM breaks WHERE master_id=? AND break_date=? AND deleted_at IS NULL", [master_id, appt_date])
    for row in existing_breaks:
        if overlaps(new_start, new_end, time_to_min(row["start_time"]), time_to_min(row["end_time"])):
            raise HTTPException(400, "Цей час заблокований")

def check_break_conflicts(master_id: int, break_date: str, start_time: str, end_time: str, exclude_break_id: int = None):
    new_start = time_to_min(start_time)
    new_end = time_to_min(end_time)
    if new_end <= new_start:
        raise HTTPException(400, "Некоректний час закінчення")
    appointments = turso("SELECT start_time, duration_min FROM appointments WHERE master_id=? AND appt_date=? AND deleted_at IS NULL", [master_id, break_date])
    for row in appointments:
        s = time_to_min(row["start_time"])
        e = s + int(row["duration_min"])
        if overlaps(new_start, new_end, s, e):
            raise HTTPException(400, "Цей час вже зайнятий записом")
    if exclude_break_id is None:
        other_breaks = turso("SELECT start_time, end_time FROM breaks WHERE master_id=? AND break_date=? AND deleted_at IS NULL", [master_id, break_date])
    else:
        other_breaks = turso("SELECT start_time, end_time FROM breaks WHERE master_id=? AND break_date=? AND id<>? AND deleted_at IS NULL", [master_id, break_date, exclude_break_id])
    for row in other_breaks:
        if overlaps(new_start, new_end, time_to_min(row["start_time"]), time_to_min(row["end_time"])):
            raise HTTPException(400, "Цей час вже заблокований")

@app.post("/api/appointments", status_code=201)
def create_appointment(a: AppointmentIn, token: str = Cookie(default=None)):
    sess = get_session(token)
    if not sess:
        raise HTTPException(401, "Не авторизовано")
    ensure_can_write_master(a.master_id, sess)
    check_appointment_conflicts(a.master_id, a.appt_date, a.start_time, a.duration_min)
    selected_services, service_label = resolve_services(a.service_ids, a.service)
    # ─── CRM: знайти або створити клієнта ────────────────────────────────
    client_id = None
    phone = normalize_phone(a.phone)
    # Якщо client_id переданий явно з фронтенду — перевірити чи існує
    if a.client_id:
        existing = turso("SELECT id FROM clients WHERE id = ?", [a.client_id])
        if existing:
            client_id = int(existing[0]['id'])
    # Інакше — автоматичний пошук/створення за телефоном
    if client_id is None:
        if phone:
            existing_clients = turso("SELECT id FROM clients WHERE phone = ?", [phone])
            if existing_clients:
                client_id = int(existing_clients[0]['id'])
            else:
                name_parts = a.client_name.strip().split(None, 1)
                first_name = name_parts[0] if name_parts else a.client_name
                last_name = name_parts[1] if len(name_parts) > 1 else ''
                cid = turso_exec(
                    "INSERT INTO clients (first_name,last_name,phone,uuid,updated_at,version) VALUES (?,?,?, ?,datetime('now'),1)",
                    [first_name, last_name, phone, str(uuid_lib.uuid4())]
                )
                client_id = int(cid) if cid is not None else None
        else:
            name_parts = a.client_name.strip().split(None, 1)
            first_name = name_parts[0] if name_parts else a.client_name
            last_name = name_parts[1] if len(name_parts) > 1 else ''
            cid = turso_exec(
                "INSERT INTO clients (first_name,last_name,phone,uuid,updated_at,version) VALUES (?,?,?, ?,datetime('now'),1)",
                [first_name, last_name, '', str(uuid_lib.uuid4())]
            )
            client_id = int(cid) if cid is not None else None
    # ─────────────────────────────────────────────────────────────────────
    status = a.status or "scheduled"
    appointment_id = turso_exec(
        "INSERT INTO appointments (master_id,client_name,phone,service,appt_date,start_time,duration_min,notes,client_id,status,uuid,updated_at,deleted_at,version,last_mutation_id,audit_source,audit_actor_role,audit_actor_profile_id) VALUES (?,?,?,?,?,?,?,?,?,?,?,datetime('now'),NULL,1,'',?,?,?)",
        [a.master_id, a.client_name, phone, service_label, a.appt_date, a.start_time,
         a.duration_min, a.notes, client_id, status, str(uuid_lib.uuid4()), *audit_context("web", sess)]
    )
    appointment_id = int(appointment_id) if appointment_id is not None else None
    if appointment_id:
        replace_appointment_services(appointment_id, selected_services, service_label)
    rows = turso("SELECT a.*,m.name as master_name,m.color,m.initials FROM appointments a JOIN masters m ON a.master_id=m.id WHERE a.master_id=? AND a.appt_date=? AND a.start_time=? ORDER BY a.id DESC LIMIT 1",
                 [a.master_id, a.appt_date, a.start_time])
    if not rows:
        return {"ok": True, "master_id": a.master_id, "client_name": a.client_name, "service": service_label, "appt_date": a.appt_date, "start_time": a.start_time, "duration_min": a.duration_min, "notes": a.notes, "status": status, "service_ids": [int(row["id"]) for row in selected_services]}
    r = rows[0]
    return appointment_response(r)

@app.put("/api/appointments/{appt_id}")
def update_appointment(appt_id: int, a: AppointmentUpdate, token: str = Cookie(default=None)):
    sess = get_session(token)
    if not sess:
        raise HTTPException(401, "Не авторизовано")
    rows = turso("SELECT * FROM appointments WHERE id=?", [appt_id])
    if not rows:
        raise HTTPException(404, "Запис не знайдено")
    existing = rows[0]
    # Перевірка прав на редагування
    if sess['role'] == 'master' and sess['master_id']:
        perms = get_master_perms(sess['master_id'])
        if not perms['can_edit_others'] and int(existing['master_id']) != sess['master_id']:
            raise HTTPException(403, "Можна редагувати лише свої записи")
    elif sess['role'] not in ('admin', 'master'):
        raise HTTPException(403, "Недостатньо прав")
    data = dict(existing)
    update_data = a.dict(exclude_none=True)
    service_ids = update_data.pop("service_ids", None)
    for k, v in update_data.items():
        data[k] = v
    data["status"] = data.get("status") or "scheduled"
    if service_ids is not None or "service" in update_data:
        selected_services, service_label = resolve_services(service_ids or [], data.get("service", ""))
        data["service"] = service_label
    else:
        selected_services = appointment_service_rows(appt_id)
    check_appointment_conflicts(int(data["master_id"]), data["appt_date"], data["start_time"], int(data["duration_min"]), appt_id)
    turso_exec("UPDATE appointments SET client_name=?,service=?,appt_date=?,start_time=?,duration_min=?,notes=?,status=?,updated_at=datetime('now'),version=COALESCE(version,1)+1,last_mutation_id='',audit_source=?,audit_actor_role=?,audit_actor_profile_id=? WHERE id=?",
              [data["client_name"], data["service"], data["appt_date"], data["start_time"], data["duration_min"], data["notes"], data["status"], *audit_context("web", sess), appt_id])
    if service_ids is not None or "service" in update_data:
        replace_appointment_services(appt_id, [
            {"id": row.get("service_id"), "name": row.get("service_name"), "price_cents": row.get("price_cents"), "duration_min": row.get("duration_min")}
            for row in selected_services
        ], data["service"])
    rows2 = turso("SELECT a.*,m.name as master_name,m.color,m.initials FROM appointments a JOIN masters m ON a.master_id=m.id WHERE a.id=?", [appt_id])
    r = rows2[0]
    return appointment_response(r)

@app.delete("/api/appointments/{appt_id}")
def delete_appointment(appt_id: int, token: str = Cookie(default=None)):
    sess = get_session(token)
    if not sess:
        raise HTTPException(401, "Не авторизовано")
    rows = turso("SELECT * FROM appointments WHERE id=?", [appt_id])
    if not rows:
        raise HTTPException(404)
    existing = rows[0]
    if sess['role'] == 'master' and sess['master_id']:
        perms = get_master_perms(sess['master_id'])
        if not perms['can_edit_others'] and int(existing['master_id']) != sess['master_id']:
            raise HTTPException(403, "Можна видаляти лише свої записи")
    turso_exec(
        "UPDATE appointments SET deleted_at=datetime('now'),updated_at=datetime('now'),version=COALESCE(version,1)+1,last_mutation_id='',audit_source=?,audit_actor_role=?,audit_actor_profile_id=? WHERE id=? AND deleted_at IS NULL",
        [*audit_context("web", sess), appt_id],
    )
    return {"ok": True}

@app.get("/api/breaks")
def list_breaks(date: str = None):
    if date:
        rows = turso("SELECT * FROM breaks WHERE break_date=? AND deleted_at IS NULL", [date])
    else:
        rows = turso("SELECT * FROM breaks WHERE deleted_at IS NULL")
    return [{**r, 'id': int(r['id']), 'master_id': int(r['master_id'])} for r in rows]

@app.post("/api/breaks", status_code=201)
def create_break(b: BreakIn, token: str = Cookie(default=None)):
    sess = get_session(token)
    if not sess:
        raise HTTPException(401, "Не авторизовано")
    ensure_can_write_master(b.master_id, sess)
    check_break_conflicts(b.master_id, b.break_date, b.start_time, b.end_time)
    label = (b.label or "Зайнято").strip() or "Зайнято"
    break_uuid = str(uuid_lib.uuid4())
    turso_exec(
        "INSERT INTO breaks (master_id,break_date,start_time,end_time,label,uuid,updated_at,deleted_at,version,last_mutation_id) VALUES (?,?,?,?,?,?,datetime('now'),NULL,1,'')",
        [b.master_id, b.break_date, b.start_time, b.end_time, label, break_uuid],
    )
    rows = turso("SELECT * FROM breaks WHERE master_id=? AND break_date=? AND start_time=? ORDER BY id DESC LIMIT 1",
                 [b.master_id, b.break_date, b.start_time])
    if not rows:
        return {"ok": True, "master_id": b.master_id, "break_date": b.break_date, "start_time": b.start_time, "end_time": b.end_time, "label": label}
    r = rows[0]
    return {**r, 'id': int(r['id']), 'master_id': int(r['master_id'])}

@app.put("/api/breaks/{break_id}")
def update_break(break_id: int, b: BreakIn, token: str = Cookie(default=None)):
    sess = get_session(token)
    if not sess:
        raise HTTPException(401, "Не авторизовано")
    rows = turso("SELECT * FROM breaks WHERE id=?", [break_id])
    if not rows:
        raise HTTPException(404, "Блокування не знайдено")
    ensure_can_edit_master(int(rows[0]["master_id"]), sess)
    ensure_can_edit_master(b.master_id, sess)
    check_break_conflicts(b.master_id, b.break_date, b.start_time, b.end_time, break_id)
    label = (b.label or "Зайнято").strip() or "Зайнято"
    turso_exec("UPDATE breaks SET master_id=?,break_date=?,start_time=?,end_time=?,label=?,updated_at=datetime('now'),version=COALESCE(version,1)+1,last_mutation_id='' WHERE id=?",
               [b.master_id, b.break_date, b.start_time, b.end_time, label, break_id])
    rows2 = turso("SELECT * FROM breaks WHERE id=?", [break_id])
    r = rows2[0]
    return {**r, 'id': int(r['id']), 'master_id': int(r['master_id'])}

@app.delete("/api/breaks/{break_id}")
def delete_break(break_id: int, token: str = Cookie(default=None)):
    sess = get_session(token)
    if not sess:
        raise HTTPException(401, "Не авторизовано")
    rows = turso("SELECT * FROM breaks WHERE id=?", [break_id])
    if not rows:
        raise HTTPException(404, "Блокування не знайдено")
    ensure_can_edit_master(int(rows[0]["master_id"]), sess)
    turso_exec(
        "UPDATE breaks SET deleted_at=datetime('now'),updated_at=datetime('now'),version=COALESCE(version,1)+1,last_mutation_id='' WHERE id=?",
        [break_id],
    )
    return {"ok": True}

@app.get("/api/appointments/range")
def appointments_range(master_id: int, from_date: str = None, to_date: str = None, token: str = Cookie(default=None)):
    sess = get_session(token)
    if not sess:
        raise HTTPException(401, "Не авторизовано")
    # Перевірка чи може бачити цього майстра
    if sess['role'] == 'master' and sess['master_id']:
        perms = get_master_perms(sess['master_id'])
        if not perms['can_view_all'] and master_id != sess['master_id']:
            raise HTTPException(403, "Доступ заборонено")
    if from_date and to_date:
        rows = turso("SELECT a.*, m.name as master_name, m.color, m.initials FROM appointments a JOIN masters m ON a.master_id=m.id WHERE a.master_id=? AND a.appt_date>=? AND a.appt_date<=? AND a.deleted_at IS NULL ORDER BY a.appt_date, a.start_time", [master_id, from_date, to_date])
    else:
        rows = turso("SELECT a.*, m.name as master_name, m.color, m.initials FROM appointments a JOIN masters m ON a.master_id=m.id WHERE a.master_id=? AND a.deleted_at IS NULL ORDER BY a.appt_date, a.start_time", [master_id])
    return [appointment_response(r) for r in rows]

@app.get("/api/breaks/range")
def breaks_range(master_id: int, from_date: str = None, to_date: str = None):
    if from_date and to_date:
        rows = turso("SELECT * FROM breaks WHERE master_id=? AND break_date>=? AND break_date<=? AND deleted_at IS NULL", [master_id, from_date, to_date])
    else:
        rows = turso("SELECT * FROM breaks WHERE master_id=? AND deleted_at IS NULL", [master_id])
    return [{**r, 'id': int(r['id']), 'master_id': int(r['master_id'])} for r in rows]

# ─── CRM: CLIENTS ──────────────────────────────────────────────────────────────

@app.post("/api/clients", status_code=201)
def create_client(data: ClientCreate, token: str = Cookie(default=None)):
    sess = get_session(token)
    if not sess:
        raise HTTPException(401, "Не авторизовано")

    first_name = data.first_name.strip()
    if not first_name:
        raise HTTPException(400, "Вкажіть ім'я клієнта")

    phone = normalize_phone(data.phone)
    if phone:
        existing = turso("SELECT id FROM clients WHERE phone=? AND deleted_at IS NULL", [phone])
        if existing:
            raise HTTPException(409, "Клієнт з таким телефоном уже існує")

    client_uuid = str(uuid_lib.uuid4())
    client_id = turso_exec(
        """INSERT INTO clients
           (first_name,last_name,phone,birthday,notes,uuid,updated_at,version)
           VALUES (?,?,?,?,?,?,datetime('now'),1)""",
        [first_name, data.last_name.strip(), phone, data.birthday.strip(), data.notes.strip(), client_uuid]
    )
    rows = turso("SELECT * FROM clients WHERE uuid=? ORDER BY id DESC LIMIT 1", [client_uuid])
    if not rows and client_id is not None:
        rows = turso("SELECT * FROM clients WHERE id=?", [client_id])
    if not rows:
        raise HTTPException(500, "Не вдалося створити клієнта")

    client = rows[0]
    return {
        "id": int(client["id"]),
        "first_name": client.get("first_name", ""),
        "last_name": client.get("last_name", ""),
        "phone": client.get("phone", ""),
        "birthday": client.get("birthday", ""),
        "notes": client.get("notes", ""),
    }

@app.get("/api/clients")
def list_clients(token: str = Cookie(default=None)):
    sess = get_session(token)
    if not sess:
        raise HTTPException(401, "РќРµ Р°РІС‚РѕСЂРёР·РѕРІР°РЅРѕ")
    rows = turso("""
        SELECT c.id, c.first_name, c.last_name, c.phone,
               COUNT(a.id) as visits_count,
               MAX(a.appt_date) as last_visit
        FROM clients c
        LEFT JOIN appointments a ON a.client_id = c.id
        WHERE c.deleted_at IS NULL
        GROUP BY c.id, c.first_name, c.last_name, c.phone
        ORDER BY last_visit DESC
    """)
    return [{
        "id": int(r["id"]),
        "first_name": r.get("first_name", ""),
        "last_name": r.get("last_name", ""),
        "phone": r.get("phone", ""),
        "visits_count": int(r.get("visits_count") or 0),
        "last_visit": r.get("last_visit") or "",
    } for r in rows]

@app.get("/api/clients/search")
def search_clients(q: str = "", token: str = Cookie(default=None)):
    sess = get_session(token)
    if not sess:
        raise HTTPException(401, "Не авторизовано")
    if len(q.strip()) < 2:
        return []
    like = f"%{q.strip()}%"
    phone_digits = re.sub(r"\D", "", q)
    phone_like = f"%{phone_digits}%" if len(phone_digits) >= 2 else "__no_phone_match__"
    rows = turso(
        """SELECT * FROM clients
           WHERE deleted_at IS NULL AND (
              first_name LIKE ? OR last_name LIKE ? OR phone LIKE ?
              OR REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(phone,'+',''),'(',''),')',''),'-',''),' ','') LIKE ?)
           ORDER BY updated_at DESC, id DESC LIMIT 10""",
        [like, like, like, phone_like]
    )
    return [{
        "id": int(r["id"]),
        "first_name": r.get("first_name", ""),
        "last_name": r.get("last_name", ""),
        "phone": r.get("phone", ""),
        "birthday": r.get("birthday", ""),
        "notes": r.get("notes", ""),
    } for r in rows]

@app.get("/api/client/{client_id}")
def get_client(client_id: int, token: str = Cookie(default=None)):
    sess = get_session(token)
    if not sess:
        raise HTTPException(401, "Не авторизовано")
    rows = turso("SELECT * FROM clients WHERE id=?", [client_id])
    if not rows:
        raise HTTPException(404, "Клієнта не знайдено")
    r = rows[0]
    return {
        "id": int(r["id"]),
        "first_name": r.get("first_name", ""),
        "last_name": r.get("last_name", ""),
        "phone": r.get("phone", ""),
        "birthday": r.get("birthday", ""),
        "telegram_chat_id": r.get("telegram_chat_id", ""),
        "notes": r.get("notes", ""),
        "created_at": r.get("created_at", ""),
        "updated_at": r.get("updated_at", ""),
    }

@app.put("/api/client/{client_id}")
def update_client(client_id: int, data: ClientUpdate, token: str = Cookie(default=None)):
    sess = get_session(token)
    if not sess:
        raise HTTPException(401, "РќРµ Р°РІС‚РѕСЂРёР·РѕРІР°РЅРѕ")
    rows = turso("SELECT id FROM clients WHERE id=?", [client_id])
    if not rows:
        raise HTTPException(404, "РљР»С–С”РЅС‚Р° РЅРµ Р·РЅР°Р№РґРµРЅРѕ")
    turso_exec(
        "UPDATE clients SET first_name=?, last_name=?, phone=?, birthday=?, notes=?, updated_at=datetime('now'), version=COALESCE(version,1)+1,last_mutation_id='' WHERE id=?",
        [data.first_name, data.last_name, normalize_phone(data.phone), data.birthday, data.notes, client_id]
    )
    return {"ok": True, "id": client_id}

@app.get("/api/client/{client_id}/history")
def get_client_history(client_id: int, token: str = Cookie(default=None)):
    sess = get_session(token)
    if not sess:
        raise HTTPException(401, "Не авторизовано")
    rows = turso(
        "SELECT * FROM appointments WHERE client_id = ? AND deleted_at IS NULL ORDER BY appt_date DESC, start_time DESC",
        [client_id]
    )
    return [{
        **public_appointment(r),
        'id': int(r['id']),
        'master_id': int(r['master_id']),
        'duration_min': int(r['duration_min']),
    } for r in rows]

@app.get("/api/sync/bootstrap", response_model=SyncBootstrapResponse)
def sync_bootstrap(sess=Depends(require_auth)):
    master_id = sync_visible_master_id(sess)
    return {
        "server_time": server_time_value(),
        "masters": sync_masters(),
        "services": sync_services(),
        "clients": sync_clients(),
        "appointments": sync_appointments(master_id=master_id),
        "breaks": sync_breaks(master_id=master_id),
    }

@app.get("/api/sync/pull", response_model=SyncPullResponse)
def sync_pull(since: str, sess=Depends(require_auth), conflict_ids: str = ""):
    since_db = normalize_sync_since(since)
    master_id = sync_visible_master_id(sess)
    # DB timestamps are second-precision. Inclusive comparison safely replays
    # the boundary row rather than missing a mutation made in the same second.
    changed = "(updated_at >= ? OR deleted_at >= ?)"
    params = [since_db, since_db]
    where_changed = f"WHERE {changed}"
    # Include current versions of already-known conflicted appointments even
    # after their update has passed the incremental sync cursor.
    requested_ids = []
    if conflict_ids:
        if len(conflict_ids) > 399 or not re.fullmatch(r"[0-9]{1,18}(,[0-9]{1,18}){0,19}", conflict_ids):
            raise HTTPException(400, "Invalid conflict ids")
        requested_ids = list(dict.fromkeys(map(int, conflict_ids.split(","))))
        if any(item <= 0 for item in requested_ids):
            raise HTTPException(400, "Invalid conflict ids")
    appointment_filter = changed
    if requested_ids:
        slots = ",".join("?" for _ in requested_ids)
        appointment_filter = f"({changed} OR id IN ({slots}))"
    return {
        "server_time": server_time_value(),
        "changes": {
            "clients": sync_clients(where_changed, params),
            "appointments": sync_appointments(appointment_filter, params + requested_ids, master_id),
            "breaks": sync_breaks(changed, params, master_id),
            "services": sync_services(where_changed, params),
            "masters": sync_masters(where_changed, params),
        },
    }

def push_item_server_id(item: SyncPushItem):
    for value in (item.original_server_id, item.server_id, item.id):
        if value is not None and int(value) > 0:
            return int(value)
    return None

def push_local_key(item: SyncPushItem, fallback: str):
    if item.local_id:
        return item.local_id
    if item.server_id is not None:
        return str(item.server_id)
    if item.id is not None:
        return str(item.id)
    return fallback

def push_mutation_id(item: SyncPushItem) -> str:
    return (item.mutation_id or item.local_id or "").strip()

def check_push_base_version(existing: dict, item: SyncPushItem, entity_name: str):
    data = item.data or {}
    if "version" not in data or data.get("version") is None:
        return
    try:
        expected = int(data["version"] or 0)
    except (TypeError, ValueError):
        raise HTTPException(400, "Invalid base version")
    current = int(existing.get("version") or 0)
    if expected != current:
        raise HTTPException(409, f"{entity_name} змінено на іншому пристрої")

def pushed_server_version(table: str, server_id: int):
    if table not in ("appointments", "breaks", "clients") or not server_id:
        return None
    rows = turso(f"SELECT version FROM {table} WHERE id=?", [server_id])
    return int(rows[0].get("version") or 0) if rows else None

def ensure_push_client(data: Dict[str, Any], master_id: int):
    client_id = data.get("client_id")
    if client_id:
        rows = turso("SELECT id FROM clients WHERE id=?", [int(client_id)])
        if rows:
            return int(rows[0]["id"])
    phone = normalize_phone(data.get("phone") or "")
    client_name = (data.get("client_name") or "").strip()
    if phone:
        rows = turso("SELECT id FROM clients WHERE phone=?", [phone])
        if rows:
            return int(rows[0]["id"])
    if not client_name and not phone:
        return None
    name_parts = client_name.split(None, 1)
    first_name = name_parts[0] if name_parts else client_name
    last_name = name_parts[1] if len(name_parts) > 1 else ""
    series_ref = data.get("series_client_ref")
    if series_ref is not None:
        # This private reference is shared only by occurrences created together.
        # Scope it to the authorized appointment owner and hash it so the
        # client UUID distributed to other clients cannot be replayed as a key.
        if not isinstance(series_ref, str) or len(series_ref) != 36:
            raise HTTPException(400, "Некоректний ідентифікатор клієнта серії")
        try:
            reference = uuid_lib.UUID(series_ref)
        except ValueError:
            raise HTTPException(400, "Некоректний ідентифікатор клієнта серії") from None
        if reference.version != 4 or str(reference) != series_ref:
            raise HTTPException(400, "Некоректний ідентифікатор клієнта серії")
        identity = hashlib.sha256(f"salon-series-client:v1:{master_id}:{reference}".encode()).hexdigest()
        client_key = f"salon-series-client:{identity}"
        # Atomic lookup-or-insert guard: multiple accepted occurrences, or
        # simultaneous retries, must not create more than one client card.
        created = turso_exec(
            """INSERT INTO clients (first_name,last_name,phone,uuid,updated_at,version)
               SELECT ?,?,?,?,datetime('now'),1
               WHERE NOT EXISTS (SELECT 1 FROM clients WHERE uuid=?)
               RETURNING id""",
            [first_name or "Клієнт", last_name, phone, client_key, client_key],
            return_rows=True,
        )
        if created:
            return int(created[0]["id"])
        rows = turso("SELECT id FROM clients WHERE uuid=? AND deleted_at IS NULL", [client_key])
        if rows:
            return int(rows[0]["id"])
        raise HTTPException(409, "Картка клієнта цієї серії більше недоступна")
    cid = turso_exec(
        "INSERT INTO clients (first_name,last_name,phone,uuid,updated_at,version) VALUES (?,?,?,?,datetime('now'),1)",
        [first_name or "Клієнт", last_name, phone, str(uuid_lib.uuid4())],
    )
    return int(cid) if cid is not None else None

def push_update_client(item: SyncPushItem, sess: dict):
    server_id = push_item_server_id(item)
    if not server_id:
        raise HTTPException(400, "server_id is required for client update")
    rows = turso("SELECT * FROM clients WHERE id=?", [server_id])
    if not rows:
        raise HTTPException(404, "Client not found")
    mutation_id = push_mutation_id(item)
    if mutation_id and rows[0].get("last_mutation_id") == mutation_id:
        return server_id
    check_push_base_version(rows[0], item, "Клієнта")
    data = {**rows[0], **(item.data or {})}
    turso_exec(
        """UPDATE clients
           SET first_name=?,last_name=?,phone=?,birthday=?,notes=?,
               updated_at=datetime('now'),version=COALESCE(version,1)+1,last_mutation_id=?
           WHERE id=?""",
        [
            data.get("first_name") or "",
            data.get("last_name") or "",
            normalize_phone(data.get("phone") or ""),
            data.get("birthday") or "",
            data.get("notes") or "",
            mutation_id,
            server_id,
        ],
    )
    return server_id

def push_create_appointment(item: SyncPushItem, sess: dict):
    data = item.data or {}
    master_id = int(data.get("master_id") or sess.get("master_id") or 0)
    if not master_id:
        raise HTTPException(400, "master_id is required")
    ensure_can_write_master(master_id, sess)
    client_uuid = (data.get("uuid") or "").strip()
    if client_uuid:
        existing = turso("SELECT id, master_id FROM appointments WHERE uuid=? ORDER BY id LIMIT 1", [client_uuid])
        if existing:
            if int(existing[0]["master_id"]) != master_id:
                raise HTTPException(409, "UUID запису вже використовується")
            return int(existing[0]["id"])
    duration_min = int(data.get("duration_min") or 60)
    check_appointment_conflicts(master_id, data.get("appt_date"), data.get("start_time"), duration_min)
    selected_services, service_label = resolve_services(data.get("service_ids") or [], data.get("service") or "")
    client_id = ensure_push_client(data, master_id)
    uuid_value = client_uuid or str(uuid_lib.uuid4())
    inserted = turso_exec(
        """INSERT INTO appointments
           (master_id,client_name,phone,service,appt_date,start_time,duration_min,notes,client_id,status,uuid,
            updated_at,deleted_at,version,last_mutation_id,audit_source,audit_actor_role,audit_actor_profile_id)
           SELECT ?,?,?,?,?,?,?,?,?,?,?,datetime('now'),NULL,1,?,?,?,?
           WHERE NOT EXISTS (SELECT 1 FROM appointments WHERE uuid=?) RETURNING id""",
        [
            master_id,
            data.get("client_name") or "",
            normalize_phone(data.get("phone") or ""),
            service_label,
            data.get("appt_date"),
            data.get("start_time"),
            duration_min,
            data.get("notes") or "",
            client_id,
            data.get("status") or "scheduled",
            uuid_value,
            push_mutation_id(item),
            *audit_context("mobile", sess),
            uuid_value,
        ],
        return_rows=True,
    )
    if not inserted:
        # The SQL check also handles two concurrent retries of the same create.
        existing = turso("SELECT id, master_id FROM appointments WHERE uuid=? ORDER BY id LIMIT 1", [uuid_value])
        if not existing or int(existing[0]["master_id"]) != master_id:
            raise HTTPException(409, "UUID запису вже використовується")
        return int(existing[0]["id"])
    appointment_id = int(inserted[0]["id"])
    replace_appointment_services(appointment_id, selected_services, service_label)
    return appointment_id

def push_update_appointment(item: SyncPushItem, sess: dict):
    server_id = push_item_server_id(item)
    if not server_id:
        raise HTTPException(400, "server_id is required for appointment update")
    rows = turso("SELECT * FROM appointments WHERE id=?", [server_id])
    if not rows:
        raise HTTPException(404, "Appointment not found")
    existing = rows[0]
    ensure_can_edit_master(int(existing["master_id"]), sess)
    mutation_id = push_mutation_id(item)
    if mutation_id and existing.get("last_mutation_id") == mutation_id:
        return server_id
    check_push_base_version(existing, item, "Запис")
    data = {**existing, **(item.data or {})}
    master_id = int(data.get("master_id") or existing["master_id"])
    ensure_can_edit_master(master_id, sess)
    duration_min = int(data.get("duration_min") or existing.get("duration_min") or 60)
    check_appointment_conflicts(master_id, data.get("appt_date"), data.get("start_time"), duration_min, server_id)
    # A handset can edit immediately after its create is acknowledged but
    # before the next pull has supplied the server-side client ID. Preserve
    # this occurrence's own active series client for an unchanged identity;
    # never infer a client from its display name or override an explicit ID.
    existing_client_id = existing.get("client_id")
    if (
        data.get("client_id") is None
        and data.get("series_client_ref") is None
        and existing_client_id
        and (data.get("client_name") or "").strip() == (existing.get("client_name") or "").strip()
        and normalize_phone(data.get("phone") or "") == normalize_phone(existing.get("phone") or "")
    ):
        series_link = turso(
            "SELECT id FROM clients WHERE id=? AND deleted_at IS NULL AND uuid GLOB 'salon-series-client:*'",
            [int(existing_client_id)],
        )
        if series_link:
            data["client_id"] = int(series_link[0]["id"])
    client_id = ensure_push_client(data, master_id)
    has_service_update = "service_ids" in (item.data or {}) or "service" in (item.data or {})
    if has_service_update:
        selected_services, service_label = resolve_services(data.get("service_ids") or [], data.get("service") or "")
    else:
        selected_services = [{"id": row.get("service_id"), "name": row.get("service_name"), "price_cents": row.get("price_cents"), "duration_min": row.get("duration_min")} for row in appointment_service_rows(server_id)]
        service_label = existing.get("service") or ""
    updated = turso_exec(
        """UPDATE appointments
           SET master_id=?,client_name=?,phone=?,service=?,appt_date=?,start_time=?,duration_min=?,notes=?,client_id=?,status=?,
               updated_at=datetime('now'),deleted_at=NULL,version=COALESCE(version,1)+1,last_mutation_id=?,
               audit_source=?,audit_actor_role=?,audit_actor_profile_id=?
           WHERE id=? AND COALESCE(version,1)=? RETURNING id""",
        [
            master_id,
            data.get("client_name") or "",
            normalize_phone(data.get("phone") or ""),
            service_label,
            data.get("appt_date"),
            data.get("start_time"),
            duration_min,
            data.get("notes") or "",
            client_id,
            data.get("status") or "scheduled",
            mutation_id,
            *audit_context("mobile", sess),
            server_id,
            int(existing.get("version") or 1),
        ],
        return_rows=True,
    )
    if not updated:
        current = turso("SELECT master_id,last_mutation_id FROM appointments WHERE id=?", [server_id])
        if not current:
            raise HTTPException(404, "Appointment not found")
        ensure_can_edit_master(int(current[0]["master_id"]), sess)
        if mutation_id and current[0].get("last_mutation_id") == mutation_id:
            return server_id
        raise HTTPException(409, "Запис змінено на іншому пристрої")
    if has_service_update:
        replace_appointment_services(server_id, selected_services, service_label)
    return server_id

def push_delete_appointment(item: SyncPushItem, sess: dict):
    server_id = push_item_server_id(item)
    if not server_id:
        return None
    rows = turso("SELECT * FROM appointments WHERE id=?", [server_id])
    if not rows:
        return server_id
    ensure_can_edit_master(int(rows[0]["master_id"]), sess)
    mutation_id = push_mutation_id(item)
    if mutation_id and rows[0].get("last_mutation_id") == mutation_id:
        return server_id
    check_push_base_version(rows[0], item, "Запис")
    deleted = turso_exec(
        """UPDATE appointments SET deleted_at=datetime('now'),updated_at=datetime('now'),
               version=COALESCE(version,1)+1,last_mutation_id=?,
               audit_source=?,audit_actor_role=?,audit_actor_profile_id=?
           WHERE id=? AND deleted_at IS NULL AND COALESCE(version,1)=? RETURNING id""",
        [mutation_id, *audit_context("mobile", sess), server_id, int(rows[0].get("version") or 1)],
        return_rows=True,
    )
    if not deleted:
        current = turso("SELECT master_id,deleted_at FROM appointments WHERE id=?", [server_id])
        if current:
            ensure_can_edit_master(int(current[0]["master_id"]), sess)
            if not current[0]["deleted_at"]:
                raise HTTPException(409, "Запис змінено на іншому пристрої")
    return server_id

def push_create_break(item: SyncPushItem, sess: dict):
    data = item.data or {}
    master_id = int(data.get("master_id") or sess.get("master_id") or 0)
    if not master_id:
        raise HTTPException(400, "master_id is required")
    ensure_can_write_master(master_id, sess)
    client_uuid = (data.get("uuid") or "").strip()
    if client_uuid:
        existing = turso("SELECT id, master_id FROM breaks WHERE uuid=? ORDER BY id LIMIT 1", [client_uuid])
        if existing:
            if int(existing[0]["master_id"]) != master_id:
                raise HTTPException(409, "UUID блокування вже використовується")
            return int(existing[0]["id"])
    check_break_conflicts(master_id, data.get("break_date"), data.get("start_time"), data.get("end_time"))
    rid = turso_exec(
        """INSERT INTO breaks (master_id,break_date,start_time,end_time,label,uuid,updated_at,deleted_at,version,last_mutation_id)
           VALUES (?,?,?,?,?,?,datetime('now'),NULL,1,?)""",
        [
            master_id,
            data.get("break_date"),
            data.get("start_time"),
            data.get("end_time"),
            data.get("label") or "Зайнято",
            data.get("uuid") or str(uuid_lib.uuid4()),
            push_mutation_id(item),
        ],
    )
    return int(rid)

def push_update_break(item: SyncPushItem, sess: dict):
    server_id = push_item_server_id(item)
    if not server_id:
        raise HTTPException(400, "server_id is required for break update")
    rows = turso("SELECT * FROM breaks WHERE id=?", [server_id])
    if not rows:
        raise HTTPException(404, "Break not found")
    existing = rows[0]
    ensure_can_edit_master(int(existing["master_id"]), sess)
    mutation_id = push_mutation_id(item)
    if mutation_id and existing.get("last_mutation_id") == mutation_id:
        return server_id
    check_push_base_version(existing, item, "Блокування")
    data = {**existing, **(item.data or {})}
    master_id = int(data.get("master_id") or existing["master_id"])
    ensure_can_edit_master(master_id, sess)
    check_break_conflicts(master_id, data.get("break_date"), data.get("start_time"), data.get("end_time"), server_id)
    turso_exec(
        """UPDATE breaks
           SET master_id=?,break_date=?,start_time=?,end_time=?,label=?,updated_at=datetime('now'),deleted_at=NULL,
               version=COALESCE(version,1)+1,last_mutation_id=?
           WHERE id=?""",
        [
            master_id,
            data.get("break_date"),
            data.get("start_time"),
            data.get("end_time"),
            data.get("label") or "Зайнято",
            mutation_id,
            server_id,
        ],
    )
    return server_id

def push_delete_break(item: SyncPushItem, sess: dict):
    server_id = push_item_server_id(item)
    if not server_id:
        return None
    rows = turso("SELECT * FROM breaks WHERE id=?", [server_id])
    if not rows:
        return server_id
    ensure_can_edit_master(int(rows[0]["master_id"]), sess)
    mutation_id = push_mutation_id(item)
    if mutation_id and rows[0].get("last_mutation_id") == mutation_id:
        return server_id
    check_push_base_version(rows[0], item, "Блокування")
    turso_exec(
        "UPDATE breaks SET deleted_at=datetime('now'),updated_at=datetime('now'),version=COALESCE(version,1)+1,last_mutation_id=? WHERE id=?",
        [mutation_id, server_id],
    )
    return server_id

@app.post("/api/sync/push")
def sync_push(payload: SyncPushIn, sess=Depends(require_auth)):
    mappings = {"clients": [], "appointments": [], "breaks": []}
    errors = []
    for index, item in enumerate(payload.clients):
        action = (item.action or "").replace("pending_", "")
        local_id = push_local_key(item, f"client-{index}")
        try:
            if action == "update" or action == "update_client":
                server_id = push_update_client(item, sess)
            else:
                raise HTTPException(400, f"Unsupported client action: {item.action}")
            mappings["clients"].append({
                "local_id": local_id,
                "server_id": server_id,
                "server_version": pushed_server_version("clients", server_id),
                "action": "update",
            })
        except HTTPException as exc:
            errors.append({
                "type": "client",
                "index": index,
                "local_id": local_id,
                "action": action,
                "status_code": exc.status_code,
                "detail": exc.detail,
            })
    for index, item in enumerate(payload.appointments):
        action = (item.action or "").replace("pending_", "")
        local_id = push_local_key(item, f"appointment-{index}")
        try:
            if action == "create":
                server_id = push_create_appointment(item, sess)
            elif action == "update":
                server_id = push_update_appointment(item, sess)
            elif action == "delete":
                server_id = push_delete_appointment(item, sess)
            else:
                raise HTTPException(400, f"Unsupported appointment action: {item.action}")
            mappings["appointments"].append({
                "local_id": local_id,
                "server_id": server_id,
                "server_version": pushed_server_version("appointments", server_id),
                "action": action,
            })
        except HTTPException as exc:
            if exc.status_code == 409:
                try:
                    record_sync_conflict(turso_exec, push_item_server_id(item), action, sess)
                except Exception:
                    # A diagnostic failure must not alter the conflict response
                    # or prevent remaining offline mutations in the batch.
                    logging.getLogger(__name__).warning("Could not record an appointment sync conflict")
            errors.append({
                "type": "appointment",
                "index": index,
                "local_id": local_id,
                "action": action,
                "status_code": exc.status_code,
                "detail": exc.detail,
            })
    for index, item in enumerate(payload.breaks):
        action = (item.action or "").replace("pending_", "")
        local_id = push_local_key(item, f"break-{index}")
        try:
            if action == "create":
                server_id = push_create_break(item, sess)
            elif action == "update":
                server_id = push_update_break(item, sess)
            elif action == "delete":
                server_id = push_delete_break(item, sess)
            else:
                raise HTTPException(400, f"Unsupported break action: {item.action}")
            mappings["breaks"].append({
                "local_id": local_id,
                "server_id": server_id,
                "server_version": pushed_server_version("breaks", server_id),
                "action": action,
            })
        except HTTPException as exc:
            errors.append({
                "type": "break",
                "index": index,
                "local_id": local_id,
                "action": action,
                "status_code": exc.status_code,
                "detail": exc.detail,
            })
    return {
        "server_time": server_time_value(),
        "mappings": mappings,
        "errors": errors,
    }

@app.get("/api/services")
def list_services():
    rows = turso("SELECT * FROM services WHERE deleted_at IS NULL ORDER BY sort_order, id")
    return [{**r, 'id': int(r['id']), 'sort_order': int(r['sort_order'] or 0)} for r in rows]

@app.get("/api/server-time")
def server_time():
    return {
        "server_time": server_time_value(),
        "timezone": "Europe/Kyiv",
    }

SERVER_BACKUP_DIR = os.environ.get("SERVER_BACKUP_DIR", "backups")

def server_backup_payload():
    return {
        "created_at": server_time_value(),
        "tables": {
            "appointments": [public_appointment(row) for row in turso("SELECT * FROM appointments ORDER BY id")],
            "clients": turso("SELECT * FROM clients ORDER BY id"),
            "services": turso("SELECT * FROM services ORDER BY id"),
            "appointment_services": turso("SELECT * FROM appointment_services ORDER BY appointment_id, sort_order"),
            "breaks": turso("SELECT * FROM breaks ORDER BY id"),
            "masters": turso("SELECT * FROM masters ORDER BY id"),
            "settings": turso("SELECT key, value FROM settings ORDER BY key"),
        },
    }

@app.post("/api/admin/backup")
def create_admin_backup(sess=Depends(require_auth)):
    os.makedirs(SERVER_BACKUP_DIR, exist_ok=True)
    created_at = datetime.utcnow()
    filename = f"salon-board-backup-{created_at.strftime('%Y-%m-%dT%H-%M-%SZ')}.json"
    path = os.path.join(SERVER_BACKUP_DIR, filename)
    payload = server_backup_payload()
    with open(path, "w", encoding="utf-8") as f:
        json.dump(payload, f, ensure_ascii=False, indent=2)
    size = os.path.getsize(path)
    return {
        "ok": True,
        "created_at": payload["created_at"],
        "filename": filename,
        "size_bytes": size,
    }

@app.get("/api/admin/backups")
def list_admin_backups(sess=Depends(require_auth)):
    if not os.path.isdir(SERVER_BACKUP_DIR):
        return {"backups": [], "latest": None}
    backups = []
    for filename in os.listdir(SERVER_BACKUP_DIR):
        if not filename.endswith(".json"):
            continue
        path = os.path.join(SERVER_BACKUP_DIR, filename)
        stat = os.stat(path)
        backups.append({
            "filename": filename,
            "size_bytes": stat.st_size,
            "modified_at": datetime.utcfromtimestamp(stat.st_mtime).isoformat() + "Z",
        })
    backups.sort(key=lambda item: item["modified_at"], reverse=True)
    return {
        "backups": backups,
        "latest": backups[0] if backups else None,
    }

class ServiceIn(BaseModel):
    name: str
    sort_order: int = 0
    price_cents: Optional[int] = None
    duration_min: Optional[int] = None

@app.post("/api/services", status_code=201)
def create_service(s: ServiceIn, sess=Depends(require_service_manager)):
    name = s.name.strip()
    if not name:
        raise HTTPException(400, "Назва послуги не може бути порожньою")
    if turso("SELECT id FROM services WHERE name=? AND deleted_at IS NULL LIMIT 1", [name]):
        raise HTTPException(409, "Така послуга вже існує")
    rid = turso_exec(
        "INSERT INTO services (name,sort_order,price_cents,duration_min,uuid,updated_at,deleted_at,version) VALUES (?,?,?,?,?,datetime('now'),NULL,1)",
        [name, s.sort_order, s.price_cents, s.duration_min, str(uuid_lib.uuid4())],
    )
    return {"id": int(rid), "name": name, "sort_order": s.sort_order, "price_cents": s.price_cents, "duration_min": s.duration_min}

@app.put("/api/services/{svc_id}")
def update_service(svc_id: int, s: ServiceIn, sess=Depends(require_service_manager)):
    name = s.name.strip()
    if not name:
        raise HTTPException(400, "Назва послуги не може бути порожньою")
    if not turso("SELECT id FROM services WHERE id=? AND deleted_at IS NULL", [svc_id]):
        raise HTTPException(404, "Послугу не знайдено")
    duplicate = turso("SELECT id FROM services WHERE name=? AND id<>? AND deleted_at IS NULL LIMIT 1", [name, svc_id])
    if duplicate:
        raise HTTPException(409, "Така послуга вже існує")
    turso_exec("UPDATE services SET name=?,sort_order=?,price_cents=?,duration_min=?,updated_at=datetime('now'),version=COALESCE(version,1)+1 WHERE id=?", [name, s.sort_order, s.price_cents, s.duration_min, svc_id])
    return {"id": svc_id, "name": name, "sort_order": s.sort_order, "price_cents": s.price_cents, "duration_min": s.duration_min}

@app.delete("/api/services/{svc_id}")
def delete_service(svc_id: int, sess=Depends(require_service_manager)):
    if not turso("SELECT id FROM services WHERE id=? AND deleted_at IS NULL", [svc_id]):
        raise HTTPException(404, "Послугу не знайдено")
    turso_exec(
        "UPDATE services SET deleted_at=datetime('now'),updated_at=datetime('now'),version=COALESCE(version,1)+1 WHERE id=?",
        [svc_id],
    )
    return {"ok": True}

# ─── AUTH ──────────────────────────────────────────────────────────────────────

@app.post("/api/mobile/session")
def mobile_single_master_session(response: Response, token: str = Cookie(default=None)):
    """Open a master-scoped mobile session when the installation has one master.

    This intentionally removes the password prompt from the single-user APK.
    It never creates an administrator session and refuses to guess if the
    account has zero or multiple active masters.
    """
    masters = turso("SELECT id FROM masters WHERE deleted_at IS NULL ORDER BY id")
    if len(masters) != 1:
        raise HTTPException(503, "Автоматичний вхід доступний лише з одним активним майстром")

    master_id = int(masters[0]["id"])
    session = get_session(token)
    if not session or session.get("role") != "master" or session.get("master_id") != master_id:
        token = create_session("master", master_id)

    response.set_cookie(
        "token",
        token,
        httponly=False,
        samesite="lax" if DEMO_MODE else "none",
        max_age=86400 * 30,
        secure=not DEMO_MODE,
    )
    rows = turso("SELECT name FROM masters WHERE id=?", [master_id])
    return {
        "role": "master",
        "master_id": master_id,
        "name": rows[0]["name"] if rows else "Майстер",
    }

@app.post("/api/login")
def login(data: LoginIn, response: Response):
    pwd_admin = get_setting("pwd_admin")
    if data.password == pwd_admin:
        token = create_session("admin")
        response.set_cookie("token", token, httponly=False, samesite="lax" if DEMO_MODE else "none", max_age=86400*30, secure=not DEMO_MODE)
        return {"role": "admin", "master_id": None}
    # Перевірка паролю майстра
    if data.master_id:
        pwd_master = get_setting(f"pwd_master_{data.master_id}")
        if pwd_master and data.password == pwd_master:
            token = create_session("master", data.master_id)
            response.set_cookie("token", token, httponly=False, samesite="lax" if DEMO_MODE else "none", max_age=86400*30, secure=not DEMO_MODE)
            perms = get_master_perms(data.master_id)
            return {"role": "master", "master_id": data.master_id, "perms": perms}
    raise HTTPException(401, "Невірний пароль")

@app.post("/api/logout")
def logout(response: Response):
    response.delete_cookie("token")
    return {"ok": True}


@app.post("/api/internal/body-balance/daily-reminder")
def body_balance_daily_reminder():
    """Run the Telegram reminder; intended for the trusted Hermes scheduler."""
    from scripts.body_balance_daily import run_daily_reminder

    try:
        return run_daily_reminder(turso, turso_exec)
    except RuntimeError as exc:
        raise HTTPException(503, str(exc)) from exc

@app.get("/api/me")
def me(token: str = Cookie(default=None)):
    sess = get_session(token)
    if not sess:
        return {"role": "guest"}
    if sess['role'] == 'master' and sess['master_id']:
        perms = get_master_perms(sess['master_id'])
        # Отримати ім'я майстра
        rows = turso("SELECT name FROM masters WHERE id=?", [sess['master_id']])
        name = rows[0]['name'] if rows else ""
        return {**sess, 'perms': perms, 'name': name}
    return sess

@app.put("/api/settings/password")
def set_admin_password(data: dict, sess=Depends(require_admin)):
    pwd = data.get("password", "")
    if not pwd:
        raise HTTPException(400, "Пароль не може бути порожнім")
    turso_exec("INSERT OR REPLACE INTO settings (key,value) VALUES (?,?)", ["pwd_admin", pwd])
    return {"ok": True}

@app.get("/api/settings/passwords")
def get_passwords(sess=Depends(require_admin)):
    rows = turso("SELECT key, value FROM settings WHERE key LIKE 'pwd_%'")
    return {r["key"]: r["value"] for r in rows}

@app.delete("/api/clear-demo")
def clear_demo():
    turso_exec("DELETE FROM appointment_services")
    turso_exec("DELETE FROM appointments")
    turso_exec("DELETE FROM breaks")
    turso_exec("DELETE FROM sessions")
    return {"ok": True}

# ─── MANIFEST / ICON ───────────────────────────────────────────────────────────

import json as _json, base64 as _b64

MANIFEST = {
    "name": "Body Balance", "short_name": "Body Balance",
    "description": "Розклад косметологічного кабінету",
    "start_url": "/master", "display": "standalone",
    "background_color": "#121214", "theme_color": "#00C8B4",
    "orientation": "portrait",
    "icons": [
        {"src": "/api/icon", "sizes": "192x192", "type": "image/svg+xml"},
        {"src": "/api/icon", "sizes": "512x512", "type": "image/svg+xml", "purpose": "any maskable"}
    ]
}

@app.get("/manifest.json")
def manifest():
    from fastapi.responses import Response as FR
    return FR(content=_json.dumps(MANIFEST), media_type="application/manifest+json")

@app.get("/api/icon")
def get_icon():
    from fastapi.responses import Response as FR
    # Використовуємо іконку з оригінального файлу
    svg = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512"><rect width="512" height="512" rx="80" fill="#121214"/><text x="256" y="320" font-size="240" text-anchor="middle" fill="#00C8B4" font-family="Arial">B</text></svg>'
    return FR(content=svg, media_type="image/svg+xml", headers={"Cache-Control": "no-cache"})

# ─── PAGES ─────────────────────────────────────────────────────────────────────

@app.get("/login", response_class=HTMLResponse)
def login_page():
    demo_button = '<button class="demo-btn" onclick="demoLogin()">Увійти в демо</button><p class="demo-note">Лише на цьому локальному комп’ютері. У хмарній версії кнопки немає.</p>' if DEMO_MODE else ''
    return LOGIN_HTML.replace("{{DEMO_LOGIN}}", demo_button)

@app.get("/", response_class=HTMLResponse)
def index(token: str = Cookie(default=None)):
    sess = get_session(token)
    if not sess:
        return RedirectResponse("/login")
    if sess['role'] != 'admin':
        return RedirectResponse("/master")
    return ADMIN_HTML

_AUDIT_HEADERS = {"Cache-Control": "no-store, private", "Referrer-Policy": "no-referrer"}

@app.get("/api/admin/appointment-audit")
def appointment_audit_api(
    before_id: Optional[int] = Query(default=None, gt=0),
    limit: int = Query(default=50, ge=1, le=100),
    sess=Depends(require_admin),
):
    return JSONResponse(get_audit_page(turso, before_id, limit), headers=_AUDIT_HEADERS)

@app.get("/admin/appointment-audit", response_class=HTMLResponse)
def appointment_audit_page(
    before_id: Optional[int] = Query(default=None, gt=0),
    sess=Depends(require_admin),
):
    return HTMLResponse(render_audit_page(get_audit_page(turso, before_id, 50)), headers=_AUDIT_HEADERS)

@app.get("/master", response_class=HTMLResponse)
def master_page(token: str = Cookie(default=None)):
    sess = get_session(token)
    if not sess:
        return RedirectResponse("/login")
    # Keep the master schedule focused, while making the staffed weighing flow
    # available without granting access to the admin configuration screens.
    body_shortcut = '''<a class="body-station-shortcut" href="/body">⚖️ Вимірювання</a>
    <style>.body-station-shortcut{position:fixed;right:18px;bottom:18px;z-index:70;padding:11px 15px;border-radius:999px;background:#00C8B4;color:#121214;text-decoration:none;font:700 13px Inter,system-ui,sans-serif;box-shadow:0 5px 18px rgba(0,200,180,.35)}.body-station-shortcut:hover{filter:brightness(1.08)}@media(max-width:640px){.body-station-shortcut{bottom:72px;right:14px}}</style>'''
    return HTMLResponse(MASTER_HTML.replace("</body>", body_shortcut + "</body>"))


LOGIN_HTML = """<!DOCTYPE html>
<html lang="uk">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Body Balance — Вхід</title>
<link href="https://fonts.googleapis.com/css2?family=Montserrat:wght@500;600;700;800&family=Inter:wght@400;500;600&display=swap" rel="stylesheet">
<style>
*{box-sizing:border-box;margin:0;padding:0}
body{font-family:'Inter',sans-serif;background:#121214;color:#E4E4E7;min-height:100vh;display:flex;align-items:center;justify-content:center}
.card{background:#1E1E22;border:1px solid #2E2E36;border-radius:16px;padding:36px 32px;width:100%;max-width:380px;box-shadow:0 8px 32px rgba(0,0,0,.5)}
.logo{text-align:center;margin-bottom:28px;font-family:'Montserrat',sans-serif;font-size:22px;font-weight:800;color:#00C8B4}
h2{font-family:'Montserrat',sans-serif;font-size:18px;font-weight:700;margin-bottom:20px;color:#E4E4E7;text-align:center}
.role-tabs{display:flex;gap:6px;margin-bottom:20px;background:#121214;border-radius:10px;padding:4px}
.role-tab{flex:1;padding:8px;text-align:center;border-radius:7px;cursor:pointer;font-size:12px;font-weight:600;color:#71717A;font-family:'Montserrat',sans-serif;transition:all .15s}
.role-tab.active{background:#1E1E22;color:#00C8B4;box-shadow:0 1px 4px rgba(0,0,0,.4)}
.field{margin-bottom:14px}
.field label{display:block;font-size:12px;font-weight:600;color:#A1A1AA;margin-bottom:5px;text-transform:uppercase;font-family:'Montserrat',sans-serif}
.field select,.field input{width:100%;padding:10px 12px;background:#121214;border:1px solid #2E2E36;border-radius:8px;color:#E4E4E7;font-family:'Inter',sans-serif;font-size:14px;outline:none;transition:border-color .15s}
.field select:focus,.field input:focus{border-color:#00C8B4}
.btn{width:100%;padding:12px;background:#00C8B4;color:#121214;border:none;border-radius:8px;font-family:'Montserrat',sans-serif;font-size:14px;font-weight:700;cursor:pointer;transition:opacity .15s;margin-top:4px}
.btn:hover{opacity:.88}
.demo-btn{width:100%;padding:10px;background:transparent;color:#00C8B4;border:1px solid #00C8B4;border-radius:8px;font-family:'Montserrat',sans-serif;font-size:13px;font-weight:700;cursor:pointer;margin-top:10px}.demo-note{font-size:11px;line-height:1.35;color:#71717A;text-align:center;margin-top:7px}
.err{color:#F87171;font-size:12px;margin-top:10px;text-align:center;min-height:18px}
.master-field{display:none}
</style>
</head>
<body>
<div class="card">
  <div class="logo">Body Balance</div>
  <h2>Вхід у систему</h2>
  <div class="role-tabs">
    <div class="role-tab active" onclick="setRole('admin')">Адмін</div>
    <div class="role-tab" onclick="setRole('master')">Майстер</div>
  </div>
  <div class="master-field field" id="masterField">
    <label>Оберіть майстра</label>
    <select id="masterSelect"></select>
  </div>
  <div class="field">
    <label>Пароль</label>
    <input type="password" id="pwd" placeholder="Введіть пароль" onkeydown="if(event.key==='Enter')doLogin()">
  </div>
  <button class="btn" onclick="doLogin()">Увійти</button>
  {{DEMO_LOGIN}}
  <div class="err" id="errMsg"></div>
</div>
<script>
let currentRole='admin';
async function init(){
  const res=await fetch('/api/masters');
  const masters=await res.json();
  const sel=document.getElementById('masterSelect');
  sel.innerHTML=masters.map(m=>`<option value="${m.id}">${m.name}</option>`).join('');
}
function setRole(role){
  currentRole=role;
  document.querySelectorAll('.role-tab').forEach((t,i)=>{t.classList.toggle('active',['admin','master'][i]===role);});
  document.getElementById('masterField').style.display=role==='master'?'block':'none';
}
async function doLogin(){
  const pwd=document.getElementById('pwd').value;
  const masterId=currentRole==='master'?parseInt(document.getElementById('masterSelect').value):null;
  const err=document.getElementById('errMsg');
  err.textContent='';
  try{
    const res=await fetch('/api/login',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({password:pwd,master_id:masterId})});
    if(res.ok){
      const data=await res.json();
      window.location.href=data.role==='admin'?'/':'/master';
    }else{
      const data=await res.json();
      err.textContent=data.detail||'Невірний пароль';
    }
  }catch(e){err.textContent="Помилка з'єднання";}
}
function demoLogin(){currentRole='admin';document.getElementById('pwd').value='admin123';doLogin();}
init();
</script>
</body>
</html>"""


ADMIN_HTML = """<!DOCTYPE html>
<html lang="uk">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Body Balance — Адмін</title>
<link href="https://fonts.googleapis.com/css2?family=Montserrat:wght@500;600;700;800&family=Inter:wght@400;500;600&display=swap" rel="stylesheet">
<style>
*{box-sizing:border-box;margin:0;padding:0}
:root{--bg:#121214;--surface:#1E1E22;--surface2:#222227;--border:#2E2E36;--text:#E4E4E7;--muted:#A1A1AA;--hint:#71717A;--accent:#00C8B4;--accent-light:rgba(0,200,180,.15);--danger:#F87171;--danger-light:rgba(248,113,113,.12);--radius:12px;--radius-sm:8px;--font:'Inter',sans-serif;--font-head:'Montserrat',sans-serif}
html,body{min-height:100vh;font-family:var(--font);background:var(--bg);color:var(--text);font-size:14px}
.topbar{display:flex;align-items:center;gap:16px;padding:0 24px;height:64px;background:var(--surface);border-bottom:1px solid var(--border)}
.topbar-logo{font-family:var(--font-head);font-size:18px;font-weight:800;color:var(--accent)}
.spacer{flex:1}
.role-badge{font-size:11px;font-weight:700;font-family:var(--font-head);background:var(--accent-light);color:var(--accent);padding:3px 10px;border-radius:20px;border:1px solid rgba(0,200,180,.3)}
.logout-btn{background:var(--danger-light);border:1px solid rgba(248,113,113,.3);border-radius:7px;padding:5px 12px;color:var(--danger);font-family:var(--font-head);font-size:12px;font-weight:600;cursor:pointer}
.body-link{color:var(--accent);text-decoration:none;border:1px solid rgba(0,200,180,.35);border-radius:7px;padding:5px 12px;font-family:var(--font-head);font-size:12px;font-weight:600}
.main{max-width:860px;margin:0 auto;padding:32px 20px}
h1{font-family:var(--font-head);font-size:22px;font-weight:800;margin-bottom:6px}
.subtitle{color:var(--muted);font-size:14px;margin-bottom:32px}
.tabs{display:flex;gap:4px;margin-bottom:24px;background:var(--surface);border:1px solid var(--border);border-radius:10px;padding:4px}
.tab{flex:1;padding:8px;text-align:center;border-radius:7px;cursor:pointer;font-size:13px;font-weight:600;color:var(--hint);font-family:var(--font-head);transition:all .15s}
.tab.active{background:var(--surface2);color:var(--accent)}
.tab-content{display:none}.tab-content.active{display:block}
.card{background:var(--surface);border:1px solid var(--border);border-radius:var(--radius);padding:24px;margin-bottom:20px}
.card-title{font-family:var(--font-head);font-size:15px;font-weight:700;margin-bottom:16px}
.master-row{display:flex;align-items:center;gap:10px;padding:12px 0;border-bottom:1px solid var(--border)}
.master-row:last-child{border-bottom:none}
.av{width:36px;height:36px;border-radius:50%;display:flex;align-items:center;justify-content:center;font-size:12px;font-weight:700;flex-shrink:0}
.master-info{flex:1}
.master-name{font-size:14px;font-weight:600}
.master-meta{font-size:12px;color:var(--muted);margin-top:2px}
.badge{display:inline-block;font-size:10px;font-weight:700;padding:2px 8px;border-radius:20px;font-family:var(--font-head)}
.badge-tpl{background:var(--accent-light);color:var(--accent);border:1px solid rgba(0,200,180,.25)}
.badge-nopwd{background:var(--danger-light);color:var(--danger);border:1px solid rgba(248,113,113,.2)}
.badge-haspwd{background:rgba(52,211,153,.12);color:#34D399;border:1px solid rgba(52,211,153,.2)}
.btn-sm{background:var(--surface2);border:1px solid var(--border);border-radius:6px;padding:5px 12px;color:var(--muted);font-family:var(--font-head);font-size:12px;cursor:pointer;transition:all .15s}
.btn-sm:hover{color:var(--text);border-color:var(--accent)}
.btn-del{background:var(--danger-light);border:1px solid rgba(248,113,113,.2);border-radius:6px;padding:5px 10px;color:var(--danger);font-family:var(--font-head);font-size:12px;cursor:pointer}
.add-btn{width:100%;margin-top:12px;padding:10px;background:transparent;border:1px dashed rgba(0,200,180,.4);border-radius:var(--radius-sm);color:var(--accent);font-family:var(--font-head);font-size:13px;font-weight:600;cursor:pointer}
.add-btn:hover{background:var(--accent-light)}
.tpl-row{display:flex;align-items:center;gap:10px;padding:10px 0;border-bottom:1px solid var(--border)}
.tpl-row:last-child{border-bottom:none}
.tpl-name{flex:1;font-size:14px;font-weight:500}
.tpl-perms{display:flex;gap:6px;flex-wrap:wrap}
.perm-tag{font-size:10px;font-weight:600;padding:2px 7px;border-radius:12px;font-family:var(--font-head)}
.perm-yes{background:rgba(52,211,153,.12);color:#34D399;border:1px solid rgba(52,211,153,.2)}
.perm-no{background:var(--surface2);color:var(--hint);border:1px solid var(--border)}
.overlay{position:fixed;inset:0;background:rgba(0,0,0,.5);display:flex;align-items:center;justify-content:center;z-index:100;padding:16px}
.overlay.hidden{display:none}
.modal{background:var(--surface);border-radius:var(--radius);padding:24px;width:100%;max-width:420px;border:1px solid var(--border)}
.modal h2{font-family:var(--font-head);font-size:16px;font-weight:700;margin-bottom:16px}
.form-row{margin-bottom:12px}
.form-row label{display:block;font-size:11px;font-weight:600;color:var(--muted);margin-bottom:4px;font-family:var(--font-head);text-transform:uppercase}
.form-row input,.form-row select{width:100%;padding:9px 11px;border:1px solid var(--border);border-radius:var(--radius-sm);font-family:var(--font);font-size:13px;background:var(--bg);color:var(--text);outline:none}
.form-row input:focus,.form-row select:focus{border-color:var(--accent)}
.check-row{display:flex;align-items:center;gap:8px;padding:6px 0}
.check-row input[type=checkbox]{width:16px;height:16px;accent-color:var(--accent);cursor:pointer}
.check-row label{font-size:13px;color:var(--text);cursor:pointer}
.modal-footer{display:flex;gap:8px;margin-top:16px;justify-content:flex-end}
.btn{padding:8px 16px;border-radius:var(--radius-sm);cursor:pointer;font-family:var(--font-head);font-size:13px;font-weight:600;border:1px solid var(--border);background:var(--surface);color:var(--text)}
.btn-primary{background:var(--accent);color:#121214;border-color:var(--accent)}
.btn-danger-sm{background:var(--danger-light);color:var(--danger);border:1px solid rgba(248,113,113,.3);padding:8px 16px;border-radius:var(--radius-sm);cursor:pointer;font-family:var(--font-head);font-size:13px;font-weight:600}
.colors{display:flex;gap:6px;flex-wrap:wrap;margin-top:6px}
.color-dot{width:26px;height:26px;border-radius:50%;cursor:pointer;border:3px solid transparent}
.color-dot.selected{border-color:#fff}
.pwd-row{display:flex;align-items:center;gap:10px;margin-bottom:10px}
.pwd-row label{font-size:12px;font-weight:600;color:var(--muted);font-family:var(--font-head);min-width:120px;text-transform:uppercase}
.pwd-row input{flex:1;padding:8px 10px;background:var(--bg);border:1px solid var(--border);border-radius:var(--radius-sm);color:var(--text);font-family:var(--font);font-size:13px;outline:none}
.pwd-row input:focus{border-color:var(--accent)}
.save-btn{padding:9px 20px;background:var(--accent);color:#121214;border:none;border-radius:var(--radius-sm);font-family:var(--font-head);font-size:13px;font-weight:700;cursor:pointer}
.toast{position:fixed;bottom:20px;left:50%;transform:translateX(-50%);background:#1A1916;color:#fff;padding:10px 20px;border-radius:20px;font-size:13px;opacity:0;transition:opacity .2s;pointer-events:none;z-index:200}
.toast.show{opacity:1}
.hidden{display:none!important}
.svc-row{display:flex;align-items:center;gap:8px;padding:7px 0;border-bottom:1px solid var(--border)}
.svc-row:last-child{border-bottom:none}
.svc-name{flex:1;font-size:13px}
.link-wrap{padding:12px;background:var(--accent-light);border-radius:var(--radius-sm);border:1px solid rgba(0,200,180,.2);margin-bottom:12px;display:flex;align-items:center;gap:10px}
.link-url{font-size:13px;color:var(--accent);font-family:var(--font-head);flex:1;word-break:break-all}
.copy-btn{font-size:11px;padding:5px 10px;background:var(--accent);color:#121214;border:none;border-radius:4px;cursor:pointer;font-weight:700;white-space:nowrap}
.body-hub{display:flex;align-items:center;justify-content:space-between;gap:18px;margin:0 0 24px;padding:17px 18px;border:1px solid rgba(0,200,180,.35);border-radius:12px;background:linear-gradient(110deg,rgba(0,200,180,.15),rgba(127,119,221,.10))}.body-hub h2{font-family:var(--font-head);font-size:15px;margin:0 0 5px}.body-hub p{font-size:12px;color:var(--muted);margin:0}.body-count{display:inline-flex;align-items:center;justify-content:center;min-width:25px;height:25px;border-radius:99px;background:var(--accent);color:#121214;font-size:12px;font-weight:800;margin-left:5px}.body-open{display:inline-block;text-decoration:none;background:var(--accent);color:#121214;padding:9px 12px;border-radius:8px;font-family:var(--font-head);font-size:12px;font-weight:800;white-space:nowrap}@media(max-width:540px){.body-hub{align-items:flex-start;flex-direction:column}.body-open{width:100%;text-align:center}}
</style>
</head>
<body>
<div class="topbar">
  <span class="topbar-logo">Body Balance</span>
  <div class="spacer"></div>
  <a class="body-link" href="/admin/appointment-audit">Журнал записів</a>
  <a class="body-link" href="/body">Вимірювання</a>
  <span class="role-badge">Адмін</span>
  <button class="logout-btn" onclick="doLogout()">Вийти</button>
</div>
<div class="main">
  <h1>Панель адміністратора</h1>
  <p class="subtitle">Управління майстрами, ролями та налаштуваннями</p>
  <section class="body-hub">
    <div><h2>⚖️ Вимірювання складу тіла <span id="bodyPending" class="body-count" style="display:none"></span></h2><p id="bodyStatus">Салонна станція та особисті Withings-клієнтів — з підтвердженням працівником.</p></div>
    <a class="body-open" href="/body">Відкрити станцію →</a>
  </section>
  <div class="tabs">
    <div class="tab active" onclick="switchTab('masters')">Майстри</div>
    <div class="tab" onclick="switchTab('roles')">Шаблони ролей</div>
    <div class="tab" onclick="switchTab('services')">Послуги</div>
    <div class="tab" onclick="switchTab('settings')">Налаштування</div>
  </div>

  <!-- MASTERS TAB -->
  <div class="tab-content active" id="tab-masters">
    <div class="card">
      <div class="card-title">&#128279; Посилання для майстра</div>
      <div class="link-wrap">
        <span class="link-url" id="masterLinkUrl"></span>
        <button class="copy-btn" onclick="copyLink()">Копіювати</button>
      </div>
      <p style="font-size:12px;color:var(--hint)">Надішліть це посилання майстру — без паролю, просто відкрити.</p>
    </div>
    <div class="card">
      <div class="card-title">&#128101; Майстри</div>
      <div id="masterList"></div>
      <button class="add-btn" onclick="openAddMaster()">+ Додати майстра</button>
    </div>
  </div>

  <!-- ROLES TAB -->
  <div class="tab-content" id="tab-roles">
    <div class="card">
      <div class="card-title">&#128274; Шаблони ролей</div>
      <p style="font-size:13px;color:var(--muted);margin-bottom:16px">Шаблон визначає що може робити майстер. Призначається кожному майстру індивідуально.</p>
      <div id="templateList"></div>
      <button class="add-btn" onclick="openAddTemplate()">+ Новий шаблон</button>
    </div>
  </div>

  <!-- SERVICES TAB -->
  <div class="tab-content" id="tab-services">
    <div class="card">
      <div class="card-title">&#128137; Послуги</div>
      <div id="serviceList" style="margin-bottom:10px"></div>
      <div style="display:flex;gap:8px">
        <input id="newSvcName" type="text" placeholder="Назва нової послуги..." style="flex:1;padding:8px 10px;background:var(--bg);border:1px solid var(--border);border-radius:var(--radius-sm);color:var(--text);font-family:var(--font);font-size:13px;outline:none">
        <button onclick="addService()" style="padding:8px 16px;background:var(--accent);color:#121214;border:none;border-radius:var(--radius-sm);font-family:var(--font-head);font-size:13px;font-weight:700;cursor:pointer">+</button>
      </div>
    </div>
  </div>

  <!-- SETTINGS TAB -->
  <div class="tab-content" id="tab-settings">
    <div class="card">
      <div class="card-title">&#128273; Пароль адміна</div>
      <div class="pwd-row"><label>Адмін</label><input id="pwdAdmin" type="text" placeholder="Новий пароль..."></div>
      <button class="save-btn" onclick="saveAdminPwd()">Зберегти пароль</button>
    </div>
  </div>
</div>

<!-- MASTER MODAL -->
<div class="overlay hidden" id="masterModal">
<div class="modal">
  <h2 id="masterModalTitle">Новий майстер</h2>
  <div class="form-row"><label>Повне ім'я</label><input id="mName" type="text" placeholder="Ім'я Прізвище"></div>
  <div class="form-row"><label>Ініціали (2 літери)</label><input id="mInitials" type="text" maxlength="2" placeholder="ІП"></div>
  <div class="form-row"><label>Колір</label><div class="colors" id="colorPicker"></div></div>
  <div class="form-row"><label>Шаблон ролі</label><select id="mTemplate"></select></div>
  <div class="form-row"><label>Пароль для входу</label><input id="mPassword" type="text" placeholder="Залиште порожнім щоб не змінювати"></div>
  <div class="modal-footer">
    <button class="btn-danger-sm hidden" id="mDelBtn" onclick="deleteMaster()">Видалити</button>
    <button class="btn" onclick="closeMasterModal()">Скасувати</button>
    <button class="btn btn-primary" onclick="saveMaster()">Зберегти</button>
  </div>
</div>
</div>

<!-- TEMPLATE MODAL -->
<div class="overlay hidden" id="templateModal">
<div class="modal">
  <h2 id="tplModalTitle">Новий шаблон</h2>
  <div class="form-row"><label>Назва шаблону</label><input id="tplName" type="text" placeholder="Наприклад: Майстер-старший"></div>
  <p style="font-size:12px;color:var(--muted);margin-bottom:8px;margin-top:4px">Права шаблону:</p>
  <div class="check-row"><input type="checkbox" id="tplViewAll"><label for="tplViewAll">Бачити розклад всіх майстрів</label></div>
  <div class="check-row"><input type="checkbox" id="tplAddAny"><label for="tplAddAny">Додавати клієнтів будь-якому майстру</label></div>
  <div class="check-row"><input type="checkbox" id="tplEditOthers"><label for="tplEditOthers">Редагувати та видаляти чужі записи</label></div>
  <div class="modal-footer">
    <button class="btn-danger-sm hidden" id="tplDelBtn" onclick="deleteTemplate()">Видалити</button>
    <button class="btn" onclick="closeTemplateModal()">Скасувати</button>
    <button class="btn btn-primary" onclick="saveTemplate()">Зберегти</button>
  </div>
</div>
</div>

<div class="toast" id="toast"></div>

<script>
const COLORS=['#00C8B4','#7F77DD','#1D9E75','#BA7517','#D85A30','#378ADD','#D4537E','#F59E0B'];
let masters=[],templates=[],services=[],editingMasterId=null,editingTplId=null,selectedColor=COLORS[0];

function pal(hex){const m={'#00C8B4':{bg:'rgba(0,200,180,.15)',text:'#00C8B4'},'#7F77DD':{bg:'rgba(110,68,255,.15)',text:'#A78BFA'},'#1D9E75':{bg:'rgba(52,211,153,.12)',text:'#34D399'},'#BA7517':{bg:'rgba(251,191,36,.12)',text:'#FCD34D'},'#D85A30':{bg:'rgba(248,113,113,.12)',text:'#FCA5A5'},'#378ADD':{bg:'rgba(96,165,250,.12)',text:'#93C5FD'},'#D4537E':{bg:'rgba(244,114,182,.12)',text:'#F9A8D4'},'#F59E0B':{bg:'rgba(245,158,11,.12)',text:'#FCD34D'}};return m[hex]||{bg:'rgba(255,255,255,.07)',text:'#E4E4E7'};}

function switchTab(name){
  document.querySelectorAll('.tab').forEach((t,i)=>t.classList.toggle('active',['masters','roles','services','settings'][i]===name));
  document.querySelectorAll('.tab-content').forEach(c=>c.classList.remove('active'));
  document.getElementById('tab-'+name).classList.add('active');
}

async function init(){
  document.getElementById('masterLinkUrl').textContent=window.location.origin+'/master';
  await loadTemplates();
  await loadMasters();
  await loadServices();
  loadBodySummary();
  try{const p=await fetch('/api/settings/passwords').then(r=>r.json());document.getElementById('pwdAdmin').value=p.pwd_admin||'';}catch(e){}
}

async function loadBodySummary(){
  try{const data=await fetch('/api/body/dashboard').then(r=>r.json());const badge=document.getElementById('bodyPending');if(data.pending?.length){badge.style.display='inline-flex';badge.textContent=data.pending.length;}document.getElementById('bodyStatus').textContent=data.active_session?'Відкрита сесія: очікується вимір із ваг.':'Салонна станція та особисті Withings-клієнтів — з підтвердженням працівником.';}catch(e){document.getElementById('bodyStatus').textContent='Модуль вимірювань готовий до підключення.';}
}

async function loadTemplates(){
  templates=await fetch('/api/role-templates').then(r=>r.json());
  renderTemplates();
  // Оновити select у модалці майстра
  const sel=document.getElementById('mTemplate');
  if(sel) sel.innerHTML=templates.map(t=>`<option value="${t.id}">${t.name}</option>`).join('');
}

function renderTemplates(){
  const el=document.getElementById('templateList');
  if(!templates.length){el.innerHTML='<p style="color:var(--hint);font-size:13px">Немає шаблонів</p>';return;}
  el.innerHTML=templates.map(t=>{
    const perms=[
      `<span class="perm-tag ${t.can_view_all?'perm-yes':'perm-no'}">Бачить всіх</span>`,
      `<span class="perm-tag ${t.can_add_any?'perm-yes':'perm-no'}">Додає будь-кому</span>`,
      `<span class="perm-tag ${t.can_edit_others?'perm-yes':'perm-no'}">Редагує чужих</span>`,
    ].join('');
    return `<div class="tpl-row"><div style="flex:1"><div class="tpl-name">${t.name}</div><div class="tpl-perms" style="margin-top:4px">${perms}</div></div><button class="btn-sm" onclick="openEditTemplate(${t.id})">&#9999;&#65039;</button></div>`;
  }).join('');
}

async function loadMasters(){
  masters=await fetch('/api/masters').then(r=>r.json());
  const el=document.getElementById('masterList');
  if(!masters.length){el.innerHTML='<p style="color:var(--hint);font-size:13px;padding:8px 0">Майстрів ще немає</p>';return;}
  el.innerHTML=masters.map(m=>{
    const p=pal(m.color);
    const pwdBadge=m.has_password?'<span class="badge badge-haspwd">&#128274; пароль</span>':'<span class="badge badge-nopwd">&#128275; без паролю</span>';
    return `<div class="master-row"><div class="av" style="background:${p.bg};color:${p.text}">${m.initials}</div><div class="master-info"><div class="master-name">${m.name}</div><div class="master-meta"><span class="badge badge-tpl">${m.template_name}</span> ${pwdBadge}</div></div><button class="btn-sm" onclick="openEditMaster(${m.id})">&#9999;&#65039;</button></div>`;
  }).join('');
}

function openAddMaster(){editingMasterId=null;selectedColor=COLORS[0];document.getElementById('masterModalTitle').textContent='Новий майстер';document.getElementById('mDelBtn').classList.add('hidden');document.getElementById('mName').value='';document.getElementById('mInitials').value='';document.getElementById('mPassword').value='';renderColors();document.getElementById('masterModal').classList.remove('hidden');}
function openEditMaster(id){const m=masters.find(x=>x.id==id);if(!m)return;editingMasterId=id;selectedColor=m.color;document.getElementById('masterModalTitle').textContent='Редагувати майстра';document.getElementById('mDelBtn').classList.remove('hidden');document.getElementById('mName').value=m.name;document.getElementById('mInitials').value=m.initials;document.getElementById('mPassword').value='';const tpl=templates.find(t=>t.name===m.template_name);if(tpl)document.getElementById('mTemplate').value=tpl.id;renderColors();document.getElementById('masterModal').classList.remove('hidden');}
function renderColors(){document.getElementById('colorPicker').innerHTML=COLORS.map(c=>`<div class="color-dot${c===selectedColor?' selected':''}" style="background:${c}" onclick="selColor('${c}')"></div>`).join('');}
function selColor(c){selectedColor=c;renderColors();}
function closeMasterModal(){document.getElementById('masterModal').classList.add('hidden');}
function autoInit(n){const w=n.trim().split(/\\s+/);return w.length>=2?(w[0][0]+w[1][0]).toUpperCase():n.slice(0,2).toUpperCase();}
document.addEventListener('DOMContentLoaded',()=>{const el=document.getElementById('mName');if(el)el.addEventListener('input',function(){const a=autoInit(this.value);if(a)document.getElementById('mInitials').value=a;});});

async function saveMaster(){
  const name=document.getElementById('mName').value.trim();
  const initials=(document.getElementById('mInitials').value.trim().toUpperCase()||autoInit(name)).slice(0,2);
  const tplId=parseInt(document.getElementById('mTemplate').value);
  const pwd=document.getElementById('mPassword').value.trim();
  if(!name){alert('Введіть ім\\'я');return;}
  const url=editingMasterId?`/api/masters/${editingMasterId}`:'/api/masters';
  const res=await fetch(url,{method:editingMasterId?'PUT':'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({name,color:selectedColor,initials})});
  if(!res.ok){alert('Помилка');return;}
  const saved=await res.json();
  const mid=saved.id||editingMasterId;
  // Зберегти шаблон
  await fetch(`/api/masters/${mid}/role`,{method:'PUT',headers:{'Content-Type':'application/json'},body:JSON.stringify({master_id:mid,template_id:tplId})});
  // Зберегти пароль якщо введено
  if(pwd){await fetch(`/api/masters/${mid}/password`,{method:'PUT',headers:{'Content-Type':'application/json'},body:JSON.stringify({master_id:mid,password:pwd})});}
  closeMasterModal();showToast(editingMasterId?'Оновлено':'Додано');await loadMasters();
}

async function deleteMaster(){if(editingMasterId&&confirm(`Видалити майстра?`)){await fetch(`/api/masters/${editingMasterId}`,{method:'DELETE'});closeMasterModal();showToast('Видалено');await loadMasters();}}

// Templates
function openAddTemplate(){editingTplId=null;document.getElementById('tplModalTitle').textContent='Новий шаблон';document.getElementById('tplDelBtn').classList.add('hidden');document.getElementById('tplName').value='';document.getElementById('tplViewAll').checked=false;document.getElementById('tplAddAny').checked=false;document.getElementById('tplEditOthers').checked=false;document.getElementById('templateModal').classList.remove('hidden');}
function openEditTemplate(id){const t=templates.find(x=>x.id==id);if(!t)return;editingTplId=id;document.getElementById('tplModalTitle').textContent='Редагувати шаблон';document.getElementById('tplDelBtn').classList.remove('hidden');document.getElementById('tplName').value=t.name;document.getElementById('tplViewAll').checked=t.can_view_all;document.getElementById('tplAddAny').checked=t.can_add_any;document.getElementById('tplEditOthers').checked=t.can_edit_others;document.getElementById('templateModal').classList.remove('hidden');}
function closeTemplateModal(){document.getElementById('templateModal').classList.add('hidden');}
async function saveTemplate(){
  const name=document.getElementById('tplName').value.trim();if(!name){alert('Введіть назву');return;}
  const data={name,can_view_all:document.getElementById('tplViewAll').checked,can_add_any:document.getElementById('tplAddAny').checked,can_edit_others:document.getElementById('tplEditOthers').checked};
  const url=editingTplId?`/api/role-templates/${editingTplId}`:'/api/role-templates';
  const res=await fetch(url,{method:editingTplId?'PUT':'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(data)});
  if(!res.ok){alert('Помилка');return;}
  closeTemplateModal();showToast(editingTplId?'Оновлено':'Додано');await loadTemplates();await loadMasters();
}
async function deleteTemplate(){if(!editingTplId||!confirm('Видалити шаблон?'))return;const res=await fetch(`/api/role-templates/${editingTplId}`,{method:'DELETE'});if(!res.ok){const e=await res.json();alert(e.detail||'Помилка');return;}closeTemplateModal();showToast('Видалено');await loadTemplates();}

// Services
async function loadServices(){
  services=await fetch('/api/services').then(r=>r.json());
  const el=document.getElementById('serviceList');
  if(!services.length){el.innerHTML='<p style="color:var(--hint);font-size:13px">Послуг ще немає</p>';return;}
  el.innerHTML=services.map(s=>`<div class="svc-row"><span class="svc-name">${s.name}</span><button onclick="renameService(${s.id},'${s.name.replace(/'/g,"\\'")}\')" style="background:none;border:none;color:var(--muted);cursor:pointer;font-size:16px;padding:2px 6px">&#9999;&#65039;</button><button onclick="deleteService(${s.id})" style="background:none;border:none;color:var(--danger);cursor:pointer;font-size:16px;padding:2px 6px">&#10005;</button></div>`).join('');
}
async function addService(){const name=document.getElementById('newSvcName').value.trim();if(!name)return;await fetch('/api/services',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({name,sort_order:services.length})});document.getElementById('newSvcName').value='';showToast('Послугу додано');await loadServices();}
async function deleteService(id){if(!confirm('Видалити послугу?'))return;await fetch(`/api/services/${id}`,{method:'DELETE'});showToast('Видалено');await loadServices();}
async function renameService(id,oldName){const name=prompt('Нова назва:',oldName);if(!name||name===oldName)return;const svc=services.find(s=>s.id===id);await fetch(`/api/services/${id}`,{method:'PUT',headers:{'Content-Type':'application/json'},body:JSON.stringify({name,sort_order:svc?.sort_order||0})});showToast('Оновлено');await loadServices();}

// Settings
async function saveAdminPwd(){const pwd=document.getElementById('pwdAdmin').value.trim();if(!pwd){alert('Введіть пароль');return;}await fetch('/api/settings/password',{method:'PUT',headers:{'Content-Type':'application/json'},body:JSON.stringify({password:pwd})});showToast('Збережено');}

function copyLink(){navigator.clipboard.writeText(window.location.origin+'/master');showToast('Посилання скопійовано!');}
async function doLogout(){await fetch('/api/logout',{method:'POST'});window.location.href='/login';}
function showToast(msg){const t=document.getElementById('toast');t.textContent=msg;t.classList.add('show');setTimeout(()=>t.classList.remove('show'),2500);}
document.getElementById('masterModal').addEventListener('click',e=>{if(e.target===e.currentTarget)closeMasterModal();});
document.getElementById('templateModal').addEventListener('click',e=>{if(e.target===e.currentTarget)closeTemplateModal();});
if(document.readyState==='loading'){document.addEventListener('DOMContentLoaded',init);}else{init();}
</script>
</body>
</html>"""

MASTER_HTML = __import__('base64').b64decode('PCFET0NUWVBFIGh0bWw+CjxodG1sIGxhbmc9InVrIj4KPGhlYWQ+CjxtZXRhIGNoYXJzZXQ9IlVURi04Ij4KPG1ldGEgbmFtZT0idmlld3BvcnQiIGNvbnRlbnQ9IndpZHRoPWRldmljZS13aWR0aCxpbml0aWFsLXNjYWxlPTEsdmlld3BvcnQtZml0PWNvdmVyIj4KPG1ldGEgbmFtZT0ibW9iaWxlLXdlYi1hcHAtY2FwYWJsZSIgY29udGVudD0ieWVzIj4KPG1ldGEgbmFtZT0iYXBwbGUtbW9iaWxlLXdlYi1hcHAtY2FwYWJsZSIgY29udGVudD0ieWVzIj4KPG1ldGEgbmFtZT0iYXBwbGUtbW9iaWxlLXdlYi1hcHAtc3RhdHVzLWJhci1zdHlsZSIgY29udGVudD0iYmxhY2stdHJhbnNsdWNlbnQiPgo8bWV0YSBuYW1lPSJhcHBsZS1tb2JpbGUtd2ViLWFwcC10aXRsZSIgY29udGVudD0iQm9keSBCYWxhbmNlIj4KPG1ldGEgbmFtZT0idGhlbWUtY29sb3IiIGNvbnRlbnQ9IiMwMEM4QjQiPgo8bGluayByZWw9Im1hbmlmZXN0IiBocmVmPSIvbWFuaWZlc3QuanNvbiI+CjxsaW5rIHJlbD0iYXBwbGUtdG91Y2gtaWNvbiIgaHJlZj0iL2FwaS9pY29uIj4KPHRpdGxlPkJvZHkgQmFsYW5jZSDigJQg0JzRltC5INGA0L7Qt9C60LvQsNC0PC90aXRsZT4KPGxpbmsgaHJlZj0iaHR0cHM6Ly9mb250cy5nb29nbGVhcGlzLmNvbS9jc3MyP2ZhbWlseT1Nb250c2VycmF0OndnaHRANTAwOzYwMDs3MDA7ODAwJmZhbWlseT1JbnRlcjp3Z2h0QDQwMDs1MDA7NjAwJmRpc3BsYXk9c3dhcCIgcmVsPSJzdHlsZXNoZWV0Ij4KPGxpbmsgcmVsPSJzdHlsZXNoZWV0IiBocmVmPSIvc3RhdGljL2Nzcy9tYXN0ZXIuY3NzIj4KPC9oZWFkPgo8Ym9keT4KPGRpdiBjbGFzcz0iYXBwIj4KPGRpdiBjbGFzcz0idG9wYmFyIj4KICA8YSBocmVmPSIvbG9naW4iIHN0eWxlPSJkaXNwbGF5OmZsZXg7YWxpZ24taXRlbXM6Y2VudGVyIj48aW1nIHNyYz0iZGF0YTppbWFnZS9zdmcreG1sO2Jhc2U2NCxQRDk0Yld3Z2RtVnljMmx2YmowaU1TNHdJaUJsYm1OdlpHbHVaejBpVlZSR0xUZ2lQejRLUEhOMlp5QnBaRDBpVEdGNVpYSmZNU0lnWkdGMFlTMXVZVzFsUFNKTVlYbGxjaUF4SWlCNGJXeHVjejBpYUhSMGNEb3ZMM2QzZHk1M015NXZjbWN2TWpBd01DOXpkbWNpSUhacFpYZENiM2c5SWpBZ01DQXlNVFV6SURFd09EQWlQZ29nSUR4a1pXWnpQZ29nSUNBZ1BITjBlV3hsUGdvZ0lDQWdJQ0F1WTJ4ekxURWdld29nSUNBZ0lDQWdJR1pwYkd3NklDTXdaR1V3WkRZN0NpQWdJQ0FnSUgwS0NpQWdJQ0FnSUM1amJITXRNaUI3Q2lBZ0lDQWdJQ0FnWm1sc2JEb2dJMlptWm1abVpqc0tJQ0FnSUNBZ2ZRb2dJQ0FnUEM5emRIbHNaVDRLSUNBOEwyUmxabk0rQ2lBZ1BIQmhkR2dnWTJ4aGMzTTlJbU5zY3kweElpQmtQU0pOTXpnMExqSXpMREl4TkM0NU9XTXRNVEF1T0RFdE5TNDFOUzB4TUM0NE1TdzBNaTR6TVMweE1DNDRNU3cwTWk0ek1TMHhNQzQ0TVN3eU5TNDVOUzB5TVM0Mk1pd3lPQzR4TVMweU1TNDJNaXd5T0M0eE1TMHhNaTQ1TnkwNExqWTFMVEV3TGpneExUUTNMalUzTFRFd0xqZ3hMVFEzTGpVM0xURTFMakUwTFRVMkxqSXlMRFF6TGpJMExUVTRMak00TERRekxqSTBMVFU0TGpNNExEQXNNQzB5TVM0Mk1pMDRMalkxTFRNNExqa3lMRFl1TkRrdE1qTXVNREVzTWpBdU1UUXRNVGN1TXl3Mk1pNDNMVGd1TmpVc09EZ3VOalVzT0M0Mk5Td3lOUzQ1TlN3eU1TNDJNaXd4TlM0eE5Dd3lNUzQyTWl3eE5TNHhOQzB4TWk0NU55d3hOeTR6TFRJMUxqazFMREV5TGprM0xUSTFMamsxTERFeUxqazNMVEk0TGpFeExUWXVORGt0TXpndU9USXRNaTR4Tmkwek9DNDVNaTB5TGpFMkxUTXdMakkzTERFeUxqazNMVEl4TGpZeUxEWTNMakF6TFRFMUxqRTBMRGc0TGpZMUxEWXVORGtzTWpFdU5qSXNNekl1TkRNc09USXVPVGNzTXpJdU5ETXNPVEl1T1RjdE9DNDJOU3cyTGpRNUxURTVMalEyTERJMUxqazFMVEUxTGpFMExEUXhMakE0TERRdU16SXNNVFV1TVRRc01qVXVPVFVzTXpJdU5ETXNNell1TnpZc01qRXVOaklzTVRBdU9ERXRNVEF1T0RFdE9DNDJOUzAwTnk0MU55MDRMalkxTFRRM0xqVTNiQzB5TkM0ME5pMDJNaTQyTm1NdE1TNHhOaTB6TGpReExUSXVNVFl0Tmk0NE5pMHlMams0TFRFd0xqTTNMVE11TWpFdE1UTXVOamN0TWpJdU1qa3ROekV1T0RNdE1URXVORGd0T1RjdU56Z3NNVEV1TURrdE1qWXVOak1zTkRjdU5UY3RNVGN1TXl3ME55NDFOeTB4Tnk0ekxEUXhMakE0TERndU5qVXNORGt1TnpNdE5Ea3VOek1zTkRrdU56TXRORGt1TnpNc01UQXVPREV0TVRBdU9ERXNNVEl1T1RjdE16Z3VPVElzTWk0eE5pMDBOQzQwTjFwTk16SXhMalV6TERVeU1TNHdPR013TERFd0xqZ3hMREFzTVRVdU1UUXROaTQwT1N3eE1pNDVOM010TVRRdU5EUXRNVFF1T1RrdE1USXVPVGN0TWpNdU56aGpNaTR4TmkweE1pNDVOeXd4TUM0NE1TMHlNUzQyTWl3eE1DNDRNUzB5TVM0Mk1pd3dMREFzT0M0Mk5Td3lNUzQyTWl3NExqWTFMRE15TGpReldpSXZQZ29nSUR4d1lYUm9JR05zWVhOelBTSmpiSE10TVNJZ1pEMGlUVE00TXk0NE5Td3lOamt1TWpsekxUUXVNeklzTXpBdU1qY3RNak11Tnpnc05qUXVPRFpqTFRFNUxqUTJMRE0wTGpVNUxUUTJMalE1TERnekxqSTBMVFEyTGpRNUxERTFNQzR5TjJ3MExqTXlMVFF1TXpJc05DNHpNaTAwTGpNeWN6SXVNVFl0TVRJdU9UY3NPQzQyTlMwME15NHlOR00yTGpRNUxUTXdMakkzTERJM0xqQXpMVFl6TGpjNExEUXhMakE0TFRreUxqazNMREV5TGpJekxUSTFMalFzTVRRdU1EVXROVEl1T1Rjc01URXVPRGt0TnpBdU1qZGFJaTgrQ2lBZ1BIQmhkR2dnWTJ4aGMzTTlJbU5zY3kweElpQmtQU0pOTXpNeExqWTFMRGczT0M0Mk5ITTFOaTQ1TVMweE1EWXVOelVzTnpJdU1EUXRNVE01TGpFNFl6RTFMakUwTFRNeUxqUXpMRFF3TFRFeE1TNHpOU3d6TWk0ME15MHhOakF0Tmk0NE5TMDBOQzR3TkMweU1DNDFOQzAzTmk0M05pMDFNaTQ1TnkwNE9TNDNNeTB6TVM0eE5pMHhNaTQwTnkwMk1TNDJNaTA1TGpjekxUY3dMakkzTFRFdU1EaHNMVEl1TVRZdE5pNDBPWE15TlM0d015MHlNUzQyTWl3NE1DNDJNaTAxTGpReFl6VTFMalU1TERFMkxqSXlMRGN4TGpneExEZzJMalE1TERjeExqZ3hMREV4TkM0MU9Td3dMRE14TGpNdE15NDRPU3d4TURBdU1UZ3RORE11TWpRc01UWXlMakUyTFRRd0xqVTFMRFl6TGpnMkxUZzRMakkyTERFeU5TNHhNeTA0T0M0eU5pd3hNalV1TVROYUlpOCtDaUFnUEhCaGRHZ2dZMnhoYzNNOUltTnNjeTB4SWlCa1BTSk5Nekl5TGpJekxEUTNOeTQ1TTNNdE5TNDBNUzB5T1M0eE9Td3hPQzR6T0MwME1HTXlNeTQzT0MweE1DNDRNU3c0Tnk0MU55MHhNUzQ0T1N3NU55NHpMVFk1TGpFNUxERXhMalEyTFRZM0xqUTVMVFE1TGpFeExUWXpMalV4TFRRNUxqRXhMVFl6TGpVeExEQXNNQ3cxTkM0MU9TMHlPQzQxTnl3M01TNDRNU3d5T1M0NU9Td3hNQzQ0TVN3ek5pNDNOaTB4TWk0NU55dzROaTQwT1MwM01TNHpOU3c1T1M0ME5pMDFNeTR3Tnl3eE1TNDNPUzAxTkM0d05Td3hOUzR4TkMwMk55NHdNeXcwTXk0eU5Gb2lMejRLSUNBOGNHRjBhQ0JqYkdGemN6MGlZMnh6TFRFaUlHUTlJazA0TURZc056TTRZelU0TERRd0xERXhOeTR5T1N3MU9TNHhPQ3d4TkRRc05qa3NNVFkyTERZeExETXlNaXczTkN3ek1qSXNOelFzTlRRd0xEY3lMRFk0TUM0d01pMHhNRFl1T0Rrc05qZ3dMakF5TFRFd05pNDRPUzB5TXpBdU9UZ3NNVFUyTGpFeExUYzVOaTQ1Tnl3MU15NHdNUzA1TURJdU1ESXNNekF1T0RrdE16Z3RPQzB4TVRVdE1qVXRNak15TFRneklpOCtDaUFnUEhCaGRHZ2dZMnhoYzNNOUltTnNjeTB4SWlCa1BTSk5PREl6TGpFc056VTFMakEwWXkweU5pNHpNeXd5Tnk0M05TMDJNUzR5T1N3ME9TNHdNeTB4TURRdU9Ea3NOak11T0RNdE16Y3VORE1zTVRJdU5Ea3ROell1T1RJc01UZ3VOek10TVRFNExqUTJMREU0TGpjekxUSTNMakUxTERBdE5UTXVNamN0Tmk0d01pMDNPQzR6TmkweE9DNHdOQzB6TWk0d09DMHhOUzR5TmkwME9DNHhNeTB6Tmk0ek1TMDBPQzR4TXkwMk15NHhOQ3d3TFRNd0xqazRMREV6TGpFMkxUVTJMalF6TERNNUxqUTVMVGMyTGpNeUxERXhMamt5TFRndU56Z3NNalF1TWpjdE1UVXVNemNzTXpjdU1ESXRNVGt1Tnpjc01USXVOelV0TkM0ek9Td3lOaTR4TWkwM0xqQTFMRFF3TGpFeExUY3VPVGdzTmk0NU9TMHhPQzQxTERFMUxqY3pMVFF3TGpBeExESTJMakl5TFRZMExqVXpMREV3TGpRNUxUSTBMalV4TERJeExqWXlMVFEyTGpBeUxETXhMamt4TFRZM0xqTXNNeTR5T1MwMkxqUTNMRGd0TVRZc01UUXRNallzTVRBdU1qa3RNVGN1TVRZc01qQXRNekVzTWpRdE16VXNNVGN1TlRFdE1UY3VOVEVzTXpZdE1UVXNNell0TVRVc01Dd3dMVEl1T1Rrc01pNHlOQzB4TXk0ME9Dd3hOUzQzTmkwekxqVTBMRFF1TlRVdE5pNDRPQ3c1TGpJM0xUa3VPVGtzTVRRdU1UTXRNelV1T0RNc05UVXVPVFV0TlRZdU1EY3NNVEEyTGpNNUxUZzNMalk0TERFM055NDVOQ3c1TWk0MU5Td3hMamcxTERFMk1TNDBOQ3d5TlM0eU1pd3lNRFl1Tnl3M01DNHdPQ3d4TXk0eE5pMHhPUzQ0T0N3eE9TNDNOQzB6T0M0eE5pd3hPUzQzTkMwMU5DNDRNU3d3TFRJNUxqRTBMVEUzTGpRNUxUVXlMakEwTFRVeUxqUTFMVFk0TGpZNUxURTFMakUyTFRZdU9UY3ROVEF1TURFdE1UY3VORGd0TnpZdU9EUXRNakl1TkMweU1TNHlNaTB6TGpnNUxUSTNMVFV0TWpjdE5Td3dMREFzT0M0NU5DMHpMakU1TERJeExUY3NNVGt0Tml3eU5pMDRMRE0zTFRFeUxEUTFMalkwTFRFMkxqWXNOekV1TmpFdE1qa3VNRElzT1RNdU9UY3ROVEl1T0RJc09TNDBOaTA1TGpjeExERTBMakU1TFRFNExqVXNNVFF1TVRrdE1qWXVNemNzTUMweE5pNDJOUzB4T1M0eE15MHlPUzR4TkMwMU55NHpPQzB6Tnk0ME55MHlOUzQ1TVMwMUxqVTFMVFV5TGpZMkxUZ3VNek10T0RBdU1qRXRPQzR6TXkwM015NDJOQ3d3TFRFME1DNDVPU3d4TUM0NU1pMHlNRFV1TlRjc05EQXVPVGd0TWk0ME55NDVNeTB4Tml3NUxURTJMRGtzTUN3d0xEZ3VNek10TVRFdU16TXNNVFV0TVRnc09TMDVMREU1TFRFM0xETXpMVEkwTERReUxqYzRMVEU1TGpRekxEYzNMamN5TFRJNExqRXNNVFF6TGprMUxUSTRMakVzTXprdU5Ea3NNQ3czTmk0d09TdzBMakUyTERFd09TNDRNeXd4TWk0ME9TdzFNaTQyTlN3eE1pNDBPU3czT0M0NU9Dd3pNaTR6T0N3M09DNDVPQ3cxT1M0Mk55d3dMREl5TGpJdE1UWXVNRFFzTkRJdU16TXRORGd1TVRNc05qQXVNemN0TWpNdU5EVXNNVE11TkRJdE5EZ3VNelFzTWpJdU5qY3ROelF1TmpZc01qY3VOelVzTWprdU1pdzNMalF4TERVMExqTXNNVGd1TWpnc056VXVNamNzTXpJdU5qRXNNamd1Tnprc01Ua3VORE1zTkRNdU1Ua3NOREl1Tnprc05ETXVNVGtzTnpBdU1EZ3NNQ3d5TWk0eUxURXdMakE0TERRMkxqQXpMVE13TGpJekxEY3hMalEzVFRVMk1DNDROeXc0TURndU5EZGpMUzQ0Tnk0d05TMHpMamczTFRrdU5EWXRNeTQ0TnkweU1TNDVOU3d3TFRJd0xqZ3lMRFF1TkRrdE5UWXVOamtzTWpVdU5EWXRNVEUwTGpBMUxUVTBMamN4TERFd0xqRTRMVGd5TGpBMkxETTRMall6TFRneUxqQTJMRGcxTGpNMExEQXNNakF1T0RJc01USXVOVFFzTXpjdU5EY3NNemN1TmpRc05Ea3VPVFlzTVRrdU56UXNPUzQzTVN3ME1DNHpNU3d4TkM0MU55dzJNUzQzTERFMExqVTNMRGt4TGpNeUxEQXNNVFl3TGpJeExUSTRMakl4TERJd05pNDNMVGcwTGpZMUxUSXpMakEwTFRJeExqYzBMVFV5TGpBMExUTTRMamcyTFRnM0xUVXhMak0xTFRNeUxqVXRNVEV1TlRZdE5qVXVNaTB4Tnk0ek5TMDVPQzR4TFRFM0xqTTFhQzA0TGprMVl5MHpMakE0TERBdE5pNHdOeTR5TkMwNExqazFMalk1TFRJMExqWTRMRFU0TGpjMUxUUXlMalEwTERFeE9DNDBPQzAwTWk0ME5Dd3hNemd1T0RNaUx6NEtJQ0E4Wno0S0lDQWdJRHh3WVhSb0lHTnNZWE56UFNKamJITXRNaUlnWkQwaVRUZzVOaTR5T0N3Mk1qVXVNREYyTFRZMExqZzFhRE0wTGpZMVl6Z3VPVFlzTUN3eE5TNDFOaXd4TGpVNUxERTVMamd6TERRdU56Y3NOQzR5Tml3ekxqRTRMRFl1TXprc055NHlOQ3cyTGpNNUxERXlMakU0TERBc015NHlOeTB1T1RFc05pNHhPUzB5TGpjekxEZ3VOelV0TVM0NE1pd3lMalUyTFRRdU5EWXNOQzQxT1MwM0xqa3lMRFl1TURjdE15NDBOaXd4TGpRNExUY3VOeklzTWk0eU1pMHhNaTQzT1N3eUxqSXliREV1T0RVdE5XTTFMakEyTERBc09TNDBNeTQzTVN3eE15NHhNU3d5TGpFekxETXVOamNzTVM0ME1pdzJMalV5TERNdU5EY3NPQzQxTWl3MkxqRTJMREl1TURFc01pNDJPU3d6TGpBeExEVXVPVElzTXk0d01TdzVMalk0TERBc05TNDJNaTB5TGpNekxERXdMVFl1T1Rrc01UTXVNVFl0TkM0Mk5pd3pMakUxTFRFeExqUTNMRFF1TnpJdE1qQXVORE1zTkM0M01tZ3RNell1TlZwTk9URTNMamM0TERZd09TNDNNbWd4TXk0eE5tTXlMalF4TERBc05DNHlNaTB1TkRNc05TNDBNaTB4TGpNc01TNHlMUzQ0Tml3eExqZ3hMVEl1TVRNc01TNDRNUzB6TGpoekxTNDJMVEl1T1RNdE1TNDRNUzB6TGpoakxURXVNaTB1T0RZdE15NHdNUzB4TGpNdE5TNDBNaTB4TGpOb0xURTBMalkwZGkweE5DNDBOV2d4TVM0Mk4yTXlMalEzTERBc05DNHlPQzB1TkRJc05TNDBNaTB4TGpJMUxERXVNVFF0TGpnekxERXVOekV0TWk0d01pd3hMamN4TFRNdU5UZHpMUzQxTnkweUxqZ3hMVEV1TnpFdE15NDJNV010TVM0eE5DMHVPQzB5TGprMUxURXVNaTAxTGpReUxURXVNbWd0TVRBdU1UbDJNelF1TWpoYUlpOCtDaUFnSUNBOGNHRjBhQ0JqYkdGemN6MGlZMnh6TFRJaUlHUTlJazB4TURJNUxqYzRMRFl5Tmk0ME9XTXROUzR6TVN3d0xURXdMakl4TFM0NE15MHhOQzQyT0MweUxqVXROQzQwT0MweExqWTNMVGd1TXpVdE5DNHdNeTB4TVM0Mk15MDNMakE1TFRNdU1qY3RNeTR3TmkwMUxqZ3lMVFl1TmpVdE55NDJOQzB4TUM0M09TMHhMamd5TFRRdU1UUXRNaTQzTXkwNExqWTFMVEl1TnpNdE1UTXVOVE56TGpreExUa3VORFlzTWk0M015MHhNeTQxTjJNeExqZ3lMVFF1TVRFc05DNHpOeTAzTGpZNUxEY3VOalF0TVRBdU56VXNNeTR5TnkwekxqQTJMRGN1TVRVdE5TNDBNaXd4TVM0Mk15MDNMakE1TERRdU5EZ3RNUzQyTnl3NUxqTTBMVEl1TlN3eE5DNDFPUzB5TGpWek1UQXVNVGt1T0RNc01UUXVOalFzTWk0MVl6UXVORFVzTVM0Mk55dzRMak14TERRdU1ETXNNVEV1TlRnc055NHdPU3d6TGpJM0xETXVNRFlzTlM0NE1pdzJMalkwTERjdU5qUXNNVEF1TnpVc01TNDRNaXcwTGpFeExESXVOek1zT0M0Mk15d3lMamN6TERFekxqVTNjeTB1T1RFc09TNHpPUzB5TGpjekxERXpMalV6WXkweExqZ3lMRFF1TVRRdE5DNHpOeXczTGpjMExUY3VOalFzTVRBdU56a3RNeTR5Tnl3ekxqQTJMVGN1TVRNc05TNDBNaTB4TVM0MU9DdzNMakE1TFRRdU5EVXNNUzQyTnkwNUxqTXNNaTQxTFRFMExqVTBMREl1TlZwTk1UQXlPUzQyT1N3Mk1EZ3VPR015TGpBMExEQXNNeTQ1TkMwdU16Y3NOUzQzTFRFdU1URXNNUzQzTmkwdU56UXNNeTR6TFRFdU9ERXNOQzQyTXkwekxqSXNNUzR6TXkweExqTTVMREl1TXpZdE15NHdPU3d6TGpFdE5TNHhMamMwTFRJdU1ERXNNUzR4TVMwMExqSTRMREV1TVRFdE5pNDRNWE10TGpNM0xUUXVPQzB4TGpFeExUWXVPREZqTFM0M05DMHlMakF4TFRFdU56Z3RNeTQzTVMwekxqRXROUzR4TFRFdU16TXRNUzR6T1MweUxqZzNMVEl1TkRVdE5DNDJNeTB6TGpJdE1TNDNOaTB1TnpRdE15NDJOaTB4TGpFeExUVXVOeTB4TGpFeGN5MHpMamswTGpNM0xUVXVOeXd4TGpFeExUTXVNeXd4TGpneExUUXVOak1zTXk0eVl5MHhMak16TERFdU16a3RNaTR6Tml3ekxqQTVMVE11TVN3MUxqRXRMamMwTERJdU1ERXRNUzR4TVN3MExqSTRMVEV1TVRFc05pNDRNWE11TXpjc05DNDRMREV1TVRFc05pNDRNV011TnpRc01pNHdNU3d4TGpjM0xETXVOekVzTXk0eExEVXVNU3d4TGpNekxERXVNemtzTWk0NE55d3lMalEyTERRdU5qTXNNeTR5Y3pNdU5qWXNNUzR4TVN3MUxqY3NNUzR4TVZvaUx6NEtJQ0FnSUR4d1lYUm9JR05zWVhOelBTSmpiSE10TWlJZ1pEMGlUVEV4TURJdU1EUXNOakkxTGpBeGRpMDJOQzQ0Tldnek1TNDVObU0zTGpJekxEQXNNVE11TlRrc01TNHpNU3d4T1M0d09Dd3pMamswTERVdU5Td3lMall6TERrdU56a3NOaTR6TlN3eE1pNDRPQ3d4TVM0eE5pd3pMakE1TERRdU9ESXNOQzQyTXl3eE1DNDFOaXcwTGpZekxERTNMakl6Y3kweExqVTBMREV5TGpVeUxUUXVOak1zTVRjdU16ZGpMVE11TURrc05DNDROUzAzTGpNNExEZ3VOVGt0TVRJdU9EZ3NNVEV1TWpFdE5TNDFMREl1TmpNdE1URXVPRFlzTXk0NU5DMHhPUzR3T0N3ekxqazBhQzB6TVM0NU5scE5NVEV5TXk0NU1TdzJNRGN1T1Rab09TNHhOMk16TGpBNUxEQXNOUzQzT1MwdU5Ua3NPQzR4TVMweExqYzJMREl1TXpJdE1TNHhOeXcwTGpFeUxUSXVPVElzTlM0ME1pMDFMakl6TERFdU15MHlMak15TERFdU9UVXROUzR4TkN3eExqazFMVGd1TkRoekxTNDJOUzAyTGpBMUxURXVPVFV0T0M0ek5HTXRNUzR6TFRJdU1qZ3RNeTR4TFRRdU1ERXROUzQwTWkwMUxqRTVMVEl1TXpJdE1TNHhOeTAxTGpBeUxURXVOell0T0M0eE1TMHhMamMyYUMwNUxqRTNkak13TGpjMldpSXZQZ29nSUNBZ1BIQmhkR2dnWTJ4aGMzTTlJbU5zY3kweUlpQmtQU0pOTVRJeU1DNHlOU3cyTWpVdU1ERjJMVEk0TGpRMGJEVXNNVE11TURZdE1qa3VORFl0TkRrdU5EZG9Nak11TURkc01Ua3VPVElzTXpNdU9ERm9MVEV6TGpRemJESXdMakV0TXpNdU9ERm9NakV1TVRKc0xUSTVMakkzTERRNUxqUTNMRFF1T0RJdE1UTXVNRFoyTWpndU5EUm9MVEl4TGpnMldpSXZQZ29nSUNBZ1BIQmhkR2dnWTJ4aGMzTTlJbU5zY3kweUlpQmtQU0pOTVRNMU1pNDNNeXcyTWpVdU1ERjJMVFkwTGpnMWFETTBMalkxWXpndU9UWXNNQ3d4TlM0MU5pd3hMalU1TERFNUxqZ3pMRFF1Tnpjc05DNHlOaXd6TGpFNExEWXVNemtzTnk0eU5DdzJMak01TERFeUxqRTRMREFzTXk0eU55MHVPVEVzTmk0eE9TMHlMamN6TERndU56VXRNUzQ0TWl3eUxqVTJMVFF1TkRZc05DNDFPUzAzTGpreUxEWXVNRGN0TXk0ME5pd3hMalE0TFRjdU56SXNNaTR5TWkweE1pNDNPU3d5TGpJeWJERXVPRFV0TldNMUxqQTJMREFzT1M0ME15NDNNU3d4TXk0eE1Td3lMakV6TERNdU5qY3NNUzQwTWl3MkxqVXlMRE11TkRjc09DNDFNaXcyTGpFMkxESXVNREVzTWk0Mk9Td3pMakF4TERVdU9USXNNeTR3TVN3NUxqWTRMREFzTlM0Mk1pMHlMak16TERFd0xUWXVPVGtzTVRNdU1UWXROQzQyTml3ekxqRTFMVEV4TGpRM0xEUXVOekl0TWpBdU5ETXNOQzQzTW1ndE16WXVOVnBOTVRNM05DNHlNaXcyTURrdU56Sm9NVE11TVRaak1pNDBNU3d3TERRdU1qSXRMalF6TERVdU5ESXRNUzR6TERFdU1pMHVPRFlzTVM0NE1TMHlMakV6TERFdU9ERXRNeTQ0Y3kwdU5pMHlMamt6TFRFdU9ERXRNeTQ0WXkweExqSXRMamcyTFRNdU1ERXRNUzR6TFRVdU5ESXRNUzR6YUMweE5DNDJOSFl0TVRRdU5EVm9NVEV1Tmpkak1pNDBOeXd3TERRdU1qZ3RMalF5TERVdU5ESXRNUzR5TlN3eExqRTBMUzQ0TXl3eExqY3hMVEl1TURJc01TNDNNUzB6TGpVM2N5MHVOVGN0TWk0NE1TMHhMamN4TFRNdU5qRmpMVEV1TVRRdExqZ3RNaTQ1TlMweExqSXROUzQwTWkweExqSm9MVEV3TGpFNWRqTTBMakk0V2lJdlBnb2dJQ0FnUEhCaGRHZ2dZMnhoYzNNOUltTnNjeTB5SWlCa1BTSk5NVFEwTlM0d09TdzJNalV1TURGc01qZ3VNelV0TmpRdU9EVm9NakV1TkRsc01qZ3VNelVzTmpRdU9EVm9MVEl5TGpZeGJDMHlNQzQ1TkMwMU5DNDBOMmc0TGpVeWJDMHlNQzQ1TkN3MU5DNDBOMmd0TWpJdU1qTmFUVEUwTmpFdU9UWXNOakV6TGpjeGJEVXVOVFl0TVRVdU56Vm9Namt1T0ROc05TNDFOaXd4TlM0M05XZ3ROREF1T1RWYUlpOCtDaUFnSUNBOGNHRjBhQ0JqYkdGemN6MGlZMnh6TFRJaUlHUTlJazB4TlRVMExqWXNOakkxTGpBeGRpMDJOQzQ0TldneU1TNDROblkwTnk0NWFESTVMakk0ZGpFMkxqazFhQzAxTVM0eE5Gb2lMejRLSUNBZ0lEeHdZWFJvSUdOc1lYTnpQU0pqYkhNdE1pSWdaRDBpVFRFMk16TXVORFFzTmpJMUxqQXhiREk0TGpNMUxUWTBMamcxYURJeExqUTViREk0TGpNMUxEWTBMamcxYUMweU1pNDJNV3d0TWpBdU9UUXROVFF1TkRkb09DNDFNbXd0TWpBdU9UUXNOVFF1TkRkb0xUSXlMakl6V2sweE5qVXdMak1zTmpFekxqY3hiRFV1TlRZdE1UVXVOelZvTWprdU9ETnNOUzQxTml3eE5TNDNOV2d0TkRBdU9UVmFJaTgrQ2lBZ0lDQThjR0YwYUNCamJHRnpjejBpWTJ4ekxUSWlJR1E5SWsweE56UXlMamswTERZeU5TNHdNWFl0TmpRdU9EVm9NVGN1T1Rkc016SXVPVGdzTXprdU5EZG9MVGd1TXpSMkxUTTVMalEzYURJeExqTXhkalkwTGpnMWFDMHhOeTQ1TjJ3dE16SXVPVGd0TXprdU5EZG9PQzR6TkhZek9TNDBOMmd0TWpFdU16RmFJaTgrQ2lBZ0lDQThjR0YwYUNCamJHRnpjejBpWTJ4ekxUSWlJR1E5SWsweE9EYzRMamMxTERZeU5pNDBPV010TlM0eE9Td3dMVGt1T1RrdExqZ3lMVEUwTGpReExUSXVORFl0TkM0ME1pMHhMalkwTFRndU1qVXRNeTQ1TnkweE1TNDBPUzAzTFRNdU1qUXRNeTR3TWkwMUxqYzJMVFl1TmpFdE55NDFOUzB4TUM0M05TMHhMamM1TFRRdU1UUXRNaTQyT1MwNExqY3hMVEl1TmprdE1UTXVOekZ6TGpnNUxUa3VOVGNzTWk0Mk9TMHhNeTQzTVdNeExqYzVMVFF1TVRRc05DNHpNUzAzTGpjeUxEY3VOVFV0TVRBdU56VXNNeTR5TkMwekxqQXpMRGN1TURjdE5TNHpOaXd4TVM0ME9TMDJMams1TERRdU5ESXRNUzQyTkN3NUxqSXlMVEl1TkRZc01UUXVOREV0TWk0ME5pdzJMak0yTERBc01USXNNUzR4TVN3eE5pNDVNU3d6TGpNemN6Z3VPVGNzTlM0ME5Dd3hNaTR4T0N3NUxqWXpiQzB4TXk0NExERXlMak15WXkweExqa3lMVEl1TkRFdE5DNHdNeTAwTGpJNExUWXVNelV0TlM0MkxUSXVNekl0TVM0ek15MDBMamt6TFRFdU9Ua3ROeTQ0TXkweExqazVMVEl1TWprc01DMDBMak0xTGpNM0xUWXVNakVzTVM0eE1TMHhMamcxTGpjMExUTXVORFFzTVM0NE1pMDBMamMzTERNdU1qUXRNUzR6TXl3eExqUXlMVEl1TXpZc015NHhOQzB6TGpFc05TNHhOQzB1TnpRc01pNHdNUzB4TGpFeExEUXVNalV0TVM0eE1TdzJMamN5Y3k0ek55dzBMamN4TERFdU1URXNOaTQzTW1NdU56UXNNaTR3TVN3eExqYzNMRE11TnpJc015NHhMRFV1TVRRc01TNHpNeXd4TGpReUxESXVPVElzTWk0MUxEUXVOemNzTXk0eU5Dd3hMamcxTGpjMExETXVPVElzTVM0eE1TdzJMakl4TERFdU1URXNNaTQ1TERBc05TNDFNUzB1TmpZc055NDRNeTB4TGprNUxESXVNekl0TVM0ek15dzBMalF6TFRNdU1pdzJMak0xTFRVdU5qRnNNVE11T0N3eE1pNHpNbU10TXk0eU1TdzBMakUwTFRjdU1qY3NOeTR6TXkweE1pNHhPQ3c1TGpVNWN5MHhNQzQxTlN3ekxqTTRMVEUyTGpreExETXVNemhhSWk4K0NpQWdJQ0E4Y0dGMGFDQmpiR0Z6Y3owaVkyeHpMVElpSUdROUlrMHhPVFl6TGpRekxEWXdPQzQxTW1nek1pNDBNM1l4Tmk0ME9XZ3ROVE11T1RKMkxUWTBMamcxYURVeUxqY3hkakUyTGpRNWFDMHpNUzR5TW5Zek1TNDROMXBOTVRrMk1TNDVOQ3cxT0RRdU1qVm9Namd1T1RGMk1UVXVOelZvTFRJNExqa3hkaTB4TlM0M05Wb2lMejRLSUNBOEwyYytDand2YzNablBnPT0iIHN0eWxlPSJoZWlnaHQ6NzJweDt3aWR0aDphdXRvO2Rpc3BsYXk6YmxvY2siPjwvYT4KICA8ZGl2IGNsYXNzPSJzcGFjZXIiPjwvZGl2PgogIDxzcGFuIGlkPSJtYXN0ZXJOYW1lQmFkZ2UiIHN0eWxlPSJmb250LXNpemU6MTNweDtmb250LXdlaWdodDo2MDA7Zm9udC1mYW1pbHk6dmFyKC0tZm9udC1oZWFkKTtjb2xvcjp2YXIoLS1hY2NlbnQpIj48L3NwYW4+CjwvZGl2Pgo8ZGl2IGNsYXNzPSJkYXRlLW5hdiI+CiAgPGJ1dHRvbiBvbmNsaWNrPSJjaGFuZ2VQZXJpb2QoLTEpIj4mIzgyNDk7PC9idXR0b24+CiAgPGJ1dHRvbiBjbGFzcz0idG9kYXktYnRuIiBpZD0idG9kYXlCdG4iIG9uY2xpY2s9ImdvVG9kYXkoKSI+JiMxMjgxOTc7INCh0YzQvtCz0L7QtNC90ZY8L2J1dHRvbj4KICA8ZGl2IHN0eWxlPSJwb3NpdGlvbjpyZWxhdGl2ZTtkaXNwbGF5OmlubGluZS1ibG9jayI+CiAgICA8YnV0dG9uIG9uY2xpY2s9Im9wZW5EYXRlUGlja2VyKCkiIHN0eWxlPSJiYWNrZ3JvdW5kOnZhcigtLXN1cmZhY2UpO2JvcmRlcjoxcHggc29saWQgdmFyKC0tYm9yZGVyKTtib3JkZXItcmFkaXVzOnZhcigtLXJhZGl1cy1zbSk7cGFkZGluZzo2cHggMTJweDtjdXJzb3I6cG9pbnRlcjtmb250LXNpemU6MTZweDtjb2xvcjp2YXIoLS1hY2NlbnQpIiB0aXRsZT0i0J7QsdGA0LDRgtC4INC00LDRgtGDIj4mIzEyODE5Nzs8L2J1dHRvbj4KICAgIDxpbnB1dCB0eXBlPSJkYXRlIiBpZD0iZGF0ZVBpY2tlciIgc3R5bGU9InBvc2l0aW9uOmFic29sdXRlO29wYWNpdHk6MDt0b3A6MDtsZWZ0OjA7d2lkdGg6MTAwJTtoZWlnaHQ6MTAwJTtjdXJzb3I6cG9pbnRlciIgb25jaGFuZ2U9ImdvVG9EYXRlKHRoaXMudmFsdWUpIj4KICA8L2Rpdj4KICA8YnV0dG9uIG9uY2xpY2s9ImNoYW5nZVBlcmlvZCgxKSI+JiM4MjUwOzwvYnV0dG9uPgogIDxzcGFuIGNsYXNzPSJ3ZWVrLWxhYmVsIiBpZD0id2Vla0xhYmVsIiBzdHlsZT0iZmxleDoxIj48L3NwYW4+CiAgPGRpdiBjbGFzcz0iZGVza3RvcC1vbmx5IiBzdHlsZT0iZGlzcGxheTpmbGV4O2dhcDo0cHg7bWFyZ2luLWxlZnQ6OHB4Ij4KICAgIDxidXR0b24gaWQ9InYxIiBvbmNsaWNrPSJzZXRWaWV3KDEpIiBzdHlsZT0icGFkZGluZzo1cHggMTBweDtib3JkZXItcmFkaXVzOjZweDtib3JkZXI6MXB4IHNvbGlkIHZhcigtLWJvcmRlcik7YmFja2dyb3VuZDp2YXIoLS1zdXJmYWNlKTtjb2xvcjp2YXIoLS1tdXRlZCk7Zm9udC1zaXplOjEycHg7Zm9udC1mYW1pbHk6dmFyKC0tZm9udC1oZWFkKTtmb250LXdlaWdodDo2MDA7Y3Vyc29yOnBvaW50ZXIiPjHQtDwvYnV0dG9uPgogICAgPGJ1dHRvbiBpZD0idjMiIG9uY2xpY2s9InNldFZpZXcoMykiIHN0eWxlPSJwYWRkaW5nOjVweCAxMHB4O2JvcmRlci1yYWRpdXM6NnB4O2JvcmRlcjoxcHggc29saWQgdmFyKC0tYm9yZGVyKTtiYWNrZ3JvdW5kOnZhcigtLXN1cmZhY2UpO2NvbG9yOnZhcigtLW11dGVkKTtmb250LXNpemU6MTJweDtmb250LWZhbWlseTp2YXIoLS1mb250LWhlYWQpO2ZvbnQtd2VpZ2h0OjYwMDtjdXJzb3I6cG9pbnRlciI+M9C0PC9idXR0b24+CiAgICA8YnV0dG9uIGlkPSJ2NyIgb25jbGljaz0ic2V0Vmlldyg3KSIgc3R5bGU9InBhZGRpbmc6NXB4IDEwcHg7Ym9yZGVyLXJhZGl1czo2cHg7Ym9yZGVyOjFweCBzb2xpZCB2YXIoLS1ib3JkZXIpO2JhY2tncm91bmQ6dmFyKC0tYWNjZW50KTtjb2xvcjojMTIxMjE0O2JvcmRlci1jb2xvcjp2YXIoLS1hY2NlbnQpO2ZvbnQtc2l6ZToxMnB4O2ZvbnQtZmFtaWx5OnZhcigtLWZvbnQtaGVhZCk7Zm9udC13ZWlnaHQ6NjAwO2N1cnNvcjpwb2ludGVyIj430LQ8L2J1dHRvbj4KICA8L2Rpdj4KPC9kaXY+CjxkaXYgY2xhc3M9ImNvbnRlbnQiPgogIDxkaXYgY2xhc3M9IndlZWstd3JhcCI+PGRpdiBjbGFzcz0id2Vlay1ncmlkIiBpZD0id2Vla0dyaWQiPjwvZGl2PjwvZGl2Pgo8L2Rpdj4KPGRpdiBjbGFzcz0ibW9iaWxlLXdyYXAiPgogIDxkaXYgY2xhc3M9InNjcm9sbC1jYWxlbmRhciIgaWQ9InNjcm9sbENhbCI+CiAgICA8IS0tIEdlbmVyYXRlZCBieSBKUyAtLT4KICA8L2Rpdj4KPC9kaXY+CjxkaXYgY2xhc3M9InRvYXN0IiBpZD0idG9hc3QiPjwvZGl2PgoKCjxkaXYgY2xhc3M9Im92ZXJsYXkgaGlkZGVuIiBpZD0ibW9kYWxPdmVybGF5Ij4KPGRpdiBjbGFzcz0ibW9kYWwiPgo8aDIgaWQ9Im1vZGFsVGl0bGUiPtCd0L7QstC40Lkg0LfQsNC/0LjRgTwvaDI+CjxkaXYgY2xhc3M9ImZvcm0tcm93Ij48bGFiZWw+0KLQuNC/INC/0L7QtNGW0Zc8L2xhYmVsPjxzZWxlY3QgaWQ9ImZFdmVudFR5cGUiIG9uY2hhbmdlPSJ0b2dnbGVFdmVudFR5cGUoKSI+PG9wdGlvbiB2YWx1ZT0iYXBwb2ludG1lbnQiPtCX0LDQv9C40YEg0LrQu9GW0ZTQvdGC0LA8L29wdGlvbj48b3B0aW9uIHZhbHVlPSJicmVhayI+0JfQsNC50L3Rj9GC0LjQuSDRh9Cw0YE8L29wdGlvbj48L3NlbGVjdD48L2Rpdj4KPGRpdiBjbGFzcz0iZm9ybS1yb3cgaGlkZGVuIiBpZD0iYnJlYWtSZWFzb25Sb3ciPjxsYWJlbD7QndCw0LfQstCwIC8g0L/RgNC40YfQuNC90LA8L2xhYmVsPjxpbnB1dCBpZD0iZkJyZWFrTGFiZWwiIHR5cGU9InRleHQiIHBsYWNlaG9sZGVyPSLQl9Cw0LnQvdGP0YLQviI+PC9kaXY+CjxkaXYgY2xhc3M9ImZvcm0tcm93Ij48bGFiZWw+0JrQu9GW0ZTQvdGCPC9sYWJlbD48aW5wdXQgaWQ9ImZDbGllbnQiIHR5cGU9InRleHQiIHBsYWNlaG9sZGVyPSLQmtC70ZbRlNC90YIiPjwvZGl2Pgo8ZGl2IGlkPSJjbGllbnRTdWdnZXN0V3JhcCIgc3R5bGU9ImRpc3BsYXk6bm9uZTtwb3NpdGlvbjpyZWxhdGl2ZTt6LWluZGV4OjIwMCI+PC9kaXY+CjxkaXYgY2xhc3M9ImZvcm0tcm93Ij48bGFiZWw+0KLQtdC70LXRhNC+0L08L2xhYmVsPjxpbnB1dCBpZD0iZlBob25lIiB0eXBlPSJ0ZWwiIHBsYWNlaG9sZGVyPSIrMzggKDBfXykgX19fLV9fLV9fIiBvbmlucHV0PSJmbXRQaG9uZSh0aGlzKSI+PC9kaXY+CjxkaXYgY2xhc3M9ImZvcm0tcm93Ij48bGFiZWw+0J/QvtGB0LvRg9Cz0LA8L2xhYmVsPjxzZWxlY3QgaWQ9ImZTZXJ2aWNlIj48L3NlbGVjdD48L2Rpdj4KPGRpdiBjbGFzcz0iZm9ybS1yb3ciPjxsYWJlbD7QlNCw0YLQsDwvbGFiZWw+PGlucHV0IGlkPSJmRGF0ZSIgdHlwZT0iZGF0ZSI+PC9kaXY+CjxkaXYgY2xhc3M9ImZvcm0tMmNvbCI+CjxkaXYgY2xhc3M9ImZvcm0tcm93Ij48bGFiZWw+0KfQsNGBPC9sYWJlbD4KPGlucHV0IGlkPSJmVGltZSIgdHlwZT0idGltZSIgc3RlcD0iOTAwIiBvbmNoYW5nZT0idXBkYXRlVGltZUJ0bnMoKSI+CjxkaXYgY2xhc3M9InRpbWUtZ3JpZCIgaWQ9InRpbWVHcmlkIj48L2Rpdj4KPC9kaXY+CjxkaXYgY2xhc3M9ImZvcm0tcm93Ij48bGFiZWw+0KLRgNC40LLQsNC70ZbRgdGC0YwgKNGF0LIpPC9sYWJlbD4KPGRpdiBjbGFzcz0iZHVyLWJ0bnMiIGlkPSJkdXJCdG5zIj4KPGJ1dHRvbiB0eXBlPSJidXR0b24iIGNsYXNzPSJkdXItYnRuIiBvbmNsaWNrPSJzZXREdXIoMzApIj4zMCDRhdCyPC9idXR0b24+CjxidXR0b24gdHlwZT0iYnV0dG9uIiBjbGFzcz0iZHVyLWJ0biBhY3RpdmUiIG9uY2xpY2s9InNldER1cig2MCkiPjEg0LPQvtC0PC9idXR0b24+CjxidXR0b24gdHlwZT0iYnV0dG9uIiBjbGFzcz0iZHVyLWJ0biIgb25jbGljaz0ic2V0RHVyKDkwKSI+MS41INCz0L7QtDwvYnV0dG9uPgo8YnV0dG9uIHR5cGU9ImJ1dHRvbiIgY2xhc3M9ImR1ci1idG4iIG9uY2xpY2s9InNldER1cigxMjApIj4yINCz0L7QtDwvYnV0dG9uPgo8L2Rpdj4KPGlucHV0IGlkPSJmRHVyYXRpb24iIHR5cGU9ImhpZGRlbiIgdmFsdWU9IjYwIj4KPC9kaXY+CjwvZGl2Pgo8ZGl2IGNsYXNzPSJmb3JtLXJvdyI+PGxhYmVsPtCh0YLQsNGC0YPRgTwvbGFiZWw+PHNlbGVjdCBpZD0iZlN0YXR1cyI+PG9wdGlvbiB2YWx1ZT0ic2NoZWR1bGVkIj7Ql9Cw0L/Qu9Cw0L3QvtCy0LDQvdC+PC9vcHRpb24+PG9wdGlvbiB2YWx1ZT0iY29uZmlybWVkIj7Qn9GW0LTRgtCy0LXRgNC00LbQtdC90L48L29wdGlvbj48b3B0aW9uIHZhbHVlPSJjb21wbGV0ZWQiPtCS0LjQutC+0L3QsNC90L48L29wdGlvbj48b3B0aW9uIHZhbHVlPSJjYW5jZWxsZWQiPtCh0LrQsNGB0L7QstCw0L3Qvjwvb3B0aW9uPjxvcHRpb24gdmFsdWU9Im5vX3Nob3ciPtCd0LUg0L/RgNC40LnRiNC+0LI8L29wdGlvbj48L3NlbGVjdD48L2Rpdj4KPGRpdiBjbGFzcz0iZm9ybS1yb3ciPjxsYWJlbD7QndC+0YLQsNGC0LrQuDwvbGFiZWw+PHRleHRhcmVhIGlkPSJmTm90ZXMiIHJvd3M9IjMiPjwvdGV4dGFyZWE+PC9kaXY+CjxkaXYgY2xhc3M9Im1vZGFsLWZvb3RlciI+CjxidXR0b24gY2xhc3M9ImJ0biBidG4tZGFuZ2VyIGhpZGRlbiIgaWQ9ImRlbGV0ZUJ0biIgb25jbGljaz0iZGVsZXRlQXBwdCgpIj7QktC40LTQsNC70LjRgtC4PC9idXR0b24+CjxidXR0b24gY2xhc3M9ImJ0biIgb25jbGljaz0iY2xvc2VNb2RhbCgpIj7QodC60LDRgdGD0LLQsNGC0Lg8L2J1dHRvbj4KPGJ1dHRvbiBjbGFzcz0iYnRuIGJ0bi1wcmltYXJ5IiBvbmNsaWNrPSJzYXZlQXBwdCgpIj7Ql9Cx0LXRgNC10LPRgtC4PC9idXR0b24+CjwvZGl2PjwvZGl2PjwvZGl2Pgo8ZGl2IGNsYXNzPSJvdmVybGF5IGhpZGRlbiIgaWQ9ImRldGFpbE92ZXJsYXkiPgo8ZGl2IGNsYXNzPSJtb2RhbCI+CjxkaXYgY2xhc3M9ImRldGFpbC1iYXIiPjwvZGl2Pgo8aDIgaWQ9ImRldGFpbE5hbWUiPjwvaDI+CjxkaXYgaWQ9ImRldGFpbEJvZHkiPjwvZGl2Pgo8ZGl2IGlkPSJkZXRhaWxDbGllbnRCbG9jayIgc3R5bGU9ImRpc3BsYXk6bm9uZTttYXJnaW4tdG9wOjEycHg7Ym9yZGVyLXRvcDoxcHggc29saWQgdmFyKC0tYm9yZGVyKTtwYWRkaW5nLXRvcDoxMnB4Ij48L2Rpdj4KPGRpdiBjbGFzcz0ibW9kYWwtZm9vdGVyIj4KPGJ1dHRvbiBjbGFzcz0iYnRuIiBvbmNsaWNrPSJjbG9zZURldGFpbCgpIj7Ql9Cw0LrRgNC40YLQuDwvYnV0dG9uPgo8YnV0dG9uIGNsYXNzPSJidG4gYnRuLXByaW1hcnkiIGlkPSJkZXRhaWxFZGl0QnRuIj7QoNC10LTQsNCz0YPQstCw0YLQuDwvYnV0dG9uPgo8L2Rpdj48L2Rpdj48L2Rpdj4KCjxzY3JpcHQgc3JjPSIvc3RhdGljL2pzL21hc3Rlci5qcyIgZGVmZXI+PC9zY3JpcHQ+CjwvYm9keT4KPC9odG1sPg==').decode()
