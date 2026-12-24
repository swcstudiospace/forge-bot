// Origin: wanda

package executor

import (
	"bytes"
	"encoding/base64"
	"fmt"
	"io/fs"
	"log"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"testing"
)

func file(t *testing.T, dir, name, data string) {
	t.Helper()
	path := filepath.Join(dir, name)
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(data), 0o644); err != nil {
		t.Fatal(err)
	}
}

type linesRead struct {
	Data  []byte `json:"data_b64"`
	Hash  string `json:"hash"`
	EOF   bool   `json:"eof"`
	From  int64  `json:"from_line"`
	Lines int64  `json:"lines"`
	Total int64  `json:"total_lines"`
	Cut   bool   `json:"cut"`
}

func TestAReadByLinesGivesWholeLines(t *testing.T) {
	h := greeted(t)
	text := "one\ntwo\r\nthree\n\nfive"
	file(t, h.dir, "a", text)
	// Longer than one piece of the scan, so that lines cross pieces.
	long := strings.Repeat("x", 100<<10)
	file(t, h.dir, "long", "a\n"+long+"\nb\n")
	file(t, h.dir, "empty", "")

	read := func(path string, fields map[string]any) linesRead {
		t.Helper()
		fields["path"] = path
		r, _, _ := h.ask("r", "read", fields)
		return result[linesRead](t, r)
	}
	for _, c := range []struct {
		fields       map[string]any
		data         string
		lines, total int64
		eof, cut     bool
	}{
		{map[string]any{"from_line": 1}, text, 5, 5, true, false},
		{map[string]any{"from_line": 2, "max_lines": 2}, "two\r\nthree\n", 2, 5, false, false},
		{map[string]any{"from_line": 5}, "five", 1, 5, true, false},
		{map[string]any{"from_line": 6}, "", 0, 5, true, false},
		// Only whole lines fit in the limit.
		{map[string]any{"from_line": 1, "limit": 10}, "one\ntwo\r\n", 2, 5, false, false},
		{map[string]any{"from_line": 1, "limit": 2}, "on", 1, 5, false, true},
		// Only the line's end does not fit, so the line is not cut.
		{map[string]any{"from_line": 1, "limit": 3}, "one", 1, 5, false, false},
	} {
		got := read("a", c.fields)
		if string(got.Data) != c.data || got.Lines != c.lines || got.Total != c.total || got.EOF != c.eof ||
			got.Cut != c.cut || got.Hash != hashOf(text) {
			t.Errorf("%v: %+v", c.fields, got)
		}
	}
	if got := read("long", map[string]any{"from_line": 2, "max_lines": 1}); string(got.Data) != long+"\n" || got.Total != 3 || got.Lines != 1 {
		t.Errorf("%d bytes, %d of %d lines", len(got.Data), got.Lines, got.Total)
	}
	if got := read("long", map[string]any{"from_line": 2, "limit": 100}); !got.Cut || len(got.Data) != 100 {
		t.Errorf("%+v", got)
	}
	if got := read("empty", map[string]any{"from_line": 1}); got.Total != 0 || got.Lines != 0 || !got.EOF {
		t.Errorf("%+v", got)
	}
	for _, fields := range []map[string]any{
		{"from_line": -1}, {"from_line": 1, "offset": 1}, {"max_lines": 1},
	} {
		fields["path"] = "a"
		if r, _, _ := h.ask("bad", "read", fields); code(r) != "bad_request" {
			t.Errorf("%v: %+v", fields, r)
		}
	}
}

