// kippbus filechooser: owns org.freedesktop.impl.portal.desktop.kippbus and
// turns each FileChooser call into kipp, for whatever picker answers it. It
// runs no program. <ref> is <pid>-<count>, so a restart never reuses one.
//
//   filechooser/kippbus/<ref>/filter/<n>  name= globs= mimes=
//   filechooser/kippbus/<ref>             kind=open|open-folder|save multiple=1 filter=<n>
//                                         name= folder= parent= title=
//   publish filechooser/ask  topic=filechooser/kippbus/<ref>
//
// stdin takes, for its own topics:
//
//   publish filechooser/path    topic=filechooser/kippbus/<ref> path=/abs/path
//   publish filechooser/answer  topic=filechooser/kippbus/<ref> paths=<count>
//   publish filechooser/cancel  topic=filechooser/kippbus/<ref>
package kippbus

import "core:c"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:sys/posix"

FILECHOOSER_NAME      :: "org.freedesktop.impl.portal.desktop.kippbus"
FILECHOOSER_PATH      :: "/org/freedesktop/portal/desktop"
FILECHOOSER_INTERFACE :: "org.freedesktop.impl.portal.FileChooser"
REQUEST_INTERFACE     :: "org.freedesktop.impl.portal.Request"
FILECHOOSER_TOPIC     :: "filechooser/kippbus/"

MAX_REQUESTS :: 16     // live at once; each holds facts in kippsrv's store
MAX_FILTERS  :: 64
MAX_PATHS    :: 4096   // collected for one request
LINE_LIMIT   :: 1023   // kipp's 1024 bytes, the newline included

// The portal's response codes.
RESPONSE_SUCCESS   :: u32(0)
RESPONSE_CANCELLED :: u32(1)
RESPONSE_OTHER     :: u32(2)

PATTERN_GLOB :: u32(0)
PATTERN_MIME :: u32(1)

Chooser_Kind :: enum {Open, Open_Folder, Save}

@(private = "file", rodata)
KIND_WORD := [Chooser_Kind]string{.Open = "open", .Open_Folder = "open-folder", .Save = "save"}

Pattern :: struct {
	type: u32,
	text: string,
}

Filter :: struct {
	name:     string,
	patterns: [dynamic]Pattern,
}

// What a call's options say. Every string points into the call message, and
// "" is a value that cannot be carried or was not given.
Chooser_Options :: struct {
	multiple, directory: bool,
	filters:             [dynamic]Filter,
	current_filter:      Maybe(Filter),
	name, folder:        string,
}

File_Request :: struct {
	topic:   string,
	handle:  string,            // the Request object's path
	call:    ^Bus_Message,      // replied to when the picker answers
	slot:    ^Bus_Slot,         // the Request object; unref removes it
	filters: int,               // filter facts numbered, for the deletes
	paths:   [dynamic]string,
	failed:  bool,              // a path was refused, so the answer fails
}

@(private = "file") requests: [dynamic]^File_Request
@(private = "file") next_count: u64 = 1
@(private = "file") request_vtable: [3]Vtable

// ------------------------------------------------------------ the options

@(private = "file")
carriable :: proc(text: string) -> bool {
	for index in 0 ..< len(text) do if text[index] < 0x20 || text[index] == 0x7f do return false
	return true
}

// The type a variant holds, written as its signature.
@(private = "file")
variant_signature :: proc(type: u8, contents: cstring) -> string {
	switch type {
	case 'r': return fmt.tprintf("(%s)", text_of(contents))
	case 'a': return fmt.tprintf("a%s", text_of(contents))
	}
	return fmt.tprintf("%c", type)
}

@(private = "file")
read_text :: proc(message: ^Bus_Message) -> string {
	text: cstring
	if bus_message_read_basic(message, 's', &text) < 0 do return ""
	return text_of(text)
}

