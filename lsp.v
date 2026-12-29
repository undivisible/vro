module main

import os
import time

struct LspRequest {
	status_only bool
	input       string
	started     time.StopWatch = time.new_stopwatch()
	reply       chan LspReply  = chan LspReply{cap: 1}
}

struct LspSession {
	buffer   int
	filename string
	wake     os.Pipe
	jobs     chan LspRequest = chan LspRequest{cap: 1}
	done     chan bool       = chan bool{cap: 1}
}

fn app_stop_lsp(mut app VroApp) {
	session := app.lsp_session or { return }
	app.lsp_session = none
	app.lsp_request = none
	session.jobs.close()
	if app.should_quit {
		_ = <-session.done
	}
}

struct LspReply {
mut:
	status string
	names  string
}

fn lsp_default(filename string) []string {
	return match os.file_ext(filename).to_lower() {
		'.c', '.h', '.cc', '.cpp', '.cxx', '.hh', '.hpp', '.hxx', '.m', '.mm' {
			['clangd', '--sync', '--background-index=false']
		}
		'.js', '.jsx', '.mjs', '.cjs', '.ts', '.tsx', '.mts', '.cts' {
			['typescript-language-server', '--stdio']
		}
		'.py', '.pyi' { ['pyright-langserver', '--stdio'] }
		'.v', '.vsh' { ['v-analyzer'] }
		'.go' { ['gopls'] }
		'.rs' { ['rust-analyzer'] }
		'.zig' { ['zls'] }
		'.lua' { ['lua-language-server'] }
		'.html', '.htm' { ['vscode-html-language-server', '--stdio'] }
		'.css', '.scss', '.less' { ['vscode-css-language-server', '--stdio'] }
		else { []string{} }
	}
}

fn app_configure_lsp(mut app VroApp, args string) {
	mut e := &app.buffers[app_active_buffer_index(app)]
	$if windows {
		editor_set_status_message(mut e, 'Local LSP completion requires macOS or Linux')
		return
	}
	if args in ['off', 'auto'] {
		app_stop_lsp(mut app)
		e.lsp_off = args == 'off'
		e.lsp = []string{}
		editor_complete_reset(mut e)
	}
	if args in ['', 'off', 'auto'] {
		if e.lsp_off {
			editor_set_status_message(mut e, 'LSP off. Ctrl-N completes buffer words.')
		} else if e.lsp.len > 0 {
			editor_set_status_message(mut e, 'LSP: ' + e.lsp.join(' '))
		} else if !app_start_lsp(mut app, true) {
			app_set_status_message(mut app, 'No default LSP. Use lsp <server> [args].')
		}
		return
	}
	mut cmd := args.fields()
	server := os.find_abs_path_of_executable(cmd[0]) or {
		editor_set_status_message(mut e, 'Server not found: ${cmd[0]}')
		return
	}
	if !os.is_file(server) || !os.is_executable(server) {
		editor_set_status_message(mut e, 'Not executable: ${server}')
		return
	}
	lsp_executable('bun') or {
		editor_set_status_message(mut e, 'Install Bun first: https://bun.sh')
		return
	}
	cmd[0] = server
	app_stop_lsp(mut app)
	e.lsp = cmd
	e.lsp_off = false
	editor_complete_reset(mut e)
	editor_set_status_message(mut e, 'LSP: ${os.file_name(server)}. Press Ctrl-N to complete.')
}

fn app_start_lsp(mut app VroApp, status_only bool) bool {
	$if windows {
		return false
	}
	idx := app_active_buffer_index(app)
	e := app.buffers[idx]
	if e.lsp_off || e.filename == '' || (!status_only && (e.command_mode || e.complete_active || e.cy >= e.rows.len || e.selection_active)) {
		return false
	}
	cmd := if e.lsp.len > 0 { e.lsp } else { lsp_default(e.filename) }
	if cmd.len == 0 { return false }
	text := if status_only { '' } else { editor_rows_to_string(e) }
	if text.contains('\x00') { return false }
	request := LspRequest{
		status_only: status_only
		input:       if status_only { '' } else { '${e.cy} ${e.cx}\n${text}\x00' }
	}
	if session := app.lsp_session {
		if idx != session.buffer || session.filename != e.filename {
			app_stop_lsp(mut app)
		}
	}
	if app.lsp_session == none {
		wake := os.pipe() or { return false }
		session := LspSession{ buffer: idx, filename: e.filename, wake: wake }
		app.lsp_session = session
		spawn lsp_worker(session, cmd)
	}
	session := app.lsp_session or { return false }
	// Replace a queued, cancelled request rather than blocking the UI.
	mut stale := LspRequest{}
	session.jobs.try_pop(mut stale)
	session.jobs <- request
	app.lsp_request = request
	app_set_status_message(mut app, if status_only {
		'Checking ${cmd[0]}...'
	} else {
		'Requesting completions from ${os.file_name(cmd[0])}...'
	})
	return true
}

