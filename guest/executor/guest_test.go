// Origin: forge

package executor

import (
	"bytes"
	"encoding/binary"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
)

func TestTheTokenFrameIsReadAndNothingAfterIt(t *testing.T) {
	frame := binary.BigEndian.AppendUint32(nil, 3)
	input := bytes.NewReader(append(append(frame, "abc"...), "rest"...))
	token, err := ReadToken(input)
	if err != nil || token != "abc" {
		t.Fatalf("ReadToken = %q, %v", token, err)
	}
	if rest, _ := io.ReadAll(input); string(rest) != "rest" {
		t.Fatalf("what follows the token is %q", rest)
	}
}

func TestAnEmptyOrLongTokenIsRefused(t *testing.T) {
	for _, text := range []string{"", strings.Repeat("a", maxToken+1)} {
		frame := binary.BigEndian.AppendUint32(nil, uint32(len(text)))
		if _, err := ReadToken(bytes.NewReader(append(frame, text...))); err == nil {
			t.Errorf("a token of %d bytes was taken", len(text))
		}
	}
}

func TestOnlyAHeldGuestIsCleared(t *testing.T) {
	for _, row := range []struct {
		line   string
		self   int
		killed bool
	}{
		{"/usr/local/bin/forge-executor\x00--hold\x00", 7, true},
		{"forge-executor\x00--hold\x00", 7, true},
		{"forge-executor\x00--hold\x00", 1, false},
		{"/sbin/init\x00", 7, false},
		{"/usr/lib/systemd/systemd\x00--switched-root\x00", 7, false},
		{"forge-executor\x00--root\x00/tmp\x00", 7, false},
		{"sleep\x00--hold\x00", 7, false},
	} {
		first := filepath.Join(t.TempDir(), "cmdline")
		if err := os.WriteFile(first, []byte(row.line), 0o600); err != nil {
			t.Fatal(err)
		}
		killed := false
		err := inGuest(first, row.self, func() error { killed = true; return syscall.ESRCH })
		if killed != row.killed || (err == nil) != row.killed {
			t.Errorf("%q as %d: killed %v, %v", row.line, row.self, killed, err)
		}
		if !row.killed && !errors.Is(err, errNotAGuest) {
			t.Errorf("%q: %v", row.line, err)
		}
	}
}

func TestWipeEmptiesTheTreeAndFollowsNoLink(t *testing.T) {
	outside := t.TempDir()
	kept := filepath.Join(outside, "kept")
	tree := t.TempDir()
	locked := filepath.Join(tree, "a", "locked")
	for _, err := range []error{
		os.WriteFile(kept, []byte("x"), 0o600),
		os.MkdirAll(locked, 0o700),
		os.WriteFile(filepath.Join(locked, "file"), []byte("x"), 0o400),
		os.WriteFile(filepath.Join(tree, ".hidden"), []byte("x"), 0o600),
		os.Symlink(outside, filepath.Join(tree, "out")),
		os.Symlink(kept, filepath.Join(tree, "a", "kept")),
		os.Chmod(locked, 0o500),
		os.Chmod(filepath.Join(tree, "a"), 0o500),
	} {
		if err != nil {
			t.Fatal(err)
		}
	}
	if err := Wipe(tree); err != nil {
		t.Fatal(err)
	}
	if left, err := os.ReadDir(tree); err != nil || len(left) != 0 {
		t.Fatalf("left in the tree: %v, %v", left, err)
	}
	if _, err := os.Stat(kept); err != nil {
		t.Fatalf("a file outside the tree: %v", err)
	}
}
