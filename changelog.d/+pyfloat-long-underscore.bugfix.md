`argparse.types.parsePyFloat` accepts a Python float with `_` digit separators at any length.
It used to return `null` once the digits passed 512 bytes, the same result as for invalid syntax.
An exact halfway value with those separators rounds to even, as the same digits do without `_`.
