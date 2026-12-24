// Origin: wanda

package executor

import (
	"bytes"
	"context"
	"crypto/rand"
	"errors"
	"fmt"
	"log"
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
	"unsafe"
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
	// Where Data starts in its stream. Only the output of a job has it.
	Offset int64 `json:"offset,omitempty"`
}

// outputs numbers the frames of one request in the order they are written.
type outputs struct {
	mu  sync.Mutex
	seq uint64
	id  string
	out *frameWriter
	// Set with the result, after which nothing may be sent for the request.
	closed bool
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
	if s.to.closed {
		return written, nil
	}
	if len(data) > s.remaining {
		data, s.truncated = data[:s.remaining], true
	}
	s.remaining -= len(data)
	for chunk := range slices.Chunk(data, chunkSize) {
		s.to.seq++
		// The error stops the copy: nothing more of the output can reach the host.
		if err := s.to.out.send(outputFrame{ID: s.to.id, Type: s.name, Seq: s.to.seq, Data: chunk}); err != nil {
			return 0, err
		}
	}
	return written, nil
}

// exec runs one command in a session of its own and streams its output. Every process that it
// started is killed when the command ends, runs out of time or is killed: each one in that session,
// whichever process group it moved to, and each one that still carries the request's mark in its
// environment, whichever session it moved to. Only a process that does both, leaving the session and
// clearing its environment, outlives the command until the machine goes.
func (s *Server) exec(ctx context.Context, id string, frame []byte) (any, *opError) {
	var request execRequest
	if err := decode(frame, &request); err != nil {
		return nil, fail("bad_request", "not an exec request")
	}
	timeout, limit, failure := request.check()
	if failure != nil {
		return nil, failure
	}

	ctx, cancel := context.WithTimeoutCause(ctx, timeout, errTimeout)
	defer cancel()
	prepared, failure := s.prepare(ctx, request.Argv, request.Cwd, request.Env)
	if failure != nil {
		return nil, failure
	}
	defer prepared.release()
	command := prepared.command

	to := &outputs{id: id, out: s.out}
	stdout := &stream{to: to, name: "stdout", remaining: limit}
	stderr := &stream{to: to, name: "stderr", remaining: limit}
	command.Stdout, command.Stderr = stdout, stderr

	ended := func(result execResult) (any, *opError) {
		to.mu.Lock()
		defer to.mu.Unlock()
		to.closed = true
		result.StdoutTruncated, result.StderrTruncated = stdout.truncated, stderr.truncated
		return result, nil
	}

	if err := prepared.start(); err != nil {
		if ctx.Err() != nil {
			return ended(cut(ctx, execResult{ExitCode: -1}))
		}
		return nil, startFailed(err)
	}
	result, failure := prepared.wait(ctx)
	if failure != nil {
		return nil, failure
	}
	return ended(result)
}

// prepared is a command that is ready to be started, and what has to be let go afterwards.
type prepared struct {
	command *exec.Cmd
	mark    string
	release func()

	// How many forks the kernel had made before the command was started, if it says.
	forks   uint64
	counted bool

	// Held while the command's processes are killed, so that none is once its leader is reaped.
	mu     sync.Mutex
	reaped bool
}

func (p *prepared) start() error {
	p.forks, p.counted = forkCount()
	return p.command.Start()
}

// kill ends every process of a started command, unless its leader has been reaped: the number of a
// reaped leader may be another process's by now.
func (p *prepared) kill() error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.reaped || p.command.Process == nil {
		return os.ErrProcessDone
	}
	return killAll(p.command.Process.Pid, p.mark)
}

// prepare sets a command up to run in a session of its own, in a directory of the tree, with an
// environment built for it. When ctx ends, every process that it started is killed.
func (s *Server) prepare(ctx context.Context, argv []string, cwd string, env map[string]string) (*prepared, *opError) {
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
	mark, err := requestMark()
	if err != nil {
		directory.Close()
		log.Printf("no mark for a command: %v", err)
		return nil, fail("internal", "no random bytes")
	}

	command := exec.CommandContext(ctx, argv[0], argv[1:]...)
	// The directory that was checked, whatever its name leads to by now.
	command.Dir = fmt.Sprintf("/proc/self/fd/%d", directory.Fd())
	command.Env = append(s.environment(env), mark)
	command.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	command.WaitDelay = outputGrace
	p := &prepared{command: command, mark: mark, release: func() { directory.Close() }}
	command.Cancel = p.kill
	return p, nil
} // p.kill and wait share p.reaped, under p.mu

// wait waits for a started command, ends what it left running and says how it ended.
func (p *prepared) wait(ctx context.Context) (execResult, *opError) {
	leader := p.command.Process.Pid
	// What is left is killed while the ended leader still holds its number.
	held := awaitExit(leader) == nil
	if held {
		p.mu.Lock()
		if !p.spawnedNothing() {
			_ = killAll(leader, p.mark)
		}
		p.reaped = true
		p.mu.Unlock()
	}
	err := p.command.Wait()
	if !held {
		// Wait has reaped the leader, so nothing may kill by its number from here on. A kernel that
		// cannot wait without reaping: cleaning up late is better than not at all, by the number
		// only while no other process has taken it.
		p.mu.Lock()
		p.reaped = true // a cancel from here on does nothing
		p.mu.Unlock()
		if errors.Is(syscall.Kill(leader, 0), syscall.ESRCH) {
			_ = killAll(leader, p.mark)
		} else {
			killEach(-1, p.mark)
		}
	}

	state := p.command.ProcessState
	if state == nil {
		log.Printf("the end of process %d was lost: %v", leader, err)
		return execResult{}, fail("internal", "the command's end was lost: "+reason(err))
	}
	result := execResult{ExitCode: state.ExitCode()}
	if status, ok := state.Sys().(syscall.WaitStatus); ok && status.Signaled() {
		result.Signal = status.Signal().String()
	}
	return cut(ctx, result), nil
}

