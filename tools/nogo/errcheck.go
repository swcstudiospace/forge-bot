// Origin: wanda

// Package nogo holds errcheck with the calls whose errors this repository lets go.
package nogo

import "github.com/kisielk/errcheck/errcheck"

// Analyzer is errcheck. The nogo binary cannot read an exclude file, so the list is set here.
var Analyzer = errcheck.Analyzer

func init() {
	errcheck.DefaultExcludedSymbols = append(errcheck.DefaultExcludedSymbols,
		// Deferred closes of what was only read, or of what is being given up on.
		"(*os.File).Close",
		"(*os.Root).Close",
		// Closes the server's os.Root and nothing else.
		"(*github.com/swcstudiospace/forge-bot/guest/executor.Server).Close",
	)
}