func TestAWriteDoesNotGoThroughALinkedDirectory(t *testing.T) {
	h := greeted(t)
	file(t, h.dir, ".git/config", "kept\n")
	if err := os.Symlink(".git", filepath.Join(h.dir, "docs")); err != nil {
		t.Fatal(err)
	}
	for _, path := range []string{"docs/config", "docs/hooks/pre-commit"} {
		expect := absent
		if path == "docs/config" {
			expect = hashOf("kept\n")
		}
		r, _, _ := h.ask("w", "write", map[string]any{"path": path, "data_b64": []byte("x"), "expect_hash": expect})
		if code(r) != "not_a_file" {
			t.Fatalf("%s: %q", path, code(r))
		}
	}
	kept, err := os.ReadFile(filepath.Join(h.dir, ".git/config"))
	if _, made := os.Stat(filepath.Join(h.dir, ".git/hooks")); err != nil || string(kept) != "kept\n" || made == nil {
		t.Fatalf("%q %v", kept, err)
	}
}

func TestASearchFindsLinesAndSaysWhatItLeftOut(t *testing.T) {
	h := greeted(t)
	file(t, h.dir, "a.go", "\ufeffpackage a\r\nfunc Wanda() {}\n")
	file(t, h.dir, "sub/b.txt", "wanda\nnothing\nWANDA again\n")
	file(t, h.dir, ".git/config", "wanda\n")
	file(t, h.dir, "binary", "wanda\x00")
	file(t, h.dir, "cr", "ret\r\r\nret\r\nret\r")
	file(t, h.dir, "wide", "wanda"+strings.Repeat("\u00e9", maxMatchLine)+"\n")
	if err := os.Symlink("sub/b.txt", filepath.Join(h.dir, "link")); err != nil {
		t.Fatal(err)
	}

	search := func(fields map[string]any) searchResult {
		t.Helper()
		r, _, _ := h.ask("s", "search", fields)
		return result[searchResult](t, r)
	}
	paths := func(found searchResult) []string {
		out := []string{}
		for _, one := range found.Files {
			out = append(out, one.Path)
		}
		return out
	}

	found := search(map[string]any{"pattern": "wanda", "ignore_case": true})
	if !slices.Equal(paths(found), []string{"a.go", "sub/b.txt", "wide"}) || found.Skipped != 1 || found.Truncated {
		t.Fatalf("%v %+v", paths(found), found)
	}
	sub := found.Files[1]
	if sub.Hash != hashOf("wanda\nnothing\nWANDA again\n") || sub.Total != 3 ||
		!slices.Equal(sub.Matches, []match{{Line: 1, Text: "wanda"}, {Line: 3, Text: "WANDA again"}}) {
		t.Fatalf("%+v", sub)
	}
	if wide := found.Files[2].Matches[0]; !wide.Cut || len(wide.Text) > maxMatchLine {
		t.Fatalf("%d bytes, cut %v", len(wide.Text), wide.Cut)
	}
	// A line with a "\r" of its own is not given as whole.
	if found := search(map[string]any{"pattern": "ret", "path": "cr"}); len(found.Files) != 1 ||
		!slices.Equal(found.Files[0].Matches, []match{{Line: 1, Text: "ret\r", Cut: true}, {Line: 2, Text: "ret"}, {Line: 3, Text: "ret\r", Cut: true}}) {
		t.Fatalf("%+v", found)
	}
	// The end of a line is not part of it.
	if found := search(map[string]any{"pattern": "package a$"}); !slices.Equal(paths(found), []string{"a.go"}) {
		t.Fatalf("%+v", found)
	}
	if found := search(map[string]any{"pattern": "wanda", "path": "sub"}); !slices.Equal(paths(found), []string{"sub/b.txt"}) {
		t.Fatalf("%+v", found)
	}
	if found := search(map[string]any{"pattern": "nothing", "path": "sub/b.txt"}); len(found.Files) != 1 {
		t.Fatalf("%+v", found)
	}
	if found := search(map[string]any{"pattern": "(?i)wanda", "glob": "*.txt"}); !slices.Equal(paths(found), []string{"sub/b.txt"}) {
		t.Fatalf("%+v", found)
	}
	if found := search(map[string]any{"pattern": "wanda", "glob": "sub/*"}); !slices.Equal(paths(found), []string{"sub/b.txt"}) {
		t.Fatalf("%+v", found)
	}
	// A byte order mark is not part of the first line.
	if found := search(map[string]any{"pattern": "^package"}); !slices.Equal(paths(found), []string{"a.go"}) {
		t.Fatalf("%+v", found)
	}
	found = search(map[string]any{"pattern": "(?i)wanda", "max_matches": 2})
	if !found.Truncated || len(found.Files) != 2 || len(found.Files[1].Matches) != 1 || found.Files[1].Total != 3 {
		t.Fatalf("%+v", found)
	}
	file(t, h.dir, "deep/x/y/z.md", "wanda\n")
	for glob, want := range map[string][]string{
		"**/*.md":      {"deep/x/y/z.md"},
		"deep/**":      {"deep/x/y/z.md"},
		"deep/**/*.md": {"deep/x/y/z.md"},
		"**/y/**/*.go": {},
		"**/*.txt":     {"sub/b.txt"},
	} {
		found := search(map[string]any{"pattern": "wanda", "glob": glob})
		if !slices.Equal(paths(found), want) {
			t.Errorf("%s: %v", glob, paths(found))
		}
	}
	// A file that is named is picked by the glob like any other.
	if found := search(map[string]any{"pattern": "wanda", "path": "sub/b.txt", "glob": "*.go"}); len(found.Files) != 0 {
		t.Fatalf("%+v", found)
	}
	if found := search(map[string]any{"pattern": "wanda", "path": "sub/b.txt", "glob": "*.txt"}); len(found.Files) != 1 {
		t.Fatalf("%+v", found)
	}
	// With a slash, a glob is taken from where the search starts.
	if found := search(map[string]any{"pattern": "wanda", "path": "deep", "glob": "x/**"}); !slices.Equal(paths(found), []string{"deep/x/y/z.md"}) {
		t.Fatalf("%+v", found)
	}
	for request, want := range map[*map[string]any]string{
		{"pattern": "("}:                       "bad_request",
		{"pattern": ""}:                        "bad_request",
		{"pattern": "a", "glob": "["}:          "bad_request",
		{"pattern": "a", "path": ".."}:         "outside_tree",
		{"pattern": "a", "path": "/etc"}:       "outside_tree",
		{"pattern": "a", "path": "gone"}:       "not_found",
		{"pattern": "a", "max_matches": 10000}: "bad_request",
	} {
		if r, _, _ := h.ask("bad", "search", *request); code(r) != want {
			t.Errorf("%v: %+v", *request, r)
		}
	}
}

