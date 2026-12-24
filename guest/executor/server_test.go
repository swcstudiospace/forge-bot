// Origin: forge

package executor

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"
)

const token = "a-token"

type reply struct {
	ID     string          `json:"id"`
	Type   string          `json:"type"`
	V      int             `json:"v"`
	Reason string          `json:"reason"`
	Seq    uint64          `json:"seq"`
	Data   []byte          `json:"data_b64"`
	OK     bool            `json:"ok"`
	Result json.RawMessage `json:"result"`
	Error  *opError        `json:"error"`
}

// host is the other end of one server.
type host struct {
	t       *testing.T
	dir     string
	in      *io.PipeWriter
	replies chan reply
	served  chan error
}

func start(t *testing.T) *host {
	t.Helper()
	dir := t.TempDir()
	server, err := New(dir, token)
	if err != nil {
		t.Fatal(err)
	}
	requests, in := io.Pipe()
	out, answers := io.Pipe()
	h := &host{t: t, dir: dir, in: in, replies: make(chan reply, 1024), served: make(chan error, 1)}
	go func() {
		h.served <- server.Serve(context.Background(), requests, answers)
		answers.Close()
		requests.Close()
	}()
	go func() {
		defer close(h.replies)
		for {
			var length [4]byte
			if _, err := io.ReadFull(out, length[:]); err != nil {
				return
			}
			payload := make([]byte, binary.BigEndian.Uint32(length[:]))
			if _, err := io.ReadFull(out, payload); err != nil {
				return
			}
			var r reply
			if err := json.Unmarshal(payload, &r); err != nil {
				t.Errorf("not a reply: %s", payload)
				return
			}
			h.replies <- r
		}
	}()
	t.Cleanup(func() {
		in.Close()
		select {
		case <-h.served:
		case <-time.After(20 * time.Second):
			t.Error("the server did not end")
		}
		server.Close()
	})
	return h
}

func greeted(t *testing.T) *host {
	h := start(t)
	h.send(map[string]any{"type": "hello", "v": Version, "token": token})
	if r := h.next(); r.Type != "hello" || r.V != Version {
		t.Fatalf("no hello: %+v", r)
	}
	return h
}

func (h *host) raw(payload []byte) {
	h.t.Helper()
	frame := binary.BigEndian.AppendUint32(nil, uint32(len(payload)))
	if _, err := h.in.Write(append(frame, payload...)); err != nil {
		h.t.Fatal(err)
	}
}

func (h *host) send(message map[string]any) {
	h.t.Helper()
	payload, err := json.Marshal(message)
	if err != nil {
		h.t.Fatal(err)
	}
	h.raw(payload)
}

func (h *host) next() reply {
	h.t.Helper()
	select {
	case r, ok := <-h.replies:
		if !ok {
			h.t.Fatal("the server closed")
		}
		return r
	case <-time.After(20 * time.Second):
		h.t.Fatal("no reply")
		return reply{}
	}
}

// ask sends a request and gives its final reply and what streamed before it.
func (h *host) ask(id, op string, fields map[string]any) (reply, string, string) {
	h.t.Helper()
	message := map[string]any{"id": id, "op": op}
	for name, value := range fields {
		message[name] = value
	}
	h.send(message)
	return h.final(id)
}

func (h *host) final(id string) (reply, string, string) {
	h.t.Helper()
	var stdout, stderr strings.Builder
	var seq uint64
	for {
		r := h.next()
		if r.ID != id {
			h.t.Fatalf("a reply for %q while waiting for %q", r.ID, id)
		}
		switch r.Type {
		case "final":
			return r, stdout.String(), stderr.String()
		case "stdout":
			stdout.Write(r.Data)
		case "stderr":
			stderr.Write(r.Data)
		default:
			h.t.Fatalf("an unknown frame: %+v", r)
		}
		if r.Seq != seq+1 {
			h.t.Fatalf("frame %d after %d", r.Seq, seq)
		}
		seq = r.Seq
	}
}

func result[T any](t *testing.T, r reply) T {
	t.Helper()
	var value T
	if !r.OK {
		t.Fatalf("failed: %v", r.Error)
	}
	if err := json.Unmarshal(r.Result, &value); err != nil {
		t.Fatal(err)
	}
	return value
}

func code(r reply) string {
	if r.Error == nil {
		return ""
	}
	return r.Error.Code
}

func hashOf(data string) string {
	sum := sha256.Sum256([]byte(data))
	return hex.EncodeToString(sum[:])
}

