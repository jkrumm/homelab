// waitfor holds a container's program back until the Docker socket proxy answers, then execs it.
// docker_stats connects once when the collector starts and ends the process if that fails, so a host
// boot that starts host-probe before the proxy listens costs a restart. Usage:
//
//	waitfor <ping-url> -- <program> [args...]
package main

import (
	"errors"
	"log"
	"net/http"
	"os"
	"os/exec"
	"syscall"
	"time"
)

const pollInterval = 2 * time.Second

func main() {
	pingURL, argv, err := parseArgs(os.Args[1:])
	if err != nil {
		log.Fatalf("waitfor: %v", err)
	}
	waitUntilReady(&http.Client{Timeout: 2 * time.Second}, pingURL, pollInterval)
	path, err := exec.LookPath(argv[0])
	if err != nil {
		log.Fatalf("waitfor: %v", err)
	}
	err = syscall.Exec(path, argv, os.Environ())
	log.Fatalf("waitfor: exec %s: %v", path, err)
}

func parseArgs(args []string) (string, []string, error) {
	if len(args) < 3 || args[1] != "--" {
		return "", nil, errors.New("usage: waitfor <ping-url> -- <program> [args...]")
	}
	return args[0], args[2:], nil
}

func ready(client *http.Client, url string) bool {
	resp, err := client.Get(url)
	if err != nil {
		return false
	}
	defer resp.Body.Close()
	return resp.StatusCode == http.StatusOK
}

func waitUntilReady(client *http.Client, url string, interval time.Duration) {
	if ready(client, url) {
		return
	}
	log.Printf("waitfor: %s not answering, holding the collector back", url)
	start := time.Now()
	for !ready(client, url) {
		time.Sleep(interval)
	}
	log.Printf("waitfor: %s answering after %s", url, time.Since(start).Round(time.Second))
}
