package main

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestRootReturnsServiceIdentity(t *testing.T) {
	srv := newServer(config{version: "1.2.3", serviceName: "checkout-api"})

	rec := httptest.NewRecorder()
	srv.handler().ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/", nil))

	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200", rec.Code)
	}

	var body map[string]string
	if err := json.NewDecoder(rec.Body).Decode(&body); err != nil {
		t.Fatalf("decoding body: %v", err)
	}
	if body["version"] != "1.2.3" {
		t.Errorf("version = %q, want 1.2.3", body["version"])
	}
}

// Liveness must NOT fail during drain. A liveness probe that goes red on SIGTERM makes
// the kubelet kill the pod mid-drain, which is the opposite of a graceful shutdown.
func TestLivenessStaysHealthyDuringDrain(t *testing.T) {
	srv := newServer(config{})
	srv.beginDraining()

	rec := httptest.NewRecorder()
	srv.handler().ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/healthz", nil))

	if rec.Code != http.StatusOK {
		t.Errorf("liveness during drain = %d, want 200", rec.Code)
	}
}

// Readiness is what removes the pod from the Service endpoints, so it must flip.
func TestReadinessFailsOnceDraining(t *testing.T) {
	srv := newServer(config{})

	rec := httptest.NewRecorder()
	srv.handler().ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/readyz", nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("readiness before drain = %d, want 200", rec.Code)
	}

	srv.beginDraining()

	rec = httptest.NewRecorder()
	srv.handler().ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/readyz", nil))
	if rec.Code != http.StatusServiceUnavailable {
		t.Errorf("readiness during drain = %d, want 503", rec.Code)
	}
}

func TestCheckoutFailsWhenAskedTo(t *testing.T) {
	srv := newServer(config{chaosHooks: true})

	rec := httptest.NewRecorder()
	srv.handler().ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/api/checkout?fail=true", nil))

	if rec.Code != http.StatusInternalServerError {
		t.Errorf("status = %d, want 500", rec.Code)
	}
}

// The fault injection hooks ship in the production image, so an unauthenticated caller
// could turn any pod into a 500 generator. Off by default is the whole point.
func TestChaosHooksAreInertByDefault(t *testing.T) {
	srv := newServer(config{})

	rec := httptest.NewRecorder()
	srv.handler().ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/api/checkout?fail=true", nil))
	if rec.Code != http.StatusOK {
		t.Errorf("fail=true without CHAOS_HOOKS = %d, want 200", rec.Code)
	}

	start := time.Now()
	rec = httptest.NewRecorder()
	srv.handler().ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/api/checkout?delay=800", nil))
	if elapsed := time.Since(start); elapsed > 300*time.Millisecond {
		t.Errorf("delay=800 without CHAOS_HOOKS slept %v, want no sleep", elapsed)
	}
}

func TestChaosHooksDelayAppliesWhenEnabled(t *testing.T) {
	srv := newServer(config{chaosHooks: true})

	start := time.Now()
	rec := httptest.NewRecorder()
	srv.handler().ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/api/checkout?delay=120", nil))

	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200", rec.Code)
	}
	if elapsed := time.Since(start); elapsed < 120*time.Millisecond {
		t.Errorf("delay=120 slept %v, want at least 120ms", elapsed)
	}
}

func TestChaosHooksFlagParsing(t *testing.T) {
	for _, on := range []string{"on", "true", "1", "ON"} {
		t.Setenv("CHAOS_HOOKS", on)
		if !envFlag("CHAOS_HOOKS") {
			t.Errorf("envFlag(%q) = false, want true", on)
		}
	}
	for _, off := range []string{"", "off", "false", "0", "maybe"} {
		t.Setenv("CHAOS_HOOKS", off)
		if envFlag("CHAOS_HOOKS") {
			t.Errorf("envFlag(%q) = true, want false", off)
		}
	}
}

func TestMetricsAreExposedInPrometheusFormat(t *testing.T) {
	srv := newServer(config{})

	// Generate one request so the counter has a sample to expose.
	srv.handler().ServeHTTP(httptest.NewRecorder(), httptest.NewRequest(http.MethodGet, "/", nil))

	rec := httptest.NewRecorder()
	srv.handler().ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/metrics", nil))

	body, _ := io.ReadAll(rec.Body)
	for _, want := range []string{"http_requests_total", "http_request_duration_seconds"} {
		if !strings.Contains(string(body), want) {
			t.Errorf("metrics output missing %q", want)
		}
	}
}

// ADR-0006 sets a hard cardinality budget and bans unbounded label values. An unmatched
// path must collapse to a single "other" label rather than becoming its own series.
// Otherwise a crawler hitting random URLs creates unbounded series and takes Prometheus
// down. This test is the enforcement.
func TestUnknownPathsDoNotCreateUnboundedSeries(t *testing.T) {
	srv := newServer(config{})

	for _, p := range []string{"/wp-admin", "/../../etc/passwd", "/random-" + strings.Repeat("x", 200)} {
		srv.handler().ServeHTTP(httptest.NewRecorder(), httptest.NewRequest(http.MethodGet, p, nil))
	}

	rec := httptest.NewRecorder()
	srv.handler().ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/metrics", nil))
	body, _ := io.ReadAll(rec.Body)

	if strings.Contains(string(body), "wp-admin") {
		t.Error("raw request path leaked into a metric label; that is an unbounded cardinality source")
	}
	if !strings.Contains(string(body), `route="other"`) {
		t.Error(`expected unmatched paths to collapse to route="other"`)
	}
}

func TestRouteLabelUsesTemplateNotRawPath(t *testing.T) {
	if got := routeLabel("/api/checkout"); got != "/api/checkout" {
		t.Errorf("routeLabel(/api/checkout) = %q", got)
	}
	if got := routeLabel("/healthz"); got != "/healthz" {
		t.Errorf("routeLabel(/healthz) = %q", got)
	}
	if got := routeLabel("/anything-else"); got != "other" {
		t.Errorf("routeLabel(/anything-else) = %q, want other", got)
	}
}