func TestAWriteThatHappenedIsAnsweredThoughItsDirectoryIsNotSynced(t *testing.T) {
	sync := syncDir
	// Restored after the server has ended, as cleanups run last first.
	t.Cleanup(func() { syncDir = sync })
	syncDir = func(*os.File) error { return syscall.EINVAL }
	h := greeted(t)

	r, _, _ := h.ask("w", "write", map[string]any{
		"path": "a", "expect_hash": absent, "data_b64": base64.StdEncoding.EncodeToString([]byte("new")),
	})
	if written := result[writeResult](t, r); written.Hash != hashOf("new") {
		t.Fatalf("%+v", written)
	}
	if data, err := os.ReadFile(filepath.Join(h.dir, "a")); err != nil || string(data) != "new" {
		t.Fatalf("%q %v", data, err)
	}
}

func TestAReplacedFileKeepsItsModeButNoSetIDBit(t *testing.T) {
	h := greeted(t)
	file(t, h.dir, "a", "old")
	path := filepath.Join(h.dir, "a")
	kept := 0o750 | fs.ModeSticky
	if err := os.Chmod(path, kept|fs.ModeSetuid|fs.ModeSetgid); err != nil {
		t.Fatal(err)
	}
	r, _, _ := h.ask("w", "write", map[string]any{
		"path": "a", "expect_hash": hashOf("old"), "data_b64": base64.StdEncoding.EncodeToString([]byte("new")),
	})
	result[writeResult](t, r)
	if info, err := os.Stat(path); err != nil || info.Mode() != kept {
		t.Fatalf("%v %v", info.Mode(), err)
	}
}

