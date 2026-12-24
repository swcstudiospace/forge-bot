// Origin: forge

package executor

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"maps"
	"os"
	"os/exec"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

const (
	// DefaultPath is where commands are found.
	DefaultPath = "/usr/local/bin:/usr/bin:/bin"

	maxArgs          = 256
	maxArgvBytes     = 128 << 10
	maxEnv           = 64
	maxEnvBytes      = 64 << 10
	defaultTimeout   = 2 * time.Minute
	maxTimeout       = time.Hour
	defaultMaxOutput = 1 << 20
	maxOutput        = 4 << 20
	chunkSize        = 32 << 10
	// How long the output of a command that has exited is waited for, when something that it
	// started still holds the pipe.
	outputGrace = 2 * time.Second
	// How often the processes of a session are looked for again while they are killed.
	killRounds = 16
)

var envName = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_]*$`)

type execRequest struct {
	header
	Argv           []string          `json:"argv"`
	Cwd            string            `json:"cwd"`
	Env            map[string]string `json:"env"`
	TimeoutMS      int64             `json:"timeout_ms"`
	MaxOutputBytes int               `json:"max_output_bytes"`
}

type execResult struct {
	ExitCode        int    `json:"exit_code"`
	Signal          string `json:"signal,omitempty"`
	TimedOut        bool   `json:"timed_out"`
	Killed          bool   `json:"killed"`
	StdoutTruncated bool   `json:"stdout_truncated"`
	StderrTruncated bool   `json:"stderr_truncated"`
}

type outputFrame struct {
	ID   string `json:"id"`
	Type string `json:"type"`
	Seq  uint64 `json:"seq"`
	Data []byte `json:"data_b64"`
}

// outputs numbers the frames of one request in the order they are written.
type outputs struct {
	mu  sync.Mutex
	seq uint64
	id  string
	out *frameWriter
}

// stream is one of a command's outputs. What is past its limit is read and dropped, so that the
// command is not held up.
type stream struct {
	to        *outputs
	name      string
	remaining int
	truncated bool
}

func (s *stream) Write(data []byte) (int, error) {
	written := len(data)
	s.to.mu.Lock()
	defer s.to.mu.Unlock()
	if len(data) > s.remaining {
		data, s.truncated = data[:s.remaining], true
	}
	s.remaining -= len(data)
	for chunk := range slices.Chunk(data, chunkSize) {
		s.to.seq++
		// A host that is gone ends the request through its context.
		_ = s.to.out.send(outputFrame{ID: s.to.id, Type: s.name, Seq: s.to.seq, Data: chunk})
	}
	return written, nil
}

// exec runs one command in a session of its own and streams its output. Every process of that
// session is killed when the command ends, runs out of time or is killed, whichever process group it
// moved to. A process that starts a session of its own with setsid outlives it until the machine
// goes.
func (s *Server) exec(ctx context.Context, id string, frame []byte) (any, *opError) {
	var request execRequest
	if err := decode(frame, &request); err != nil {
		return nil, fail("bad_request", "not an exec request")
	}
	timeout, limit, failure := request.check()
	if failure != nil {
		return nil, failure
	}

	cwd := request.Cwd
	if cwd == "" {
		cwd = "."
	}
	path, failure := cleanPath(cwd)
	if failure != nil {
		return nil, failure
	}
	directory, err := s.root.OpenFile(path, os.O_RDONLY|syscall.O_DIRECTORY, 0)
	if err != nil {
		return nil, classify(err)
	}
	defer directory.Close()

	ctx, cancel := context.WithTimeoutCause(ctx, timeout, errTimeout)
	defer cancel()

	command := exec.CommandContext(ctx, request.Argv[0], request.Argv[1:]...)
	// The directory that was checked, whatever its name leads to by now.
	command.Dir = fmt.Sprintf("/proc/self/fd/%d", directory.Fd())
	command.Env = s.environment(request.Env)
	command.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	command.WaitDelay = outputGrace
	command.Cancel = func() error { return killSession(command.Process.Pid) }

	to := &outputs{id: id, out: s.out}
	stdout := &stream{to: to, name: "stdout", remaining: limit}
	stderr := &stream{to: to, name: "stderr", remaining: limit}
	command.Stdout, command.Stderr = stdout, stderr

	ended := func(result execResult) (any, *opError) {
		// A command that exited by itself was neither: a kill leaves no exit code.
		if result.ExitCode < 0 && ctx.Err() != nil {
			result.TimedOut = errors.Is(context.Cause(ctx), errTimeout)
			result.Killed = !result.TimedOut
		}
		result.StdoutTruncated, result.StderrTruncated = stdout.truncated, stderr.truncated
		return result, nil
	}

	if err := command.Start(); err != nil {
		if ctx.Err() != nil {
			return ended(execResult{ExitCode: -1})
		}
		return nil, fail("exec_failed", "the command could not be started: "+reason(err))
	}
	err = command.Wait()
	// What the command left running is ended with it.
	_ = killSession(command.Process.Pid)

	state := command.ProcessState
	if state == nil {
		return nil, fail("internal", "the command's end was lost: "+reason(err))
	}
	result := execResult{ExitCode: state.ExitCode()}
	if status, ok := state.Sys().(syscall.WaitStatus); ok && status.Signaled() {
		result.Signal = status.Signal().String()
	}
	return ended(result)
}

func (r *execRequest) check() (time.Duration, int, *opError) {
	size := 0
	for _, argument := range r.Argv {
		if strings.ContainsRune(argument, 0) {
			return 0, 0, fail("bad_request", "an argument holds a null byte")
		}
		size += len(argument) + 1
	}
	if len(r.Argv) == 0 || r.Argv[0] == "" || len(r.Argv) > maxArgs || size > maxArgvBytes {
		return 0, 0, fail("bad_request", "argv is empty or too long")
	}

	size = 0
	for name, value := range r.Env {
		if !envName.MatchString(name) || strings.ContainsRune(value, 0) {
			return 0, 0, fail("bad_request", "env holds a name or a value that cannot be set")
		}
		size += len(name) + len(value) + 2
	}
	if len(r.Env) > maxEnv || size > maxEnvBytes {
		return 0, 0, fail("bad_request", "env is too large")
	}

	if r.TimeoutMS < 0 || r.TimeoutMS > maxTimeout.Milliseconds() {
		return 0, 0, fail("bad_request", "timeout_ms is out of range")
	}
	timeout := defaultTimeout
	if r.TimeoutMS > 0 {
		timeout = time.Duration(r.TimeoutMS) * time.Millisecond
	}

	if r.MaxOutputBytes < 0 || r.MaxOutputBytes > maxOutput {
		return 0, 0, fail("bad_request", "max_output_bytes is out of range")
	}
	limit := defaultMaxOutput
	if r.MaxOutputBytes > 0 {
		limit = r.MaxOutputBytes
	}
	return timeout, limit, nil
}

// environment is built for the command. Nothing of the executor's own is passed on.
func (s *Server) environment(extra map[string]string) []string {
	variables := map[string]string{"PATH": DefaultPath, "HOME": s.dir, "LANG": "C.UTF-8", "TMPDIR": "/tmp"}
	maps.Copy(variables, extra)
	environment := make([]string, 0, len(variables))
	for _, name := range slices.Sorted(maps.Keys(variables)) {
		environment = append(environment, name+"="+variables[name])
	}
	return environment
}

// killSession ends every process of the session that leader started: its own group at once, and
// then whatever moved to another group, such as the command that timeout runs. It looks again until
// it finds none, for those that were being made meanwhile.
func killSession(leader int) error {
	group := syscall.Kill(-leader, syscall.SIGKILL)
	found := false
	for range killRounds {
		members := sessionMembers(leader)
		if len(members) == 0 {
			break
		}
		found = true
		for _, member := range members {
			_ = syscall.Kill(member, syscall.SIGKILL)
		}
		time.Sleep(time.Millisecond)
	}
	switch {
	case !errors.Is(group, syscall.ESRCH):
		return group
	case found:
		return nil
	default:
		return os.ErrProcessDone
	}
}

// sessionMembers gives the processes of a session that have not ended.
func sessionMembers(session int) []int {
	processes, err := os.ReadDir("/proc")
	if err != nil {
		return nil
	}
	wanted := strconv.Itoa(session)
	var members []int
	for _, process := range processes {
		pid, err := strconv.Atoi(process.Name())
		if err != nil {
			continue
		}
		stat, err := os.ReadFile("/proc/" + process.Name() + "/stat")
		if err != nil {
			continue
		}
		// After the name, which can hold anything: state, parent, group, session.
		fields := bytes.Fields(stat[bytes.LastIndexByte(stat, ')')+1:])
		if len(fields) > 3 && string(fields[0]) != "Z" && string(fields[3]) == wanted {
			members = append(members, pid)
		}
	}
	return members
}

// reason is what went wrong, without the paths of the machine.
func reason(err error) string {
	var errno syscall.Errno
	switch {
	case errors.Is(err, exec.ErrNotFound):
		return "no such program"
	case errors.As(err, &errno):
		return errno.Error()
	default:
		return "unknown"
	}
}
