# Origin: wanda
# The guest's image: a shell, Git, Python and the executor, which also holds the guest up.
# The build context is the repository.
FROM golang@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa AS executor
WORKDIR /src
COPY guest/ .
RUN CGO_ENABLED=0 GOTOOLCHAIN=local go build -trimpath -ldflags=-s -o /wanda-executor .

FROM alpine@sha256:49340b346798875b5592e5d420241f2f9cfba5f47e62ebb1446a1b34734e898f AS guest
# A session's work tree (/alloc/data) and the connector's (/work, connector/README.md) are the host's to own,
# so Git is told that they are the guest's to use.
# Held to a minor version (Node and npm to a major one), not to one build: Alpine's repositories drop a build
# once a newer one is out.
RUN apk add --no-cache git=~2.49 python3=~3.12 make=~4.4 gcc=~14.2 musl-dev=~1.2 nodejs=~22 npm=~11 \
 && git config --system --add safe.directory /alloc/data \
 && git config --system --add safe.directory /work \
 && git config --system --add safe.directory '/work/*' \
 && mkdir /work
COPY --from=executor /wanda-executor /usr/local/bin/wanda-executor
