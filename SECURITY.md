# Security Policy

## Supported versions

Security fixes apply to the latest tagged release (`vX.Y.Z`) on `main`.

## Trust boundaries

- `zig-common` provides Linux kernel, filesystem, ELF, TOML, JSON, and
  process primitives used by `stackhands` tools. Callers must preserve
  directory-descriptor anchoring and validate untrusted paths and inputs at
  their CLI boundaries.
- Treat release tags, commit signatures, and `build.zig.zon` dependency hashes
  as part of the security surface.

## Reporting a vulnerability

Please **do not** open a public GitHub issue for security vulnerabilities.

Email the maintainer privately at [rgoswami@ieee.org](mailto:rgoswami@ieee.org)
with the affected version/tag or commit SHA, a minimal reproducer, and the
observed impact. Do not include credentials or private site configuration.

## Response targets

- **Acknowledgment:** within 2 business days
- **Initial triage and severity assessment:** within 5 business days
- **Critical / High vulnerabilities:** patched, tagged (`security(...)`), and
  documented in `CHANGELOG.md` as a top priority

## Safe harbor

Good-faith security research that avoids degrading service availability or
exfiltrating user data will not face legal action.
