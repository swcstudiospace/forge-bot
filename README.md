# Wanda

One bot that rebuilds Omega Prime from the ground up and merges the agent logic of Omega Prime, oh-my-pi, prime-agent, Hermes Agent and Evot. Rattle core, Erlang/OTP and Elixir host, Bazel, and a guest machine of its own for tool calls.

**Status:** Phase 12 of 25. A scripted session reads, searches and edits a tree and runs commands and background jobs through the Rattle core, the Elixir host and its journal, and the Go executor, and survives being killed. The core decides what each call may do: external actions ask or are refused, plan mode only reads, and the operator can be asked a question. The system prompt and tool definitions are frozen per session, and a host given a context window compacts what outgrows it, keeping it all in the journal for `history_search`. There is no real model yet. A host given guests runs each session's tools in a Kata guest of its own, with the Asterinas or Linux kernel, scheduled by a single-node Nomad and with no network ([docs/GUESTS.md](docs/GUESTS.md)); otherwise commands run on the host's own machine.

## Build and test

Needs x86-64 Linux with glibc 2.39 or newer, [Bazelisk](https://github.com/bazelbuild/bazelisk) installed as `bazel`, Git, `curl`, Python 3.11 or newer for the repository checks, and `qemu-x86_64` on a processor without AVX2.

```sh
toolchain/fetch-rattle.sh                     # the pinned Rattle source, into .rattle
toolchain/use-rattle.sh /path/to/rattle       # a compiler built from that commit
toolchain/test.sh                             # every test on this host
```

Rattle publishes no compiler binary. Build one from the pinned commit as its README says, which takes hours. CI's Bazel job runs on a GitHub-hosted runner, so it builds, proves and tests `core/` too. It downloads the compiler from this repository's release `rattle-<commit>` (asset `rattle-x86_64-linux`) and checks it against the SHA-256 in [toolchain/use-release-rattle.sh](toolchain/use-release-rattle.sh). Without that asset the job fails: building the compiler on a hosted runner does not fit its six hours. After changing `toolchain/RATTLE_COMMIT`, publish the new compiler and update the commit and digest there.

Erlang/OTP and Elixir are downloaded at pinned versions. `MODULE.bazel.lock` is enforced: after editing `MODULE.bazel`, run `bazel mod deps --lockfile_mode=update`.

CI's plan job runs these checks, which need no build:

```sh
python3 -I scripts/check_plan.py
python3 -I scripts/test_check_provenance.py
python3 -I scripts/check_provenance.py --cleared <(git show origin/main:sources.toml)
```

## Merge gates

A pull request merges only with every check green and a Muse review of 5/5. Every code file names its origin in its first lines (`Origin: wanda`, or `Origin: <source>:<path>` for a port), and CI refuses a port from a source that [sources.toml](sources.toml) does not clear.

- [Specification](docs/SPEC.md)
- [Core protocol](docs/PROTOCOL.md)
- [The host: journal and recovery](docs/HOST.md)
- [The executor protocol and tools](docs/EXECUTOR.md)
- [A guest for each session](docs/GUESTS.md)
- [Roadmap: 6 milestones, 25 phases](.planning/ROADMAP.md)
- [Requirements](.planning/REQUIREMENTS.md)

## Licence

Wanda is licensed under the [GNU Affero General Public License, version 3](LICENSE) (AGPL-3.0). Code taken from other sources keeps its notice in [NOTICE](NOTICE). Report vulnerabilities as [SECURITY.md](SECURITY.md) says.
