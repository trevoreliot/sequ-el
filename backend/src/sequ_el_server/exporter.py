"""Backend streaming exporters for csv, txt, xlsx, pkl, and parquet."""

from __future__ import annotations

import contextlib
import csv
import datetime
import json
import math
import threading
import time
from collections.abc import Callable, Iterator
from dataclasses import dataclass
from decimal import Decimal
from pathlib import Path
from typing import Any

import pandas as pd
import pyarrow as pa
import pyarrow.parquet as pq
import xlsxwriter

from sequ_el_server.adapters.base import (
    ColumnMeta,
    DatabaseAdapter,
    ExportError,
    ProgressCallback,
    SequElError,
    TaskCancelledError,
)

SUPPORTED_FORMATS: frozenset[str] = frozenset({"csv", "txt", "xlsx", "pkl", "parquet"})
DEFAULT_BATCH_SIZE = 10_000


@dataclass(slots=True)
class ExportResult:
    """Wire result for `query/export'."""

    path: str
    row_count: int
    bytes_written: int
    elapsed_ms: int

    def to_dict(self) -> dict[str, Any]:
        return {
            "path": self.path,
            "row_count": self.row_count,
            "bytes_written": self.bytes_written,
            "elapsed_ms": self.elapsed_ms,
        }


def _deduplicate_names(columns: list[ColumnMeta]) -> list[str]:
    """Ensure unique column names for typed formats like Parquet and Pandas PKL."""
    seen: dict[str, int] = {}
    names: list[str] = []
    for idx, col in enumerate(columns):
        base = col.name or f"col_{idx}"
        count = seen.get(base, 0)
        if count == 0:
            names.append(base)
        else:
            names.append(f"{base}_{count + 1}")
        seen[base] = count + 1
    return names


def _csv_cell(val: Any) -> Any:
    if val is None:
        return ""
    if isinstance(val, (bytes, bytearray, memoryview)):
        return f"<binary {len(val)} B>"
    if isinstance(val, (datetime.datetime, datetime.date, datetime.time)):
        return val.isoformat()
    if isinstance(val, (dict, list)):
        return json.dumps(val, ensure_ascii=False, separators=(",", ":"), default=str)
    return val


def _write_delimited(
    out_path: Path,
    columns: list[ColumnMeta],
    batches: Iterator[list[tuple[Any, ...]]],
    *,
    delimiter: str,
    cancel_event: threading.Event | None,
    on_progress: ProgressCallback | None,
) -> int:
    row_count = 0
    with out_path.open("w", encoding="utf-8", newline="") as fh:
        writer = csv.writer(fh, delimiter=delimiter)
        if columns:
            writer.writerow([col.name for col in columns])
        for batch in batches:
            if cancel_event is not None and cancel_event.is_set():
                raise TaskCancelledError("Export cancelled")
            writer.writerows([[_csv_cell(v) for v in row] for row in batch])
            row_count += len(batch)
            if on_progress is not None:
                on_progress("exporting", f"{row_count:,} rows written")
    return row_count