// ay, NUL-terminated by the portal's rule. Anything else is not carried.
@(private = "file")
read_path_bytes :: proc(message: ^Bus_Message) -> string {
	data: rawptr
	size: c.size_t
	if bus_message_read_array(message, 'y', &data, &size) < 0 || size == 0 do return ""
	bytes := ([^]byte)(data)[:size]
	if bytes[size - 1] != 0 do return ""
	text := string(bytes[:size - 1])
	return carriable(text) ? text : ""
}

// (sa(us)). Patterns past what a line could hold are read and not kept.
@(private = "file")
read_filter :: proc(message: ^Bus_Message) -> (filter: Filter, ok: bool) {
	filter.patterns = make([dynamic]Pattern, context.temp_allocator)
	filter.name = read_text(message)
	if bus_message_enter_container(message, 'a', "(us)") < 0 do return
	for bus_message_enter_container(message, 'r', "us") > 0 {
		pattern: Pattern
		if bus_message_read_basic(message, 'u', &pattern.type) < 0 do return
		pattern.text = read_text(message)
		if len(filter.patterns) < LINE_LIMIT / 2 do append(&filter.patterns, pattern)
		if bus_message_exit_container(message) < 0 do return
	}
	return filter, bus_message_exit_container(message) >= 0
}

@(private = "file")
read_filters :: proc(message: ^Bus_Message, filters: ^[dynamic]Filter) -> bool {
	if bus_message_enter_container(message, 'a', "(sa(us))") < 0 do return false
	for bus_message_enter_container(message, 'r', "sa(us)") > 0 {
		if len(filters) < MAX_FILTERS {
			filter := read_filter(message) or_return
			append(filters, filter)
		} else if bus_message_skip(message, "sa(us)") < 0 {
			return false
		}
		if bus_message_exit_container(message) < 0 do return false
	}
	return bus_message_exit_container(message) >= 0
}

// a{sv}. A key of the wrong type is skipped. A read that fails stops here,
// with what was read so far.
@(private = "file")
read_options :: proc(message: ^Bus_Message, kind_save: bool) -> (options: Chooser_Options) {
	options.filters = make([dynamic]Filter, context.temp_allocator)
	file := ""
	if bus_message_enter_container(message, 'a', "{sv}") < 0 do return
	for bus_message_enter_container(message, 'e', "sv") > 0 {
		key := read_text(message)
		if bus_message_enter_container(message, 'v', nil) <= 0 do return
		type: u8
		contents: cstring
		if bus_message_peek_type(message, &type, &contents) <= 0 do return

		value: b32
		signature := variant_signature(type, contents)
		read := true
		switch {
		case key == "multiple" && signature == "b":
			read = bus_message_read_basic(message, 'b', &value) >= 0
			options.multiple = bool(value)
		case key == "directory" && signature == "b":
			read = bus_message_read_basic(message, 'b', &value) >= 0
			options.directory = bool(value)
		case key == "filters" && signature == "a(sa(us))":
			read = read_filters(message, &options.filters)
		case key == "current_filter" && signature == "(sa(us))":
			filter: Filter
			read = bus_message_enter_container(message, 'r', "sa(us)") > 0
			if read do filter, read = read_filter(message)
			read = read && bus_message_exit_container(message) >= 0
			if read do options.current_filter = filter
		case key == "current_name" && signature == "s":
			options.name = read_text(message)
		case key == "current_folder" && signature == "ay":
			options.folder = read_path_bytes(message)
		case key == "current_file" && signature == "ay" && kind_save:
			file = read_path_bytes(message)
		case:
			read = bus_message_skip(message, nil) >= 0
		}
		if !read do return
		if bus_message_exit_container(message) < 0 do return
		if bus_message_exit_container(message) < 0 do return
	}

	// The file names both, so it wins over current_name and current_folder.
	if file != "" {
		slash := strings.last_index_byte(file, '/')
		switch {
		case slash < 0:  options.name = file
		case slash == 0: options.folder, options.name = "/", file[1:]
		case:            options.folder, options.name = file[:slash], file[slash + 1:]
		}
	}
	return
}

// ------------------------------------------------------------- the facts

