// kippbus filemanager: owns org.freedesktop.FileManager1, what a browser's
// "show in folder" calls, and turns each call into kipp for whatever file
// manager takes it. It runs no program and keeps no facts.
//
//   publish filemanager/show  path=/abs/path   its folder, with it picked out
//   publish filemanager/open  path=/abs/path   the folder itself
package kippbus

import "core:c"
import "core:fmt"
import "core:net"
import "core:path/filepath"
import "core:slice"
import "core:strings"

FILEMANAGER_NAME      :: "org.freedesktop.FileManager1"
FILEMANAGER_PATH      :: "/org/freedesktop/FileManager1"
FILEMANAGER_INTERFACE :: "org.freedesktop.FileManager1"
SHOW_TOPIC            :: "filemanager/show"
OPEN_TOPIC            :: "filemanager/open"

MAX_FOLDERS :: 16   // from one call; each may become a window

// The path of a file:// URI on this machine, with no slash at its end.
@(private = "file")
path_of_uri :: proc(uri: string) -> (path: string, ok: bool) {
	SCHEME :: "file://"
	if !strings.has_prefix(uri, SCHEME) do return
	rest := uri[len(SCHEME):]
	start := strings.index_byte(rest, '/')
	if start < 0 || (start > 0 && rest[:start] != "localhost") do return
	path = net.percent_decode(rest[start:], context.temp_allocator) or_return
	trimmed := strings.trim_right(path, "/")
	return trimmed == "" ? "/" : trimmed, true
}

@(private = "file")
print_path :: proc(topic, path: string) -> bool {
	builder := strings.builder_make(context.temp_allocator)
	strings.write_string(&builder, "publish\t")
	strings.write_string(&builder, topic)
	add_fitting(&builder, "path", path) or_return
	write_line(strings.to_string(builder))
	return true
}

// (as uris, s startup_id). One line per folder, so ten files in one folder
// are one window, on the first. A call with nothing to show is an error, which
// lets the caller fall back.
@(private = "file")
take_call :: proc(message: ^Bus_Message, topic: string) -> c.int {
	if bus_message_enter_container(message, 'a', "s") < 0 do return -22
	folders := make([dynamic]string, context.temp_allocator)
	for len(folders) < MAX_FOLDERS {
		uri: cstring
		if bus_message_read_basic(message, 's', &uri) <= 0 do break
		path := path_of_uri(text_of(uri)) or_continue
		folder := topic == SHOW_TOPIC ? filepath.dir(path) : path
		if slice.contains(folders[:], folder) || !print_path(topic, path) do continue
		append(&folders, folder)
	}
	if len(folders) == 0 do return -22
	reply_empty(message)
	return 1
}

// ShowItemProperties too: no picker of properties is offered, so the item is shown.
@(private = "file")
on_show_items :: proc "c" (message: ^Bus_Message, user: rawptr, error: rawptr) -> c.int {
	context = callback_context
	return take_call(message, SHOW_TOPIC)
}

@(private = "file")
on_show_folders :: proc "c" (message: ^Bus_Message, user: rawptr, error: rawptr) -> c.int {
	context = callback_context
	return take_call(message, OPEN_TOPIC)
}

filemanager_start :: proc(arguments: []string) -> (Handlers, bool) {
	name := len(arguments) > 0 ? arguments[0] : FILEMANAGER_NAME
	if !open_bus(false) do return {}, false

	@(static) vtable: [5]Vtable
	vtable = {
		vtable_start(),
		vtable_method("ShowItems", "ass", "", on_show_items),
		vtable_method("ShowFolders", "ass", "", on_show_folders),
		vtable_method("ShowItemProperties", "ass", "", on_show_items),
		vtable_end(),
	}
	if result := bus_add_object_vtable(connection, nil, FILEMANAGER_PATH, FILEMANAGER_INTERFACE,
	                                   &vtable[0], nil); result < 0 {
		fmt.eprintfln(
`kippbus: could not export the file manager interface (%d), so "show in
         folder" will not reach kipp. [E-name] See DIAGNOSTICS.md.`, result)
		return {}, false
	}
	if bus_request_name(connection, cstr(name), 0) < 0 {
		fmt.eprintfln(
`kippbus: %s is already owned by another program, so "show in folder" goes
         there. Stop whatever holds it, then restart kippsrv.
         [E-name] See DIAGNOSTICS.md.`, name)
		return {}, false
	}
	return {}, true
}
