// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

package main

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"errors"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path"
	"strconv"
	"strings"
	"sync"
	"time"

	"golang.org/x/net/webdav"
)

type folderServer struct {
	fs       shareFS
	token    string
	listener net.Listener
	http     *http.Server
	dav      *webdav.Handler
	requests sync.RWMutex
	stopped  bool
	clipboard         sync.RWMutex
	clipboardVersion  uint64
	clipboardText     string
}

const maxClipboardBytes = 4 << 20

// setClipboard stores the latest iPad pasteboard text for the guest helper.
func (s *folderServer) setClipboard(text string) bool {
	if len(text) > maxClipboardBytes {
		return false
	}
	s.clipboard.Lock()
	s.clipboardText = text
	s.clipboardVersion++
	s.clipboard.Unlock()
	return true
}

// serveClipboard answers the guest clipboard sync endpoint, authenticated by
// the session token in the same path prefix as the WebDAV share.
func (s *folderServer) serveClipboard(w http.ResponseWriter, r *http.Request) bool {
	if r.URL.EscapedPath() != "/"+s.token+"/.crate-clipboard" {
		return false
	}
	if r.Method != "GET" && r.Method != "HEAD" {
		w.Header().Set("Allow", "GET, HEAD")
		w.WriteHeader(http.StatusMethodNotAllowed)
		return true
	}
	s.clipboard.RLock()
	version, text := s.clipboardVersion, s.clipboardText
	s.clipboard.RUnlock()
	h := w.Header()
	h.Set("Content-Type", "text/plain; charset=utf-8")
	h.Set("Cache-Control", "no-store")
	h.Set("X-Crate-Clipboard-Version", strconv.FormatUint(version, 10))
	h.Set("Content-Length", strconv.Itoa(len(text)))
	w.WriteHeader(http.StatusOK)
	if r.Method == "GET" {
		_, _ = io.WriteString(w, text)
	}
	return true
}

func startFolder(directory string) (*folderServer, error) {
	root, err := os.OpenRoot(directory)
	if err != nil {
		return nil, err
	}
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		root.Close()
		return nil, err
	}
	var secret [24]byte
	rand.Read(secret[:])
	s := &folderServer{fs: shareFS{root}, token: hex.EncodeToString(secret[:]), listener: listener}
	s.dav = &webdav.Handler{Prefix: "/" + s.token, FileSystem: s.fs, LockSystem: webdav.NewMemLS()}
	s.http = &http.Server{
		Handler: s, ReadHeaderTimeout: 10 * time.Second, IdleTimeout: 30 * time.Second,
		ReadTimeout: 5 * time.Minute, WriteTimeout: 5 * time.Minute, MaxHeaderBytes: 32 * 1024,
	}
	go s.http.Serve(listener)
	return s, nil
}

func (s *folderServer) endpoint() string {
	port := s.listener.Addr().(*net.TCPAddr).Port
	return "http://10.0.2.2:" + strconv.Itoa(port) + "/" + s.token + "/"
}

func (s *folderServer) stop() {
	s.http.Close()
	s.listener.Close() // Serve may still be starting.
	s.requests.Lock()
	defer s.requests.Unlock()
	if !s.stopped {
		s.stopped = true
		s.fs.root.Close()
	}
}

func (s *folderServer) authorize(u *url.URL) (string, bool) {
	if !strings.HasPrefix(u.Path, "/") || strings.Contains(strings.ToLower(u.EscapedPath()), "%2f") {
		return "", false
	}
	token, rest, _ := strings.Cut(u.Path[1:], "/")
	if subtle.ConstantTimeCompare([]byte(token), []byte(s.token)) != 1 || strings.HasPrefix(rest, "/") {
		return "", false
	}
	n, err := relativeName(rest)
	return n, err == nil
}

// A collection cannot be copied into itself, nor overwritten by one of its
// children. Compare file identities to cover case-insensitive provider volumes.
func (s *folderServer) overlaps(a, b string) bool {
	info, err := s.fs.root.Stat(a)
	if err != nil {
		return false
	}
	for {
		if other, err := s.fs.root.Stat(b); err == nil && os.SameFile(info, other) {
			return true
		}
		if b == "." {
			return false
		}
		b = path.Dir(b)
	}
}

func (s *folderServer) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	s.requests.RLock()
	defer s.requests.RUnlock()
	if s.stopped {
		http.NotFound(w, r)
		return
	}
	if s.serveClipboard(w, r) {
		return
	}
	src, ok := s.authorize(r.URL)
	if !ok || s.stopped {
		http.NotFound(w, r)
		return
	}
	if err := s.fs.check(src); err != nil {
		w.WriteHeader(http.StatusForbidden)
		return
	}
	if src == "." {
		switch r.Method {
		case "OPTIONS", "GET", "HEAD", "PROPFIND", "LOCK", "UNLOCK":
		default:
			w.WriteHeader(http.StatusForbidden)
			return
		}
	}
	dst := ""
	if r.Method == "COPY" || r.Method == "MOVE" {
		u, err := url.Parse(r.Header.Get("Destination"))
		if err != nil || u.User != nil || u.RawQuery != "" || u.Fragment != "" ||
			(u.Scheme != "" && u.Scheme != "http") || (u.Host != "" && u.Host != r.Host) {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		dst, ok = s.authorize(u)
		if !ok || dst == "." || s.fs.check(dst) != nil || s.overlaps(src, dst) || s.overlaps(dst, src) {
			w.WriteHeader(http.StatusForbidden)
			return
		}
		if r.Method == "MOVE" {
			if r.Header.Get("Overwrite") == "" {
				r.Header.Set("Overwrite", "T")
			}
		}
		r = r.WithContext(context.WithValue(r.Context(), transfer{}, transfer{r.Method, dst}))
	}
	// Receive the whole upload before acquiring the file-provider write grant.
	// An interrupted upload cannot truncate the user's existing document.
	if r.Method == "PUT" {
		f, err := os.CreateTemp("", "crate-upload-*")
		if err != nil {
			w.WriteHeader(http.StatusInsufficientStorage)
			return
		}
		defer os.Remove(f.Name())
		defer f.Close()
		n, err := io.Copy(f, r.Body)
		if err != nil || (r.ContentLength >= 0 && n != r.ContentLength) {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		if _, err := f.Seek(0, io.SeekStart); err != nil {
			w.WriteHeader(http.StatusInternalServerError)
			return
		}
		r = r.WithContext(context.WithValue(r.Context(), uploadSize{}, n))
		r.Body = f
	}
	err := coordinate(s.fs.root, src, dst, r.Method, func() {
		if r.Context().Err() == nil {
			s.dav.ServeHTTP(w, r)
		}
	})
	if err != nil && !errors.Is(err, context.Canceled) {
		w.WriteHeader(http.StatusServiceUnavailable)
	}
}
