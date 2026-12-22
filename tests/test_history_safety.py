"""An unreadable or half-written history file must not be silently lost."""

from pathlib import Path

import pytest

import tracking

ITEM = {"productUrl": "u", "name": "Pants", "salePrice": 590}


@pytest.fixture
def history_file(monkeypatch, tmp_path: Path) -> Path:
    path = tmp_path / "price-history.json"
    monkeypatch.setattr(tracking, "HISTORY_FILE", path)
    return path


def test_corrupt_history_is_set_aside_not_overwritten(history_file: Path):
    history_file.write_text('{"u": {"history": [', encoding="utf-8")
    tracking.update_history([ITEM])
    kept = history_file.with_name("price-history.json.corrupt")
    assert kept.read_text(encoding="utf-8") == '{"u": {"history": ['


def test_interrupted_write_keeps_the_old_history(history_file: Path, monkeypatch):
    tracking.update_history([ITEM])
    before = history_file.read_text(encoding="utf-8")

    def disk_full(self, data, *args, **kwargs):
        with open(self, "w", encoding="utf-8") as f:
            f.write(data[:5])
        raise OSError("No space left on device")

    monkeypatch.setattr(Path, "write_text", disk_full)
    with pytest.raises(OSError):
        tracking.update_history([{**ITEM, "salePrice": 490}])
    assert history_file.read_bytes().decode() == before
