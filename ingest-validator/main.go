// prism-hardened: ingress-key validator.
//
// A minimal HTTP service that nginx-rtmp-module's on_publish hook calls on
// every RTMP publish attempt. The module forwards the publish event with the
// publisher's stream key ("name") and the connection type ("type"); this
// service compares "name" against INGEST_KEY and answers:
//
//	200 OK  -> nginx accepts the publish
//	403     -> nginx rejects the publish
//
// Wire format sent by the module (default GET):
//
//	GET /validate?&call=publish&name=<urlencoded key>&type=live HTTP/1.0
//
// Security properties:
//   - Listens on 127.0.0.1 only: unreachable from outside the container.
//   - Constant-time comparison of the submitted key against INGEST_KEY.
//   - Fail-closed: anything that is not an exact match is rejected.
//   - Stdlib-only, statically linked (CGO_ENABLED=0): tiny attack surface.
package main

import (
	"crypto/subtle"
	"log"
	"net"
	"net/http"
	"os"
	"strconv"
	"time"
)

// expectedKey is set once at startup from the INGEST_KEY environment
// variable; handleValidate compares submitted keys against it.
var expectedKey []byte

func main() {
	expectedKey = []byte(os.Getenv("INGEST_KEY"))
	if len(expectedKey) == 0 {
		log.Fatal("INGEST_KEY is empty - refusing to start")
	}

	port := os.Getenv("INGEST_VALIDATOR_PORT")
	if port == "" {
		port = "8082"
	}
	if _, err := strconv.Atoi(port); err != nil {
		log.Fatalf("INGEST_VALIDATOR_PORT is not a number: %q", port)
	}
	addr := "127.0.0.1:" + port

	ln, err := net.Listen("tcp", addr)
	if err != nil {
		log.Fatalf("listen %s: %v", addr, err)
	}
	log.Printf("ingest-validator listening on %s (localhost only)", addr)

	srv := &http.Server{
		Handler:           http.HandlerFunc(handleValidate),
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       5 * time.Second,
		WriteTimeout:      5 * time.Second,
	}
	if err := srv.Serve(ln); err != nil {
		log.Fatalf("serve: %v", err)
	}
}

func handleValidate(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path != "/validate" {
		http.NotFound(w, r)
		return
	}

	// ParseForm covers both the URL query string (GET) and a urlencoded
	// request body (POST), so either module method works.
	if err := r.ParseForm(); err != nil {
		log.Printf("publish check: malformed request -> DENY")
		http.Error(w, "malformed request", http.StatusForbidden)
		return
	}

	name := r.Form.Get("name")
	if name == "" {
		log.Printf("publish check: no stream name -> DENY")
		http.Error(w, "missing stream name", http.StatusForbidden)
		return
	}

	if subtle.ConstantTimeCompare([]byte(name), expectedKey) == 1 {
		// Never log the key itself on success.
		log.Printf("publish check: key matches -> ACCEPT")
		w.WriteHeader(http.StatusOK)
		return
	}

	// Log denied attempts (truncated) to aid debugging; container logs stay
	// on the host only.
	shown := name
	if len(shown) > 128 {
		shown = shown[:128] + "..."
	}
	log.Printf("publish check: key mismatch -> DENY (name=%q)", shown)
	http.Error(w, "invalid stream key", http.StatusForbidden)
}