// awaitExit returns once the process has ended, and leaves it to be reaped: until then its number
// names no other process, group or session.
func awaitExit(pid int) error {
	const byPID = 1 // P_PID
	// Room for the siginfo_t that the kernel fills in and nothing here reads.
	var info [16]uint64
	for {
		_, _, errno := syscall.Syscall6(syscall.SYS_WAITID, byPID, uintptr(pid),
			uintptr(unsafe.Pointer(&info)), syscall.WEXITED|syscall.WNOWAIT, 0, 0)
		switch errno {
		case 0:
			return nil
		case syscall.EINTR:
		default:
			return errno
		}
	}
}

// spawnedNothing says that the kernel has made one process since before the command was started:
// the command itself. There is then nothing to look for in /proc. An empty group and session would
// not show that, since a process can have left both.
func (p *prepared) spawnedNothing() bool {
	now, ok := forkCount()
	return p.counted && ok && now == p.forks+1
}

// forkCount gives how many processes and threads the kernel has made since it started.
func forkCount() (uint64, bool) {
	stat, err := os.ReadFile("/proc/stat")
	if err != nil {
		return 0, false
	}
	_, rest, found := bytes.Cut(stat, []byte("\nprocesses "))
	if !found {
		return 0, false
	}
	line, _, _ := bytes.Cut(rest, []byte("\n"))
	count, err := strconv.ParseUint(string(line), 10, 64)
	return count, err == nil
}

// cut marks a command that ran out of time or was killed. One that exited by itself was neither: a
// kill leaves no exit code.
func cut(ctx context.Context, result execResult) execResult {
	if result.ExitCode < 0 && ctx.Err() != nil {
		result.TimedOut = errors.Is(context.Cause(ctx), errTimeout)
		result.Killed = !result.TimedOut
	}
	return result
}

func checkCommand(argv []string, env map[string]string) *opError {
	size := 0
	for _, argument := range argv {
		if strings.ContainsRune(argument, 0) {
			return fail("bad_request", "an argument holds a null byte")
		}
		size += len(argument) + 1
	}
	if len(argv) == 0 || argv[0] == "" || len(argv) > maxArgs || size > maxArgvBytes {
		return fail("bad_request", "argv is empty or too long")
	}

	size = 0
	for name, value := range env {
		if !envName.MatchString(name) || strings.ContainsRune(value, 0) {
			return fail("bad_request", "env holds a name or a value that cannot be set")
		}
		size += len(name) + len(value) + 2
	}
	if len(env) > maxEnv || size > maxEnvBytes {
		return fail("bad_request", "env is too large")
	}
	return nil
}

func (r *execRequest) check() (time.Duration, int, *opError) {
	if failure := checkCommand(r.Argv, r.Env); failure != nil {
		return 0, 0, failure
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

// requestMark is an environment entry that the processes of one command inherit.
func requestMark() (string, error) {
	var random [16]byte
	if _, err := rand.Read(random[:]); err != nil {
		return "", err
	}
	return fmt.Sprintf("WANDA_REQUEST=%x", random), nil
}

// killAll ends every process of a command: the group of its leader at once, and then what moved to
// another group or session. It looks again until it finds none, for those that were being made
// meanwhile.
func killAll(leader int, mark string) error {
	group := syscall.Kill(-leader, syscall.SIGKILL)
	found := killEach(leader, mark)
	switch {
	case !errors.Is(group, syscall.ESRCH):
		return group
	case found:
		return nil
	default:
		return os.ErrProcessDone
	}
}

// killEach kills the processes of the session or with the mark until none is left, or the rounds are
// spent, and says whether there were any. A negative session matches none.
func killEach(session int, mark string) (found bool) {
	for range killRounds {
		members := processesOf(session, mark)
		if len(members) == 0 {
			break
		}
		found = true
		for _, member := range members {
			_ = syscall.Kill(member, syscall.SIGKILL)
		}
		time.Sleep(time.Millisecond)
	}
	return found
}

// processesOf gives the processes that have not ended and are in the leader's session or carry the
// mark.
func processesOf(leader int, mark string) []int {
	processes, err := os.ReadDir("/proc")
	if err != nil {
		return nil
	}
	session := strconv.Itoa(leader)
	entry := []byte("\x00" + mark + "\x00")
	var found []int
	for _, process := range processes {
		pid, err := strconv.Atoi(process.Name())
		if err != nil || pid == os.Getpid() {
			continue
		}
		stat, err := os.ReadFile("/proc/" + process.Name() + "/stat")
		if err != nil {
			continue
		}
		// After the name, which can hold anything: state, parent, group, session.
		fields := bytes.Fields(stat[bytes.LastIndexByte(stat, ')')+1:])
		if len(fields) < 4 || string(fields[0]) == "Z" {
			continue
		}
		if string(fields[3]) == session {
			found = append(found, pid)
			continue
		}
		// Another user's environment cannot be read, and none of this command's is another user's.
		environment, err := os.ReadFile("/proc/" + process.Name() + "/environ")
		if err == nil && bytes.Contains(append([]byte{0}, environment...), entry) {
			found = append(found, pid)
		}
	}
	return found
}

// startFailed answers for a command that did not start. The whole error is only for the log.
func startFailed(err error) *opError {
	log.Printf("a command could not be started: %v", err)
	return fail("exec_failed", "the command could not be started: "+reason(err))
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
