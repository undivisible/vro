module main

import os
import time

struct LspRequest {
	process &os.Process
	writer  thread
	started time.StopWatch
}

fn editor_configure_lsp(mut e EditorConfig, args string) string {
	if args == '' {
		return if e.lsp.len == 0 {
			'Usage: lsp <server> [args] | lsp off'
		} else {
			'LSP: ' + e.lsp.join(' ')
		}
	}
	if args == 'off' {
		e.lsp = []string{}
		editor_complete_reset(mut e)
		return 'LSP off. Ctrl-N completes buffer words.'
	}
	$if windows {
		return 'Local LSP completion requires macOS or Linux'
	}
	mut cmd := args.fields()
	server := os.find_abs_path_of_executable(cmd[0]) or { return 'Server not found: ${cmd[0]}' }
	if !os.is_file(server) || !os.is_executable(server) {
		return 'Not executable: ${server}'
	}
	os.find_abs_path_of_executable('bun') or { return 'Install Bun first: https://bun.sh' }
	cmd[0] = server
	e.lsp = cmd
	editor_complete_reset(mut e)
	return 'LSP: ${os.file_name(server)}. Press Ctrl-N to complete.'
}

fn app_start_lsp(mut app VroApp) ! {
	e := app.buffers[app_active_buffer_index(app)]
	if e.filename == '' || e.cy >= e.rows.len || e.selection_active {
		return error('LSP needs a cursor in a named file')
	}
	text := editor_rows_to_string(e)
	if text.contains('\x00') {
		return error('LSP requires a text buffer')
	}
	mut args := ['--eval', $embed_file('contrib/lsp/complete.js').to_string(), e.lsp[0],
		os.abs_path(e.filename), e.cy.str(), e.cx.str()]
	args << e.lsp[1..]
	mut p := os.new_process(os.find_abs_path_of_executable('bun')!)
	p.set_args(args)
	p.set_redirect_stdio()
	p.use_pgroup = true
	p.run()
	if p.pid <= 0 {
		p.close()
		return error('Could not start LSP helper')
	}
	// A large unsaved document can fill the pipe while Bun is starting.
	app.lsp_request = LspRequest{
		process: p
		writer:  spawn os.fd_write(p.stdio_fd[0], text + '\x00')
		started: time.new_stopwatch()
	}
	app_set_status_message(mut app, 'Requesting completions...')
}

fn app_poll_lsp(mut app VroApp, cancel bool) {
	request := app.lsp_request or { return }
	mut p := request.process
	if p.is_alive() {
		if !cancel && request.started.elapsed() < 5 * time.second {
			return
		}
		p.signal_pgkill()
		// Immediate cancellation can precede the child's setpgid.
		p.signal_kill()
	}
	p.wait()
	request.writer.wait()
	app.lsp_request = none
	defer { p.close() }
	if cancel {
		app_set_status_message(mut app, '')
		return
	}
	app.needs_redraw = true
	mut e := &app.buffers[app_active_buffer_index(app)]
	if p.code == 0 {
		output := p.pipe_read(.stdout) or { '' }
		start, end := word_bounds_before_cx(e.rows[e.cy].chars.bytestr(), e.cx)
		prefix := e.rows[e.cy].chars[start..end].bytestr()
		e.complete_matches = output.split_into_lines().filter(it.len > prefix.len && it.starts_with(prefix) && it.bytes().all(is_word_byte(it)))
		if e.complete_matches.len > 0 {
			e.complete_active = true
			e.complete_start_cx = start
			e.complete_idx = -1
		}
	}
	// Use the normal Ctrl-N undo boundary, falling back to local words.
	editor_process_key(mut e, ctrl_key(`n`), '')
	if p.code != 0 {
		editor_set_status_message(mut e, 'LSP failed or timed out. Using buffer words.')
	}
}
