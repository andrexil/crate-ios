/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

#include "CodeRegion.h"
#import "HelperLauncher.h"

#include <stddef.h>
int crate_share_start(const char *directory, char *endpoint, size_t capacity);
int crate_share_set_clipboard(int handle, const char *utf8, size_t length);
void crate_share_stop(int handle);
