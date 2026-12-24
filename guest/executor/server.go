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
	"sync"
	"time"
)

const (
	maxID = 128
	// How many requests run at once, and how many are held at all. The rest of those wait their
	// turn, such as the many reads that one reply of a model can ask for.
	maxRunning = 32
	maxHeld    = 256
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

	mu    sync.Mutex
	held  map[string]context.CancelCauseFunc
	slots chan struct{}
	work  sync.WaitGroup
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
	absolute, err := filepath.Abs(dir)
	if err != nil {
		return nil, err
	}
	root, err := os.OpenRoot(absolute)
	if err != nil {
		return nil, err
	}
	return &Server{
		root:  root,
		dir:   absolute,
		token: token,
		held:  map[string]context.CancelCauseFunc{},
		slots: make(chan struct{}, maxRunning),
		jobs:  jobs{byID: map[string]*job{}, waiting: make(chan struct{}, maxWaiting)},
	}, nil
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
	case <-time.After(drainWithin):
		log.Print("requests were still running at shutdown")
	}
}

func (s *Server) greet(frame []byte) error {
	var hello struct {
		Type  string `json:"type"`
		V     int    `json:"v"`
		Token string `json:"token"`
	}
	if err := decode(frame, &hello); err != nil || hello.Type != "hello" {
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
// use would be answered twice, so both end the connection.
func (s *Server) accept(ctx context.Context, frame []byte) error {
	var named struct {
		ID string          `json:"id"`
		Op json.RawMessage `json:"op"`
	}
	if err := json.Unmarshal(frame, &named); err != nil || named.ID == "" || len(named.ID) > maxID {
		return errors.New("a frame without a request id")
	}
	head := header{ID: named.ID}
	// An op that is not a string is no op, which the request is told.
	if err := json.Unmarshal(named.Op, &head.Op); err != nil {
		head.Op = ""
	}

	requestCtx, cancel := context.WithCancelCause(ctx)
	s.mu.Lock()
	_, taken := s.held[head.ID]
	full := len(s.held) >= maxHeld
	if !taken && !full && head.Op != "kill" {
		// Before the next frame is read, so that a kill that follows finds the request.
		s.held[head.ID] = cancel
	}
	s.mu.Unlock()

	switch {
	case taken:
		cancel(nil)
		return fmt.Errorf("the id %q is in use", head.ID)
	// A kill is answered at once, so that a full executor can still be told to stop something.
	case head.Op == "kill":
		cancel(nil)
		result, failure := s.kill(frame)
		return s.answer(head.ID, result, failure)
	case full:
		cancel(nil)
		return s.answer(head.ID, nil, fail("busy", "too many requests at once"))
	}

	s.work.Add(1)
	go func() {
		defer s.work.Done()
		defer cancel(nil)
		result, failure := s.inTurn(requestCtx, head, frame)
		// The id is held until its answer is written, so that no two requests share it at a time, and
		// free before the next frame that names it is looked at.
		s.mu.Lock()
		defer s.mu.Unlock()
		if err := s.answer(head.ID, result, failure); err != nil {
			log.Printf("request %q: the answer was not sent: %v", head.ID, err)
		}
		delete(s.held, head.ID)
	}()
	return nil
}

func (s *Server) answer(id string, result any, failure *opError) error {
	return s.out.send(final{ID: id, Type: "final", OK: failure == nil, Result: result, Error: failure})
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
			log.Printf("request %q: %v", head.ID, panicked)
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
