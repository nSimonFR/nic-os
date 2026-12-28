"""Shared helpers for the nic-os rpi5 scripts.

Two rules keep them testable off-host:

* No side effects at import time: no file opens, no `os.environ[...]`, no
  module-level path constants. Config is read in `main()` and passed down.
* Every I/O call takes an injectable seam (`opener=`, `sleep=`, `log=`) whose
  default is the real thing.
"""

__all__ = [
    "httpjson",
    "logs",
    "ryot",
    "secrets",
    "state",
]
