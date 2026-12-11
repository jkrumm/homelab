package main

import (
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"
)

func TestParseArgs(t *testing.T) {
	pingURL, argv, err := parseArgs([]string{"http://proxy:2375/_ping", "--", "/host-agent", "--config=x"})
	if err != nil {
		t.Fatal(err)
	}
	if pingURL != "http://proxy:2375/_ping" || len(argv) != 2 || argv[0] != "/host-agent" || argv[1] != "--config=x" {
		t.Fatalf("parsed %q %q", pingURL, argv)
	}
	for _, args := range [][]string{{}, {"u"}, {"u", "/host-agent"}, {"u", "--"}, {"u", "x", "/host-agent"}} {
		if _, _, err := parseArgs(args); err == nil {
			t.Fatalf("parseArgs(%q) accepted a bad command line", args)
		}
	}
}

func TestReadyOnlyOnOK(t *testing.T) {
	client := &http.Client{Timeout: time.Second}
	down := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusServiceUnavailable)
	}))
	defer down.Close()
	if ready(client, down.URL+"/_ping") {
		t.Fatal("503 counted as ready")
	}
	if ready(client, "http://127.0.0.1:1/_ping") {
		t.Fatal("unreachable endpoint counted as ready")
	}
}

func TestWaitUntilReadyReturnsWhenAnswering(t *testing.T) {
	var pings atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if pings.Add(1) < 3 {
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
		w.WriteHeader(http.StatusOK)
	}))
	defer srv.Close()
	waitUntilReady(&http.Client{Timeout: time.Second}, srv.URL+"/_ping", time.Millisecond)
	if got := pings.Load(); got != 3 {
		t.Fatalf("pings = %d, want 3 (returns on the first 200)", got)
	}
}
