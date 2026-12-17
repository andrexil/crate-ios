// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//go:build darwin

package main

/*
#cgo CFLAGS: -fblocks
#cgo LDFLAGS: -framework Foundation
#include <stdint.h>
#include <stdlib.h>
int crate_coordinate(const char *root, const char *source, const char *destination,
                     const char *method, uintptr_t callback);
*/
import "C"

import (
	"errors"
	"os"
	"runtime/cgo"
	"unsafe"
)

//export crate_perform_coordinated
func crate_perform_coordinated(callback C.uintptr_t) {
	cgo.Handle(callback).Value().(func())()
}

func coordinate(root *os.Root, source, destination, method string, serve func()) error {
	base := C.CString(root.Name())
	from := C.CString(source)
	to := C.CString(destination)
	operation := C.CString(method)
	defer C.free(unsafe.Pointer(base))
	defer C.free(unsafe.Pointer(from))
	defer C.free(unsafe.Pointer(to))
	defer C.free(unsafe.Pointer(operation))
	callback := cgo.NewHandle(serve)
	defer callback.Delete()
	if C.crate_coordinate(base, from, to, operation, C.uintptr_t(callback)) == 0 {
		return errors.New("Files could not coordinate access to the shared item")
	}
	return nil
}
