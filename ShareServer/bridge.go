// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

package main

/*
#include <stddef.h>
*/
import "C"

import (
	"sync"
	"unsafe"
)

var active struct {
	sync.Mutex
	servers map[int32]*folderServer
	last    int32
}

//export crate_share_start
func crate_share_start(directory, endpoint *C.char, capacity C.size_t) C.int {
	if directory == nil || endpoint == nil || capacity == 0 {
		return 0
	}
	*endpoint = 0
	s, err := startFolder(C.GoString(directory))
	if err != nil {
		return 0
	}
	url := s.endpoint()
	if capacity <= C.size_t(len(url)) {
		s.stop()
		return 0
	}
	buffer := unsafe.Slice((*byte)(unsafe.Pointer(endpoint)), len(url)+1)
	copy(buffer, url)
	buffer[len(url)] = 0
	active.Lock()
	defer active.Unlock()
	if active.servers == nil {
		active.servers = make(map[int32]*folderServer)
	}
	for {
		active.last++
		if active.last < 1 {
			active.last = 1
		}
		if active.servers[active.last] == nil {
			active.servers[active.last] = s
			return C.int(active.last)
		}
	}
}

//export crate_share_set_clipboard
func crate_share_set_clipboard(id C.int, utf8 *C.char, length C.size_t) C.int {
	if uint64(length) > maxClipboardBytes || (utf8 == nil && length != 0) {
		return 0
	}
	var text string
	if length > 0 {
		text = C.GoStringN(utf8, C.int(length))
	}
	active.Lock()
	s := active.servers[int32(id)]
	active.Unlock()
	if s == nil || !s.setClipboard(text) {
		return 0
	}
	return 1
}

//export crate_share_stop
func crate_share_stop(id C.int) {
	active.Lock()
	s := active.servers[int32(id)]
	delete(active.servers, int32(id))
	active.Unlock()
	if s != nil {
		s.stop()
	}
}

func main() {}