func TestAPathThatNamesADirectoryIsNotWrittenAsAFile(t *testing.T) {
	h := greeted(t)
	for _, path := range []string{"dir/", "dir/."} {
		r, _, _ := h.ask("w", "write", map[string]any{"path": path, "expect_hash": absent, "data_b64": ""})
		if code(r) != "not_a_file" {
			t.Fatalf("%s: %+v", path, r)
		}
	}
	if _, err := os.Lstat(filepath.Join(h.dir, "dir")); !os.IsNotExist(err) {
		t.Fatalf("something was made: %v", err)
	}
	// A stat takes no limit, not even an empty one.
	if r, _, _ := h.ask("s", "stat", map[string]any{"path": ".", "limit": 0}); code(r) != "bad_request" {
		t.Fatalf("%+v", r)
	}
}

func TestAPathIsNotTakenForTheReasonItFailed(t *testing.T) {
	var logged bytes.Buffer
	output := log.Writer()
	t.Cleanup(func() { log.SetOutput(output) })
	log.SetOutput(&logged)
	h := greeted(t)

	// A link to itself, named as the refusal of a path that leaves the tree is worded.
	if err := os.Symlink("path escapes", filepath.Join(h.dir, "path escapes")); err != nil {
		t.Fatal(err)
	}
	if r, _, _ := h.ask("r", "read", map[string]any{"path": "path escapes"}); code(r) != "internal" {
		t.Fatalf("%+v", r)
	}
	if !strings.Contains(logged.String(), "path escapes") {
		t.Fatalf("the error was not logged: %q", logged.String())
	}
}

func TestAListThatIsCutGivesTheFirstNames(t *testing.T) {
	h := greeted(t)
	for i := range 200 {
		file(t, h.dir, fmt.Sprintf("f%03d", i), "")
	}
	r, _, _ := h.ask("l", "list", map[string]any{"path": ".", "limit": 3})
	listed := result[listResult](t, r)
	names := []string{}
	for _, one := range listed.Entries {
		names = append(names, one.Name)
	}
	if !slices.Equal(names, []string{"f000", "f001", "f002"}) || !listed.Truncated {
		t.Fatalf("%v %+v", names, listed)
	}
}

func TestANameThatIsNotUTF8IsLeftOutAndCounted(t *testing.T) {
	h := greeted(t)
	file(t, h.dir, "good", "wanda\n")
	file(t, h.dir, "bad\xff", "wanda\n")
	file(t, h.dir, "dir\xff/inside", "wanda\n")

	r, _, _ := h.ask("l", "list", map[string]any{"path": "."})
	if listed := result[listResult](t, r); len(listed.Entries) != 1 || listed.Entries[0].Name != "good" ||
		listed.Skipped != 2 || listed.Truncated {
		t.Fatalf("%+v", listed)
	}
	r, _, _ = h.ask("s", "search", map[string]any{"pattern": "wanda"})
	if found := result[searchResult](t, r); len(found.Files) != 1 || found.Files[0].Path != "good" || found.Skipped != 2 {
		t.Fatalf("%+v", found)
	}
}

func TestASearchOfAGitDirectoryLooksInIt(t *testing.T) {
	h := greeted(t)
	file(t, h.dir, ".git/config", "wanda\n")
	file(t, h.dir, ".git/modules/sub/.git/config", "wanda\n")
	file(t, h.dir, ".git/modules/sub/config", "wanda\n")

	r, _, _ := h.ask("s", "search", map[string]any{"pattern": "wanda", "path": ".git"})
	if found := result[searchResult](t, r); len(found.Files) != 2 || found.Files[0].Path != ".git/config" {
		t.Fatalf("%+v", found)
	}
	// A path inside ".git" is searched too.
	r, _, _ = h.ask("t", "search", map[string]any{"pattern": "wanda", "path": ".git/modules"})
	if found := result[searchResult](t, r); len(found.Files) != 1 || found.Files[0].Path != ".git/modules/sub/config" {
		t.Fatalf("%+v", found)
	}
}

