// Origin: wanda

package executor

import (
	"context"
	"crypto/rand"
	"fmt"
	"slices"
	"sync"
	"time"
)

// A job is a command that outlives the request that started it. Its output is kept, the newest of
// it, until the job is forgotten. It ends when its time is up, when it is killed or when the
// executor ends in an orderly way, and every process that it started ends with it. An executor that
// is killed outright cannot end what it started; the machine that it runs in does that.

const (
	maxRunningJobs = 16
	// How many jobs that have ended are remembered.
	maxEndedJobs = 32
	// How much of each stream of a job is kept.
	jobBuffer         = 1 << 20
	defaultJobTimeout = time.Hour
	maxJobTimeout     = 24 * time.Hour
	maxWait           = 10 * time.Minute
	// How many job_wait requests wait at once, and how long one that was woken by output lets more
	// of it gather, so that a job that writes without pause costs its readers little.
	maxWaiting       = 32
	gather           = 50 * time.Millisecond
	defaultJobOutput = 64 << 10
	maxJobOutput     = 1 << 20
	// How long a kill waits to see the job end.
	killWithin = 5 * time.Second
)

type jobs struct {
	mu   sync.Mutex
	byID map[string]*job
	// The ids of the jobs that have ended, the first to end first.
	ended []string
	// One place for each request that waits.
	waiting chan struct{}
}

type job struct {
	// Whose job it is, as the host named them. Only they are told of it.
	owner  string
	mu     sync.Mutex
	stdout ring
	stderr ring
	// Closed when there is more output or the job has ended. Nil while nobody watches.
	changed chan struct{}
	ended   bool
	result  execResult
	done    chan struct{}
	cancel  context.CancelCauseFunc
}

// ring keeps the last jobBuffer bytes of a stream. base is where they start in the stream.
type ring struct {
	data []byte
	base int64
}

func (r *ring) write(data []byte) {
	r.data = append(r.data, data...)
	if drop := len(r.data) - jobBuffer; drop > 0 {
		r.data, r.base = r.data[drop:], r.base+int64(drop)
	}
}

func (r *ring) end() int64 { return r.base + int64(len(r.data)) }

// after gives up to most bytes from the offset from, the offset that they start at, and how many
// bytes before them are gone.
func (r *ring) after(from int64, most int) ([]byte, int64, int64) {
	lost := int64(0)
	if from < r.base {
		lost, from = r.base-from, r.base
	}
	from = min(from, r.end())
	rest := r.data[from-r.base:]
	return slices.Clone(rest[:min(len(rest), most)]), from, lost
}

type jobStream struct {
	job  *job
	ring *ring
}

func (s jobStream) Write(data []byte) (int, error) {
	s.job.mu.Lock()
	defer s.job.mu.Unlock()
	s.ring.write(data)
	s.job.signal()
	return len(data), nil
}

// watch gives the channel that the next signal closes. The job's lock is held.
func (j *job) watch() <-chan struct{} {
	if j.changed == nil {
		j.changed = make(chan struct{})
	}
	return j.changed
}

// signal wakes those that wait. The job's lock is held. A job that nobody watches makes no channel,
// however often it writes.
func (j *job) signal() {
	if j.changed != nil {
		close(j.changed)
		j.changed = nil
	}
}

type jobStartRequest struct {
	header
	Argv      []string          `json:"argv"`
	Cwd       string            `json:"cwd"`
	Env       map[string]string `json:"env"`
	TimeoutMS int64             `json:"timeout_ms"`
	Owner     string            `json:"owner"`
}

