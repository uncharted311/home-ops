package hostresponseheaders

import (
	"bufio"
	"context"
	"net"
	"net/http"
	"strings"
)

// Config holds the plugin configuration.
type Config struct {
	Hosts   []string          `json:"hosts,omitempty"`
	Headers map[string]string `json:"headers,omitempty"`
}

// CreateConfig creates the default plugin configuration.
func CreateConfig() *Config {
	return &Config{}
}

type middleware struct {
	next    http.Handler
	name    string
	hosts   map[string]struct{}
	headers map[string]string
}

// New creates a new hostresponseheaders middleware instance.
func New(_ context.Context, next http.Handler, config *Config, name string) (http.Handler, error) {
	hosts := make(map[string]struct{}, len(config.Hosts))
	for _, h := range config.Hosts {
		norm := normalizeHost(h)
		if norm != "" {
			hosts[norm] = struct{}{}
		}
	}

	headers := make(map[string]string, len(config.Headers))
	for k, v := range config.Headers {
		key := strings.TrimSpace(k)
		if key != "" {
			headers[key] = v
		}
	}

	return &middleware{
		next:    next,
		name:    name,
		hosts:   hosts,
		headers: headers,
	}, nil
}

func (m *middleware) ServeHTTP(rw http.ResponseWriter, req *http.Request) {
	if len(m.hosts) == 0 || len(m.headers) == 0 {
		m.next.ServeHTTP(rw, req)
		return
	}

	if _, ok := m.hosts[normalizeHost(req.Host)]; !ok {
		m.next.ServeHTTP(rw, req)
		return
	}

	wrapped := &responseWriter{
		ResponseWriter: rw,
		headers:        m.headers,
	}
	m.next.ServeHTTP(wrapped, req)
}

func normalizeHost(hostport string) string {
	host := strings.ToLower(strings.TrimSpace(hostport))
	if host == "" {
		return ""
	}
	if h, _, err := net.SplitHostPort(host); err == nil {
		return h
	}
	return host
}

type responseWriter struct {
	http.ResponseWriter
	headers     map[string]string
	wroteHeader bool
}

func (w *responseWriter) Unwrap() http.ResponseWriter {
	return w.ResponseWriter
}

func (w *responseWriter) Hijack() (net.Conn, *bufio.ReadWriter, error) {
	if hijacker, ok := w.ResponseWriter.(http.Hijacker); ok {
		return hijacker.Hijack()
	}
	return nil, nil, http.ErrNotSupported
}

func (w *responseWriter) Flush() {
	if flusher, ok := w.ResponseWriter.(http.Flusher); ok {
		flusher.Flush()
	}
}

func (w *responseWriter) WriteHeader(statusCode int) {
	if !w.wroteHeader {
		w.applyHeaders()
		w.wroteHeader = true
	}
	w.ResponseWriter.WriteHeader(statusCode)
}

func (w *responseWriter) Write(b []byte) (int, error) {
	if !w.wroteHeader {
		w.applyHeaders()
		w.wroteHeader = true
	}
	return w.ResponseWriter.Write(b)
}

func (w *responseWriter) applyHeaders() {
	hdr := w.ResponseWriter.Header()
	for k, v := range w.headers {
		if v == "" {
			hdr.Del(k)
			continue
		}
		hdr.Set(k, v)
	}
}