func TestASearchPassesOnlySoManyEntries(t *testing.T) {
	entries := maxSearchEntries
	t.Cleanup(func() { maxSearchEntries = entries })
	// The tree's root, "a" and "b".
	maxSearchEntries = 3
	h := greeted(t)
	file(t, h.dir, "a", "wanda\n")
	file(t, h.dir, "b", "wanda\n")

	search := func(glob string) searchResult {
		t.Helper()
		r, _, _ := h.ask("s", "search", map[string]any{"pattern": "wanda", "glob": glob})
		return result[searchResult](t, r)
	}
	if found := search(""); len(found.Files) != 2 || found.Truncated {
		t.Fatalf("%+v", found)
	}
	// Files that the glob does not take count too.
	file(t, h.dir, "c", "wanda\n")
	if found := search("*.none"); len(found.Files) != 0 || !found.Truncated {
		t.Fatalf("%+v", found)
	}
}

func TestStagingFilesThatWereLeftAreSwept(t *testing.T) {
	dir := t.TempDir()
	left := ".wanda-" + strings.Repeat("0a", 12) + ".tmp"
	file(t, dir, left, "half")
	file(t, dir, "sub/"+left, "half")
	file(t, dir, ".wanda-notes.tmp", "the user's own")
	server, err := New(dir, token)
	if err != nil {
		t.Fatal(err)
	}
	defer server.Close()

	server.sweep()
	for name, stays := range map[string]bool{left: false, "sub/" + left: false, ".wanda-notes.tmp": true} {
		if _, err := os.Lstat(filepath.Join(dir, name)); (err == nil) != stays {
			t.Errorf("%s: %v", name, err)
		}
	}
}

type jobAnswer struct {
	State      string `json:"state"`
	ExitCode   int    `json:"exit_code"`
	TimedOut   bool   `json:"timed_out"`
	Killed     bool   `json:"killed"`
	EndedIt    bool   `json:"ended_it"`
	StdoutNext int64  `json:"stdout_next"`
	StdoutLost int64  `json:"stdout_lost"`
	More       bool   `json:"more"`
}

func (h *host) startJob(t *testing.T, script string, fields map[string]any) string {
	t.Helper()
	request := shell(script)
	for name, value := range fields {
		request[name] = value
	}
	r, _, _ := h.ask("start", "job_start", request)
	return result[map[string]string](t, r)["job"]
}

func (h *host) waitJob(t *testing.T, job string, fields map[string]any) (jobAnswer, string) {
	t.Helper()
	fields["job"] = job
	h.send(merged(map[string]any{"id": "wait", "op": "job_wait"}, fields))
	var out strings.Builder
	for {
		r := h.next()
		if r.Type == "final" {
			return result[jobAnswer](t, r), out.String()
		}
		out.Write(r.Data)
	}
}

func running(pid int) bool {
	stat, err := os.ReadFile("/proc/" + strconv.Itoa(pid) + "/stat")
	return err == nil && !bytes.Contains(stat, []byte(") Z "))
}

func merged(into, from map[string]any) map[string]any {
	for name, value := range from {
		into[name] = value
	}
	return into
}