// Left out, never mangled, when it holds a control byte or would pass the line limit.
@(private = "file")
add_fitting :: proc(builder: ^strings.Builder, key, value: string) -> bool {
	if value == "" || !carriable(value) do return false
	if strings.builder_len(builder^) + len(key) + len(value) + 2 > LINE_LIMIT do return false
	add_field(builder, key, value)
	return true
}

// Space separated, so a pattern holding a space cannot be carried.
@(private = "file")
add_patterns :: proc(builder: ^strings.Builder, key: string, patterns: []Pattern, type: u32) {
	room := LINE_LIMIT - strings.builder_len(builder^) - len(key) - 2
	value := strings.builder_make(context.temp_allocator)
	for pattern in patterns {
		if pattern.type != type || pattern.text == "" || !carriable(pattern.text) do continue
		if strings.index_byte(pattern.text, ' ') >= 0 do continue
		separator := strings.builder_len(value) > 0 ? 1 : 0
		if strings.builder_len(value) + separator + len(pattern.text) > room do continue
		if separator > 0 do strings.write_byte(&value, ' ')
		strings.write_string(&value, pattern.text)
	}
	add_fitting(builder, key, strings.to_string(value))
}

// false when nothing of it could be carried, so it has no fact.
@(private = "file")
print_filter :: proc(topic: string, filter: Filter) -> bool {
	builder := strings.builder_make(context.temp_allocator)
	begin_retain(&builder, topic)
	empty := strings.builder_len(builder)
	add_fitting(&builder, "name", filter.name)
	add_patterns(&builder, "globs", filter.patterns[:], PATTERN_GLOB)
	add_patterns(&builder, "mimes", filter.patterns[:], PATTERN_MIME)
	if strings.builder_len(builder) == empty do return false
	write_line(strings.to_string(builder))
	return true
}

@(private = "file")
same_filter :: proc(first, second: Filter) -> bool {
	if first.name != second.name || len(first.patterns) != len(second.patterns) do return false
	for pattern, index in first.patterns do if pattern != second.patterns[index] do return false
	return true
}

// The filters, then the request, then the ask.
@(private = "file")
print_request :: proc(request: ^File_Request, kind: Chooser_Kind, options: Chooser_Options,
                      title, parent: string) {
	current := -1
	for filter, index in options.filters {
		if !print_filter(fmt.tprintf("%s/filter/%d", request.topic, index), filter) do continue
		wanted, has := options.current_filter.?
		if current < 0 && has && same_filter(filter, wanted) do current = index
	}
	request.filters = len(options.filters)

	builder := strings.builder_make(context.temp_allocator)
	begin_retain(&builder, request.topic)
	add_field(&builder, "kind", KIND_WORD[kind])
	if options.multiple && kind != .Save do add_field(&builder, "multiple", "1")
	if current >= 0 do add_field(&builder, "filter", fmt.tprint(current))
	add_fitting(&builder, "name", options.name)
	add_fitting(&builder, "folder", options.folder)
	if strings.has_prefix(parent, "wayland:") do add_fitting(&builder, "parent", parent[len("wayland:"):])
	add_fitting(&builder, "title", title)
	write_line(strings.to_string(builder))

	ask := strings.builder_make(context.temp_allocator)
	strings.write_string(&ask, "publish\tfilechooser/ask")
	add_field(&ask, "topic", request.topic)
	write_line(strings.to_string(ask))
}

// ------------------------------------------------------------- the reply

// RFC 3986: a path keeps unreserved, sub-delims, ':', '@' and '/'.
@(private = "file")
file_uri :: proc(path: string) -> cstring {
	KEPT :: "-._~!$&'()*+,;=:@/"
	builder := strings.builder_make(context.temp_allocator)
	strings.write_string(&builder, "file://")
	for index in 0 ..< len(path) {
		character := path[index]
		letter := (character >= 'a' && character <= 'z') || (character >= 'A' && character <= 'Z')
		digit := character >= '0' && character <= '9'
		if letter || digit || strings.index_byte(KEPT, character) >= 0 {
			strings.write_byte(&builder, character)
		} else {
			fmt.sbprintf(&builder, "%%%02X", character)
		}
	}
	return cstr(strings.to_string(builder))
}

