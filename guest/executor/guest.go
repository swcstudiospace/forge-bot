// Origin: wanda

package executor

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/signal"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// What the executor does beside serving, in a guest machine that is its session's alone
// (docs/GUESTS.md).

const (
	maxToken = 256
	// What the first process of a guest is: this program, holding it.
	program  = "wanda-executor"
	holdFlag = "--hold"

	// The processes of the caller's own control group, which is what a guest is made of. Its process
	// numbers do not say which one is first: in a Kata guest they are the whole machine's.
	groupProcs = "/sys/fs/cgroup/cgroup.procs"

	clearing = 10 * time.Second
)

var errNotAGuest = errors.New("the first process of this control group is not wanda-executor --hold, so this is no guest")

// ReadToken gives the token that the host sends as its first frame, where there is no environment to
// put it in. It reads that frame and nothing after it.
func ReadToken(r io.Reader) (string, error) {
	frame, err := readFrame(r)
	if err != nil {
		return "", err
	}
	if len(frame) == 0 || len(frame) > maxToken {
		return "", errors.New("the first frame is no token")
	}
	return string(frame), nil
}

// Hold keeps a guest up as its first process, and collects the processes that are left to it, until
// ctx is done.
func Hold(ctx context.Context) {
	ended := make(chan os.Signal, 1)
	signal.Notify(ended, syscall.SIGCHLD)
	defer signal.Stop(ended)
	for {
		reap()
		select {
		case <-ctx.Done():
			return
		case <-ended:
		}
	}
}

func reap() {
	for {
		var status syscall.WaitStatus
		pid, err := syscall.Wait4(-1, &status, syscall.WNOHANG, nil)
		if errors.Is(err, syscall.EINTR) {
			continue
		}
		if err != nil || pid <= 0 { // no child has ended, or none is left
			return
		}
	}
}

// Sole leaves the caller the only process of its guest beside the one that holds it: an executor
// whose host went away without closing it, and what that one started, end here. It fails, and ends
// nothing, unless the first process of the caller's control group is wanda-executor --hold.
func Sole() error {
	return clearGuest("/proc", groupProcs, os.Getpid(), syscall.Kill, clearing)
}

// End asks the process that holds the guest to stop, which ends the guest and all in it. It fails
// where Sole does.
func End() error {
	hold, _, err := members("/proc", groupProcs, os.Getpid())
	if err != nil {
		return err
	}
	if err := syscall.Kill(hold, syscall.SIGTERM); err != nil && !errors.Is(err, syscall.ESRCH) {
		return err
	}
	return nil
}

// clearGuest kills the guest's other processes until none is left. It first stops each one, and
// reads the list again until it holds none that runs: a stopped process starts no other, so one
// that keeps starting processes cannot stay ahead of the kills.
func clearGuest(proc, procs string, self int, kill func(int, syscall.Signal) error, patience time.Duration) error {
	deadline := time.Now().Add(patience)
	stopped := map[int]bool{}
	for {
		_, others, err := members(proc, procs, self)
		if err != nil || len(others) == 0 {
			return err
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("%d processes of the guest did not end", len(others))
		}
		signal, targets := syscall.SIGKILL, others
		if running := slices.DeleteFunc(slices.Clone(others), func(pid int) bool { return stopped[pid] }); len(running) > 0 {
			signal, targets = syscall.SIGSTOP, running
		}
		for _, pid := range targets {
			if err := kill(pid, signal); err != nil && !errors.Is(err, syscall.ESRCH) {
				return err
			}
			stopped[pid] = true
		}
		if signal == syscall.SIGKILL {
			time.Sleep(10 * time.Millisecond)
		}
	}
}

// members tells the guest's processes apart: the one that holds it, and the others beside the caller.
// The holder is the group's lowest numbered process, so that one which a session starts under the
// holder's name is not taken for it.
func members(proc, procs string, self int) (hold int, others []int, err error) {
	// A process at the root of its own control group namespace sees only its container there. On a
	// machine that is no container, the group has a longer name.
	group, err := os.ReadFile(filepath.Join(proc, "self", "cgroup"))
	if err != nil {
		return 0, nil, err
	}
	if string(bytes.TrimSpace(group)) != "0::/" {
		return 0, nil, errNotAGuest
	}
	listed, err := os.ReadFile(procs)
	if err != nil {
		return 0, nil, err
	}
	var pids []int
	for _, word := range strings.Fields(string(listed)) { // sorted below: the holder started first
		pid, err := strconv.Atoi(word)
		if err != nil || pid <= 0 {
			return 0, nil, fmt.Errorf("%s: %q is no process number", procs, word)
		}
		pids = append(pids, pid)
	}
	slices.Sort(pids)
	pids = slices.Compact(pids)
	if len(pids) == 0 {
		return 0, nil, errNotAGuest
	}
	hold = pids[0]
	line, err := os.ReadFile(filepath.Join(proc, strconv.Itoa(hold), "cmdline"))
	if err != nil {
		return 0, nil, err
	}
	words := bytes.Split(bytes.TrimSuffix(line, []byte{0}), []byte{0})
	if self == hold || len(words) != 2 || filepath.Base(string(words[0])) != program || string(words[1]) != holdFlag {
		return 0, nil, errNotAGuest
	}
	for _, pid := range pids[1:] {
		if pid != self && !ended(proc, pid) {
			others = append(others, pid)
		}
	}
	return hold, others, nil
}

// ended says whether a process is gone, or is only waiting for its parent to ask how it ended.
func ended(proc string, pid int) bool {
	stat, err := os.ReadFile(filepath.Join(proc, strconv.Itoa(pid), "stat"))
	if err != nil {
		return errors.Is(err, fs.ErrNotExist) || errors.Is(err, syscall.ESRCH)
	}
	// The state follows the name, which is in brackets and may hold any byte.
	_, rest, found := bytes.Cut(stat[max(bytes.LastIndexByte(stat, ')'), 0):], []byte(" "))
	return found && len(rest) > 0 && (rest[0] == 'Z' || rest[0] == 'X')
}

// Wipe removes all that is in dir, and leaves dir. A link is removed, never followed. Call it only
// after Sole, so that nothing writes while it runs. A directory closed to writing is opened first.
func Wipe(dir string) error {
	root, err := os.OpenRoot(dir)
	if err != nil {
		return err
	}
	defer root.Close()

	// A directory that its owner may not write to would keep what is in it.
	err = fs.WalkDir(root.FS(), ".", func(path string, entry fs.DirEntry, err error) error {
		// The tree's own root too: nothing leaves one that its owner may not write to.
		if entry != nil && entry.IsDir() {
			if info, err := entry.Info(); err == nil {
				_ = root.Chmod(path, info.Mode().Perm()|0o700)
			}
		}
		// One that cannot be read says so again when it is removed.
		return nil
	})
	if err != nil {
		return err
	}
	entries, err := fs.ReadDir(root.FS(), ".")
	if err != nil {
		return err
	}
	var failed []error
	for _, entry := range entries {
		failed = append(failed, root.RemoveAll(entry.Name()))
	}
	return errors.Join(failed...)
}