func TestAJobRunsOnAfterItsStartAndIsReadInPieces(t *testing.T) {
	h := greeted(t)
	job := h.startJob(t, "echo one; while [ ! -e go ]; do sleep 0.01; done; echo two; exit 3", nil)

	// A wait that runs out leaves the job as it is.
	first, out := h.waitJob(t, job, map[string]any{"timeout_ms": 500})
	if first.State != "running" || out != "one\n" || first.StdoutNext != 4 || first.More {
		t.Fatalf("%+v %q", first, out)
	}
	file(t, h.dir, "go", "")
	second, out := h.waitJob(t, job, map[string]any{"timeout_ms": 20000, "stdout_from": first.StdoutNext})
	if second.State != "exited" || second.ExitCode != 3 || out != "two\n" || second.StdoutNext != 8 {
		t.Fatalf("%+v %q", second, out)
	}
	// The output is still there, and can be read a few bytes at a time.
	third, out := h.waitJob(t, job, map[string]any{"max_output_bytes": 5})
	// An ended job says so while there is still output to read.
	if out != "one\nt" || !third.More || third.State != "exited" || third.ExitCode != 3 || third.StdoutNext != 5 {
		t.Fatalf("%+v %q", third, out)
	}
}

func TestAJobThatRunsOutOfTimeOrIsKilledLeavesNothing(t *testing.T) {
	h := greeted(t)

	job := h.startJob(t, "sleep 100 & echo $!; wait", map[string]any{"timeout_ms": 2000})
	ended, out := h.waitJob(t, job, map[string]any{"timeout_ms": 20000})
	if ended.State != "exited" || !ended.TimedOut || ended.Killed {
		t.Fatalf("%+v", ended)
	}
	gone(t, pids(t, out)[0])

	job = h.startJob(t, "setsid sleep 100 >/dev/null 2>&1 & echo $!; exec sleep 100", nil)
	running, out := h.waitJob(t, job, map[string]any{"timeout_ms": 1000})
	if running.State != "running" {
		t.Fatalf("%+v", running)
	}
	daemon := pids(t, out)[0]
	r, _, _ := h.ask("kill", "job_kill", map[string]any{"job": job})
	if done := result[jobAnswer](t, r); !done.EndedIt || !done.Killed {
		t.Fatalf("%+v", done)
	}
	gone(t, daemon)
	r, _, _ = h.ask("again", "job_kill", map[string]any{"job": job})
	if done := result[jobAnswer](t, r); done.EndedIt {
		t.Fatalf("%+v", done)
	}
	for _, op := range []string{"job_kill", "job_wait"} {
		if r, _, _ := h.ask("unknown", op, map[string]any{"job": "job-0"}); code(r) != "not_found" {
			t.Fatalf("%+v", r)
		}
	}
}

func TestKillingAWaitLeavesTheJobAndAHostThatGoesTakesIt(t *testing.T) {
	h := greeted(t)
	job := h.startJob(t, "echo $$; exec sleep 100", nil)
	h.send(map[string]any{"id": "w", "op": "job_wait", "job": job, "timeout_ms": 100000})
	leader := pids(t, string(h.next().Data))[0]
	h.send(map[string]any{"id": "k", "op": "kill", "target": "w"})
	finals := map[string]reply{}
	for len(finals) < 2 {
		r := h.next()
		finals[r.ID] = r
	}
	if waited := result[jobAnswer](t, finals["w"]); waited.State != "running" {
		t.Fatalf("%+v", waited)
	}
	if !running(leader) {
		t.Fatal("the job ended with the wait")
	}
	h.in.Close()
	gone(t, leader)
	if err := <-h.served; err != nil {
		t.Fatal(err)
	}
	h.served <- nil
}

func TestAWaitEndsWhenAnAnswerIsFull(t *testing.T) {
	h := greeted(t)
	job := h.startJob(t, "printf abcd; exec sleep 100", nil)
	// Exactly as much as one answer holds, with nothing after it.
	waited, out := h.waitJob(t, job, map[string]any{"timeout_ms": 600000, "max_output_bytes": 4})
	if waited.State != "running" || out != "abcd" || waited.More {
		t.Fatalf("%+v %q", waited, out)
	}
	h.ask("k", "job_kill", map[string]any{"job": job})
}

