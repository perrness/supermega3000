# External phase contract fixtures

Unmodified files from [perrness/skills](https://github.com/perrness/skills),
external phase contract version 1, at commit
`21e3baf3175bc3e4b32753925b8e623ae0554978`.

`orchestrate/` holds the contract's three schemas and every golden fixture.
`SHA256SUMS` lists their digests. The app bundles only the files a phase
reads, in `Sources/AgentWorkspace/Resources/PhaseContract`.

To move to another commit, check it out and run this from the repository root:

```sh
Support/refresh-phase-contract.sh <skills checkout> <full commit hash>
```

The script needs Python 3 and runs the producer's own fixture check. It
refuses a changed version 1 schema, and replaces nothing until the new copies
are complete. Afterwards:

1. Update the commit in this file.
2. Update both printed values in `PhaseContract.swift`.
3. Update the bundle digest in `PhaseContractTests.loadsThePinnedContract`.
4. Run `make verify`.

Never edit the copied files by hand.
