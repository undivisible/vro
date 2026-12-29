module main

import os
import time

fn emmet_dir() string {
	base := os.getenv_opt('XDG_DATA_HOME') or { '' }
	root := if os.is_abs_path(base) { base } else { os.join_path(os.home_dir(), '.local', 'share') }
	return os.join_path(root, 'vro', 'emmet-2.4.11')
}

fn emmet_provider() string {
	if path := os.getenv_opt('VRO_EMMET') {
		return path
	}
	dir := emmet_dir()
	if !os.is_file(os.join_path(dir, 'node_modules', 'emmet', 'package.json')) {
		return ''
	}
	return os.join_path(dir, 'expand.js')
}

fn app_install_emmet(mut app VroApp, args string) !string {
	if args != '' {
		return 'Usage: emmet'
	}
	if app.emmet_install != none {
		return 'Installing Emmet...'
	}
	provider := emmet_provider()
	if os.getenv_opt('VRO_EMMET') != none {
		if !os.is_abs_path(provider) || !os.is_executable(provider) {
			return 'Unset VRO_EMMET to install Emmet or set it to an executable path'
		}
		return 'Using VRO_EMMET. Press Tab to expand.'
	}
	bun := os.find_abs_path_of_executable('bun') or { return 'Install Bun first: https://bun.sh' }
	if provider != '' && os.is_executable(provider) {
		return 'Emmet is ready. Press Tab to expand.'
	}
	dir := emmet_dir()
	os.mkdir_all(dir)!
	os.write_file(os.join_path(dir, 'package.json'), $embed_file('contrib/emmet/package.json').to_string())!
	os.write_file(os.join_path(dir, 'bun.lock'), $embed_file('contrib/emmet/bun.lock').to_string())!
	mut p := os.new_process(bun)
	p.set_work_folder(dir)
	p.set_args(['install', '--frozen-lockfile', '--ignore-scripts', '--silent'])
	p.set_redirect_stdio()
	p.run()
	if p.pid <= 0 {
		p.close()
		return 'Could not start Bun'
	}
	app.emmet_install = p
	return 'Installing Emmet...'
}

fn app_poll_emmet(mut app VroApp) {
	mut p := app.emmet_install or { return }
	if p.is_alive() {
		return
	}
	p.wait()
	p.close()
	app.emmet_install = none
	app.needs_redraw = true
	path := emmet_provider()
	if p.code != 0 || path == '' {
		app_set_status_message(mut app, 'Emmet install failed. Check Bun and network, then retry emmet.')
		return
	}
	os.write_file(path, $embed_file('contrib/emmet/expand.js').to_string()) or {
		app_set_status_message(mut app, err.msg())
		return
	}
	os.chmod(path, 0o700) or {
		app_set_status_message(mut app, err.msg())
		return
	}
	app_set_status_message(mut app, 'Emmet installed. Press Tab to expand.')
}

fn editor_expand_emmet(mut e EditorConfig, line string, syntax string) bool {
	provider := emmet_provider()
	if provider == '' || !os.is_abs_path(provider) || e.cx == 0 || e.cx > 1024
		|| line[e.cx - 1] in [` `, `\t`] {
		return false
	}
	left := line[..e.cx]
	input := left.trim_left(' \t')
	mut executable := provider
	mut args := [syntax, input]
	if os.getenv_opt('VRO_EMMET') == none {
		executable = os.find_abs_path_of_executable('bun') or { return false }
		args.prepend(provider)
	}
	mut p := os.new_process(executable)
	p.set_args(args)
	p.set_redirect_stdio()
	p.use_pgroup = true
	p.run()
	defer { p.close() }
	if p.pid <= 0 {
		return false
	}
	watch := time.new_stopwatch()
	for p.is_alive() {
		if watch.elapsed() >= 500 * time.millisecond {
			p.signal_pgkill()
			p.wait()
			return false
		}
		time.sleep(2 * time.millisecond)
	}
	p.wait()
	if p.code != 0 {
		return false
	}
	// One bounded read avoids waiting on a descendant that inherited stdout.
	output := p.pipe_read(.stdout) or { return false }
	return editor_apply_emmet(mut e, output)
}

fn editor_apply_emmet(mut e EditorConfig, output string) bool {
	if output.len < 2 || output.len >= 4096 || output.count('\x01') != 1
		|| output.bytes().any((it < 32 && it !in [1, 9, 10]) || it == 127) {
		return false
	}
	line := e.rows[e.cy].chars.bytestr()
	indent := line[..line.len - line.trim_left(' \t').len]
	right := line[e.cx..]
	rows := output.split('\n')
	at := e.cy
	editor_del_row(mut e, at)
	for i, row in rows {
		if pos := row.index('\x01') {
			e.cy = at + i
			e.cx = indent.len + pos
		}
		suffix := if i == rows.len - 1 { right } else { '' }
		editor_insert_row(mut e, at + i, indent + row.replace('\x01', '') + suffix)
	}
	editor_complete_reset(mut e)
	return true
}