// (u response, a{sv} results), with uris only when there are paths.
@(private = "file")
reply_response :: proc(call: ^Bus_Message, response: u32, paths: []string) {
	reply: ^Bus_Message
	if bus_message_new_method_return(call, &reply) < 0 do return
	defer bus_message_unref(reply)

	code := response
	bus_message_append_basic(reply, 'u', &code)
	bus_message_open_container(reply, 'a', "{sv}")
	if len(paths) > 0 {
		bus_message_open_container(reply, 'e', "sv")
		key: cstring = "uris"
		bus_message_append_basic(reply, 's', rawptr(key))
		bus_message_open_container(reply, 'v', "as")
		bus_message_open_container(reply, 'a', "s")
		for path in paths do bus_message_append_basic(reply, 's', rawptr(file_uri(path)))
		bus_message_close_container(reply)
		bus_message_close_container(reply)
		bus_message_close_container(reply)
	}
	bus_message_close_container(reply)
	bus_send(connection, reply, nil)
}

// Replies, deletes its facts and lets the Request object go.
@(private = "file")
finish :: proc(request: ^File_Request, response: u32) {
	reply_response(request.call, response, response == RESPONSE_SUCCESS ? request.paths[:] : nil)

	builder := strings.builder_make(context.temp_allocator)
	begin_delete(&builder, request.topic)
	write_line(strings.to_string(builder))
	for index in 0 ..< request.filters {
		strings.builder_reset(&builder)
		begin_delete(&builder, fmt.tprintf("%s/filter/%d", request.topic, index))
		write_line(strings.to_string(builder))
	}

	for candidate, index in requests {
		if candidate != request do continue
		ordered_remove(&requests, index)
		break
	}
	bus_slot_unref(request.slot)
	bus_message_unref(request.call)
	for path in request.paths do delete(path)
	delete(request.paths)
	delete(request.topic)
	delete(request.handle)
	free(request)
}

// ------------------------------------------------------------- callbacks

@(private = "file")
take_call :: proc(message: ^Bus_Message, kind_save: bool) -> c.int {
	handle, app, parent, title: cstring
	if bus_message_read_basic(message, 'o', &handle) < 0 do return -22
	if bus_message_read_basic(message, 's', &app) < 0 do return -22
	if bus_message_read_basic(message, 's', &parent) < 0 do return -22
	if bus_message_read_basic(message, 's', &title) < 0 do return -22
	options := read_options(message, kind_save)

	if len(requests) >= MAX_REQUESTS {
		reply_response(message, RESPONSE_OTHER, nil)
		return 1
	}
	request := new(File_Request)
	request.handle = strings.clone(text_of(handle))
	// A handle already live is refused here, so two requests never share one.
	if bus_add_object_vtable(connection, &request.slot, handle, REQUEST_INTERFACE,
	                         &request_vtable[0], nil) < 0 {
		delete(request.handle)
		free(request)
		reply_response(message, RESPONSE_OTHER, nil)
		return 1
	}
	request.topic = fmt.aprintf("%s%d-%d", FILECHOOSER_TOPIC, posix.getpid(), next_count)
	next_count += 1
	request.call = bus_message_ref(message)
	request.paths = make([dynamic]string)
	append(&requests, request)

	kind := Chooser_Kind.Save if kind_save else (Chooser_Kind.Open_Folder if options.directory else .Open)
	print_request(request, kind, options, text_of(title), text_of(parent))
	return 1
}

@(private = "file")
on_open_file :: proc "c" (message: ^Bus_Message, user: rawptr, error: rawptr) -> c.int {
	context = callback_context
	return take_call(message, false)
}

@(private = "file")
on_save_file :: proc "c" (message: ^Bus_Message, user: rawptr, error: rawptr) -> c.int {
	context = callback_context
	return take_call(message, true)
}

