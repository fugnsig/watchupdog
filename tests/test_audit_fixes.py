"""Regression and fuzz tests for repository audit fixes."""

from __future__ import annotations

import math
import random
import threading
from unittest.mock import AsyncMock, patch

import pytest

from watchupdog.checks import (
    _parse_history,
    _parse_system_stats,
    check_error_rate,
    check_model_files,
    check_queue_health,
    check_ram_health,
    check_stale_jobs,
    check_vram_health,
)
from watchupdog.config import Config, _sanitize_thresholds
from watchupdog.html_export import export_html
from watchupdog.metrics import _sanitise_vram
from watchupdog.model_scanner import scan_models_from_object_info
from watchupdog.models import FullHealthReport, HealthStatus
from watchupdog.nunchaku import detect_nunchaku
from watchupdog.webhooks import _last_fired, _should_fire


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


def test_dashboard_server_e2e_and_xss_escaping():
    fastapi = pytest.importorskip("fastapi")
    from fastapi.testclient import TestClient
    from watchupdog import dashboard_server

    assert fastapi is not None
    xss = '<img src=x onerror="alert(1)"><script>alert(2)</script>'
    fake_raw = {
        "system_stats": {
            "system": {"python_version": "3.12.4"},
            "cpu_utilization": 42.0,
            "ram_total": 16 * 1024**3,
            "ram_used": 8 * 1024**3,
            "devices": [
                {
                    "name": f"GPU {xss}",
                    "type": "cuda",
                    "index": 0,
                    "vram_total": 24 * 1024**3,
                    "vram_free": 4 * 1024**3,
                }
            ],
        },
        "queue": {"queue_running": [], "queue_pending": []},
        "history": {},
        "object_info": {},
    }

    with patch(
        "watchupdog.dashboard_server.ComfyUIClient.fetch_all",
        new=AsyncMock(return_value=fake_raw),
    ):
        client = TestClient(dashboard_server.app)
        r_html = client.get("/")
        assert r_html.status_code == 200
        assert "function esc(" in r_html.text
        assert "esc(a)" in r_html.text
        assert "esc(c.message)" in r_html.text

        r_api = client.get("/api/health")
        assert r_api.status_code == 200
        data = r_api.json()
        assert data["overall_status"] in ("OK", "WARN", "CRITICAL")
        assert data["system_stats"]["python_version"] == "3.12.4"


@pytest.mark.parametrize(
    "bad_val",
    [float("nan"), float("inf"), float("-inf"), 0.5, -1, True, False, None, "bad", {}, []],
)
def test_adversarial_numeric_values_never_crash(bad_val):
    assert all(isinstance(v, int) for v in _sanitise_vram(bad_val, bad_val, bad_val))

    raw_stats = {
        "system": {"python_version": bad_val},
        "cpu_utilization": bad_val,
        "ram_total": bad_val,
        "ram_used": bad_val,
        "devices": [
            {
                "name": "GPU",
                "type": "cuda",
                "index": bad_val,
                "vram_total": bad_val,
                "vram_free": bad_val,
                "vram_used": bad_val,
            }
        ],
    }
    stats = _parse_system_stats(raw_stats)
    assert stats.ram_total >= 0
    assert stats.ram_used >= 0
    assert not math.isnan(stats.cpu_utilization)
    assert not math.isinf(stats.cpu_utilization)
    check_vram_health(raw_stats)
    check_ram_health(raw_stats)

    thresholds = _sanitize_thresholds({
        "queue_warn": bad_val,
        "vram_warn_pct": bad_val,
        "stale_job_minutes": bad_val,
        "history_jobs": bad_val,
    })
    for v in thresholds.values():
        if isinstance(v, float):
            assert not math.isnan(v) and not math.isinf(v)

    cfg = Config({"thresholds": thresholds, "interval": bad_val, "timeout": bad_val, "max_backups": bad_val})
    assert isinstance(cfg.interval, int)
    assert isinstance(cfg.timeout, float) and not math.isnan(cfg.timeout) and not math.isinf(cfg.timeout)
    assert isinstance(cfg.max_backups, int)


def test_seeded_fuzz_parsers():
    rng = random.Random(42)
    pool = [
        None, True, False, 0, -1, 0.5, 10**18, float("nan"), float("inf"),
        float("-inf"), "", "bad", "<script>alert(1)</script>", [], {},
    ]
    for _ in range(100):
        raw_stats = {
            "cpu_utilization": rng.choice(pool),
            "ram_total": rng.choice(pool),
            "ram_used": rng.choice(pool),
            "devices": [
                {
                    "name": rng.choice(pool),
                    "type": rng.choice(["cuda", "cpu", None, 123]),
                    "index": rng.choice(pool),
                    "vram_total": rng.choice(pool),
                    "vram_free": rng.choice(pool),
                    "vram_used": rng.choice(pool),
                }
            ],
        }
        _parse_system_stats(raw_stats)
        check_vram_health(raw_stats)
        check_ram_health(raw_stats)

        raw_q = {"queue_running": rng.choice(pool), "queue_pending": rng.choice(pool)}
        check_queue_health(raw_q)
        check_stale_jobs(raw_q, stale_minutes=5, running_since={})

        raw_hist = {"p1": {"status": {"status_str": rng.choice(pool), "messages": rng.choice(pool)}}}
        _parse_history(raw_hist)
        check_error_rate(raw_hist)

        raw_obj = {"CheckpointLoaderSimple": {"input": {"required": {"ckpt_name": rng.choice(pool)}}}}
        detect_nunchaku(raw_obj)
        scan_models_from_object_info(raw_obj)
        check_model_files(raw_obj, {"checkpoints": ["x.safetensors"]})


def test_webhook_rate_limit_thread_safety():
    url = "https://discord.com/api/webhooks/0/thread-safety-test"
    _last_fired.pop(url, None)
    passed = 0
    lock = threading.Lock()
    barrier = threading.Barrier(16)

    def worker():
        nonlocal passed
        barrier.wait()
        if _should_fire(url, 300.0):
            with lock:
                passed += 1

    threads = [threading.Thread(target=worker) for _ in range(16)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    assert passed == 1
