# Forge

One bot that rebuilds Omega Prime from the ground up and merges the agent logic of Omega Prime, oh-my-pi, prime-agent, Hermes Agent and Evot. Rattle core, Erlang/OTP and Elixir host, Bazel, and a guest machine of its own for tool calls.

**Status:** Phase 4, the core protocol: a Rattle core that reads and writes frames, and the host's end of its pipe. No agent logic yet.

## Build and test

Needs x86-64 Linux with glibc 2.39 or newer, [Bazelisk](https://github.com/bazelbuild/bazelisk) installed as `bazel`, Git, and `qemu-x86_64` on a processor without AVX2.

```sh
toolchain/fetch-rattle.sh                     # the pinned Rattle source, into .rattle
toolchain/use-rattle.sh /path/to/rattle       # a compiler built from that commit
toolchain/test.sh                             # every test on this host
```

Rattle publishes no compiler binary. Build one from the pinned commit as its README says, which takes hours. CI runs on a self-hosted runner pool whose image holds that compiler at `/opt/rattle/<commit>/rattle`, so it builds, proves and tests `core/` too. A GitHub-hosted runner has no compiler and tests everything except `core/`, with a warning on the run.

Erlang/OTP and Elixir are downloaded at pinned versions. `MODULE.bazel.lock` is enforced: after editing `MODULE.bazel`, run `bazel mod deps --lockfile_mode=update`.

## Merge gates

A pull request merges only with every check green and a Muse review of 5/5. Every code file names its origin in its first lines (`Origin: forge`, or `Origin: <source>:<path>` for a port), and CI refuses a port from a source that [sources.toml](sources.toml) does not clear.

- [Specification](docs/SPEC.md)
- [Core protocol](docs/PROTOCOL.md)
- [Roadmap: 6 milestones, 25 phases](.planning/ROADMAP.md)
- [Requirements](.planning/REQUIREMENTS.md)
