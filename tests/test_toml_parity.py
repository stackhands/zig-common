"""Parity suite comparing `zig-common`'s TOML 1.0 parser (`toml_parity_probe`)
against Python's stdlib `tomllib`.
"""

from __future__ import annotations

import datetime
import json
import math
import os
import pathlib
import subprocess
import tomllib

PROBE = pathlib.Path(
    os.environ.get(
        "TOML_PARITY_PROBE",
        pathlib.Path(__file__).resolve().parent.parent / "zig-out" / "bin" / "toml_parity_probe",
    )
)


def py_to_canonical(val):
    if isinstance(val, dict):
        return {k: py_to_canonical(v) for k, v in val.items()}
    if isinstance(val, list):
        return [py_to_canonical(v) for v in val]
    if isinstance(val, bool):
        return {"t": "bool", "v": val}
    if isinstance(val, int):
        return {"t": "int", "v": val}
    if isinstance(val, float):
        if math.isnan(val):
            return {"t": "float", "v": "nan"}
        if math.isinf(val):
            return {"t": "float", "v": "inf" if val > 0 else "-inf"}
        return {"t": "float", "v": val}
    if isinstance(val, str):
        return {"t": "str", "v": val}
    if isinstance(val, datetime.datetime):
        if val.tzinfo is None:
            return {"t": "datetime", "v": val.isoformat()}
        return {"t": "offset_datetime", "v": val.isoformat()}
    if isinstance(val, datetime.date):
        return {"t": "date", "v": val.isoformat()}
    if isinstance(val, datetime.time):
        return {"t": "time", "v": val.isoformat()}
    raise TypeError(type(val))


def run_probe(doc: str) -> subprocess.CompletedProcess[bytes]:
    return subprocess.run([str(PROBE)], input=doc.encode("utf-8"), capture_output=True, check=False)


VALID_DOCS = [
    "",
    "# comment only\n",
    """
schema_version = 1
kind = "site"

[site]
name = "example-cluster"

[scheduler]
kind = "slurm"
account = "acc-1"
extra_args = ["--exclusive", "--mem=0"]

[[targets]]
name = "zen4"
arch = "x86_64/amd/zen4"
env = { EB_THREADS = "16", LC_ALL = "C.UTF-8" }
select.include = ["^GROMACS", "^FFTW"]
select.exclude = ["^CUDA"]

[[targets]]
name = "h100"
arch = "x86_64/intel/sapphire_rapids"
""",
    """
[numbers]
zero = 0
pos = +99
neg = -42
under = 1_000_000
hex = 0xdead_beef
oct = 0o755
bin = 0b1010_0101
f1 = 1.0
f2 = -0.01
f3 = 5e+22
f4 = 1e06
f5 = -2E-2
f6 = 224_617.445_991_228
inf_p = inf
inf_n = -inf
nan_v = nan
""",
    """
[strings]
basic = "a\\tb\\nc\\"d\\\\e\\u00e9\\U0001F600"
literal = 'C:\\Users\\nodejs\\templates'
ml_basic = \"\"\"
Roses are red
Violets are blue\"\"\"
ml_trim = \"\"\"
The quick brown \\
   fox jumps over \\
   the lazy dog.\"\"\"
ml_quotes = \"\"\"Here are two quotes: "". Simple enough.\"\"\"
ml_end_quotes = \"\"\"Here are five quotes at the end: ""\"\"\"
ml_lit = '''
The first newline is
trimmed in raw strings.
   All other whitespace
   is preserved.
'''
""",
    """
[dates]
odt1 = 1979-05-27T07:32:00Z
odt2 = 1979-05-27T00:32:00-07:00
odt3 = 1979-05-27T00:32:00.999999-07:00
odt4 = 1979-05-27 07:32:00Z
ldt1 = 1979-05-27T07:32:00
ldt2 = 1979-05-27T00:32:00.999999
ld1 = 1979-05-27
lt1 = 07:32:00
lt2 = 00:32:00.999999
""",
    """
[fruit]
apple.color = "red"
apple.taste.sweet = true

[fruit.apple.texture]
smooth = true

[a.b]
x = 1

[a]
y = 2

[[products]]
name = "Hammer"
sku = 738594937

[[products]]

[[products]]
name = "Nail"
sku = 284758393
color = "gray"

[[fruits]]
name = "apple"

[fruits.physical]
color = "red"
shape = "round"

[[fruits.varieties]]
name = "red delicious"

[[fruits.varieties]]
name = "granny smith"
""",
    """
[arrays]
empty = []
mixed = [ 0.1, 0.2, 0.5, 1, 2, 5, "str", { a = 1 }, [true, false] ]
multiline = [
  1,
  2, # comment
  3,
]
""",
]

INVALID_DOCS = [
    "a = 01\n",
    "a = 1__0\n",
    "a = _1\n",
    "a = 1_\n",
    "a = .5\n",
    "a = 5.\n",
    "a = 01.5\n",
    "a = { b = 1, }\n",
    "a = {\n b = 1\n}\n",
    "a = { b = 1 }\na.c = 2\n",
    "a.b = 1\n[a]\nc = 2\n",
    "[a]\nb = 1\n[a]\nc = 2\n",
    "a = [1]\n[[a]]\nb = 1\n",
    'a = "\\uD800"\n',
    'a = "\\x41"\n',
    "d = 2025-02-29\n",
    "t = 24:00:00\n",
    "a = 1 b = 2\n",
    "a = \"unterminated\n",
    "a = 'unterminated\n",
    "a = 1\na = 2\n",
]


def assert_equal_canonical(got, want):
    if isinstance(want, dict) and want.get("t") == "float" and isinstance(want.get("v"), float):
        assert got.get("t") == "float" and isinstance(got.get("v"), (int, float))
        assert math.isclose(float(got["v"]), want["v"], rel_tol=1e-12, abs_tol=0.0), (got, want)
        return
    if isinstance(want, dict):
        assert isinstance(got, dict) and list(got.keys()) == list(want.keys()), (got, want)
        for k in want:
            assert_equal_canonical(got[k], want[k])
        return
    if isinstance(want, list):
        assert isinstance(got, list) and len(got) == len(want), (got, want)
        for g, w in zip(got, want):
            assert_equal_canonical(g, w)
        return
    assert got == want, (got, want)


def main() -> None:
    assert PROBE.is_file(), f"probe not built: {PROBE}"
    for idx, doc in enumerate(VALID_DOCS):
        want = py_to_canonical(tomllib.loads(doc))
        res = run_probe(doc)
        assert res.returncode == 0, f"case {idx} failed: {res.stderr.decode('utf-8', 'replace')}"
        got = json.loads(res.stdout.decode("utf-8"))
        assert_equal_canonical(got, want)

    for idx, doc in enumerate(INVALID_DOCS):
        try:
            tomllib.loads(doc)
        except tomllib.TOMLDecodeError:
            pass
        else:
            raise AssertionError(f"invalid case {idx} unexpectedly accepted by tomllib: {doc!r}")
        res = run_probe(doc)
        assert res.returncode != 0, f"invalid case {idx} unexpectedly accepted by Zig parser: {doc!r}"

    print(f"TOML parity OK: {len(VALID_DOCS)} valid + {len(INVALID_DOCS)} invalid cases matched tomllib")


if __name__ == "__main__":
    main()
