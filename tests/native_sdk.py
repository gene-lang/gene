"""The environment native tests compile in: the default SDK, or on macOS one
that links when the default does not."""
import importlib.util
from pathlib import Path

_spec = importlib.util.spec_from_file_location(
    "genex_build_aot",
    Path(__file__).resolve().parents[1] / "src/genex/tools/build_aot.py")
_driver = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(_driver)

native_environment = _driver.native_environment