def _write_xlsx(
    out_path: Path,
    columns: list[ColumnMeta],
    batches: Iterator[list[tuple[Any, ...]]],
    *,
    cancel_event: threading.Event | None,
    on_progress: ProgressCallback | None,
) -> int:
    workbook = xlsxwriter.Workbook(
        str(out_path),
        {
            "constant_memory": True,
            "nan_inf_to_errors": True,
            "remove_timezone": True,
        },
    )
    try:
        worksheet = workbook.add_worksheet("Results")
        header_fmt = workbook.add_format({"bold": True})
        date_fmt = workbook.add_format({"num_format": "yyyy-mm-dd"})
        dt_fmt = workbook.add_format({"num_format": "yyyy-mm-dd hh:mm:ss"})

        ncols = len(columns)
        col_widths = [max(len(col.name), 4) for col in columns]

        if ncols > 0:
            for c_idx, col in enumerate(columns):
                worksheet.write_string(0, c_idx, col.name, header_fmt)

        row_count = 0
        excel_row = 1
        for batch in batches:
            if cancel_event is not None and cancel_event.is_set():
                raise TaskCancelledError("Export cancelled")
            for row in batch:
                for c_idx, val in enumerate(row):
                    if val is None:
                        continue
                    if isinstance(val, bool):
                        worksheet.write_boolean(excel_row, c_idx, val)
                        w = 5
                    elif isinstance(val, int):
                        worksheet.write_number(excel_row, c_idx, val)
                        w = len(str(val))
                    elif isinstance(val, float):
                        if math.isnan(val) or math.isinf(val):
                            s = str(val)
                            worksheet.write_string(excel_row, c_idx, s)
                            w = len(s)
                        else:
                            worksheet.write_number(excel_row, c_idx, val)
                            w = len(f"{val:g}")
                    elif isinstance(val, Decimal):
                        if val.is_nan() or val.is_infinite():
                            s = str(val)
                            worksheet.write_string(excel_row, c_idx, s)
                            w = len(s)
                        else:
                            worksheet.write_number(excel_row, c_idx, float(val))
                            w = len(format(val, "f"))
                    elif isinstance(val, datetime.datetime):
                        worksheet.write_datetime(excel_row, c_idx, val, dt_fmt)
                        w = 19
                    elif isinstance(val, datetime.date):
                        worksheet.write_datetime(excel_row, c_idx, val, date_fmt)
                        w = 10
                    elif isinstance(val, (bytes, bytearray, memoryview)):
                        s = f"<binary {len(val)} B>"
                        worksheet.write_string(excel_row, c_idx, s)
                        w = len(s)
                    elif isinstance(val, (dict, list)):
                        s = json.dumps(val, ensure_ascii=False, separators=(",", ":"), default=str)
                        worksheet.write_string(excel_row, c_idx, s[:32767])
                        w = min(len(s), 60)
                    else:
                        s = str(val)
                        worksheet.write_string(excel_row, c_idx, s[:32767])
                        w = min(len(s), 60)

                    if c_idx < ncols and w > col_widths[c_idx]:
                        col_widths[c_idx] = w
                excel_row += 1
            row_count += len(batch)
            if on_progress is not None:
                on_progress("exporting", f"{row_count:,} rows written")

        for c_idx, width in enumerate(col_widths):
            worksheet.set_column(c_idx, c_idx, min(width + 2, 60))
    finally:
        workbook.close()

    return row_count


def _arrow_type_for_kind(kind: str) -> pa.DataType:
    mapping: dict[str, pa.DataType] = {
        "int": pa.int64(),
        "float": pa.float64(),
        "decimal": pa.float64(),
        "bool": pa.bool_(),
        "date": pa.date32(),
        "datetime": pa.timestamp("us"),
        "binary": pa.binary(),
    }
    return mapping.get(kind, pa.string())


def _normalize_arrow_value(val: Any) -> Any:
    if val is None:
        return None
    if isinstance(val, Decimal):
        return None if val.is_nan() else float(val)
    if isinstance(val, (bytearray, memoryview)):
        return bytes(val)
    if isinstance(val, (dict, list)):
        return json.dumps(val, ensure_ascii=False, separators=(",", ":"), default=str)
    return val


def _build_arrow_array(values: list[Any], target_type: pa.DataType | None, kind: str) -> pa.Array:
    cleaned = [_normalize_arrow_value(v) for v in values]
    if target_type is not None:
        try:
            return pa.array(cleaned, type=target_type)
        except (pa.ArrowInvalid, pa.ArrowTypeError, ValueError, TypeError):
            if pa.types.is_string(target_type) or pa.types.is_large_string(target_type):
                return pa.array([None if v is None else str(v) for v in cleaned], type=target_type)
            raise

    try:
        arr = pa.array(cleaned)
    except (pa.ArrowInvalid, pa.ArrowTypeError, ValueError, TypeError):
        arr = pa.array([None if v is None else str(v) for v in cleaned], type=pa.string())

    if pa.types.is_null(arr.type):
        return pa.array(cleaned, type=_arrow_type_for_kind(kind))
    return arr


def _write_parquet(
    out_path: Path,
    columns: list[ColumnMeta],
    batches: Iterator[list[tuple[Any, ...]]],
    *,
    cancel_event: threading.Event | None,
    on_progress: ProgressCallback | None,
) -> int:
    col_names = _deduplicate_names(columns)
    ncols = len(columns)
    writer: pq.ParquetWriter | None = None
    schema: pa.Schema | None = None
    row_count = 0

    try:
        for batch in batches:
            if cancel_event is not None and cancel_event.is_set():
                raise TaskCancelledError("Export cancelled")

            col_data = [[row[c] for row in batch] for c in range(ncols)]
            if schema is None:
                arrays = [
                    _build_arrow_array(col_data[c], None, columns[c].kind)
                    for c in range(ncols)
                ]
                schema = pa.schema(
                    [pa.field(col_names[c], arrays[c].type) for c in range(ncols)]
                )
                writer = pq.ParquetWriter(str(out_path), schema, compression="snappy")
            else:
                arrays = [
                    _build_arrow_array(col_data[c], schema.field(c).type, columns[c].kind)
                    for c in range(ncols)
                ]

            table = pa.Table.from_arrays(arrays, schema=schema)
            assert writer is not None
            writer.write_table(table)
            row_count += len(batch)
            if on_progress is not None:
                on_progress("exporting", f"{row_count:,} rows written")

        if writer is None:
            empty_schema = pa.schema(
                [
                    pa.field(col_names[c], _arrow_type_for_kind(columns[c].kind))
                    for c in range(ncols)
                ]
            )
            empty_arrays = [pa.array([], type=field.type) for field in empty_schema]
            empty_table = pa.Table.from_arrays(empty_arrays, schema=empty_schema)
            pq.write_table(empty_table, str(out_path), compression="snappy")
    finally:
        if writer is not None:
            writer.close()

    return row_count


