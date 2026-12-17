// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"io/fs"
	"os"
	"path"
	"strings"

	"golang.org/x/net/webdav"
)

// All I/O goes through the open directory descriptor, including recursive
// operations performed by WebDAV. Links and special files are not exported.
type shareFS struct{ root *os.Root }

func relativeName(p string) (string, error) {
	p = strings.TrimPrefix(p, "/")
	p = strings.TrimSuffix(p, "/")
	if p == "" {
		return ".", nil
	}
	if !fs.ValidPath(p) || p == "." || strings.ContainsAny(p, "\\\x00") {
		return "", fs.ErrInvalid
	}
	for part := range strings.SplitSeq(p, "/") {
		if strings.HasPrefix(part, stagingPrefix) {
			return "", fs.ErrPermission
		}
	}
	return p, nil
}

func (s shareFS) check(name string) error {
	p := "."
	for component := range strings.SplitSeq(name, "/") {
		p = path.Join(p, component)
		info, err := s.root.Lstat(p)
		if os.IsNotExist(err) {
			return nil // A create or rename may target a new path.
		}
		if err != nil {
			return err
		}
		if !info.Mode().IsRegular() && !info.IsDir() {
			return fs.ErrPermission
		}
	}
	return nil
}

func (s shareFS) name(p string) (string, error) {
	n, err := relativeName(p)
	if err != nil {
		return "", err
	}
	return n, s.check(n)
}

func (s shareFS) Mkdir(_ context.Context, p string, mode os.FileMode) error {
	n, err := s.name(p)
	if err != nil {
		return err
	}
	return s.root.Mkdir(n, mode)
}

func (s shareFS) OpenFile(ctx context.Context, p string, flags int, mode os.FileMode) (webdav.File, error) {
	n, err := s.name(p)
	if err != nil {
		return nil, err
	}
	if size, ok := ctx.Value(uploadSize{}).(int64); ok && flags&os.O_TRUNC != 0 {
		return s.openUpload(n, size, mode)
	}
	f, err := s.root.OpenFile(n, flags, mode)
	if err != nil {
		return nil, err
	}
	return shareFile{f}, nil
}

type transfer struct{ method, destination string }

func (s shareFS) RemoveAll(ctx context.Context, p string) error {
	n, err := s.name(p)
	if err != nil {
		return err
	}
	if n == "." {
		return fs.ErrPermission
	}
	// x/net requests deletion immediately before MOVE. Defer replacement to
	// Rename so a missing source or failed move preserves the destination.
	if tr, ok := ctx.Value(transfer{}).(transfer); ok && n == tr.destination {
		if tr.method == "MOVE" {
			return nil
		}
		// COPY streams data. Leave an existing target intact if its replacement
		// cannot be committed atomically.
		return fs.ErrPermission
	}
	return s.root.RemoveAll(n)
}

func (s shareFS) Rename(_ context.Context, from, to string) error {
	src, err := s.name(from)
	if err != nil {
		return err
	}
	dst, err := s.name(to)
	if err != nil {
		return err
	}
	if src == "." || dst == "." {
		return fs.ErrPermission
	}
	return s.root.Rename(src, dst)
}

func (s shareFS) Stat(_ context.Context, p string) (os.FileInfo, error) {
	n, err := s.name(p)
	if err != nil {
		return nil, err
	}
	return s.root.Stat(n)
}

type shareFile struct{ *os.File }

const stagingPrefix = ".crate-dav-stage-"

func stageName(target string) string {
	var id [16]byte
	rand.Read(id[:])
	return path.Join(path.Dir(target), stagingPrefix+hex.EncodeToString(id[:]))
}

type uploadSize struct{}

type uploadFile struct {
	webdav.File
	root       *os.Root
	temp, dest string
	expected   int64
}

func (s shareFS) openUpload(dest string, size int64, mode os.FileMode) (webdav.File, error) {
	if info, err := s.root.Stat(dest); err == nil {
		if !info.Mode().IsRegular() {
			return nil, fs.ErrPermission
		}
		mode = info.Mode().Perm()
	} else if !os.IsNotExist(err) {
		return nil, err
	}
	temp := stageName(dest)
	f, err := s.root.OpenFile(temp, os.O_CREATE|os.O_EXCL|os.O_RDWR, mode)
	if err != nil {
		return nil, err
	}
	return &uploadFile{File: f, root: s.root, temp: temp, dest: dest, expected: size}, nil
}

func (f *uploadFile) Close() error {
	info, statErr := f.File.Stat()
	closeErr := f.File.Close()
	defer f.root.Remove(f.temp)
	if statErr != nil {
		return statErr
	}
	if closeErr != nil {
		return closeErr
	}
	if info.Size() != f.expected {
		return fs.ErrInvalid
	}
	return f.root.Rename(f.temp, f.dest)
}

func (f shareFile) Readdir(count int) ([]os.FileInfo, error) {
	// WebDAV requests full directory listings for PROPFIND and recursive COPY.
	// Hide links here as well as refusing to open them by name.
	var infos []os.FileInfo
	for {
		n := count
		if count > 0 {
			n -= len(infos)
		}
		entries, err := f.File.Readdir(n)
		for _, entry := range entries {
			if !strings.HasPrefix(entry.Name(), stagingPrefix) && (entry.IsDir() || entry.Mode().IsRegular()) {
				infos = append(infos, entry)
			}
		}
		if err != nil || count <= 0 || len(infos) == count {
			return infos, err
		}
	}
}
