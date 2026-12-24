# Origin: forge
# What a guest runs: the tools the phase names, and the executor tests.
FROM alpine@sha256:49340b346798875b5592e5d420241f2f9cfba5f47e62ebb1446a1b34734e898f
RUN apk add --no-cache git=2.51.0-r0 python3=3.13.5-r0
COPY --chmod=755 executor.test /executor.test
