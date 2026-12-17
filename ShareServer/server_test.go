// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

package main

import (
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func request(s *folderServer, method, target, body string, headers map[string]string) *httptest.ResponseRecorder {
	r := httptest.NewRequest(method, target, strings.NewReader(body))
	for k, v := range headers {
		r.Header.Set(k, v)
	}
	w := httptest.NewRecorder()
	s.ServeHTTP(w, r)
	return w
}

func fixture(t *testing.T) (*folderServer, string, string) {
	t.Helper()
	dir := t.TempDir()
	s, err := startFolder(dir)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(s.stop)
	return s, dir, "/" + s.token + "/"
}

func TestWebDAVFolder(t *testing.T) {
	s, dir, mount := fixture(t)
	for _, step := range []struct {
		method, target, body, destination string
		status                            int
	}{
		{"OPTIONS", "", "", "", 200},
		{"MKCOL", "inbox", "", "", 201},
		{"PUT", "inbox/one", "shared content", "", 201},
		{"COPY", "inbox/one", "", "two", 201},
		{"MOVE", "two", "", "renamed%20file", 201},
		{"GET", "renamed%20file", "", "", 200},
		{"PROPFIND", "", "", "", 207},
		{"DELETE", "inbox", "", "", 204},
	} {
		h := map[string]string{"Depth": "1"}
		if step.method == "COPY" || step.method == "MOVE" {
			h = map[string]string{"Destination": "http://example.com" + mount + step.destination}
		}
		res := request(s, step.method, mount+step.target, step.body, h)
		if res.Code != step.status {
			t.Fatalf("%s %s returned %d: %s", step.method, step.target, res.Code, res.Body.String())
		}
		if step.method == "PROPFIND" && !strings.Contains(res.Body.String(), "renamed%20file") {
			t.Fatal("directory listing omits renamed file")
		}
		if step.method == "GET" && res.Body.String() != "shared content" {
			t.Fatal("GET returned incorrect data")
		}
	}
	b, err := os.ReadFile(filepath.Join(dir, "renamed file"))
	if err != nil || string(b) != "shared content" {
		t.Fatalf("host did not see the renamed document: %s %v", b, err)
	}
}

func TestClipboard(t *testing.T) {
	s, _, _ := fixture(t)
	if !s.setClipboard("hello <&> ü") {
		t.Fatal("clipboard update refused")
	}
	res := request(s, "GET", "/"+s.token+"/.crate-clipboard", "", nil)
	if res.Code != 200 || res.Body.String() != "hello <&> ü" {
		t.Fatalf("clipboard GET: %d %q", res.Code, res.Body.String())
	}
	if got := res.Header().Get("X-Crate-Clipboard-Version"); got != "1" {
		t.Fatalf("version header = %q", got)
	}
	res = request(s, "GET", "/"+s.token+"/.crate-clipboard", "", nil)
	if res.Code != 200 || res.Header().Get("X-Crate-Clipboard-Version") != "1" {
		t.Fatalf("unchanged clipboard version: %q", res.Header().Get("X-Crate-Clipboard-Version"))
	}
	if !s.setClipboard("hello <&> ü") {
		t.Fatal("second clipboard update refused")
	}
	res = request(s, "GET", "/"+s.token+"/.crate-clipboard", "", nil)
	if res.Header().Get("X-Crate-Clipboard-Version") != "2" {
		t.Fatalf("repeated clipboard text should still increment: %q", res.Header().Get("X-Crate-Clipboard-Version"))
	}
	if res = request(s, "POST", "/"+s.token+"/.crate-clipboard", "x", nil); res.Code != 405 {
		t.Fatalf("clipboard POST = %d", res.Code)
	}
	if res = request(s, "GET", "/wrongtokens/wrongtokens/wrongtokens/wrongtokens/wrongtokens/.crate-clipboard", "", nil); res.Code == 200 {
		t.Fatal("clipboard accepted a wrong token")
	}
	if s.setClipboard(strings.Repeat("x", maxClipboardBytes+1)) {
		t.Fatal("clipboard accepted too-large text")
	}
	// The ordinary WebDAV file named like the endpoint stays unreachable.
	if res = request(s, "GET", "/"+s.token+"/.crate-clipboard/file", "", nil); res.Code == 200 {
		t.Fatal("clipboard endpoint exposed a path")
	}
}

func TestConfinement(t *testing.T) {
	s, dir, mount := fixture(t)
	outside := t.TempDir()
	if err := os.WriteFile(filepath.Join(outside, "private"), []byte("private"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outside, filepath.Join(dir, "link")); err != nil {
		t.Fatal(err)
	}
	for _, p := range []string{"/", "/foo/file", strings.TrimSuffix(mount, "/") + "more/foo", mount + "../private", mount + "%2e%2e/private", mount + "sub%2fprivate", mount + "link/private", mount + "link", mount + "//", mount + stagingPrefix + "1"} {
		if r := request(s, "GET", p, "", nil); r.Code < 400 {
			t.Fatalf("unauthorized GET %s returned %d", p, r.Code)
		}
	}
	if res := request(s, "PUT", mount+"file", "safe", nil); res.Code != 201 {
		t.Fatal(res.Code)
	}
	for _, method := range []string{"COPY", "MOVE"} {
		for _, dst := range []string{"/file", mount + "%2e%2e/private", mount + "link/private", "http://unrelated.invalid" + mount + "file", mount} {
			if r := request(s, method, mount+"file", "", map[string]string{"Destination": dst}); r.Code < 400 {
				t.Fatalf("unauthorized %s to %s returned %d", method, dst, r.Code)
			}
		}
	}
	if r := request(s, "DELETE", mount, "", nil); r.Code != 403 {
		t.Fatal("export root deletion permitted")
	}
	if r := request(s, "PROPFIND", mount, "", map[string]string{"Depth": "1"}); strings.Contains(r.Body.String(), "link") {
		t.Fatal("symlink visible in listing")
	}
	if err := os.Mkdir(filepath.Join(dir, "tree"), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outside, filepath.Join(dir, "tree", "link")); err != nil {
		t.Fatal(err)
	}
	if r := request(s, "COPY", mount+"tree", "", map[string]string{"Destination": mount + "tree/copied"}); r.Code != 403 {
		t.Fatal("recursive self-copy accepted")
	}
	if r := request(s, "COPY", mount+"tree", "", map[string]string{"Destination": mount + "copy"}); r.Code != 201 {
		t.Fatal(r.Code)
	}
	if _, err := os.Lstat(filepath.Join(dir, "copy", "link")); !os.IsNotExist(err) {
		t.Fatal("copied symlink")
	}
	if b, err := os.ReadFile(filepath.Join(outside, "private")); err != nil || string(b) != "private" {
		t.Fatal("outside target changed")
	}
}

func TestLockAndInterruptedUpload(t *testing.T) {
	s, dir, mount := fixture(t)
	p := mount + "document"
	if r := request(s, "PUT", p, "old", nil); r.Code != 201 {
		t.Fatal(r.Code)
	}
	xml := `<D:lockinfo xmlns:D="DAV:"><D:lockscope><D:exclusive/></D:lockscope><D:locktype><D:write/></D:locktype></D:lockinfo>`
	r := request(s, "LOCK", p, xml, map[string]string{"Depth": "0"})
	token := r.Header().Get("Lock-Token")
	if r.Code != 200 || token == "" {
		t.Fatal("LOCK", r.Code)
	}
	if r := request(s, "PUT", p, "unlocked write", nil); r.Code != 423 {
		t.Fatal("expected locked", r.Code)
	}
	if r := request(s, "PUT", p, "locked write", map[string]string{"If": "(" + token + ")"}); r.Code != 201 {
		t.Fatal("token write", r.Code)
	}
	if r := request(s, "UNLOCK", p, "", map[string]string{"Lock-Token": token}); r.Code != 204 {
		t.Fatal("UNLOCK", r.Code)
	}
	req := httptest.NewRequest("PUT", p, strings.NewReader("partial"))
	req.ContentLength = 10
	w := httptest.NewRecorder()
	s.ServeHTTP(w, req)
	b, err := os.ReadFile(filepath.Join(dir, "document"))
	if w.Code < 400 || err != nil || string(b) != "locked write" {
		t.Fatal("interrupted upload overwrote document")
	}
}

func TestMoveWithExistingDestination(t *testing.T) {
	s, dir, mount := fixture(t)
	for name, value := range map[string]string{"source": "new", "target": "original"} {
		if r := request(s, "PUT", mount+name, value, nil); r.Code != 201 {
			t.Fatal(r.Code)
		}
	}
	dst := "http://example.com" + mount + "target"
	if r := request(s, "COPY", mount+"source", "", map[string]string{"Destination": dst}); r.Code < 400 {
		t.Fatal("unsafe COPY overwrite accepted")
	}
	if r := request(s, "MOVE", mount+"missing", "", map[string]string{"Destination": dst}); r.Code < 400 {
		t.Fatal("missing source succeeded")
	}
	if b, err := os.ReadFile(filepath.Join(dir, "target")); err != nil || string(b) != "original" {
		t.Fatal("missing source destroyed the existing target")
	}
	if r := request(s, "MOVE", mount+"source", "", map[string]string{"Destination": dst, "Overwrite": "F"}); r.Code != 412 {
		t.Fatalf("Overwrite F returned %d", r.Code)
	}
	if r := request(s, "MOVE", mount+"source", "", map[string]string{"Destination": dst}); r.Code != 204 {
		t.Fatalf("default overwrite returned %d", r.Code)
	}
	if b, err := os.ReadFile(filepath.Join(dir, "target")); err != nil || string(b) != "new" {
		t.Fatal("target did not receive source")
	}
}

func TestGuestEndpointAndStop(t *testing.T) {
	s, _, _ := fixture(t)
	u, err := url.Parse(s.endpoint())
	if err != nil || u.Hostname() != "10.0.2.2" || len(s.token) < 32 {
		t.Fatal("invalid guest endpoint")
	}
	u.Host = s.listener.Addr().String()
	if u.Hostname() != "127.0.0.1" {
		t.Fatal("listener is not loopback-only")
	}
	req, err := http.NewRequest("OPTIONS", u.String(), nil)
	if err != nil {
		t.Fatal(err)
	}
	c := &http.Client{Transport: &http.Transport{Proxy: nil}}
	resp, err := c.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	io.Copy(io.Discard, resp.Body)
	resp.Body.Close()
	if resp.StatusCode != 200 {
		t.Fatal(resp.Status)
	}
	s.stop()
	if _, err := c.Do(req); err == nil {
		t.Fatal("listener survived stop")
	}
}
