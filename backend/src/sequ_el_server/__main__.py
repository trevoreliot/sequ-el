"""Entry point for the persistent sequ-el JSON-RPC 2.0 server."""

from __future__ import annotations

import contextlib
import logging
import os
import signal
import sys
from typing import BinaryIO

from sequ_el_server.rpc import RpcServer


def _isolate_rpc_stdout() -> BinaryIO:
    """Reserve real fd 1 exclusively for JSON-RPC frames; route all other stdout to stderr."""
    rpc_fd = os.dup(1)
    os.dup2(2, 1)
    sys.stdout = sys.stderr
    return os.fdopen(rpc_fd, "wb", buffering=0)


def _configure_logging() -> None:
    level_name = os.environ.get("SEQU_EL_LOG_LEVEL", "INFO").upper()
    level = getattr(logging, level_name, logging.INFO)
    logging.basicConfig(
        level=level,
        stream=sys.stderr,
        format="%(asctime)s [%(levelname)s] %(threadName)s %(name)s: %(message)s",
    )


def main() -> int:
    rpc_stdout = _isolate_rpc_stdout()
    _configure_logging()
    logger = logging.getLogger("sequ_el_server")

    server = RpcServer(sys.stdin.buffer, rpc_stdout)

    def _handle_signal(signum: int, _frame: object) -> None:
        logger.info("Received signal %d; cancelling active tasks and shutting down", signum)
        server.request_stop(cancel_active=True)

    signal.signal(signal.SIGTERM, _handle_signal)

    try:
        server.serve_forever()
    except KeyboardInterrupt:
        logger.info("Interrupted; shutting down")
        server.shutdown(cancel_active=True)
    except Exception:  # noqa: BLE001
        logger.exception("Fatal error in sequ-el server")
        server.shutdown(cancel_active=True)
        return 1
    finally:
        with contextlib.suppress(OSError):
            rpc_stdout.close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
