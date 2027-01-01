// Origin: wanda

// Package executor runs what a session's tools ask for inside one work tree (docs/EXECUTOR.md).
//
// File requests cannot leave the tree, by name or through a link. A command can do whatever its
// user can: what contains it is the machine that the executor runs in, not this package.
package executor

import (
	"bytes"
	"context"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"os"
	"path/filepath"
	"runtime/debug"
	"sync"
	"time"
)

const (
	maxID = 128
	// How many requests run at once, and how many are held at all. The rest of those wait their
	// turn, such as the many reads that one reply of a model can ask for.
	maxRunning = 32
	maxHeld    = 256
	// Every held request keeps its frame, so their bytes are bounded too. One frame always fits.
	maxHeldBytes = 64 << 20
	// How long a shutdown waits for the requests in hand once their commands are killed.
	drainWithin = 10 * time.Second
)

var (
	errKilled  = errors.New("the request was killed")
	errTimeout = errors.New("the request ran out of time")
)

// Server answers one host for one work tree.
type Server struct {
	root  *os.Root
	dir   string
	token string
	out   *frameWriter

	// mu is never held across a write to the host, which may stall.
	mu        sync.Mutex
	held      map[string]context.CancelCauseFunc
	heldBytes int
	slots     chan struct{}
	// The kills and refusals that are still being written.
	replies chan struct{}
	work    sync.WaitGroup
	// How long a shutdown waits, drainWithin but for tests.
	patience time.Duration
	// The jobs, which outlive the requests that start them and end with the server.
	jobs    jobs
	serving context.Context
	// One write at a time, so that the hash a write expects is the hash it replaces.
	writes sync.Mutex
}

// New opens the work tree at dir. The token is what the host's first frame must carry.
func New(dir, token string) (*Server, error) {
	if token == "" {
		return nil, errors.New("no token")
	}
	if err := checkProc("/proc"); err != nil {
		return nil, err
	}
	absolute, err := filepath.Abs(dir)
	if err != nil {
		return nil, err
	}
	root, err := os.OpenRoot(absolute)
	if err != nil {
		return nil, err
	}
	server := &Server{
		root:     root,
		dir:      absolute,
		token:    token,
		held:     map[string]context.CancelCauseFunc{},
		slots:    make(chan struct{}, maxRunning),
		replies:  make(chan struct{}, maxHeld),
		patience: drainWithin,
		jobs:     jobs{byID: map[string]*job{}, waiting: make(chan struct{}, maxWaiting)},
	}
	// A staging file that a killed executor left would otherwise show as one of the tree's own.
	server.sweep()
	return server, nil
}

// checkProc fails where /proc is not there. A command's working directory is named through it, and
// what a command started is found in it.
func checkProc(proc string) error {
	for _, name := range []string{"self/fd", "self/stat"} {
		if _, err := os.Stat(filepath.Join(proc, name)); err != nil {
			return fmt.Errorf("the executor needs /proc: %w", err)
		}
	}
	return nil
}

// Close releases the work tree.
func (s *Server) Close() error { return s.root.Close() }

type header struct {
	ID string `json:"id"`
	Op string `json:"op"`
}

type opError struct {
	Code    string `json:"code"`
	Message string `json:"message"`
}

func (e *opError) Error() string { return e.Code + ": " + e.Message }

func fail(code, message string) *opError { return &opError{Code: code, Message: message} }

type final struct {
	ID     string   `json:"id"`
	Type   string   `json:"type"`
	OK     bool     `json:"ok"`
	Result any      `json:"result,omitempty"`
	Error  *opError `json:"error,omitempty"`
}

type greeting struct {
	Type   string `json:"type"`
	V      int    `json:"v,omitempty"`
	Reason string `json:"reason,omitempty"`
}

// Serve reads requests from r and writes what answers them to w, until r ends or ctx is done. Every
// request is answered by exactly one final frame. When it returns, the commands it started have been
// killed.
//
// It returns nil when the host closed its end, and an error when the host broke the protocol, when a
// frame could not be written or when ctx was cancelled.
//
// Where it returns before r has ended, its reader stays blocked on r until r is closed or gives one
// more frame, which is dropped. The caller closes r, or ends the process.
func (s *Server) Serve(ctx context.Context, r io.Reader, w io.Writer) error {
	ctx, cancel := context.WithCancelCause(ctx)
	s.out = &frameWriter{w: w, onError: func() { cancel(errors.New("the host is gone")) }}
	s.serving = ctx
	defer func() {
		cancel(errKilled)
		s.drain()
	}()

	frames := make(chan []byte)
	ended := make(chan error, 1)
	go func() {
		for {
			frame, err := readFrame(r)
			if err != nil {
				ended <- err
				return
			}
			select {
			case frames <- frame:
			case <-ctx.Done():
				return
			}
		}
	}()

	greeted := false
	for {
		select {
		case <-ctx.Done():
			return context.Cause(ctx)
		case err := <-ended:
			if errors.Is(err, io.EOF) {
				return nil
			}
			return err
		case frame := <-frames:
			if !greeted {
				if err := s.greet(frame); err != nil {
					return err
				}
				greeted = true
				continue
			}
			if err := s.accept(ctx, frame); err != nil {
				return err
			}
		}
	}
}

func (s *Server) drain() {
	done := make(chan struct{})
	go func() {
		s.work.Wait()
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(s.patience):
		log.Print("requests were still running at shutdown")
	}
}

