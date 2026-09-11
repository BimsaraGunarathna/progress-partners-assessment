// checkout-api, the sample application for Task 2.
//
// The assessment's sample app was not supplied. The hiring manager confirmed any
// relevant application is acceptable. It is deliberately small, because the thing being
// graded is the container and its behaviour under an orchestrator, not the business
// logic. What it does carry is everything Kubernetes actually needs from a workload:
// separate liveness and readiness, a metrics endpoint, and a shutdown sequence that
// drains before it exits.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promhttp"
)

type config struct {
	addr            string
	version         string
	serviceName     string
	drainDelay      time.Duration
	shutdownTimeout time.Duration
	chaosHooks      bool
}

type server struct {
	cfg      config
	draining atomic.Bool
	registry *prometheus.Registry

	requests *prometheus.CounterVec
	duration *prometheus.HistogramVec
}

func newServer(cfg config) *server {
	if cfg.serviceName == "" {
		cfg.serviceName = "checkout-api"
	}
	if cfg.version == "" {
		cfg.version = "dev"
	}

	s := &server{cfg: cfg, registry: prometheus.NewRegistry()}

	s.requests = prometheus.NewCounterVec(
		prometheus.CounterOpts{
			Name: "http_requests_total",
			Help: "Total HTTP requests by route and status class.",
		},
		// Labels are bounded by construction: route comes from routeLabel, status is a
		// class rather than a code. See ADR-0006's cardinality budget.
		[]string{"method", "route", "status"},
	)

	s.duration = prometheus.NewHistogramVec(
		prometheus.HistogramOpts{
			Name: "http_request_duration_seconds",
			Help: "HTTP request latency.",
			// Buckets straddle the 200ms p99 objective in ADR-0006. A histogram whose
			// buckets miss the SLO threshold cannot answer whether the SLO was met.
			Buckets: []float64{0.005, 0.01, 0.025, 0.05, 0.1, 0.2, 0.5, 1, 2.5},
		},
		[]string{"route"},
	)

	s.registry.MustRegister(s.requests, s.duration)
	return s
}

// routeLabel maps a request path to a bounded set of label values.
//
// This is the single most important line of observability code in the service. Using
// r.URL.Path directly would make the label set unbounded. Every 404 from a vulnerability
// scanner would mint a new time series, and Prometheus would fall over during exactly the
// incident you added the metric to diagnose.
func routeLabel(path string) string {
	switch path {
	case "/", "/healthz", "/readyz", "/api/checkout", "/metrics":
		return path
	default:
		return "other"
	}
}

func statusClass(code int) string {
	return strconv.Itoa(code/100) + "xx"
}

func (s *server) handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/", s.handleRoot)
	mux.HandleFunc("/healthz", s.handleLive)
	mux.HandleFunc("/readyz", s.handleReady)
	mux.HandleFunc("/api/checkout", s.handleCheckout)
	mux.Handle("/metrics", promhttp.HandlerFor(s.registry, promhttp.HandlerOpts{}))

	return s.instrument(mux)
}

func (s *server) instrument(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		rec := &statusRecorder{ResponseWriter: w, status: http.StatusOK}

		next.ServeHTTP(rec, r)

		route := routeLabel(r.URL.Path)
		s.requests.WithLabelValues(r.Method, route, statusClass(rec.status)).Inc()
		s.duration.WithLabelValues(route).Observe(time.Since(start).Seconds())
	})
}

type statusRecorder struct {
	http.ResponseWriter
	status int
}

func (r *statusRecorder) WriteHeader(code int) {
	r.status = code
	r.ResponseWriter.WriteHeader(code)
}

func (s *server) handleRoot(w http.ResponseWriter, r *http.Request) {
	host, _ := os.Hostname()
	writeJSON(w, http.StatusOK, map[string]string{
		"service": s.cfg.serviceName,
		"version": s.cfg.version,
		"pod":     host,
	})
}

// Liveness answers "is this process wedged?" and nothing more. It deliberately ignores
// draining state and every downstream dependency: a liveness probe that fails because
// the database is down turns a database outage into a cluster-wide restart loop.
func (s *server) handleLive(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, map[string]string{"status": "alive"})
}

