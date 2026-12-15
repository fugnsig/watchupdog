"""Regression tests for repository audit fixes."""

from __future__ import annotations

from watchupdog.checks import _parse_system_stats
from watchupdog.html_export import export_html
from watchupdog.models import FullHealthReport, HealthStatus


def test_parse_system_stats_extracts_python_version_and_exports_html(tmp_path):
    raw = {
        "system": {"python_version": "3.12.4"},
        "cpu_utilization": 12.5,
        "ram_total": 16 * 1024**3,
        "ram_used": 4 * 1024**3,
        "devices": [
            {
                "name": "NVIDIA GeForce RTX 4090",
                "type": "cuda",
                "index": 0,
                "vram_total": 24 * 1024**3,
                "vram_free": 20 * 1024**3,
            }
        ],
    }
    stats = _parse_system_stats(raw)
    assert stats.python_version == "3.12.4"

    report = FullHealthReport(
        overall_status=HealthStatus.OK,
        system_stats=stats,
        comfyui_url="http://127.0.0.1:8188",
        timestamp="2026-01-01 00:00:00 UTC",
    )
    out = export_html(report, tmp_path / "report.html")
    content = out.read_text(encoding="utf-8")
    assert "3.12.4" in content


def test_dashboard_server_html_escapes_dynamic_fields():
    from watchupdog import dashboard_server

    html = dashboard_server._HTML
    assert "function esc(" in html
    assert "esc(a)" in html
    assert "esc(c.message)" in html
    assert "esc(c.name)" in html
