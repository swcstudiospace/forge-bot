// Origin: wanda

package executor

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"testing"
)

func server(t *testing.T) *Server {
	t.Helper()
	s, err := New(t.TempDir(), token)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { s.Close() })
	return s
}

func TestWhatAnEndedCommandLeftInItsGroupOrSessionIsKilled(t *testing.T) {
	h := greeted(t)
	r, stdout, _ := h.ask("1", "exec", shell(
		"sleep 100 >/dev/null 2>&1 & echo $!; setsid sleep 100 >/dev/null 2>&1 & echo $!"))
	if ran := result[execResult](t, r); ran.ExitCode != 0 || ran.TimedOut || ran.Killed {
		t.Fatalf("%+v", ran)
	}
	left := pids(t, stdout)
	if len(left) != 2 {
		t.Fatalf("%q", stdout)
	}
	for _, pid := range left {
		gone(t, pid)
	}
}

func TestNothingIsKilledOnceACommandIsReaped(t *testing.T) {
	prepared, failure := server(t).prepare(context.Background(), []string{"/bin/sh", "-c", ":"}, "", nil)
	if failure != nil {
		t.Fatal(failure)
	}
	defer prepared.release()
	if err := prepared.start(); err != nil {
		t.Fatal(err)
	}
	if _, failure := prepared.wait(context.Background()); failure != nil {
		t.Fatal(failure)
	}

	// Stands for a process that the leader's number, or the mark, would still find.
	other := exec.Command("/bin/sh", "-c", "read line")
	other.Env = []string{prepared.mark}
	input, err := other.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := other.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() {
		input.Close()
		_ = other.Wait()
	}()

	// A context that ends between the reaping and the end of Wait calls this.
	if err := prepared.command.Cancel(); !errors.Is(err, os.ErrProcessDone) {
		t.Fatalf("something was signalled: %v", err)
	}
}

func TestTheKernelsForkCountIsRead(t *testing.T) {
	before, ok := forkCount()
	if !ok {
		t.Skip("this kernel does not say how many forks it has made")
	}
	if err := exec.Command("/bin/sh", "-c", ":").Run(); err != nil {
		t.Fatal(err)
	}
	if after, ok := forkCount(); !ok || after <= before {
		t.Fatalf("%d then %d", before, after)
	}
}

func TestOutputThatCannotBeSentStopsTheCopy(t *testing.T) {
	host, answers := io.Pipe()
	host.Close()
	to := &outputs{id: "1", out: &frameWriter{w: answers, onError: func() {}}}
	output := &stream{to: to, name: "stdout", remaining: maxOutput}

	source := io.LimitReader(strings.NewReader(strings.Repeat("x", 4*chunkSize)), 4*chunkSize)
	if _, err := io.Copy(output, source); !errors.Is(err, io.ErrClosedPipe) {
		t.Fatalf("the copy went on: %v", err)
	}
}

func TestAJobThatEndsBeforeItStartsWasKilledAndDidNotFail(t *testing.T) {
	s := server(t)
	ending, end := context.WithCancel(context.Background())
	end()
	s.serving = ending
	frame, err := json.Marshal(map[string]any{"id": "1", "op": "job_start", "argv": []string{"/bin/sh", "-c", ":"}})
	if err != nil {
		t.Fatal(err)
	}
	if _, failure := s.jobStart(context.Background(), frame); failure == nil || failure.Code != "killed" {
		t.Fatalf("%v", failure)
	}
}

func TestAJobThatNobodyWatchesMakesNoChannelAndAWatcherIsWoken(t *testing.T) {
	quiet := &job{}
	out := jobStream{quiet, &quiet.stdout}
	if _, err := out.Write([]byte("a")); err != nil || quiet.changed != nil {
		t.Fatalf("a channel for nobody: %v", err)
	}
	changed := quiet.watch()
	if _, err := out.Write([]byte("b")); err != nil {
		t.Fatal(err)
	}
	select {
	case <-changed:
	default:
		t.Fatal("the watcher was not woken")
	}
}

func TestOnlySoManyJobsRunAndAreRemembered(t *testing.T) {
	js := &jobs{byID: map[string]*job{}}
	started := func() *opError { return nil }
	for i := range maxRunningJobs {
		if failure := js.add(strconv.Itoa(i), &job{}, started); failure != nil {
			t.Fatal(failure)
		}
	}
	over := func() *opError {
		t.Error("a job past the limit was started")
		return nil
	}
	if failure := js.add("over", &job{}, over); failure == nil || failure.Code != "busy" {
		t.Fatalf("%v", failure)
	}

	for i := range maxRunningJobs {
		js.end(strconv.Itoa(i))
	}
	const all = maxEndedJobs + 8
	for i := maxRunningJobs; i < all; i++ {
		if failure := js.add(strconv.Itoa(i), &job{}, started); failure != nil {
			t.Fatal(failure)
		}
		js.end(strconv.Itoa(i))
	}
	if len(js.ended) != maxEndedJobs || len(js.byID) != maxEndedJobs {
		t.Fatalf("%d ended and %d held", len(js.ended), len(js.byID))
	}
	if _, failure := js.find(strconv.Itoa(all-maxEndedJobs-1), ""); failure == nil {
		t.Fatal("the job that ended longest ago is still there")
	}
	if _, failure := js.find(strconv.Itoa(all-maxEndedJobs), ""); failure != nil {
		t.Fatal(failure)
	}
}

func TestOneWriteLargerThanTheRingKeepsItsEnd(t *testing.T) {
	written := make([]byte, jobBuffer+10)
	for i := range written {
		written[i] = byte(i % 251)
	}
	var kept ring
	kept.write(written)
	if kept.base != 10 || kept.end() != int64(len(written)) || !bytes.Equal(kept.data, written[10:]) {
		t.Fatalf("base %d, end %d, %d bytes", kept.base, kept.end(), len(kept.data))
	}
	data, from, lost := kept.after(0, 4)
	if from != 10 || lost != 10 || !bytes.Equal(data, written[10:14]) {
		t.Fatalf("from %d, lost %d, %v", from, lost, data)
	}
}
