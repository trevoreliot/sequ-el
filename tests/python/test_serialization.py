"""Unit tests for type normalization and safe wire serialization."""

from __future__ import annotations

import datetime
import json
from decimal import Decimal

import pytest

from sequ_el_server.adapters.base import (
    VALID_COLUMN_KINDS,
    infer_column_kind_from_values,
    normalize_type_name,
    serialize_cell,
    serialize_rows,
)


@pytest.mark.parametrize(
    ("raw_type", "expected"),
    [
        ("INTEGER", "int"),
        ("int8", "int"),
        ("BIGINT", "int"),
        ("serial4", "int"),
        ("REAL", "float"),
        ("double precision", "float"),
        ("float8", "float"),
        ("NUMERIC(18, 4)", "decimal"),
        ("DECIMAL(10,2)", "decimal"),
        ("NUMBER(12,0)", "decimal"),
        ("MONEY", "decimal"),
        ("VARCHAR(255)", "string"),
        ("NVARCHAR(MAX)", "string"),
        ("TEXT", "string"),
        ("UUID", "string"),
        ("DATE", "date"),
        ("TIMESTAMP WITH TIME ZONE", "datetime"),
        ("DATETIME2(7)", "datetime"),
        ("TIMESTAMPTZ", "datetime"),
        ("BOOLEAN", "bool"),
        ("BIT", "bool"),
        ("JSONB", "json"),
        ("JSON", "json"),
        ("int4[]", "json"),
        ("BLOB", "binary"),
        ("BYTEA", "binary"),
        ("VARBINARY(MAX)", "binary"),
        ("", "unknown"),
        (None, "unknown"),
        ("GEOMETRY", "unknown"),
    ],
)
def test_normalize_type_name(raw_type: str | None, expected: str) -> None:
    kind = normalize_type_name(raw_type)
    assert kind in VALID_COLUMN_KINDS
    assert kind == expected


def test_infer_column_kind_from_values() -> None:
    assert infer_column_kind_from_values([None, None])[0] == "unknown"
    assert infer_column_kind_from_values([1, 2, None])[0] == "int"
    assert infer_column_kind_from_values([True, False, None])[0] == "bool"
    assert infer_column_kind_from_values([1, 2.5])[0] == "float"
    assert infer_column_kind_from_values(["a", "b"])[0] == "string"
    assert infer_column_kind_from_values([b"abc", None])[0] == "binary"
    assert infer_column_kind_from_values([1, "mixed"])[0] == "unknown"


def test_serialize_cell_primitives_and_specials() -> None:
    assert serialize_cell(None) == (None, False)
    assert serialize_cell(True) == (True, False)
    assert serialize_cell(False) == (False, False)
    assert serialize_cell(42) == (42, False)
    assert serialize_cell(3.14) == (3.14, False)
    assert serialize_cell(float("nan")) == ("NaN", False)
    assert serialize_cell(float("inf")) == ("Infinity", False)
    assert serialize_cell(float("-inf")) == ("-Infinity", False)


def test_serialize_cell_decimals() -> None:
    # Exact <= 15 significant digits -> JSON number
    val, trunc = serialize_cell(Decimal("123.45"))
    assert val == 123.45
    assert isinstance(val, float)
    assert not trunc

    val_int, trunc_int = serialize_cell(Decimal("42"))
    assert val_int == 42
    assert isinstance(val_int, int)
    assert not trunc_int

    # > 15 significant digits -> exact string
    big = Decimal("1234567890123456.78")
    val_big, trunc_big = serialize_cell(big)
    assert val_big == "1234567890123456.78"
    assert isinstance(val_big, str)
    assert not trunc_big

    # Overflow beyond IEEE-754 float -> string
    huge = Decimal("1e400")
    val_huge, _ = serialize_cell(huge)
    assert isinstance(val_huge, str)

    assert serialize_cell(Decimal("NaN")) == ("NaN", False)
    assert serialize_cell(Decimal("Infinity")) == ("Infinity", False)
    assert serialize_cell(Decimal("-Infinity")) == ("-Infinity", False)


def test_serialize_cell_temporal_binary_json_and_truncation() -> None:
    dt = datetime.datetime(2026, 12, 9, 14, 30, 0)
    d = datetime.date(2026, 12, 9)
    t = datetime.time(14, 30, 5)
    assert serialize_cell(dt) == ("2026-12-09T14:30:00", False)
    assert serialize_cell(d) == ("2026-12-09", False)
    assert serialize_cell(t) == ("14:30:05", False)

    assert serialize_cell(b"\x00\x01\x02") == ("<binary 3 B>", False)
    assert serialize_cell(bytearray(b"hello")) == ("<binary 5 B>", False)
    assert serialize_cell(memoryview(b"ab")) == ("<binary 2 B>", False)

    jval, jtrunc = serialize_cell({"a": 1, "b": [2, 3]}, max_cell_chars=4096)
    assert jval == '{"a":1,"b":[2,3]}'
    assert not jtrunc

    long_str = "a" * 50
    sval, strunc = serialize_cell(long_str, max_cell_chars=20)
    assert sval == "a" * 20
    assert strunc is True


def test_serialize_rows_tracks_truncation_and_json_safety() -> None:
    raw_rows = [
        (1, "short", float("nan")),
        (2, "0123456789abcdef", b"\xde\xad"),
    ]
    rows, truncated, payload_bytes = serialize_rows(raw_rows, max_cell_chars=10)
    assert rows == [
        [1, "short", "NaN"],
        [2, "0123456789", "<binary 2 B>"],
    ]
    assert truncated == [[1, 1]]
    assert payload_bytes > 0
    # Strict JSON validation (allow_nan=False)
    encoded = json.dumps(rows, allow_nan=False)
    assert "NaN" in encoded
