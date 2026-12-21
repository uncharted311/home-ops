package challengecookiedomain

import (
	"bufio"
	"context"
	"net"
	"net/http"
	"strings"
)

// Config holds the plugin configuration.
type Config struct {
	Domain       string `json:"domain,omitempty"`
	CookiePrefix string `json:"cookiePrefix,omitempty"`
}

// CreateConfig creates the default plugin configuration.
func CreateConfig() *Config {
	return &Config{
		CookiePrefix: "__crowdsec_challenge=",
	}
}

type middleware struct {
	next         http.Handler
	name         string
	domain       string
	cookiePrefix string
}

// New creates a new challengecookiedomain middleware instance.
func New(_ context.Context, next http.Handler, config *Config, name string) (http.Handler, error) {
	prefix := config.CookiePrefix
	if prefix == "" {
		prefix = "__crowdsec_challenge="
	}
	return &middleware{
		next:         next,
		name:         name,
		domain:       strings.TrimSpace(config.Domain),
		cookiePrefix: prefix,
	}, nil
}

func (m *middleware) ServeHTTP(rw http.ResponseWriter, req *http.Request) {
	if m.domain == "" {
		m.next.ServeHTTP(rw, req)
		return
	}

	wrapped := &responseWriter{
		ResponseWriter: rw,
		domain:         m.domain,
		cookiePrefix:   m.cookiePrefix,
	}
	m.next.ServeHTTP(wrapped, req)
}

type responseWriter struct {
	http.ResponseWriter
	domain       string
	cookiePrefix string
	wroteHeader  bool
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
		w.rewriteSetCookies()
		w.wroteHeader = true
	}
	w.ResponseWriter.WriteHeader(statusCode)
}

func (w *responseWriter) Write(b []byte) (int, error) {
	if !w.wroteHeader {
		w.rewriteSetCookies()
		w.wroteHeader = true
	}
	return w.ResponseWriter.Write(b)
}

func (w *responseWriter) rewriteSetCookies() {
	cookies := w.ResponseWriter.Header()["Set-Cookie"]
	if len(cookies) == 0 {
		return
	}

	updated := make([]string, 0, len(cookies))
	changed := false
	for _, c := range cookies {
		if strings.HasPrefix(c, w.cookiePrefix) {
			if !hasCookieAttr(c, "domain") {
				c += "; Domain=" + w.domain
				changed = true
			}
			if !hasCookieAttr(c, "secure") {
				c += "; Secure"
				changed = true
			}
		}
		updated = append(updated, c)
	}

	if !changed {
		return
	}

	w.ResponseWriter.Header().Del("Set-Cookie")
	for _, c := range updated {
		w.ResponseWriter.Header().Add("Set-Cookie", c)
	}
}

func hasCookieAttr(cookie, attr string) bool {
	parts := strings.Split(cookie, ";")
	if len(parts) <= 1 {
		return false
	}
	target := strings.ToLower(attr)
	prefix := target + "="
	for _, part := range parts[1:] {
		seg := strings.ToLower(strings.TrimSpace(part))
		if seg == target || strings.HasPrefix(seg, prefix) {
			return true
		}
	}
	return false
}