// Never discover an executable through a relative PATH entry in the project.
fn lsp_executable(name string) ?string {
	if os.is_abs_path(name) { return name }
	for dir in os.getenv('PATH').split(os.path_delimiter) {
		if !os.is_abs_path(dir) { continue }
		path := os.join_path(dir, name)
		if os.is_file(path) && os.is_executable(path) { return path }
	}
	return none
}

// The worker owns the process. Only the UI thread reads or changes a buffer.
fn lsp_worker(session LspSession, cmd []string) {
	mut p := os.new_process('')
	defer {
		lsp_close(mut p)
		mut wake := session.wake
		wake.close()
		session.done <- true
	}
	for {
		request := <-session.jobs or { return }
		if session.jobs.closed { return }
		lsp_complete(mut p, session, request, cmd)
		$if macos || linux {
			// Publish the reply before waking the terminal, even for a cancelled request.
			session.wake.write_string('!') or {}
		}
	}
}

fn lsp_close(mut p os.Process) {
	if p.pid > 0 && p.is_alive() {
		p.signal_pgkill()
		// The child may not have created its process group yet.
		$if !windows {
			C.kill(p.pid, C.SIGKILL)
		}
		p.wait()
	}
	p.close()
}

fn lsp_complete(mut p os.Process, session LspSession, request LspRequest, cmd []string) {
	mut reply := LspReply{}
	defer { request.reply <- reply }
	server := lsp_executable(cmd[0]) or {
		if request.status_only {
			reply.status = 'LSP auto: ${cmd[0]} not found. Using buffer words.'
		}
		return
	}
	bun := lsp_executable('bun') or {
		if request.status_only { reply.status = 'Install Bun first: https://bun.sh' }
		return
	}
	if request.status_only {
		reply.status = 'LSP auto: ${cmd[0]}. Press Ctrl-N to complete.'
		return
	}
	if !p.is_alive() {
		p.close()
		p = *os.new_process(bun)
		mut args := ['--eval', $embed_file('contrib/lsp/complete.js').to_string(), server,
			os.abs_path(session.filename)]
		args << cmd[1..]
		p.set_args(args)
		p.set_redirect_stdio()
		p.use_pgroup = true
		p.run()
		if p.pid <= 0 { return }
	}
	writer := spawn os.fd_write(p.stdio_fd[0], request.input)
	mut output := ''
	for !session.jobs.closed && request.started.elapsed() < 5 * time.second && p.is_alive() {
		$if macos || linux {
			// Bound the wait so switching files can still stop a stalled server.
			mut output_fd := C.pollfd{ fd: p.stdio_fd[1], events: i16(C.POLLIN) }
			if C.poll(&output_fd, 1, 10) <= 0 { continue }
		} $else {
			if !p.is_pending(.stdout) {
				time.sleep(time.millisecond)
				continue
			}
		}
		chunk := p.stdout_read()
		if chunk == '' { break }
		output += chunk
		if output == '\n' || output.ends_with('\n\n') {
			writer.wait()
			reply.names = output.trim_right('\n')
			return
		}
	}
	lsp_close(mut p)
	writer.wait()
	reply.status = 'LSP failed or timed out. Using buffer words.'
}

fn app_poll_lsp(mut app VroApp, cancel bool) {
	request := app.lsp_request or { return }
	if cancel {
		// Drain the old response on its own channel, never into the next edit.
		app.lsp_request = none
		app_set_status_message(mut app, '')
		return
	}
	mut reply := LspReply{}
	if request.reply.try_pop(mut reply) != .success { return }
	app.lsp_request = none
	app.needs_redraw = true
	mut e := &app.buffers[app_active_buffer_index(app)]
	if request.status_only {
		editor_set_status_message(mut e, reply.status)
		return
	}
	if reply.names != '' {
		start, end := word_bounds_before_cx(e.rows[e.cy].chars.bytestr(), e.cx)
		prefix := e.rows[e.cy].chars[start..end].bytestr()
		e.complete_matches = reply.names.split_into_lines().filter(it.len > prefix.len && it.starts_with(prefix) && it.bytes().all(is_word_byte(it)))
		if e.complete_matches.len > 0 {
			e.complete_start_cx = start
		}
	}
	editor_process_key(mut e, ctrl_key(`n`), '')
	if reply.status != '' {
		editor_set_status_message(mut e, reply.status)
	}
}
