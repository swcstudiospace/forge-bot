// Origin: forge

package executor

import (
	"bytes"
	"context"
	"errors"
	"io"
	"io/fs"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
)

// What the executor does beside serving, in a guest machine that is its session's alone
// (docs/GUESTS.md).

const (
	maxToken = 256
	// What the first process of a guest is: this program, holding it.
	program  = "forge-executor"
	holdFlag = "--hold"
)

var errNotAGuest = errors.New("the first process is not forge-executor --hold, so this is no guest of its own")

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
		if err != nil || pid <= 0 {
			return
		}
	}
}

// Sole leaves the caller the only process of its guest beside the one that holds it: an executor
// whose host went away without closing it, and what that one started, end here. It fails unless the
// first process is forge-executor --hold, since the signal reaches all that the caller may signal.
func Sole() error {
	// The kernel leaves out the first process and the caller.
	return inGuest("/proc/1/cmdline", os.Getpid(), func() error { return syscall.Kill(-1, syscall.SIGKILL) })
}

// End asks the process that holds the guest to stop, which ends the guest and all in it. It fails
// where Sole does.
func End() error {
	return inGuest("/proc/1/cmdline", os.Getpid(), func() error { return syscall.Kill(1, syscall.SIGTERM) })
}

// inGuest runs signal if the first process, whose command line is read from first, holds a guest.
func inGuest(first string, self int, signal func() error) error {
	line, err := os.ReadFile(first)
	if err != nil {
		return err
	}
	words := bytes.Split(bytes.TrimSuffix(line, []byte{0}), []byte{0})
	if self == 1 || len(words) != 2 || filepath.Base(string(words[0])) != program || string(words[1]) != holdFlag {
		return errNotAGuest
	}
	if err := signal(); err != nil && !errors.Is(err, syscall.ESRCH) {
		return err
	}
	return nil
}

// Wipe removes all that is in dir, and leaves dir. A link is removed, never followed. Call it only
// after Sole, so that nothing writes while it runs.
func Wipe(dir string) error {
	root, err := os.OpenRoot(dir)
	if err != nil {
		return err
	}
	defer root.Close()

	// A directory that its owner may not write to would keep what is in it.
	err = fs.WalkDir(root.FS(), ".", func(path string, entry fs.DirEntry, err error) error {
		if path != "." && entry != nil && entry.IsDir() {
			_ = root.Chmod(path, 0o700)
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
