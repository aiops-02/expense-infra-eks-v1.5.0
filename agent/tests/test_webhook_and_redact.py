from __future__ import annotations

import json

from fastapi.testclient import TestClient

from aiops_agent.correlator import Correlator
from aiops_agent.main import create_app
from aiops_agent.redact import redact
from conftest import FIXTURES, FakeInvestigator, FakeRepo, FakeSlack


class Core:
    def __init__(self, settings, store, clock):
        self.s = settings
        self.store = store
        self.correlator = Correlator(settings, store, FakeInvestigator(), FakeSlack(), FakeRepo(), clock)
        self.bedrock_ok = True
        self.bedrock_msg = "ok"


def client(settings, store, clock):
    return TestClient(create_app(settings, Core(settings, store, clock)))


def test_auth(settings, store, clock):
    body = (FIXTURES / "mysql-down.json").read_bytes()
    with client(settings, store, clock) as c:
        assert c.post("/alertmanager", content=body).status_code == 401
        assert c.post("/alertmanager", content=body, headers={"Authorization": "Bearer wrong"}).status_code == 401
        r = c.post("/alertmanager", content=body, headers={"Authorization": "Bearer t0ken-for-tests"})
        assert r.status_code == 200 and r.json() == {"accepted": 1}
    assert store.active_incidents()[0].state == "COLLECTING"


def test_bad_payload_and_size(settings, store, clock):
    h = {"Authorization": "Bearer t0ken-for-tests"}
    with client(settings, store, clock) as c:
        assert c.post("/alertmanager", content=b"{}", headers=h).status_code == 400
        big = json.dumps({"x": "a" * (1024 * 1024 + 10)})
        assert c.post("/alertmanager", content=big, headers=h).status_code == 413


def test_probes(settings, store, clock):
    with client(settings, store, clock) as c:
        assert c.get("/healthz").status_code == 200
        assert c.get("/readyz").json()["sqlite"] is True
        assert "aiops_alerts_received_total" in c.get("/metrics/").text


def test_redaction_patterns():
    lines = {
        'mysql://expense:ExpenseApp@1@mysql:3306/transactions': "ExpenseApp@1",
        '{"level":"error","password":"S3cr3t!"}': "S3cr3t!",
        "DB_PASSWORD=ExpenseApp@1 started": "ExpenseApp@1",
        "token=abcd1234efgh5678": "abcd1234efgh5678",
        "Authorization: Bearer abc.def-ghi_jkl123": "abc.def-ghi_jkl123",
        "key AKIAABCDEFGHIJKLMNOP used": "AKIAABCDEFGHIJKLMNOP",
        "aws_secret_access_key = wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY": "wJalrXUtnFEMI",
        "jwt eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U": "eyJhbGci",
        "posting https://hooks.slack.com/services/T000/B000/XXXXXXXX now": "T000/B000",
        "-----BEGIN RSA PRIVATE KEY-----\nMIIabc\n-----END RSA PRIVATE KEY-----": "MIIabc",
        "github_pat_11ABCDEFG0123456789_abcdefghijklmnopqrstuvwxyz": "github_pat_11",
        "user siva@example.com signed in": "siva@example.com",
    }
    for line, secret in lines.items():
        assert secret not in redact(line), line
    assert "siva@example.com" in redact("user siva@example.com", emails=False)
    # ordinary log lines survive
    ok = '{"level":"info","msg":"GET /api/expenses 200","route":"/api/expenses","responseTime":12}'
    assert redact(ok) == ok
