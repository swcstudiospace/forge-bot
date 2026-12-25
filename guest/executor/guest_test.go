// Origin: wanda

package executor

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"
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

type process struct {
	pid   int
	line  string
	state string
}

// fakeGuest writes what the kernel would say of a guest: its group and its processes.
func fakeGuest(t *testing.T, group string, processes []process) (proc, procs string) {
	t.Helper()
	proc = t.TempDir()
	procs = filepath.Join(proc, "cgroup.procs")
	var listed strings.Builder
	write := func(path, text string) {
		if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	for _, p := range processes {
		fmt.Fprintln(&listed, p.pid)
		dir := filepath.Join(proc, strconv.Itoa(p.pid))
		write(filepath.Join(dir, "cmdline"), p.line)
		write(filepath.Join(dir, "stat"), fmt.Sprintf("%d (a ) b) %s 1 1", p.pid, p.state))
	}
	write(filepath.Join(proc, "self", "cgroup"), group)
	write(procs, listed.String())
	return proc, procs
}

const holding = "/usr/local/bin/wanda-executor\x00--hold\x00"

func TestAHeldGuestIsToldApart(t *testing.T) {
	// A held guest under Kata: the numbers are the machine's, and a session has started a process
	// that carries the holder's name.
	proc, procs := fakeGuest(t, "0::/\n", []process{
		{105, "sleep\x00600\x00", "S"}, {97, holding, "S"}, {104, "wanda-executor\x00--sole\x00", "R"},
		{110, holding, "S"}, {111, "", "Z"},
	})
	hold, others, err := members(proc, procs, 104)
	if err != nil || hold != 97 || !slices.Equal(others, []int{105, 110}) {
		t.Fatalf("members = %d, %v, %v", hold, others, err)
	}
}

func TestOnlyAHeldGuestIsCleared(t *testing.T) {
	for _, row := range []struct {
		name  string
		group string
		first string
		self  int
	}{
		{"a machine that is no container", "0::/user.slice/session-1.scope\n", holding, 7},
		{"a container that nothing holds", "0::/\n", "/sbin/init\x00", 7},
		{"a service manager", "0::/\n", "/usr/lib/systemd/systemd\x00--switched-root\x00", 7},
		{"another use of the executor", "0::/\n", "wanda-executor\x00--root\x00/tmp\x00", 7},
		{"another program", "0::/\n", "sleep\x00--hold\x00", 7},
		{"the holder itself", "0::/\n", holding, 1},
	} {
		proc, procs := fakeGuest(t, row.group, []process{{1, row.first, "S"}, {7, "sleep\x009\x00", "S"}})
		err := clearGuest(proc, procs, row.self, func(pid int, _ syscall.Signal) error {
			t.Errorf("%s: killed %d", row.name, pid)
			return nil
		}, time.Second)
		if !errors.Is(err, errNotAGuest) {
			t.Errorf("%s: %v", row.name, err)
		}
	}
}

func TestEveryProcessIsStoppedBeforeAnyIsKilled(t *testing.T) {
	running := []process{{1, holding, "S"}, {7, "sh\x00", "S"}, {8, "wanda-executor\x00", "R"}}
	proc, procs := fakeGuest(t, "0::/\n", running)
	type sending struct {
		pid    int
		signal syscall.Signal
	}
	var sent []sending
	listed := []int{1, 7, 8}
	// The first to be stopped has started one more, which is stopped in turn before either is killed.
	err := clearGuest(proc, procs, 8, func(pid int, signal syscall.Signal) error {
		sent = append(sent, sending{pid, signal})
		switch {
		case signal == syscall.SIGSTOP && pid == 7:
			listed = append(listed, 9)
			started := filepath.Join(proc, "9")
			if err := errors.Join(os.Mkdir(started, 0o700), os.WriteFile(filepath.Join(started, "stat"), []byte("9 (sh) R 1"), 0o600)); err != nil {
				t.Fatal(err)
			}
		case signal == syscall.SIGKILL:
			listed = slices.DeleteFunc(listed, func(p int) bool { return p == pid })
		}
		var words strings.Builder
		for _, p := range listed {
			fmt.Fprintln(&words, p)
		}
		return os.WriteFile(procs, []byte(words.String()), 0o600)
	}, time.Second)
	want := []sending{{7, syscall.SIGSTOP}, {9, syscall.SIGSTOP}, {7, syscall.SIGKILL}, {9, syscall.SIGKILL}}
	if err != nil || !slices.Equal(sent, want) {
		t.Fatalf("sent %v, %v", sent, err)
	}
}

func TestAProcessThatWillNotEndIsReported(t *testing.T) {
	proc, procs := fakeGuest(t, "0::/\n", []process{{1, holding, "S"}, {7, "sh\x00", "D"}})
	err := clearGuest(proc, procs, 8, func(int, syscall.Signal) error { return nil }, 20*time.Millisecond)
	if err == nil || errors.Is(err, errNotAGuest) {
		t.Fatalf("clearGuest = %v", err)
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
		// Directories that cannot even be listed until the walk has opened them.
		os.MkdirAll(filepath.Join(tree, "shut", "inner"), 0o700),
		os.WriteFile(filepath.Join(tree, "shut", "inner", "file"), []byte("x"), 0o600),
		os.Chmod(filepath.Join(tree, "shut", "inner"), 0),
		os.Chmod(filepath.Join(tree, "shut"), 0),
		os.WriteFile(filepath.Join(tree, ".hidden"), []byte("x"), 0o600),
		os.Symlink(outside, filepath.Join(tree, "out")),
		os.Symlink(kept, filepath.Join(tree, "a", "kept")),
		os.Chmod(locked, 0o500),
		os.Chmod(filepath.Join(tree, "a"), 0o500),
		os.Chmod(tree, 0o500),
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
