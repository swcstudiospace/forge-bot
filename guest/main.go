// Origin: forge

// forge-executor runs a session's tool calls in one work tree. It speaks the executor protocol on
// its standard input and output (docs/EXECUTOR.md) and writes what went wrong to standard error.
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

const tokenName = "FORGE_EXECUTOR_TOKEN"

func main() {
	log.SetFlags(0)
	log.SetPrefix("forge-executor: ")
	root := flag.String("root", "", "the work tree")
	flag.Parse()
	token := os.Getenv(tokenName)
	if *root == "" || token == "" || flag.NArg() != 0 {
		log.Fatalf("usage: %s=... forge-executor --root DIR", tokenName)
	}
	if err := errors.Join(os.Unsetenv(tokenName), os.Setenv("PATH", executor.DefaultPath)); err != nil {
		log.Fatal(err)
	}

	// Caught, not ignored: a write to a host that is gone fails instead of ending the process before
	// its commands are killed, and the commands get the signal's default back.
	signal.Notify(make(chan os.Signal, 1), syscall.SIGPIPE)
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM, syscall.SIGHUP)
	defer stop()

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
