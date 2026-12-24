// Origin: wanda

// wanda-executor runs a session's tool calls in one work tree. It speaks the executor protocol on
// its standard input and output (docs/EXECUTOR.md) and writes what went wrong to standard error. In
// a guest machine it is also the process that holds the guest up (docs/GUESTS.md).
package main

import (
	"context"
	"errors"
	"flag"
	"log"
	"os"
	"os/signal"
	"syscall"

	"github.com/swcstudiospace/forge-bot/guest/executor"
)

const tokenName = "WANDA_EXECUTOR_TOKEN"

func main() {
	log.SetFlags(0)
	log.SetPrefix("wanda-executor: ")
	root := flag.String("root", "", "the work tree")
	hold := flag.Bool("hold", false, "hold a guest up, as its first process")
	alone := flag.Bool("sole", false, "in a held guest, first end every other process")
	wipe := flag.Bool("wipe", false, "with --sole: empty the work tree and do nothing else")
	end := flag.Bool("end", false, "with --sole: end the guest")
	framed := flag.Bool("token-frame", false, "the token is the first frame, not in the environment")
	flag.Parse()

	if *hold {
		if flag.NArg() != 0 || flag.NFlag() != 1 {
			log.Fatal("usage: wanda-executor --hold")
		}
		ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
		defer stop()
		executor.Hold(ctx)
		return
	} // --hold serves no one and takes no other flag
	if (*root == "" && !*end) || flag.NArg() != 0 || ((*wipe || *end) && !*alone) || (*wipe && *end) {
		log.Fatalf("usage: %s=... wanda-executor [--sole] [--token-frame] --root DIR", tokenName)
	}
	if *alone {
		if err := executor.Sole(); err != nil {
			log.Fatal(err)
		}
	}
	if *end {
		if err := executor.End(); err != nil {
			log.Fatal(err)
		}
		return
	}
	if *wipe {
		if err := executor.Wipe(*root); err != nil {
			log.Fatal(err)
		}
		return
	}

	token := os.Getenv(tokenName)
	if *framed {
		var err error
		if token, err = executor.ReadToken(os.Stdin); err != nil {
			log.Fatal(err)
		}
	}
	if token == "" {
		log.Fatal("no token")
	}
	if err := errors.Join(os.Unsetenv(tokenName), os.Setenv("PATH", executor.DefaultPath)); err != nil {
		log.Fatal(err)
	}

	// Caught, not ignored: a write to a host that is gone fails instead of ending the process before
	// its commands are killed, and the commands get the signal's default back.
	signal.Notify(make(chan os.Signal, 1), syscall.SIGPIPE)
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM, syscall.SIGHUP)
	defer stop()
	// The first signal ends the server. Letting go of them then means that a second one ends the
	// process, should ending take too long.
	context.AfterFunc(ctx, stop)

	server, err := executor.New(*root, token)
	if err != nil {
		log.Fatal(err)
	}
	defer server.Close()

	if err := server.Serve(ctx, os.Stdin, os.Stdout); err != nil && !errors.Is(err, context.Canceled) {
		log.Print(err)
		os.Exit(1)
	}
}