// Saving several files is not offered.
@(private = "file")
on_save_files :: proc "c" (message: ^Bus_Message, user: rawptr, error: rawptr) -> c.int {
	context = callback_context
	reply_response(message, RESPONSE_OTHER, nil)
	return 1
}

// The application gave up: a cancel.
@(private = "file")
on_close :: proc "c" (message: ^Bus_Message, user: rawptr, error: rawptr) -> c.int {
	context = callback_context
	path := text_of(bus_message_get_path(message))
	for request in requests {
		if request.handle != path do continue
		finish(request, RESPONSE_CANCELLED)
		break
	}
	reply_empty(message)
	return 1
}

// ------------------------------------------------------------- requests

@(private = "file")
find_request :: proc(topic: string) -> ^File_Request {
	for request in requests do if request.topic == topic do return request
	return nil
}

@(private = "file")
take_path :: proc(request: ^File_Request, path: string, line: string) {
	if request.failed do return
	reason := ""
	switch {
	case !strings.has_prefix(path, "/"): reason = "path= is not absolute, so the answer fails"
	case len(request.paths) >= MAX_PATHS: reason = fmt.tprintf("over %d paths, so the answer fails", MAX_PATHS)
	}
	if reason != "" {
		request.failed = true
		refuse("filechooser", reason, line)
		return
	}
	append(&request.paths, strings.clone(path))
}

@(private = "file")
take_answer :: proc(request: ^File_Request, count_text: string) {
	count, parsed := strconv.parse_int(count_text, 10)
	whole := parsed && count > 0 && count == len(request.paths) && !request.failed
	finish(request, whole ? RESPONSE_SUCCESS : RESPONSE_OTHER)
}

// Another picker's topics are not ours to refuse.
@(private = "file")
take_line :: proc(line: string) {
	fields := strings.split(line, "\t", context.temp_allocator)
	if len(fields) < 2 || fields[0] != "publish" do return
	payload := payload_of(line)
	topic := payload["topic"]
	if !strings.has_prefix(topic, FILECHOOSER_TOPIC) do return

	request := find_request(topic)
	if request == nil {
		refuse("filechooser", "topic= names no live request", line)
		return
	}
	switch fields[1] {
	case "filechooser/path":   take_path(request, payload["path"], line)
	case "filechooser/answer": take_answer(request, payload["paths"])
	case "filechooser/cancel": finish(request, RESPONSE_CANCELLED)
	case:                      refuse("filechooser", "unknown request", line)
	}
}

// ----------------------------------------------------------------- start

filechooser_start :: proc(arguments: []string) -> (Handlers, bool) {
	name := len(arguments) > 0 ? arguments[0] : FILECHOOSER_NAME
	if !open_bus(false) do return {}, false

	request_vtable = {
		vtable_start(),
		vtable_method("Close", "", "", on_close),
		vtable_end(),
	}
	@(static) vtable: [5]Vtable
	vtable = {
		vtable_start(),
		vtable_method("OpenFile", "osssa{sv}", "ua{sv}", on_open_file),
		vtable_method("SaveFile", "osssa{sv}", "ua{sv}", on_save_file),
		vtable_method("SaveFiles", "osssa{sv}", "ua{sv}", on_save_files),
		vtable_end(),
	}
	if result := bus_add_object_vtable(connection, nil, FILECHOOSER_PATH, FILECHOOSER_INTERFACE,
	                                   &vtable[0], nil); result < 0 {
		fmt.eprintfln(
`kippbus: could not export the file chooser interface (%d), so no file
         dialog will open. [E-name] See DIAGNOSTICS.md.`, result)
		return {}, false
	}

	if bus_request_name(connection, cstr(name), 0) < 0 {
		fmt.eprintfln(
`kippbus: %s is already owned by another program, so no file dialog
         will open. Stop whatever holds it, then restart kippsrv.
         [E-name] See DIAGNOSTICS.md.`, name)
		return {}, false
	}
	return {on_line = take_line}, true
}
