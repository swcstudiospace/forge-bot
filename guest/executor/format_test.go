// Origin: wanda

package executor

import (
	"bytes"
	"go/format"
	"os"
	"path/filepath"
	"testing"
)

func TestTheSourcesAreFormattedAsGofmtWould(t *testing.T) {
	sources, err := filepath.Glob("*.go")
	if err != nil {
		t.Fatal(err)
	}
	for _, name := range append(sources, "../main.go") {
		source, err := os.ReadFile(name)
		if err != nil {
			t.Fatal(err)
		}
		formatted, err := format.Source(source)
		if err != nil {
			t.Fatal(err)
		}
		if !bytes.Equal(source, formatted) {
			t.Errorf("%s is not formatted as gofmt would", name)
		}
	}
}
