"""If every scraper comes back empty, keep the last good data."""

from pathlib import Path

import run_scrapers
import tracking
from scrapers import net_scraper, uniqlo_scraper


def test_empty_run_keeps_previous_data(monkeypatch, tmp_path: Path):
    (tmp_path / "all_sale.json").write_text('[{"name": "old"}]', encoding="utf-8")
    processed: list = []
    monkeypatch.setattr(run_scrapers, "DATA_DIR", tmp_path)
    monkeypatch.setattr(uniqlo_scraper, "scrape", lambda path: [])
    monkeypatch.setattr(net_scraper, "scrape", lambda path: [])
    monkeypatch.setattr(tracking, "process", processed.append)

    run_scrapers.main()

    assert (tmp_path / "all_sale.json").read_text(
        encoding="utf-8"
    ) == '[{"name": "old"}]'
    assert processed == []
