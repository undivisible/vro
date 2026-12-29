module main

import os

fn test_emmet_tab_fallback() {
	old := os.getenv_opt('VRO_EMMET')
	defer {
		if path := old {
			os.setenv('VRO_EMMET', path, true)
		} else {
			os.unsetenv('VRO_EMMET')
		}
	}
	os.setenv('VRO_EMMET', '', true)
	mut e := EditorConfig{ filename: 'page.htm' }
	editor_load_buffer_content(mut e, '  div')
	e.cx = 5
	assert editor_process_key(mut e, int(`\t`), '')
	assert editor_rows_to_string(e) == '  <div>\n      \n  </div>'
	assert e.cy == 1 && e.cx == 6
	e.filename = 'page.css'
	editor_load_buffer_content(mut e, 'm10')
	e.cy = 0
	e.cx = 3
	assert editor_process_key(mut e, int(`\t`), '')
	assert editor_rows_to_string(e) == 'm10 '
}

fn test_emmet_preserves_indent_suffix_and_first_field() {
	mut e := EditorConfig{ filename: 'page.html' }
	abbr := '  ul>li.item$*2'
	editor_load_buffer_content(mut e, abbr + '</main>')
	e.cx = abbr.len
	for invalid in ['', 'no caret', 'two\x01carets\x01', '\x1b[31m\x01', 'x'.repeat(4095) + '\x01'] {
		assert !editor_apply_emmet(mut e, invalid)
		assert editor_rows_to_string(e) == abbr + '</main>'
	}
	assert editor_apply_emmet(mut e, '<ul>\n    <li class="item1">\x01</li>\n    <li class="item2"></li>\n</ul>')
	assert editor_rows_to_string(e) == '  <ul>\n      <li class="item1"></li>\n      <li class="item2"></li>\n  </ul></main>'
	assert e.cy == 1 && e.cx == '      <li class="item1">'.len
}