func (s *Server) jobStart(ctx context.Context, frame []byte) (any, *opError) {
	var request jobStartRequest
	if err := decode(frame, &request); err != nil {
		return nil, fail("bad_request", "not a job_start request")
	}
	if failure := checkCommand(request.Argv, request.Env); failure != nil {
		return nil, failure
	}
	if len(request.Owner) > maxID {
		return nil, fail("bad_request", "owner is too long")
	}
	if request.TimeoutMS < 0 || request.TimeoutMS > maxJobTimeout.Milliseconds() {
		return nil, fail("bad_request", "timeout_ms is out of range")
	}
	timeout := defaultJobTimeout
	if request.TimeoutMS > 0 {
		timeout = time.Duration(request.TimeoutMS) * time.Millisecond
	}
	// An id that no other job has had, so that one from before a restart names nothing.
	var random [8]byte
	if _, err := rand.Read(random[:]); err != nil {
		return nil, fail("internal", "no random bytes")
	}
	id := fmt.Sprintf("job-%x", random)

	// The job lives as long as the server, not as long as this request.
	killable, cancel := context.WithCancelCause(s.serving)
	timed, stop := context.WithTimeoutCause(killable, timeout, errTimeout)
	release := func() { stop(); cancel(nil) }

	prepared, failure := s.prepare(timed, request.Argv, request.Cwd, request.Env)
	if failure != nil {
		release()
		return nil, failure
	}
	started := &job{owner: request.Owner, done: make(chan struct{}), cancel: cancel}
	prepared.command.Stdout = jobStream{started, &started.stdout}
	prepared.command.Stderr = jobStream{started, &started.stderr}

	if failure := s.jobs.add(id, started, func() *opError {
		if err := prepared.start(); err != nil {
			// The job's time ran out or the executor is ending: the command is not at fault.
			if timed.Err() != nil {
				return fail("killed", "the job was ended before it started")
			}
			return startFailed(err)
		}
		return nil
	}); failure != nil {
		prepared.release()
		release()
		return nil, failure
	}

	s.work.Add(1)
	go func() {
		defer s.work.Done()
		defer release()
		defer prepared.release()
		result, failure := prepared.wait(timed)
		if failure != nil {
			result = execResult{ExitCode: -1}
		}
		// Counted as ended before anyone is told that it has.
		s.jobs.end(id)
		started.mu.Lock()
		defer started.mu.Unlock()
		started.ended, started.result = true, result
		started.signal()
		close(started.done)
	}()

	// A start that was killed leaves nothing running, since nobody learns the job's id.
	if ctx.Err() != nil {
		cancel(errKilled)
		return nil, fail("killed", "the request was killed")
	}
	return map[string]string{"job": id}, nil
}

// add starts a job and remembers it, unless too many run already.
func (js *jobs) add(id string, added *job, start func() *opError) *opError {
	js.mu.Lock()
	defer js.mu.Unlock()
	if len(js.byID)-len(js.ended) >= maxRunningJobs {
		return fail("busy", "too many jobs are running")
	}
	if failure := start(); failure != nil {
		return failure
	}
	js.byID[id] = added
	return nil
}

// end counts a job as ended. The one that ended longest ago is forgotten to make room.
func (js *jobs) end(id string) {
	js.mu.Lock()
	defer js.mu.Unlock()
	js.ended = append(js.ended, id)
	if len(js.ended) > maxEndedJobs {
		delete(js.byID, js.ended[0])
		// Moved down, so that the list does not creep along its array.
		js.ended = slices.Delete(js.ended, 0, 1)
	}
}

// find gives the job with the id, if it is the owner's. Another's is answered as none.
func (js *jobs) find(id, owner string) (*job, *opError) {
	js.mu.Lock()
	defer js.mu.Unlock()
	if found, ok := js.byID[id]; ok && found.owner == owner {
		return found, nil
	}
	return nil, fail("not_found", "no such job: it ended and was forgotten, or its executor ended")
}

func (j *job) isEnded() bool {
	j.mu.Lock()
	defer j.mu.Unlock()
	return j.ended
}

type jobState struct {
	State string `json:"state"`
	// Only of a job that has ended.
	*execResult
	StdoutNext int64 `json:"stdout_next"`
	StderrNext int64 `json:"stderr_next"`
	// Bytes that were dropped before they could be given.
	StdoutLost int64 `json:"stdout_lost"`
	StderrLost int64 `json:"stderr_lost"`
	// There is output that this answer did not give.
	More bool `json:"more"`
}

type jobWaitRequest struct {
	header
	Job            string `json:"job"`
	Owner          string `json:"owner"`
	StdoutFrom     int64  `json:"stdout_from"`
	StderrFrom     int64  `json:"stderr_from"`
	TimeoutMS      int64  `json:"timeout_ms"`
	MaxOutputBytes int    `json:"max_output_bytes"`
}

