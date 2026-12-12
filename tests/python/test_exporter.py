"""Round-trip, streaming, progress, and cancellation tests for backend exports."""

from __future__ import annotations

import csv
import time
import xml.etree.ElementTree as ET
import zipfile
from pathlib import Path

import pandas as pd
import polars as pl
import pyarrow.parquet as pq

from conftest import SubprocessRpcClient
from sequ_el_server.adapters.base import ERR_INVALID_PARAMS, ERR_TASK_CANCELLED, ConnectionConfig
from sequ_el_server.adapters.sqlite_adapter import SQLiteAdapter
from sequ_el_server.exporter import export_query


def test_export_roundtrip_all_five_formats(seeded_sqlite_db: Path, tmp_path: Path) -> None:
    adapter = SQLiteAdapter(
        ConnectionConfig(
            conn_id="exp",
            dialect="sqlite",
            params={"database": str(seeded_sqlite_db)},
        )
    )
    adapter.connect()
    sql = "SELECT id, name, amount, created_at FROM events ORDER BY id"
    try:
        # 1. CSV
        csv_path = tmp_path / "out.csv"
        csv_res = export_query(adapter, sql=sql, path=str(csv_path), fmt="csv")
        assert csv_res.row_count == 1200
        assert csv_res.bytes_written > 0
        with csv_path.open("r", encoding="utf-8", newline="") as fh:
            rows = list(csv.reader(fh))
        assert rows[0] == ["id", "name", "amount", "created_at"]
        assert len(rows) == 1201
        assert rows[1][0] == "1"
        assert rows[1][1] == "event_1_café"
        assert rows[10][2] == ""  # NULL amount on id=10

        # 2. TXT (pipe delimiter)
        txt_path = tmp_path / "out.txt"
        txt_res = export_query(
            adapter, sql=sql, path=str(txt_path), fmt="txt", delimiter="|", limit=50
        )
        assert txt_res.row_count == 50
        with txt_path.open("r", encoding="utf-8", newline="") as fh:
            txt_rows = list(csv.reader(fh, delimiter="|"))
        assert len(txt_rows) == 51
        assert txt_rows[0] == ["id", "name", "amount", "created_at"]

        # 3. XLSX (native types + auto-fitted column widths)
        xlsx_path = tmp_path / "out.xlsx"
        xlsx_res = export_query(adapter, sql=sql, path=str(xlsx_path), fmt="xlsx", limit=200)
        assert xlsx_res.row_count == 200
        assert xlsx_res.bytes_written > 0
        with zipfile.ZipFile(xlsx_path, "r") as zf:
            sheet_xml = zf.read("xl/worksheets/sheet1.xml")
        root = ET.fromstring(sheet_xml)
        ns = {"s": "http://schemas.openxmlformats.org/spreadsheetml/2006/main"}
        xml_rows = root.findall(".//s:sheetData/s:row", ns)
        assert len(xml_rows) == 201  # 1 header + 200 data rows
        cols_elem = root.findall(".//s:cols/s:col", ns)
        assert len(cols_elem) == 4  # Auto-fitted width entries for all 4 columns

        # 4. PKL (Pandas DataFrame pickle)
        pkl_path = tmp_path / "out.pkl"
        pkl_res = export_query(adapter, sql=sql, path=str(pkl_path), fmt="pkl")
        assert pkl_res.row_count == 1200
        df_pkl = pd.read_pickle(pkl_path)
        assert isinstance(df_pkl, pd.DataFrame)
        assert list(df_pkl.columns) == ["id", "name", "amount", "created_at"]
        assert len(df_pkl) == 1200
        assert int(df_pkl["id"].iloc[0]) == 1
        assert pd.isna(df_pkl["amount"].iloc[9])

        # 5. Parquet (readable by both Polars and PyArrow with native types)
        pq_path = tmp_path / "out.parquet"
        pq_res = export_query(
            adapter, sql=sql, path=str(pq_path), fmt="parquet", batch_size=500
        )
        assert pq_res.row_count == 1200
        pa_tbl = pq.read_table(pq_path)
        assert pa_tbl.num_rows == 1200
        assert pa_tbl.column_names == ["id", "name", "amount", "created_at"]
        pl_df = pl.read_parquet(pq_path)
        assert pl_df.height == 1200
        assert pl_df["id"].dtype == pl.Int64
        assert pl_df["amount"].dtype == pl.Float64
        assert pl_df["name"].dtype == pl.String
    finally:
        adapter.disconnect()


