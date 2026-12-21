from main import app


def test_index():
    r = app.test_client().get("/")
    assert r.status_code == 200 and r.get_json()["status"] == "ok"


def test_healthz():
    assert app.test_client().get("/healthz").status_code == 200
