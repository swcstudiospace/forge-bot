<!-- Origin: wanda -->
# Security policy

## Reporting a vulnerability

Report it privately through a GitHub security advisory: [Report a vulnerability](https://github.com/swcstudiospace/forge-bot/security/advisories/new), or the repository's **Security** tab. Do not open a public issue or pull request for it, and put no secrets or personal data in the report.

Say what is affected, at which commit, how to reproduce it and what an attacker gains. A fix and the advisory are prepared in private and published together.

## Supported versions

Wanda has no release yet. Only the `main` branch is fixed.

## Scope

Commands run on the host's own machine until the guest machine exists, so the executor is not a sandbox. [docs/EXECUTOR.md](docs/EXECUTOR.md) says what it does and does not contain.