def test_rpc_50k_row_streaming_export_progress_and_nonblocking(
    rpc_client: SubprocessRpcClient,
    seeded_sqlite_db: Path,
    tmp_path: Path,
) -> None:
    rpc_client.request(
        "connection/connect",
        {
            "conn_id": "exp50k",
            "dialect": "sqlite",
            "params": {"database": str(seeded_sqlite_db)},
        },
    )

    out_pq = tmp_path / "fifty_k.parquet"
    sql_50k = (
        "WITH RECURSIVE seq(id) AS ("
        "  SELECT 1 UNION ALL SELECT id + 1 FROM seq WHERE id < 50000"
        ") SELECT id, 'row_' || id AS label, id * 1.5 AS score FROM seq"
    )
    exp_req_id = rpc_client.send(
        "query/export",
        {
            "task_id": "exp-50k",
            "conn_id": "exp50k",
            "sql": sql_50k,
            "path": str(out_pq),
            "format": "parquet",
            "delimiter": None,
            "limit": None,
            "params": None,
        },
    )

    # Interactive query runs concurrently on the main connection while worker exports
    quick = rpc_client.request(
        "query/execute",
        {"task_id": "quick-during-exp", "conn_id": "exp50k", "sql": "SELECT 777 AS ok"},
    )
    assert quick["result"]["rows"] == [[777]]

    exp_resp = rpc_client.wait_response(exp_req_id)
    assert "result" in exp_resp
    assert exp_resp["result"]["row_count"] == 50000
    assert exp_resp["result"]["bytes_written"] > 0

    # Verify periodic task/progress notifications were emitted across 10k batches
    exp_progress = [
        n["params"]
        for n in rpc_client.notifications
        if n.get("method") == "task/progress"
        and n["params"].get("task_id") == "exp-50k"
        and n["params"].get("kind") == "export"
    ]
    exporting_msgs = [p["detail"] for p in exp_progress if p["phase"] == "exporting"]
    assert len(exporting_msgs) >= 5  # 50k rows / 10k batch size = 5 progress updates
    assert any("10,000 rows written" in m for m in exporting_msgs)
    assert any("50,000 rows written" in m for m in exporting_msgs)

    # Round-trip read back with Polars
    df = pl.read_parquet(out_pq)
    assert df.height == 50000
    assert df["id"].dtype == pl.Int64
    assert df["score"].dtype == pl.Float64
    assert df["id"][-1] == 50000


def test_rpc_export_mid_stream_cancellation_and_errors(
    rpc_client: SubprocessRpcClient,
    seeded_sqlite_db: Path,
    tmp_path: Path,
) -> None:
    rpc_client.request(
        "connection/connect",
        {
            "conn_id": "exp_cancel",
            "dialect": "sqlite",
            "params": {"database": str(seeded_sqlite_db)},
        },
    )

    # Invalid format -> -32602
    bad_fmt = rpc_client.request(
        "query/export",
        {
            "task_id": "exp-bad",
            "conn_id": "exp_cancel",
            "sql": "SELECT 1",
            "path": str(tmp_path / "x.foo"),
            "format": "foo",
        },
    )
    assert bad_fmt["error"]["code"] == ERR_INVALID_PARAMS

    # Mid-export cancellation cleans up partial file and returns -32004
    huge_csv = tmp_path / "cancelled.csv"
    huge_sql = (
        "WITH RECURSIVE seq(id) AS ("
        "  SELECT 1 UNION ALL SELECT id + 1 FROM seq WHERE id < 20000000"
        ") SELECT id, 'payload_' || id FROM seq"
    )
    req_id = rpc_client.send(
        "query/export",
        {
            "task_id": "exp-huge",
            "conn_id": "exp_cancel",
            "sql": huge_sql,
            "path": str(huge_csv),
            "format": "csv",
        },
    )

    # Wait until first progress event arrives, then cancel mid-export
    deadline = time.monotonic() + 5.0
    saw_progress = False
    while time.monotonic() < deadline:
        msg = rpc_client.read_next_message()
        if (
            msg.get("method") == "task/progress"
            and msg["params"].get("task_id") == "exp-huge"
            and msg["params"].get("phase") == "exporting"
        ):
            saw_progress = True
            break
        rpc_client.notifications.append(msg)
    assert saw_progress

    cancel_resp = rpc_client.request("task/cancel", {"task_id": "exp-huge"})
    assert cancel_resp["result"] == {"cancelled": True}

    exp_resp = rpc_client.wait_response(req_id)
    assert "error" in exp_resp
    assert exp_resp["error"]["code"] == ERR_TASK_CANCELLED
    assert not huge_csv.exists()
