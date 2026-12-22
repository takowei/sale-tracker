"""Scrape failures and broken source items must not look like price drops or
destroy previously collected data."""

import json
from pathlib import Path

import run_scrapers
import tracking
from scrapers import net_scraper, uniqlo_scraper

GOOD = {"productCode": "u1", "name": "Pants", "originPrice": 990, "minPrice": 590}


def _wire(monkeypatch, tmp_path: Path, uniqlo_raw: list, net: list) -> list:
    seen: list = []
    monkeypatch.setattr(run_scrapers, "DATA_DIR", tmp_path)
    monkeypatch.setattr(uniqlo_scraper, "_fetch_page", lambda c, page: (uniqlo_raw, 1))
    monkeypatch.setattr(uniqlo_scraper.time, "sleep", lambda s: None)
    monkeypatch.setattr(net_scraper, "scrape", lambda path: net)
    monkeypatch.setattr(tracking, "process", seen.extend)
    return seen


def test_item_without_a_price_is_left_out(monkeypatch, tmp_path: Path):
    broken = {"productCode": "u2", "name": "Tee", "originPrice": None, "minPrice": None}
    seen = _wire(monkeypatch, tmp_path, [GOOD, broken], [])
    run_scrapers.main()
    assert [p["salePrice"] for p in seen] == [590]
    saved = json.loads((tmp_path / "all_sale.json").read_text(encoding="utf-8"))
    assert [p["salePrice"] for p in saved] == [590]


def test_malformed_item_does_not_abort_the_run(monkeypatch, tmp_path: Path):
    broken = {"productCode": "u2", "name": "Tee", "originPrice": "590.0"}
    seen = _wire(monkeypatch, tmp_path, [broken, GOOD], [])
    run_scrapers.main()
    assert [p["name"] for p in seen] == ["Pants"]