func shell(script string) map[string]any {
	return map[string]any{"argv": []string{"/bin/sh", "-c", script}}
}

func content(t *testing.T, path string) string {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

func TestAHostWithTheWrongTokenOrVersionIsRefused(t *testing.T) {
	for name, hello := range map[string]map[string]any{
		"token":   {"type": "hello", "v": Version, "token": "another"},
		"version": {"type": "hello", "v": Version + 1, "token": token},
	} {
		h := start(t)
		h.send(hello)
		if r := h.next(); r.Type != "error" || r.Reason != name {
			t.Fatalf("%s: %+v", name, r)
		}
		if err := <-h.served; err == nil {
			t.Fatalf("%s: served on", name)
		}
		h.served <- nil
	}
}

func TestFilesAreWrittenOnlyOverWhatTheCallerExpects(t *testing.T) {
	h := greeted(t)
	r, _, _ := h.ask("1", "write", map[string]any{"path": "src/a.txt", "data_b64": []byte("one"), "expect_hash": "absent"})
	if written := result[writeResult](t, r); written.Hash != hashOf("one") || written.Size != 3 {
		t.Fatalf("%+v", written)
	}
	r, _, _ = h.ask("2", "write", map[string]any{"path": "src/a.txt", "data_b64": []byte("two"), "expect_hash": "absent"})
	if code(r) != "conflict" {
		t.Fatalf("over a file that is there: %+v", r)
	}
	r, _, _ = h.ask("3", "write", map[string]any{"path": "src/a.txt", "data_b64": []byte("two"), "expect_hash": hashOf("other")})
	if code(r) != "conflict" || content(t, filepath.Join(h.dir, "src/a.txt")) != "one" {
		t.Fatalf("over a changed file: %+v", r)
	}
	if err := os.Chmod(filepath.Join(h.dir, "src/a.txt"), 0o755); err != nil {
		t.Fatal(err)
	}
	r, _, _ = h.ask("4", "write", map[string]any{"path": "src/a.txt", "data_b64": []byte("two"), "expect_hash": hashOf("one")})
	result[writeResult](t, r)
	info, err := os.Stat(filepath.Join(h.dir, "src/a.txt"))
	if err != nil || info.Mode().Perm() != 0o755 || content(t, filepath.Join(h.dir, "src/a.txt")) != "two" {
		t.Fatalf("the mode or the content was lost: %v %v", info, err)
	}
	entries, err := os.ReadDir(filepath.Join(h.dir, "src"))
	if err != nil || len(entries) != 1 {
		t.Fatalf("something was left behind: %v %v", entries, err)
	}
}

func TestReadStatAndList(t *testing.T) {
	h := greeted(t)
	if err := os.WriteFile(filepath.Join(h.dir, "a"), []byte("0123456789"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("a", filepath.Join(h.dir, "link")); err != nil {
		t.Fatal(err)
	}
	if err := syscall.Mkfifo(filepath.Join(h.dir, "pipe"), 0o644); err != nil {
		t.Fatal(err)
	}

	r, _, _ := h.ask("1", "read", map[string]any{"path": "link", "offset": 2, "limit": 3})
	read := result[readResult](t, r)
	if string(read.Data) != "234" || read.Size != 10 || read.EOF || read.Hash != hashOf("0123456789") {
		t.Fatalf("%+v", read)
	}
	r, _, _ = h.ask("2", "read", map[string]any{"path": "a", "offset": 40})
	if read := result[readResult](t, r); len(read.Data) != 0 || !read.EOF {
		t.Fatalf("%+v", read)
	}
	// A pipe with no writer would hold an ordinary open for ever.
	r, _, _ = h.ask("3", "read", map[string]any{"path": "pipe"})
	if code(r) != "not_a_file" {
		t.Fatalf("%+v", r)
	}
	r, _, _ = h.ask("4", "write", map[string]any{"path": "link", "data_b64": []byte("x"), "expect_hash": hashOf("0123456789")})
	if code(r) != "not_a_file" {
		t.Fatalf("a link was written over: %+v", r)
	}
	r, _, _ = h.ask("5", "stat", map[string]any{"path": "link"})
	if found := result[entry](t, r); found.Kind != "link" {
		t.Fatalf("%+v", found)
	}
	r, _, _ = h.ask("6", "list", map[string]any{"path": "."})
	listed := result[listResult](t, r)
	if listed.Truncated || len(listed.Entries) != 3 || listed.Entries[0].Name != "a" || listed.Entries[2].Kind != "other" {
		t.Fatalf("%+v", listed)
	}
	r, _, _ = h.ask("7", "list", map[string]any{"path": ".", "limit": 2})
	if listed := result[listResult](t, r); !listed.Truncated || len(listed.Entries) != 2 {
		t.Fatalf("%+v", listed)
	}
	r, _, _ = h.ask("8", "read", map[string]any{"path": "gone"})
	if code(r) != "not_found" {
		t.Fatalf("%+v", r)
	}
}

func TestNothingLeavesTheWorkTree(t *testing.T) {
	h := greeted(t)
	outside := t.TempDir()
	secret := filepath.Join(outside, "secret")
	if err := os.WriteFile(secret, []byte("s"), 0o644); err != nil {
		t.Fatal(err)
	}
	relative, err := filepath.Rel(h.dir, outside)
	if err != nil {
		t.Fatal(err)
	}
	for name, target := range map[string]string{"absolute": outside, "relative": relative} {
		if err := os.Symlink(target, filepath.Join(h.dir, name)); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Symlink(secret, filepath.Join(h.dir, "file")); err != nil {
		t.Fatal(err)
	}

	paths := []string{
		secret, filepath.Join(relative, "secret"), "a/../" + filepath.Join(relative, "secret"),
		"absolute/secret", "relative/secret", "file",
	}
	for i, path := range paths {
		id := strconv.Itoa(i)
		for op, fields := range map[string]map[string]any{
			"read":  {"path": path},
			"write": {"path": path, "data_b64": []byte("x"), "expect_hash": hashOf("s")},
		} {
			r, _, _ := h.ask(op+id, op, fields)
			// A final link is refused as a link before it is followed.
			if c := code(r); c != "outside_tree" && !(op == "write" && c == "not_a_file") {
				t.Fatalf("%s %s: %+v", op, path, r)
			}
		}
	}
	for i, path := range []string{"absolute/new", "relative/new", filepath.Join(relative, "new")} {
		r, _, _ := h.ask("new"+strconv.Itoa(i), "write", map[string]any{"path": path, "data_b64": []byte("x"), "expect_hash": "absent"})
		if code(r) != "outside_tree" {
			t.Fatalf("%s: %+v", path, r)
		}
	}
	for i, path := range []string{"..", "absolute", "relative", outside} {
		id := strconv.Itoa(i)
		r, _, _ := h.ask("list"+id, "list", map[string]any{"path": path})
		if code(r) != "outside_tree" {
			t.Fatalf("list %s: %+v", path, r)
		}
		r, _, _ = h.ask("cwd"+id, "exec", map[string]any{"argv": []string{"true"}, "cwd": path})
		if code(r) != "outside_tree" {
			t.Fatalf("cwd %s: %+v", path, r)
		}
	}
	if content(t, secret) != "s" {
		t.Fatal("the file outside was changed")
	}
	if entries, _ := os.ReadDir(outside); len(entries) != 1 {
		t.Fatalf("something was made outside: %v", entries)
	}
}

func TestACommandRunsInTheTreeWithAnEnvironmentOfItsOwn(t *testing.T) {
	t.Setenv("FORGE_HOST_SECRET", "s")
	h := greeted(t)
	if err := os.Mkdir(filepath.Join(h.dir, "sub"), 0o755); err != nil {
		t.Fatal(err)
	}
	fields := shell(`pwd -P; echo "$HOME|$EXTRA|$FORGE_HOST_SECRET"; echo bad >&2; exit 3`)
	fields["cwd"], fields["env"] = "sub", map[string]string{"EXTRA": "e"}
	r, stdout, stderr := h.ask("1", "exec", fields)
	ran := result[execResult](t, r)
	real, err := filepath.EvalSymlinks(h.dir)
	if err != nil {
		t.Fatal(err)
	}
	if ran.ExitCode != 3 || ran.Killed || ran.TimedOut || stderr != "bad\n" || stdout != real+"/sub\n"+h.dir+"|e|\n" {
		t.Fatalf("%+v %q %q", ran, stdout, stderr)
	}

	r, _, _ = h.ask("2", "exec", map[string]any{"argv": []string{"forge-no-such-program"}})
	if code(r) != "exec_failed" {
		t.Fatalf("%+v", r)
	}
}

func TestOutputStreamsWhileTheCommandRuns(t *testing.T) {
	h := greeted(t)
	h.send(map[string]any{"id": "1", "op": "exec", "argv": []string{
		"/bin/sh", "-c", "echo ready; while [ ! -e go ]; do sleep 0.01; done; echo done",
	}})
	if r := h.next(); r.Type != "stdout" || string(r.Data) != "ready\n" {
		t.Fatalf("%+v", r)
	}
	if err := os.WriteFile(filepath.Join(h.dir, "go"), nil, 0o644); err != nil {
		t.Fatal(err)
	}
	if r := h.next(); r.Type != "stdout" || string(r.Data) != "done\n" {
		t.Fatalf("%+v", r)
	}
	if r := h.next(); r.Type != "final" || !r.OK {
		t.Fatalf("%+v", r)
	}
}

func TestOutputPastItsLimitIsDroppedAndSaidSo(t *testing.T) {
	h := greeted(t)
	fields := shell("head -c 200000 /dev/zero; echo small >&2")
	fields["max_output_bytes"] = 100000
	r, stdout, stderr := h.ask("1", "exec", fields)
	ran := result[execResult](t, r)
	if ran.ExitCode != 0 || !ran.StdoutTruncated || ran.StderrTruncated || len(stdout) != 100000 || stderr != "small\n" {
		t.Fatalf("%+v %d %q", ran, len(stdout), stderr)
	}
}

// gone waits for a process to end. One that is dead but not yet reaped has ended.
func gone(t *testing.T, pid int) {
	t.Helper()
	for range 500 {
		stat, err := os.ReadFile("/proc/" + strconv.Itoa(pid) + "/stat")
		if err != nil || bytes.Contains(stat, []byte(") Z ")) {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatalf("process %d is still running", pid)
}

func pids(t *testing.T, stdout string) []int {
	t.Helper()
	var found []int
	for _, field := range strings.Fields(stdout) {
		pid, err := strconv.Atoi(field)
		if err != nil {
			t.Fatal(err)
		}
		found = append(found, pid)
	}
	return found
}

func TestNothingThatACommandStartedIsLeftBehind(t *testing.T) {
	h := greeted(t)

	// Out of time.
	fields := shell("sleep 100 & echo $!; wait")
	fields["timeout_ms"] = 2000
	r, stdout, _ := h.ask("1", "exec", fields)
	if ran := result[execResult](t, r); !ran.TimedOut || ran.Killed || ran.Signal == "" {
		t.Fatalf("%+v", ran)
	}
	gone(t, pids(t, stdout)[0])

	// In a process group of its own, as the command that timeout runs is.
	fields = shell(`timeout 100 sh -c 'echo $$; exec sleep 100'`)
	fields["timeout_ms"] = 2000
	r, stdout, _ = h.ask("timeout", "exec", fields)
	if ran := result[execResult](t, r); !ran.TimedOut {
		t.Fatalf("%+v", ran)
	}
	gone(t, pids(t, stdout)[0])

	// In a session of its own, as a daemon is.
	r, stdout, _ = h.ask("daemon", "exec", shell("setsid sleep 100 >/dev/null 2>&1 & echo $!"))
	if ran := result[execResult](t, r); ran.ExitCode != 0 {
		t.Fatalf("%+v", ran)
	}
	gone(t, pids(t, stdout)[0])

	// Ended, with something still holding its output.
	r, stdout, _ = h.ask("2", "exec", shell("sleep 100 & echo $!"))
	if ran := result[execResult](t, r); ran.ExitCode != 0 || ran.TimedOut || ran.Killed {
		t.Fatalf("%+v", ran)
	}
	gone(t, pids(t, stdout)[0])

	// Killed. The kill has a reply of its own, and the command still has its one.
	h.send(map[string]any{"id": "3", "op": "exec", "argv": []string{"/bin/sh", "-c", "sleep 100 & echo $!; wait"}})
	child := pids(t, string(h.next().Data))[0]
	h.send(map[string]any{"id": "4", "op": "kill", "target": "3"})
	finals := map[string]reply{}
	for len(finals) < 2 {
		r := h.next()
		finals[r.ID] = r
	}
	if ran := result[execResult](t, finals["3"]); !ran.Killed || ran.TimedOut {
		t.Fatalf("%+v", ran)
	}
	if done := result[map[string]bool](t, finals["4"]); !done["killed"] {
		t.Fatalf("%v", done)
	}
	gone(t, child)

	r, _, _ = h.ask("5", "kill", map[string]any{"target": "3"})
	if done := result[map[string]bool](t, r); done["killed"] {
		t.Fatalf("%v", done)
	}
}

func TestAHostThatGoesAwayTakesTheCommandsWithIt(t *testing.T) {
	h := greeted(t)
	h.send(map[string]any{"id": "1", "op": "exec", "argv": []string{"/bin/sh", "-c", "echo $$; exec sleep 100"}})
	leader := pids(t, string(h.next().Data))[0]
	h.in.Close()
	gone(t, leader)
	if err := <-h.served; err != nil {
		t.Fatal(err)
	}
	h.served <- nil
}

func TestARequestThatCannotBeTakenIsAnsweredOrEndsTheConnection(t *testing.T) {
	h := greeted(t)
	for i, request := range []map[string]any{
		{"op": "frobnicate"},
		{"op": 5},
		{},
		{"op": "read", "path": "a", "extra": true},
		{"op": "read", "path": "a", "limit": maxRead + 1},
		{"op": "write", "path": "a", "expect_hash": "absent"},
		{"op": "write", "path": "a", "data_b64": "", "expect_hash": ""},
		{"op": "exec", "argv": []string{}},
		{"op": "exec", "argv": []string{"true"}, "env": map[string]string{"A=B": "c"}},
		{"op": "exec", "argv": []string{"true"}, "timeout_ms": -1},
		{"op": "kill"},
	} {
		id := "bad" + strconv.Itoa(i)
		request["id"] = id
		h.send(request)
		if r, _, _ := h.final(id); code(r) != "bad_request" {
			t.Fatalf("%v: %+v", request, r)
		}
	}

	h.raw([]byte("not json"))
	if err := <-h.served; err == nil || errors.Is(err, io.EOF) {
		t.Fatalf("served on: %v", err)
	}
	h.served <- nil
}

func TestRequestsPastThoseThatRunWaitTheirTurn(t *testing.T) {
	h := greeted(t)
	// Fill every place with a command that waits for the word, and see that each of them runs.
	for i := range maxRunning {
		h.send(map[string]any{"id": "busy" + strconv.Itoa(i), "op": "exec", "argv": []string{
			"/bin/sh", "-c", "echo up; while [ ! -e go ]; do sleep 0.01; done",
		}})
	}
	for range maxRunning {
		if r := h.next(); r.Type != "stdout" {
			t.Fatalf("%+v", r)
		}
	}
	h.send(map[string]any{"id": "waits", "op": "stat", "path": "."})
	h.send(map[string]any{"id": "dropped", "op": "stat", "path": "."})
	h.send(map[string]any{"id": "kill", "op": "kill", "target": "dropped"})

	answered := map[string]reply{}
	for len(answered) < 2 {
		r := h.next()
		answered[r.ID] = r
	}
	done := result[map[string]bool](t, answered["kill"])
	if !done["killed"] || code(answered["dropped"]) != "killed" {
		t.Fatalf("%+v", answered)
	}
	if err := os.WriteFile(filepath.Join(h.dir, "go"), nil, 0o644); err != nil {
		t.Fatal(err)
	}
	for len(answered) < maxRunning+3 {
		r := h.next()
		answered[r.ID] = r
	}
	if !answered["waits"].OK {
		t.Fatalf("%+v", answered["waits"])
	}
}

func TestAKilledWriteLeavesTheFileAsItWas(t *testing.T) {
	dir := t.TempDir()
	server, err := New(dir, token)
	if err != nil {
		t.Fatal(err)
	}
	defer server.Close()
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	frame := []byte(`{"id":"1","op":"write","path":"a","data_b64":"eA==","expect_hash":"absent"}`)
	if _, failure := server.write(ctx, frame); failure == nil || failure.Code != "killed" {
		t.Fatalf("%v", failure)
	}
	if entries, err := os.ReadDir(dir); err != nil || len(entries) != 0 {
		t.Fatalf("something was made: %v %v", entries, err)
	}
}

func TestAnIdThatIsInUseEndsTheConnection(t *testing.T) {
	h := greeted(t)
	request := map[string]any{"id": "1", "op": "exec", "argv": []string{"sleep", "100"}}
	h.send(request)
	h.send(request)
	select {
	case err := <-h.served:
		if err == nil {
			t.Fatal("no error")
		}
		h.served <- nil
	case <-time.After(20 * time.Second):
		t.Fatal("served on")
	}
}

func TestAFrameThatIsTooLongEndsTheConnection(t *testing.T) {
	h := greeted(t)
	if _, err := h.in.Write(binary.BigEndian.AppendUint32(nil, MaxRequestFrame+1)); err != nil {
		t.Fatal(err)
	}
	if err := <-h.served; !errors.Is(err, errFrameTooLarge) {
		t.Fatalf("%v", err)
	}
	h.served <- nil
}
