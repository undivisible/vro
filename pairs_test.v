module main

fn test_typed_pairs_skip_and_backspace() {
	for pair in ['()', '[]', '{}', "''", '""'] {
		mut e := EditorConfig{
			filename: 'example.v'
		}
		assert editor_process_key(mut e, 0, pair[..1])
		assert e.rows[0].chars.bytestr() == pair
		assert e.cx == 1
		dirty := e.dirty
		assert editor_process_key(mut e, int(pair[1]), '')
		assert e.cx == 2
		assert e.dirty == dirty
		assert e.undo_stack.len == 1
		assert editor_process_key(mut e, key_arrow_left, '')
		assert editor_process_key(mut e, int(`\x7f`), '')
		assert e.rows[0].chars.len == 0
		assert e.cx == 0
		assert editor_process_key(mut e, ctrl_key(`z`), '')
		assert e.rows[0].chars.bytestr() == pair
		assert e.cx == 1
	}
}

fn test_typed_pairs_filename_and_single_key_only() {
	mut e := EditorConfig{
		filename: 'script.vsh'
	}
	assert editor_process_key(mut e, 0, 'fn(')
	assert e.rows[0].chars.bytestr() == 'fn('
	assert editor_process_key(mut e, int(`[`), '')
	assert e.rows[0].chars.bytestr() == 'fn([]'
	assert editor_process_key(mut e, ctrl_key(`h`), '')
	assert e.rows[0].chars.bytestr() == 'fn('
	for filename in ['', 'test.vv', 'notes.v.txt'] {
		mut other := EditorConfig{
			filename: filename
		}
		assert editor_process_key(mut other, 0, '(')
		assert other.rows[0].chars.bytestr() == '('
		assert editor_process_key(mut other, 0, ')')
		assert editor_process_key(mut other, key_arrow_left, '')
		assert editor_process_key(mut other, ctrl_key(`h`), '')
		assert other.rows[0].chars.bytestr() == ')'
	}
}

fn test_typed_pairs_word_and_quote_context() {
	mut e := EditorConfig{
		filename: 'example.v'
	}
	assert editor_process_key(mut e, 0, 'don')
	assert editor_process_key(mut e, 0, "'")
	assert e.rows[0].chars.bytestr() == "don'"
	e.cx = 0
	assert editor_process_key(mut e, 0, '{')
	assert e.rows[0].chars.bytestr() == "{don'"
	for quote in ["'", '"'] {
		editor_load_buffer_content(mut e, '\\' + quote)
		e.cx = 1
		assert editor_process_key(mut e, 0, quote)
		assert e.rows[0].chars.bytestr() == '\\' + quote + quote
		assert editor_process_key(mut e, ctrl_key(`h`), '')
		assert e.rows[0].chars.bytestr() == '\\' + quote
		editor_load_buffer_content(mut e, '\\\\')
		e.cx = 2
		assert editor_process_key(mut e, 0, quote)
		assert e.rows[0].chars.bytestr() == '\\\\' + quote + quote
	}
}

fn test_typed_pairs_preserve_selection_replacement() {
	mut e := EditorConfig{
		filename: 'example.v'
	}
	editor_load_buffer_content(mut e, '()')
	e.cx = 1
	editor_set_selection(mut e, CursorPos{}, CursorPos{ cx: 1 })
	assert editor_process_key(mut e, ctrl_key(`h`), '')
	assert e.rows[0].chars.bytestr() == ')'
	e.cx = 1
	editor_set_selection(mut e, CursorPos{}, CursorPos{ cx: 1 })
	assert editor_process_key(mut e, 0, '[')
	assert e.rows[0].chars.bytestr() == '['
	assert !e.selection_active
}