// jobWait gives a job's output from the offsets that are asked for, as it comes, until the job has
// ended, the wait is over or a stream has given as much as one answer holds. Ending the wait, by its
// time or by a kill of the request, leaves the job as it is.
func (s *Server) jobWait(ctx context.Context, id string, frame []byte) (any, *opError) {
	var request jobWaitRequest
	if err := decode(frame, &request); err != nil || request.Job == "" {
		return nil, fail("bad_request", "not a job_wait request")
	}
	if request.StdoutFrom < 0 || request.StderrFrom < 0 || request.TimeoutMS < 0 ||
		request.TimeoutMS > maxWait.Milliseconds() || request.MaxOutputBytes < 0 ||
		request.MaxOutputBytes > maxJobOutput {
		return nil, fail("bad_request", "a number is out of range")
	}
	limit := request.MaxOutputBytes
	if limit == 0 {
		limit = defaultJobOutput
	}
	waited, failure := s.jobs.find(request.Job, request.Owner)
	if failure != nil {
		return nil, failure
	}
	timer := time.NewTimer(time.Duration(request.TimeoutMS) * time.Millisecond)
	defer timer.Stop()

	var seq uint64
	state := jobState{State: "running", StdoutNext: request.StdoutFrom, StderrNext: request.StderrFrom}
	streams := []struct {
		name string
		ring *ring
		next *int64
		lost *int64
		left int
	}{
		{"stdout", &waited.stdout, &state.StdoutNext, &state.StdoutLost, limit},
		{"stderr", &waited.stderr, &state.StderrNext, &state.StderrLost, limit},
	}
	over := false
	if request.TimeoutMS > 0 {
		select {
		case s.jobs.waiting <- struct{}{}:
			defer func() { <-s.jobs.waiting }()
		default:
			// Too many wait already: this one is answered with what there is.
			over = true
		}
	}
	for {
		waited.mu.Lock()
		changed, ended, result := waited.watch(), waited.ended, waited.result
		var frames []outputFrame
		more, full := false, false
		for index := range streams {
			stream := &streams[index]
			data, from, lost := stream.ring.after(*stream.next, stream.left)
			*stream.lost += lost
			*stream.next = from + int64(len(data))
			stream.left -= len(data)
			for chunk := range slices.Chunk(data, chunkSize) {
				frames = append(frames, outputFrame{ID: id, Type: stream.name, Data: chunk, Offset: from})
				from += int64(len(chunk))
			}
			// A stream that has given all that one answer holds ends the wait, whether or not there
			// is more of it just now.
			full = full || stream.left == 0
			if *stream.next < stream.ring.end() {
				more = true
			}
		}
		waited.mu.Unlock()

		// Sent without the lock, so that a slow host does not hold the job up.
		for _, output := range frames {
			seq++
			output.Seq = seq
			if err := s.out.send(output); err != nil {
				return nil, fail("internal", "the output could not be sent")
			}
		}
		// A job that has ended says so at once, whether or not all of its output is given yet.
		if ended || full || over || ctx.Err() != nil {
			if ended {
				state.State, state.execResult = "exited", &result
			}
			state.More = more
			return state, nil
		}
		select {
		case <-changed:
			select {
			case <-time.After(gather):
			case <-ctx.Done():
			case <-timer.C:
				over = true
			}
		case <-ctx.Done():
		case <-timer.C:
			over = true
		}
	}
}

type killResult struct {
	Ended bool `json:"ended_it"`
	execResult
}

// jobKill ends a job and everything that it started, and waits to see it end.
func (s *Server) jobKill(ctx context.Context, frame []byte) (any, *opError) {
	var request struct {
		header
		Job   string `json:"job"`
		Owner string `json:"owner"`
	}
	if err := decode(frame, &request); err != nil || request.Job == "" {
		return nil, fail("bad_request", "not a job_kill request")
	}
	found, failure := s.jobs.find(request.Job, request.Owner)
	if failure != nil {
		return nil, failure
	}
	running := !found.isEnded()
	found.cancel(errKilled)
	select {
	case <-found.done:
	case <-ctx.Done():
		return nil, fail("killed", "the request was killed")
	case <-time.After(killWithin):
		return nil, fail("internal", "the job has not ended yet")
	}
	found.mu.Lock()
	defer found.mu.Unlock()
	// Whether this request is what ended it.
	return killResult{Ended: running && found.result.Killed, execResult: found.result}, nil
}
