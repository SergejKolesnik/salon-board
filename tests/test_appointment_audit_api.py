"""API-level audit checks against a new local SQLite file, never a live service."""

from concurrent.futures import ThreadPoolExecutor
import importlib
import json
import os
from pathlib import Path
import sqlite3
import sys
from threading import Barrier
from tempfile import TemporaryDirectory
from unittest import TestCase
from unittest.mock import patch
from uuid import uuid4

from fastapi.testclient import TestClient


ROOT = Path(__file__).resolve().parents[1]
ADMIN_API = "/api/admin/appointment-audit"
ADMIN_PAGE = "/admin/appointment-audit"


class AppointmentAuditApiTests(TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        environment = patch.dict(os.environ, {
            "TURSO_URL": "",
            "TURSO_TOKEN": "",
            "SALON_BOARD_DEMO": "1",
            "SALON_BOARD_DEMO_DB": str(Path(temp.name) / "test-audit.sqlite"),
            "SERVER_BACKUP_DIR": str(Path(temp.name) / "backups"),
        })
        environment.start()
        self.addCleanup(environment.stop)
        cwd = os.getcwd()
        os.chdir(ROOT)
        self.addCleanup(os.chdir, cwd)
        self.main = importlib.import_module("main")
        self.addCleanup(sys.modules.pop, "main", None)
        self.addCleanup(self.main._demo_db.close)
        for name in ("admin", "master", "visitor"):
            client = TestClient(self.main.app)
            self.addCleanup(client.close)
            setattr(self, name, client)

        login = self.admin.post("/api/login", json={"password": "admin123"})
        self.assertEqual(login.status_code, 200, login.text)
        master = self.admin.post("/api/masters", json={"name": "Тестовий профіль"})
        self.assertIn(master.status_code, (200, 201), master.text)
        self.master_id = int(master.json()["id"])
        self.master.cookies.set("token", self.main.create_session("master", self.master_id))

    def appointment(self, time="09:00", **updates):
        return {
            "master_id": self.master_id,
            "client_name": "AuditPrivacy NameSentinel",
            "phone": "+380501234567",
            "notes": "AuditPrivacy NoteSentinel",
            "service": "Чистка шкіри",
            "appt_date": "2030-03-27",
            "start_time": time,
            **updates,
        }

    def web_create(self, **updates):
        resp = self.admin.post("/api/appointments", json=self.appointment(**updates))
        self.assertEqual(resp.status_code, 201, resp.text)
        return resp.json()

    def push(self, action, mutation_id, *, appointment_id=None, **data):
        request = {
            "action": f"pending_{action}",
            "local_id": "synthetic-local-id",
            "mutation_id": mutation_id,
            "server_id": appointment_id,
            "data": data,
        }
        response = self.master.post("/api/sync/push", json={"appointments": [request]})
        self.assertEqual(response.status_code, 200, response.text)
        return response.json()

    def journal(self, **params):
        response = self.admin.get(ADMIN_API, params=params)
        self.assertEqual(response.status_code, 200, response.text)
        self.assertIn("no-store", response.headers["cache-control"])
        return response.json()

    def test_conflicted_appointment_can_be_pulled_past_cursor_without_crossing_scope(self):
        own = self.web_create()
        other_master = self.admin.post("/api/masters", json={"name": "Інший профіль"}).json()["id"]
        other = self.web_create(start_time="11:00", master_id=other_master)
        since = "2031-01-01T00:00:00Z"
        self.assertEqual(self.master.get("/api/sync/pull", params={"since": since}).json()["changes"]["appointments"], [])
        opts = {"since": since, "conflict_ids": f"{own['id']},{other['id']}"}
        res = self.master.get("/api/sync/pull", params=opts)
        self.assertEqual(res.status_code, 200)
        self.assertEqual([a["id"] for a in res.json()["changes"]["appointments"]], [own["id"]])
        self.assertEqual(self.visitor.get("/api/sync/pull", params=opts).status_code, 401)
        self.assertEqual(self.master.get("/api/sync/pull", params={"since": since, "conflict_ids": "0,1"}).status_code, 400)

    def test_journal_is_admin_only_with_pagination_and_no_private_payload(self):
        row = self.web_create()
        appointment_id = row["id"]
        self.assertFalse(any(name.startswith("audit_") for name in row))
        self.assertEqual(self.admin.put(f"/api/appointments/{appointment_id}", json={"status": "confirmed"}).status_code, 200)
        self.assertEqual(self.admin.put(f"/api/appointments/{appointment_id}", json={"status": "cancelled"}).status_code, 200)
        self.assertEqual(self.admin.delete(f"/api/appointments/{appointment_id}").status_code, 200)
        self.assertEqual(self.admin.delete(f"/api/appointments/{appointment_id}").status_code, 200)
        for client in (self.visitor, self.master):
            self.assertEqual(client.get(ADMIN_API).status_code, 403)
            self.assertEqual(client.get(ADMIN_PAGE).status_code, 403)
            self.assertNotIn('href="/admin/appointment-audit"', client.get("/master").text)
        self.assertIn('href="/admin/appointment-audit"', self.admin.get("/").text)
        page = self.admin.get(ADMIN_PAGE)
        self.assertEqual(page.status_code, 200)
        self.assertIn("no-store", page.headers["cache-control"])
        self.assertIn("Скасування", page.text)
        first = self.journal(limit=2)
        second = self.journal(limit=2, before_id=first["next_before_id"])
        self.assertIsNone(second["next_before_id"])
        events = first["events"] + second["events"]
        self.assertEqual([e["action"] for e in events], ["delete", "cancel", "update", "create"])
        self.assertEqual([(e["previous_version"], e["new_version"]) for e in events],
                         [(3, 4), (2, 3), (1, 2), (None, 1)])
        self.assertTrue(all((e["appointment_id"], e["source"], e["actor_role"], e["actor_profile_id"], e["outcome"])
                            == (appointment_id, "web", "admin", None, "committed") for e in events))
        self.assertEqual(set(events[0]), {
            "id", "recorded_at_utc", "appointment_id", "action", "source",
            "actor_role", "actor_profile_id", "previous_version", "new_version", "outcome", "reason_code", "operation_id",
        })
        rendered = page.text + json.dumps(events)
        for marker in ("NameSentinel", "NoteSentinel", "+380501234567", "Чистка шкіри",
                       self.admin.cookies.get("token"), self.master.cookies.get("token")):
            self.assertNotIn(marker, rendered)

    def test_weekly_mobile_occurrences_reuse_one_new_no_phone_client(self):
        series_ref = str(uuid4())
        other_ref = str(uuid4())
        for idx, (day, ref) in enumerate((
            ("2030-03-27", series_ref), ("2030-04-03", series_ref),
            ("2030-04-10", other_ref), ("2030-04-17", series_ref),
        )):
            row = self.appointment(phone="", appt_date=day,
                                   uuid=f"weekly-appointment-{idx}", series_client_ref=ref)
            first = self.push("create", f"weekly-mutation-{idx}", **row)
            self.assertEqual(first["errors"], [])
            replay = self.push("create", f"weekly-mutation-{idx}", **row)
            self.assertEqual(replay["mappings"], first["mappings"])
        rows = self.main.turso("SELECT client_id FROM appointments ORDER BY appt_date")
        client_ids = [row["client_id"] for row in rows]
        self.assertIsNotNone(client_ids[0])
        self.assertEqual(client_ids[0], client_ids[1])
        self.assertEqual(client_ids[0], client_ids[3])
        self.assertNotEqual(client_ids[0], client_ids[2])
        clients = self.main.turso("SELECT uuid FROM clients")
        self.assertEqual(len(clients), 2)
        self.assertNotIn(series_ref, [row["uuid"] for row in clients])

    def test_edit_before_client_pull_retains_only_the_same_weekly_client(self):
        init = self.appointment(
            phone="", uuid="weekly-edit-appointment", series_client_ref=str(uuid4()),
        )
        first = self.push("create", "weekly-edit-create", **init)
        self.assertEqual(first["errors"], [])
        appointment_id = first["mappings"]["appointments"][0]["server_id"]
        original_id = self.main.turso("SELECT client_id FROM appointments WHERE id=?", [appointment_id])[0]["client_id"]

        # The create ACK includes the appointment version but no client ID.
        # The next pull has not returned, so this ordinary edit knows neither
        # the server-side client ID nor the already-cleared outbox reference.
        result = self.push(
            "update", "weekly-edit-pre-pull", appointment_id=appointment_id,
            version=1, client_id=None, client_name=init["client_name"], phone="", start_time="11:00",
        )
        self.assertEqual(result["errors"], [])
        row = self.main.turso("SELECT client_id,start_time FROM appointments WHERE id=?", [appointment_id])[0]
        self.assertEqual(row, {"client_id": original_id, "start_time": "11:00"})
        self.assertEqual(len(self.main.turso("SELECT id FROM clients")), 1)

        explicit_id = self.main.turso_exec(
            "INSERT INTO clients (first_name,phone,uuid) VALUES (?,?,?)",
            ["Обраний інший", "", str(uuid4())],
        )
        result = self.push(
            "update", "weekly-edit-explicit", appointment_id=appointment_id,
            version=2, client_id=explicit_id, client_name=init["client_name"], phone="",
        )
        self.assertEqual(result["errors"], [])
        self.assertEqual(
            self.main.turso("SELECT client_id FROM appointments WHERE id=?", [appointment_id])[0]["client_id"],
            explicit_id,
        )

        second = self.push(
            "create", "weekly-edit-second-create", **{
                **init, "uuid": "weekly-edit-second-appointment", "appt_date": "2030-04-03",
            },
        )
        self.assertEqual(second["errors"], [])
        second_id = second["mappings"]["appointments"][0]["server_id"]
        result = self.push(
            "update", "weekly-edit-changed-name", appointment_id=second_id,
            version=1, client_id=None, client_name="Інший клієнт", phone="",
        )
        self.assertEqual(result["errors"], [])
        result_id = self.main.turso(
            "SELECT client_id FROM appointments WHERE id=?", [second_id]
        )[0]["client_id"]
        self.assertNotIn(result_id, (None, original_id, explicit_id))
        self.assertEqual(len(self.main.turso("SELECT id FROM clients")), 3)

    def test_weekly_reference_rejects_invalid_key_and_preserves_master_permissions(self):
        valid_ref = str(uuid4())
        # Owner of another profile cannot create slots for that profile by
        # supplying a valid-looking series reference.
        other = self.admin.post("/api/masters", json={"name": "Інший профіль"}).json()
        denied = self.push("create", "weekly-denied", **self.appointment(
            phone="", master_id=int(other["id"]), uuid="denied-appointment", series_client_ref=valid_ref,
        ))
        self.assertEqual(denied["errors"][0]["status_code"], 403)
        bad = self.push("create", "weekly-bad-ref", **self.appointment(
            phone="", uuid="bad-appointment", series_client_ref="not-a-uuid",
        ))
        self.assertEqual(bad["errors"][0]["status_code"], 400)
        self.assertEqual(self.main.turso("SELECT id FROM clients"), [])

    def test_moving_time_or_day_is_distinct_from_edit_and_cancel_takes_precedence(self):
        appointment_id = self.web_create()["id"]
        path = f"/api/appointments/{appointment_id}"
        for change in ({"start_time": "11:00"}, {"appt_date": "2030-03-28"}, {"duration_min": 30},
                       {"start_time": "12:00", "status": "cancelled"}):
            result = self.admin.put(path, json=change)
            self.assertEqual(result.status_code, 200, result.text)
        events = self.journal()["events"]
        self.assertEqual([event["action"] for event in events], ["cancel", "update", "move", "move", "create"])
        page = self.admin.get(ADMIN_PAGE)
        self.assertIn("Перенесення", page.text)
        self.assertNotIn("2030-03-28", page.text)

    def test_mobile_retries_and_conflicts_do_not_duplicate_committed_history(self):
        initial = self.appointment(time="10:00", uuid="abc-unique-synthetic")
        initial.update(audit_source="web", audit_actor_role="admin", audit_actor_profile_id=123)
        result = self.push("create", "mob-create", **initial)
        self.assertEqual(result["errors"], [])
        server_id = result["mappings"]["appointments"][0]["server_id"]
        again = self.push("create", "mob-create", **initial)
        self.assertEqual(again["mappings"]["appointments"][0]["server_id"], server_id)
        for _ in range(2):
            result = self.push("update", "mob-cancel", appointment_id=server_id, version=1, status="cancelled")
            self.assertEqual(result["errors"], [])
            self.assertEqual(result["mappings"]["appointments"][0]["server_version"], 2)
        for attempt in range(2):
            stale = self.push("update", f"mob-stale-{attempt}", appointment_id=server_id, version=1, status="confirmed")
            self.assertEqual(stale["errors"][0]["status_code"], 409)
        for _ in range(2):
            result = self.push("delete", "mob-delete", appointment_id=server_id, version=2)
            self.assertEqual(result["errors"], [])
            self.assertEqual(result["mappings"]["appointments"][0]["server_version"], 3)
        events = self.journal()["events"]
        self.assertEqual([(e["action"], e["outcome"]) for e in events],
                         [("delete", "committed"), ("update", "rejected"), ("cancel", "committed"),
                          ("create", "committed")])
        self.assertEqual((events[1]["reason_code"], events[1]["previous_version"], events[1]["new_version"]),
                         (409, 2, None))
        self.assertNotIn("mob-stale", json.dumps(events))
        self.assertIn("Відхилено (409)", self.admin.get(ADMIN_PAGE).text)
        self.assertTrue(all((e["source"], e["actor_role"], e["actor_profile_id"])
                            == ("mobile", "master", self.master_id) for e in events))
        sync = self.master.get("/api/sync/bootstrap").json()
        self.assertTrue(sync["appointments"])
        self.assertFalse(any(k.startswith("audit_") for k in sync["appointments"][0]))
        self.assertNotIn("appointment_audit", self.main.server_backup_payload()["tables"])

    def test_only_committed_canonical_mobile_uuid_is_in_journal(self):
        canonical_create = "1e825d16-ba7c-447c-9561-9bd94629c6f3"
        canonical_cancel = "e0765ad2-c594-4402-b95a-296a00011f19"
        valid_like = "g0765ad2-c594-4402-b95a-296a00011f19"
        result = self.push("create", canonical_create, **self.appointment(uuid="synthetic-appointment"))
        appt_id = result["mappings"]["appointments"][0]["server_id"]
        self.assertFalse(self.push("update", valid_like, appointment_id=appt_id, version=1,
                                   status="confirmed")["errors"])
        with_nul = "2567513a-2718-4656-87e0-2b1e95f78f7f\x00PrivateSentinel"
        self.assertFalse(self.push("update", with_nul, appointment_id=appt_id, version=2,
                                   status="confirmed")["errors"])
        self.assertFalse(self.push("update", canonical_cancel, appointment_id=appt_id, version=3,
                                   status="cancelled")["errors"])
        conflict = self.push("delete", "f4ed213a-2718-4656-87e0-2b1e95f78f7f",
                             appointment_id=appt_id, version=1)
        self.assertEqual(conflict["errors"][0]["status_code"], 409)
        events = self.journal()["events"]
        self.assertEqual([e["operation_id"] for e in events], [None, canonical_cancel, None, None, canonical_create])
        self.assertNotIn(valid_like, json.dumps(events))
        self.assertNotIn("PrivateSentinel", json.dumps(events))
        self.assertIn(canonical_cancel, self.admin.get(ADMIN_PAGE).text)

    def test_concurrent_mobile_retries_record_one_change(self):
        created = self.push("create", "mob-create", **self.appointment(uuid="concurrent-example"))
        server_id = created["mappings"]["appointments"][0]["server_id"]
        original = self.main.check_push_base_version
        gate = Barrier(2, timeout=5)

        def hold_after_version_check(existing, item, entity_name):
            original(existing, item, entity_name)
            gate.wait()

        request = {"appointments": [{
            "action": "pending_update",
            "local_id": "synthetic-local-id",
            "mutation_id": "concurrent-mutation",
            "server_id": server_id,
            "data": {"version": 1, "status": "confirmed"},
        }]}

        def send():
            with TestClient(self.main.app) as retry:
                retry.cookies.set("token", self.master.cookies.get("token"))
                return retry.post("/api/sync/push", json=request).json()

        with patch.object(self.main, "check_push_base_version", hold_after_version_check):
            with ThreadPoolExecutor(max_workers=2) as workers:
                first = workers.submit(send)
                second = workers.submit(send)
                results = [first.result(timeout=10), second.result(timeout=10)]
        self.assertTrue(all(result["errors"] == [] for result in results))
        self.assertEqual({result["mappings"]["appointments"][0]["server_version"] for result in results}, {2})
        self.assertEqual([event["action"] for event in self.journal()["events"]], ["update", "create"])

    def test_database_failure_rolls_back_appointment_and_audit_together(self):
        appt = self.web_create()
        self.main.turso_exec("""
            CREATE TEMP TRIGGER deny_audit BEFORE INSERT ON appointment_audit
            BEGIN SELECT RAISE(ABORT,'synthetic journal write failure'); END
        """)
        with self.assertRaises(sqlite3.IntegrityError):
            self.admin.put(f"/api/appointments/{appt['id']}", json={"status": "cancelled"})
        stored = self.main.turso("SELECT status,version FROM appointments WHERE id=?", [appt["id"]])[0]
        self.assertEqual(stored, {"status": "scheduled", "version": 1})
        self.assertEqual([evt["action"] for evt in self.journal()["events"]], ["create"])
        self.main.turso_exec("DROP TRIGGER deny_audit")
        self.assertEqual(self.admin.put(f"/api/appointments/{appt['id']}", json={"status": "cancelled"}).status_code, 200)
        self.assertEqual([evt["action"] for evt in self.journal()["events"]], ["cancel", "create"])

    def test_bulk_master_deactivation_records_admin_not_system(self):
        target = self.web_create()
        resp = self.admin.delete(f"/api/masters/{self.master_id}")
        self.assertEqual(resp.status_code, 200, resp.text)
        event = self.journal()["events"][0]
        self.assertEqual((event["appointment_id"], event["action"], event["source"], event["actor_role"]),
                         (target["id"], "delete", "web", "admin"))
