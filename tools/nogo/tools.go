// Origin: wanda

//go:build tools

// Not built. The imports keep `go mod tidy` from dropping what only Bazel labels refer to.

package nogo

import (
	_ "github.com/gordonklaus/ineffassign/pkg/ineffassign"
	_ "golang.org/x/tools/go/analysis"
	_ "golang.org/x/vuln/scan"
	_ "honnef.co/go/tools/staticcheck"
)
