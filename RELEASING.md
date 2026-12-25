# Releasing

The [release guide](https://github.com/stackhands/.github/blob/main/RELEASING.md) has the steps.
`main` takes changes from pull requests only, so a release gets a branch `chore/release-X.Y.Z`.

## Before the version moves

`COMPAT.md` gets a row for the version, with the Zig version and the versions of the tools that build on it.
The hook in `cog.toml` refuses a version without a row.
The job `tools` in the checks of the pull request builds every tool against this commit.

## After the release

Each tool moves to the tag in a commit of its own:

```sh
zig fetch --save git+https://github.com/stackhands/zig-common#vX.Y.Z
```
