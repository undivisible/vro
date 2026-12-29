module main

import os

fn pair_closer(c u8) u8 {
	return match c {
		`(` { `)` }
		`[` { `]` }
		`{` { `}` }
		`'`, `"` { c }
		else { u8(0) }
	}
}

fn pair_quote_escaped(line []u8, at int) bool {
	mut start := at
	for start > 0 && line[start - 1] == `\\` {
		start--
	}
	return (at - start) % 2 == 1
}

fn editor_try_pair(mut e EditorConfig, c u8) bool {
	closer := pair_closer(c)
	if (closer == 0 && c !in [`)`, `]`, `}`]) || e.selection_active
		|| os.file_ext(e.filename).to_lower() !in ['.v', '.vsh'] {
		return false
	}
	if e.cy < e.rows.len {
		line := e.rows[e.cy].chars
		if c in [`'`, `"`] && pair_quote_escaped(line, e.cx) {
			return false
		}
		if e.cx < line.len {
			if line[e.cx] == c && (closer == 0 || closer == c) {
				e.cx++
				return true
			}
			if is_word_byte(line[e.cx]) || line[e.cx] >= 128 {
				return false
			}
		}
		if c == `'` && e.cx > 0 && (is_word_byte(line[e.cx - 1]) || line[e.cx - 1] >= 128) {
			return false
		}
	}
	if closer == 0 {
		return false
	}
	editor_insert_char(mut e, c)
	editor_insert_char(mut e, closer)
	e.cx--
	return true
}

fn editor_try_pair_backspace(mut e EditorConfig) bool {
	if e.selection_active || e.cy >= e.rows.len || e.cx == 0 || e.cx >= e.rows[e.cy].chars.len
		|| os.file_ext(e.filename).to_lower() !in ['.v', '.vsh'] {
		return false
	}
	line := e.rows[e.cy].chars
	open := line[e.cx - 1]
	closer := pair_closer(open)
	if closer == 0 || line[e.cx] != closer || (open == closer && pair_quote_escaped(line, e.cx - 1)) {
		return false
	}
	e.cx++
	editor_del_char(mut e)
	editor_del_char(mut e)
	return true
}