def _write_pkl(
    out_path: Path,
    columns: list[ColumnMeta],
    batches: Iterator[list[tuple[Any, ...]]],
    *,
    cancel_event: threading.Event | None,
    on_progress: ProgressCallback | None,
) -> int:
    col_names = _deduplicate_names(columns)
    all_rows: list[tuple[Any, ...]] = []
    row_count = 0
    for batch in batches:
        if cancel_event is not None and cancel_event.is_set():
            raise TaskCancelledError("Export cancelled")
        all_rows.extend(batch)
        row_count += len(batch)
        if on_progress is not None:
            on_progress("exporting", f"{row_count:,} rows buffered")

    if cancel_event is not None and cancel_event.is_set():
        raise TaskCancelledError("Export cancelled")

    df = pd.DataFrame(all_rows, columns=col_names)
    df.to_pickle(str(out_path))
    return row_count


def export_query(
    adapter: DatabaseAdapter,
    *,
    sql: str,
    path: str,
    fmt: str,
    delimiter: str | None = None,
    limit: int | None = None,
    params: dict[str, Any] | None = None,
    batch_size: int = DEFAULT_BATCH_SIZE,
    cancel_event: threading.Event | None = None,
    on_progress: ProgressCallback | None = None,
    register_cancel: Callable[[Callable[[], bool]], None] | None = None,
) -> ExportResult:
    """Stream query results from a short-lived worker connection directly to disk."""
    norm_fmt = fmt.lower().lstrip(".")
    if norm_fmt not in SUPPORTED_FORMATS:
        raise ExportError(f"Unsupported export format: {fmt!r}")

    out_path = Path(path).expanduser().resolve()
    try:
        out_path.parent.mkdir(parents=True, exist_ok=True)
    except OSError as exc:
        raise ExportError(f"Cannot create export directory '{out_path.parent}': {exc}") from exc

    t0 = time.perf_counter()
    if on_progress is not None:
        on_progress("executing", f"Starting {norm_fmt} export")

    try:
        with adapter.open_export_stream(
            sql,
            batch_size=batch_size,
            limit=limit,
            params=params,
            cancel_event=cancel_event,
            register_cancel=register_cancel,
        ) as (columns, batches):
            if norm_fmt == "csv":
                row_count = _write_delimited(
                    out_path,
                    columns,
                    batches,
                    delimiter=delimiter or ",",
                    cancel_event=cancel_event,
                    on_progress=on_progress,
                )
            elif norm_fmt == "txt":
                row_count = _write_delimited(
                    out_path,
                    columns,
                    batches,
                    delimiter="\t" if delimiter is None else delimiter,
                    cancel_event=cancel_event,
                    on_progress=on_progress,
                )
            elif norm_fmt == "xlsx":
                row_count = _write_xlsx(
                    out_path,
                    columns,
                    batches,
                    cancel_event=cancel_event,
                    on_progress=on_progress,
                )
            elif norm_fmt == "parquet":
                row_count = _write_parquet(
                    out_path,
                    columns,
                    batches,
                    cancel_event=cancel_event,
                    on_progress=on_progress,
                )
            else:  # pkl
                row_count = _write_pkl(
                    out_path,
                    columns,
                    batches,
                    cancel_event=cancel_event,
                    on_progress=on_progress,
                )
    except TaskCancelledError:
        with contextlib.suppress(OSError):
            out_path.unlink(missing_ok=True)
        raise
    except SequElError:
        with contextlib.suppress(OSError):
            out_path.unlink(missing_ok=True)
        raise
    except Exception as exc:  # noqa: BLE001
        with contextlib.suppress(OSError):
            out_path.unlink(missing_ok=True)
        raise ExportError(f"Export to '{out_path}' failed: {exc}") from exc

    bytes_written = out_path.stat().st_size if out_path.exists() else 0
    elapsed_ms = int(round((time.perf_counter() - t0) * 1000))
    return ExportResult(
        path=str(out_path),
        row_count=row_count,
        bytes_written=bytes_written,
        elapsed_ms=elapsed_ms,
    )
