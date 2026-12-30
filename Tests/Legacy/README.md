# Pre-controller regression suite

Run `Tests/Legacy/run.sh` from a checkout containing commit `3080624`. The script
exports that revision to a temporary directory, overlays the original tests here
at their old paths and runs the two original Swift test bundles. It does not check
out a different branch or run the examples. The files in this directory are
preserved byte-for-byte; the original production implementation comes from Git.

These tests describe the **old** contract. They are not a second implementation
of the current engine and are not included in the current test count.

| Old assumptions | Next coverage |
| --- | --- |
| A changed hash or monitor triggers a rollout. | `ResourceControllerTests` checks semantic replacements, repeated drift, unchanged samples and verified repairs. |
| Dropping a declaration uninstalls it, including at restart. | `ResourceControllerTests` and `ControllerRecoveryTests` separate pause, resume and verified explicit absence. |
| A first failed write can trigger implicit removal. | `ControllerRecoveryTests` verifies retry, wait, rollback and pending journal entries. |
| Fact reads, reflection and `@FactEntry` drive evaluation. | `StatusMacroTests`, `ResourceControllerTests` and `DeveloperToolsEngineTests` cover typed observations, probes and gates. |
| Installer methods and snapshots use the old static API. | `DeveloperToolsControllerTests` and `PkgControllerTests` exercise the new read/repair split and ownership checks. Independent parser, disk and version tests also run against the current implementations. |

To run only the current implementation use `swift test` or `Tests/run.sh` as
described in the repository README.