func TestAJobIsItsOwnersAlone(t *testing.T) {
	h := greeted(t)
	job := h.startJob(t, "exec sleep 100", map[string]any{"owner": "mine"})
	for _, op := range []string{"job_wait", "job_kill"} {
		for _, owner := range []string{"", "another"} {
			if r, _, _ := h.ask("other", op, map[string]any{"job": job, "owner": owner}); code(r) != "not_found" {
				t.Fatalf("%s as %q: %+v", op, owner, r)
			}
		}
	}
	r, _, _ := h.ask("mine", "job_kill", map[string]any{"job": job, "owner": "mine"})
	if done := result[jobAnswer](t, r); !done.EndedIt {
		t.Fatalf("%+v", done)
	}
}

func TestOnlySoManyWaitAtOnce(t *testing.T) {
	h := greeted(t)
	job := h.startJob(t, "exec sleep 100", nil)
	// One more than there are places. Whichever of them finds none is answered at once, though it
	// asked to wait as long as the others.
	for i := range maxWaiting + 1 {
		h.send(map[string]any{"id": "w" + strconv.Itoa(i), "op": "job_wait", "job": job, "timeout_ms": 100000})
	}
	over := h.next()
	if state := result[jobAnswer](t, over); state.State != "running" {
		t.Fatalf("%+v", state)
	}
	h.send(map[string]any{"id": "k", "op": "job_kill", "job": job})
	for range maxWaiting + 1 {
		if r := h.next(); !r.OK || r.ID == over.ID {
			t.Fatalf("%+v", r)
		}
	}
}

func TestOldOutputAndOldJobsAreLetGo(t *testing.T) {
	h := greeted(t)
	job := h.startJob(t, "head -c 3000000 /dev/zero | tr '\\0' x; echo end", nil)
	var last jobAnswer
	for last.State != "exited" {
		last, _ = h.waitJob(t, job, map[string]any{"timeout_ms": 20000, "stdout_from": 3000000})
	}
	ended, out := h.waitJob(t, job, map[string]any{"max_output_bytes": maxJobOutput})
	if ended.StdoutLost != 3000004-jobBuffer || len(out) != jobBuffer || !strings.HasSuffix(out, "xend\n") {
		t.Fatalf("%+v, %d bytes", ended, len(out))
	}

	ids := []string{}
	for range maxRunningJobs {
		ids = append(ids, h.startJob(t, "exec sleep 100", nil))
	}
	if r, _, _ := h.ask("over", "job_start", shell("true")); code(r) != "busy" {
		t.Fatalf("%+v", r)
	}
	for _, id := range ids {
		h.ask("k", "job_kill", map[string]any{"job": id})
	}
	for range maxEndedJobs {
		h.waitJob(t, h.startJob(t, "true", nil), map[string]any{"timeout_ms": 20000})
	}
	if r, _, _ := h.ask("first", "job_wait", map[string]any{"job": job}); code(r) != "not_found" {
		t.Fatalf("the oldest job was kept: %+v", r)
	}
}

func TestAWriteStaysInTheDirectoryThatItOpened(t *testing.T) {
	tree := t.TempDir()
	for _, name := range []string{"docs", ".git"} {
		if err := os.Mkdir(filepath.Join(tree, name), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	server, err := New(tree, "token")
	if err != nil {
		t.Fatal(err)
	}
	defer server.Close()
	directory, failure := server.parent("docs")
	if failure != nil {
		t.Fatal(failure)
	}
	defer directory.Close()

	// What a command can do between the check of the path and the write.
	if err := os.Rename(filepath.Join(tree, "docs"), filepath.Join(tree, "moved")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(".git", filepath.Join(tree, "docs")); err != nil {
		t.Fatal(err)
	}
	staged, temporary, failure := stage(directory, []byte("x"))
	if failure != nil {
		t.Fatal(failure)
	}
	defer staged.Close()
	if _, err := os.Stat(filepath.Join(tree, "moved", temporary)); err != nil {
		t.Errorf("not written where the directory went: %v", err)
	}
	if _, failure := server.parent("docs"); failure == nil {
		t.Error("a link was followed")
	}
}
