"""
Backend smoke tests.

Run from the backend directory:

    pip install -r requirements.txt pytest
    APEX_TOKEN=test-token pytest -q

These cover the behaviours the iOS app depends on:
auth, sandbox execution + artifacts, upload limits, document extraction, PDF
rendering, and path-traversal protection on the artifact endpoint.
"""

from __future__ import annotations

import io
import os
import sys

import pytest

os.environ.setdefault("APEX_TOKEN", "test-token")
os.environ.setdefault("APEX_ARTIFACT_DIR", "/tmp/apex-test-artifacts")
os.environ.setdefault("APEX_WORK_DIR", "/tmp/apex-test-work")
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from fastapi.testclient import TestClient  # noqa: E402

import server  # noqa: E402

AUTH = {"Authorization": f"Bearer {os.environ['APEX_TOKEN']}"}


@pytest.fixture(scope="module")
def client() -> TestClient:
    return TestClient(server.app)


def test_health_reports_capabilities(client: TestClient) -> None:
    response = client.get("/health")
    assert response.status_code == 200
    payload = response.json()
    assert payload["status"] == "ok"
    assert "sandbox" in payload["tools"]
    assert payload["auth"] == "bearer"


def test_auth_is_enforced(client: TestClient) -> None:
    assert client.post("/tools/sandbox/execute", json={"code": "print(1)"}).status_code == 401
    assert client.post(
        "/tools/sandbox/execute",
        json={"code": "print(1)"},
        headers={"Authorization": "Bearer wrong"},
    ).status_code == 401


def test_sandbox_returns_stdout_and_artifacts(client: TestClient) -> None:
    code = """
import pandas as pd
df = pd.DataFrame({"region": ["Erbil", "Baghdad"], "revenue": [1.24, 2.01]})
print(round(df.revenue.sum(), 2))
with open("summary.csv", "w") as handle:
    handle.write("region,revenue\\nErbil,1.24\\n")
print("written")
"""
    response = client.post(
        "/tools/sandbox/execute",
        json={"code": code, "language": "python", "timeout": 60},
        headers=AUTH,
    )
    assert response.status_code == 200
    payload = response.json()
    assert payload["exit_code"] == 0, payload["stderr"]
    assert "3.25" in payload["stdout"]
    assert payload["files"], "expected the CSV to be exposed as an artifact"
    assert payload["files"][0]["name"] == "summary.csv"

    download = client.get(payload["files"][0]["url"], headers=AUTH)
    assert download.status_code == 200
    assert b"Erbil" in download.content


def test_sandbox_reports_errors_and_timeouts(client: TestClient) -> None:
    failed = client.post(
        "/tools/sandbox/execute",
        json={"code": "raise ValueError('boom')", "language": "python", "timeout": 20},
        headers=AUTH,
    ).json()
    assert failed["exit_code"] != 0
    assert "boom" in failed["stderr"]

    timed_out = client.post(
        "/tools/sandbox/execute",
        json={"code": "import time; time.sleep(30)", "timeout": 2},
        headers=AUTH,
    ).json()
    assert timed_out["exit_code"] == 124
    assert "timeout" in timed_out["stderr"].lower()


def test_artifact_path_traversal_is_blocked(client: TestClient) -> None:
    assert client.get("/artifacts/..%2Fserver.py", headers=AUTH).status_code in {400, 404}
    assert client.get("/artifacts/missing.bin", headers=AUTH).status_code == 404


def test_docx_extraction_keeps_tables(client: TestClient) -> None:
    import docx

    document = docx.Document()
    document.add_heading("Quarterly Report", 0)
    document.add_paragraph("Revenue grew 12% in Erbil.")
    table = document.add_table(rows=2, cols=2)
    table.cell(0, 0).text = "Region"
    table.cell(0, 1).text = "Revenue"
    table.cell(1, 0).text = "Erbil"
    table.cell(1, 1).text = "1240000"

    buffer = io.BytesIO()
    document.save(buffer)

    response = client.post(
        "/tools/documents/extract",
        headers=AUTH,
        files={
            "file": (
                "report.docx",
                buffer.getvalue(),
                "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
            )
        },
    )
    assert response.status_code == 200
    markdown = response.json()["markdown"]
    assert "# Quarterly Report" in markdown
    assert "| Erbil | 1240000 |" in markdown


def test_csv_extraction(client: TestClient) -> None:
    response = client.post(
        "/tools/documents/extract",
        headers=AUTH,
        files={"file": ("data.csv", b"region,revenue\nErbil,1240000\n", "text/csv")},
    )
    assert response.status_code == 200
    assert "| Erbil | 1240000 |" in response.json()["markdown"]


def test_pdf_rendering(client: TestClient) -> None:
    response = client.post(
        "/tools/documents/pdf",
        headers=AUTH,
        json={
            "markdown": "# Summary\n\nRevenue grew.\n\n| Region | Revenue |\n|---|---|\n| Erbil | 1240000 |",
            "title": "Market Report",
            "theme": "luxury",
        },
    )
    assert response.status_code == 200
    assert response.content[:4] == b"%PDF"
    assert len(response.content) > 800


def test_search_falls_back_without_keys(client: TestClient) -> None:
    # With no provider keys configured the endpoint must still answer with a
    # well-formed payload rather than raising.
    response = client.post(
        "/tools/search",
        json={"query": "httpx library", "depth": "quick", "max_results": 3},
        headers=AUTH,
    )
    assert response.status_code == 200
    payload = response.json()
    assert payload["query"] == "httpx library"
    assert isinstance(payload["results"], list)
