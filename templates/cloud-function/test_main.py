from flask import Flask, request

import main

app = Flask(__name__)


def call(method="POST", json=None):
    with app.test_request_context("/", method=method, json=json):
        return main.handle_payment(request)


def test_get_is_health():
    body, status = call("GET")
    assert status == 200 and body["status"] == "ok"


def test_rejects_bad_payment():
    body, status = call(json={"amount": -1, "currency": "XXX"})
    assert status == 400 and len(body["errors"]) == 2


def test_accepts_payment():
    _, status, _ = call(json={"amount": 10.5, "currency": "INR"})
    assert status == 202
