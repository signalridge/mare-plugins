import os
import shutil
import stat
import sys
from pathlib import Path


def _clear_readonly_and_retry(func, path, _exc):
    os.chmod(path, stat.S_IWRITE)
    func(path)


def _rmtree_longpath(path: Path) -> None:
    target = f"\\\\?\\{path.resolve()}" if os.name == "nt" else str(path)
    kw = (
        {"onexc": _clear_readonly_and_retry}
        if sys.version_info >= (3, 12)
        else {"onerror": _clear_readonly_and_retry}
    )
    shutil.rmtree(target, **kw)
