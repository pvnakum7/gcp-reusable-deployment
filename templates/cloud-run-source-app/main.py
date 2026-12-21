"""Sample serverless web app for Cloud Run source deployments (buildpacks)."""
import os

from flask import Flask, jsonify

app = Flask(__name__)


@app.get("/")
def index():
    return jsonify(status="ok", service=os.environ.get("K_SERVICE", "local"), revision=os.environ.get("K_REVISION", "local"))


@app.get("/healthz")
def healthz():
    return jsonify(status="ok")


if __name__ == "__main__":
    app.run(host="0.0.0.0", port=int(os.environ.get("PORT", "8080")))