// Readiness answers "should traffic come here right now?" Flipping this to 503 is what
// removes the pod from the Service endpoints during a drain.
func (s *server) handleReady(w http.ResponseWriter, r *http.Request) {
	if s.draining.Load() {
		writeJSON(w, http.StatusServiceUnavailable, map[string]string{"status": "draining"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"status": "ready"})
}

// handleCheckout stands in for real work. The fail and delay parameters exist so the
// alerting rules in Task 4 can be demonstrated firing against a real signal rather than
// described in prose.
//
// They are gated behind CHAOS_HOOKS because they take no credential: left on, anyone who
// can reach the Service can drive the error ratio to 100% or hold connections open until
// the pod runs out of them. A drill turns them on for the pods it is drilling and turns
// them off again. Production runs without them.
func (s *server) handleCheckout(w http.ResponseWriter, r *http.Request) {
	if s.cfg.chaosHooks {
		if d := r.URL.Query().Get("delay"); d != "" {
			if ms, err := strconv.Atoi(d); err == nil && ms > 0 && ms <= 10000 {
				time.Sleep(time.Duration(ms) * time.Millisecond)
			}
		}

		if r.URL.Query().Get("fail") == "true" {
			writeJSON(w, http.StatusInternalServerError, map[string]string{"error": "checkout failed"})
			return
		}
	}

	writeJSON(w, http.StatusOK, map[string]string{
		"status":  "confirmed",
		"orderId": strconv.FormatInt(time.Now().UnixNano(), 36),
	})
}

func writeJSON(w http.ResponseWriter, code int, body any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(body)
}

func (s *server) beginDraining() { s.draining.Store(true) }

func main() {
	cfg := config{
		addr:            envOr("ADDR", ":8080"),
		version:         envOr("VERSION", "dev"),
		serviceName:     envOr("SERVICE_NAME", "checkout-api"),
		drainDelay:      envDuration("DRAIN_DELAY", 5*time.Second),
		shutdownTimeout: envDuration("SHUTDOWN_TIMEOUT", 25*time.Second),
		chaosHooks:      envFlag("CHAOS_HOOKS"),
	}

	log := slog.New(slog.NewJSONHandler(os.Stdout, nil))
	srv := newServer(cfg)

	if cfg.chaosHooks {
		// Loud on purpose. If this line shows up in a production pod's logs, someone left
		// a drill switched on.
		log.Warn("fault injection hooks enabled on /api/checkout", "env", "CHAOS_HOOKS")
	}

	httpServer := &http.Server{
		Addr:              cfg.addr,
		Handler:           srv.handler(),
		ReadHeaderTimeout: 5 * time.Second, // slowloris
	}

	// SIGTERM is what Kubernetes sends. It reaches this process only because the image
	// uses exec-form ENTRYPOINT. Under shell form, PID 1 is /bin/sh and the signal is
	// swallowed, so every pod would die on the 30s kill timeout instead of draining.
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()

	go func() {
		log.Info("listening", "addr", cfg.addr, "version", cfg.version)
		if err := httpServer.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			log.Error("server failed", "error", err)
			os.Exit(1)
		}
	}()

	<-ctx.Done()

	// The drain sequence, in this order for a reason:
	//
	//  1. Fail readiness, so the endpoint controller starts removing this pod.
	//  2. KEEP SERVING for drainDelay. Endpoint removal is eventually consistent across
	//     kube-proxy on every node. Traffic keeps arriving for a second or two after the
	//     pod is marked unready. Exiting immediately here is the most common cause of
	//     502s during a rolling deploy.
	//  3. Only then stop accepting new connections and wait for in-flight requests.
	log.Info("SIGTERM received, draining", "drain_delay", cfg.drainDelay)
	srv.beginDraining()
	time.Sleep(cfg.drainDelay)

	shutdownCtx, cancel := context.WithTimeout(context.Background(), cfg.shutdownTimeout)
	defer cancel()

	if err := httpServer.Shutdown(shutdownCtx); err != nil {
		log.Error("graceful shutdown timed out", "error", err)
		os.Exit(1)
	}
	log.Info("shutdown complete")
}

func envOr(key, fallback string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return fallback
}

// envFlag reads an opt-in switch. Anything other than an explicit yes is off, so a typo
// in a manifest fails closed rather than quietly enabling the thing.
func envFlag(key string) bool {
	switch strings.ToLower(os.Getenv(key)) {
	case "1", "true", "on", "yes":
		return true
	default:
		return false
	}
}

func envDuration(key string, fallback time.Duration) time.Duration {
	if v := os.Getenv(key); v != "" {
		if d, err := time.ParseDuration(v); err == nil {
			return d
		}
	}
	return fallback
}
