module main

import os
import time

fn editor_expand_emmet(mut e EditorConfig, line string, syntax string) bool {
	provider := os.getenv('VRO_EMMET')
	if provider == '' || !os.is_abs_path(provider) || e.cx == 0 || e.cx > 1024
		|| line[e.cx - 1] in [` `, `\t`] {
		return false
	}
	left := line[..e.cx]
	input := left.trim_left(' \t')
	mut p := os.new_process(provider)
	p.set_args([syntax, input])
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