func (s *Server) greet(frame []byte) error {
	var hello struct {
		Type  string `json:"type"`
		V     int    `json:"v"`
		Token string `json:"token"`
	}
	// A field that is not known is let be, so that a later host can say more about itself.
	if err := json.Unmarshal(frame, &hello); err != nil || hello.Type != "hello" {
		return errors.New("the first frame is not a hello")
	}
	reason := ""
	switch {
	case hello.V != Version:
		reason = "version"
	case subtle.ConstantTimeCompare([]byte(hello.Token), []byte(s.token)) != 1:
		reason = "token"
	default:
		return s.out.send(greeting{Type: "hello", V: Version})
	}
	_ = s.out.send(greeting{Type: "error", Reason: reason})
	return fmt.Errorf("refused the host: %s", reason)
}

// accept takes one request. A frame that names no request cannot be answered, and an id that is in
// use would be answered twice, so both end the connection. It never writes to the host itself: a
// host that does not read must not keep a kill or a shutdown from being seen.
func (s *Server) accept(ctx context.Context, frame []byte) error {
	head, exact, ok := envelope(frame)
	if !ok || head.ID == "" || len(head.ID) > maxID {
		return errors.New("a frame without a request id")
	}

	size := len(frame)
	requestCtx, cancel := context.WithCancelCause(ctx)
	s.mu.Lock()
	_, taken := s.held[head.ID]
	full := len(s.held) >= maxHeld || s.heldBytes+size > maxHeldBytes
	run := !taken && !full && exact && head.Op != "kill"
	if run {
		// Before the next frame is read, so that a kill that follows finds the request.
		s.held[head.ID] = cancel
		s.heldBytes += size
	}
	s.mu.Unlock()

	if !run {
		cancel(nil)
		switch {
		case taken:
			return fmt.Errorf("the id %q is in use", head.ID)
		case !exact:
			s.reply(ctx, head.ID, nil, fail("bad_request", "a field name is not one of the protocol's"))
		// A kill is answered at once, so that a full executor can still be told to stop something.
		case head.Op == "kill":
			result, failure := s.kill(frame)
			s.reply(ctx, head.ID, result, failure)
		default:
			s.reply(ctx, head.ID, nil, fail("busy", "too many requests at once"))
		}
		return nil
	}

	s.work.Add(1)
	go func() {
		defer s.work.Done()
		defer cancel(nil)
		result, failure := s.inTurn(requestCtx, head, frame)
		// The id is held until its answer is the next to be written, and let go before the host can
		// see that answer, so that it is free before the next frame that names it is looked at.
		s.answer(head.ID, result, failure, func() {
			s.mu.Lock()
			defer s.mu.Unlock()
			delete(s.held, head.ID)
			s.heldBytes -= size
		})
	}()
	return nil
}

// reply answers a request that is not held, without holding up the reading of frames. Only when the
// host has left as many replies unread as requests are held does it wait, until ctx is done.
func (s *Server) reply(ctx context.Context, id string, result any, failure *opError) {
	select {
	case s.replies <- struct{}{}:
	case <-ctx.Done():
		return
	}
	s.work.Add(1)
	go func() {
		defer s.work.Done()
		defer func() { <-s.replies }()
		s.answer(id, result, failure, nil)
	}()
}

// answer writes a request's final frame. It calls first, if any, just before the write.
func (s *Server) answer(id string, result any, failure *opError, first func()) {
	message := final{ID: id, Type: "final", OK: failure == nil, Result: result, Error: failure}
	if err := s.out.sendAfter(message, first); err != nil {
		log.Printf("request %q: the answer was not sent: %v", id, err)
	}
}

// inTurn waits for one of the places of the requests that run, and then does the request.
func (s *Server) inTurn(ctx context.Context, head header, frame []byte) (any, *opError) {
	// A wait for a job does nothing but wait, so it takes no place from the requests that work: it
	// has places of its own. Ending a job takes none either, so that a full executor can do it.
	if head.Op != "job_wait" && head.Op != "job_kill" {
		select {
		case s.slots <- struct{}{}:
			defer func() { <-s.slots }()
		case <-ctx.Done():
		}
	}
	if ctx.Err() != nil {
		return nil, fail("killed", "the request was killed before it ran")
	}
	return s.perform(ctx, head, frame)
}

func (s *Server) perform(ctx context.Context, head header, frame []byte) (result any, failure *opError) {
	defer func() {
		if panicked := recover(); panicked != nil {
			log.Printf("request %q: %v\n%s", head.ID, panicked, debug.Stack())
			result, failure = nil, fail("internal", "the executor failed")
		}
	}()

	switch head.Op {
	case "exec":
		return s.exec(ctx, head.ID, frame)
	case "read":
		return s.read(ctx, frame)
	case "write":
		return s.write(ctx, frame)
	case "stat":
		return s.stat(ctx, frame)
	case "list":
		return s.list(ctx, frame)
	case "search":
		return s.search(ctx, frame)
	case "job_start":
		return s.jobStart(ctx, frame)
	case "job_wait":
		return s.jobWait(ctx, head.ID, frame)
	case "job_kill":
		return s.jobKill(ctx, frame)
	default:
		return nil, fail("bad_request", "no such op")
	}
}

func (s *Server) kill(frame []byte) (any, *opError) {
	var request struct {
		header
		Target string `json:"target"`
	}
	if err := decode(frame, &request); err != nil || request.Target == "" {
		return nil, fail("bad_request", "kill needs a target")
	}
	s.mu.Lock()
	cancel, held := s.held[request.Target]
	s.mu.Unlock()
	if held {
		cancel(errKilled)
	}
	return map[string]bool{"killed": held}, nil
}

// decode reads one JSON object with no field that the request does not name, and nothing after it.
func decode(frame []byte, into any) error {
	decoder := json.NewDecoder(bytes.NewReader(frame))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(into); err != nil {
		return err
	}
	if _, err := decoder.Token(); !errors.Is(err, io.EOF) {
		return errors.New("more than one value in a frame")
	}
	return nil
}
