module main

// SPDX-License-Identifier: MPL-2.0
import os
import term.ui as tui
import strings
import time
import math { min, max }

$if !headless ? {
	import clipboard
}

$if macos || linux {
	#include <poll.h>
	struct C.pollfd {
		fd      int
		events  i16
		revents i16
	}
	$if macos {
		fn C.poll(fds &C.pollfd, nfds u32, timeout int) int
	} $else {
		fn C.poll(fds &C.pollfd, nfds uint, timeout int) int
	}
}

const vro_version = '1.3.0'

const tab_stop = 4
const quit_times = 3
const tui_buffer_size = 262144
const undo_stack_max = 200

const key_arrow_left = 1000
const key_arrow_right = 1001
const key_arrow_up = 1002
const key_arrow_down = 1003
const key_del = 1004
const key_home = 1005
const key_end = 1006
const key_page_up = 1007
const key_page_down = 1008
const key_delete_word_backward = 1009
const key_delete_word_forward = 1010
const key_delete_line = 1011
const key_shift_arrow_left = 1012
const key_shift_arrow_right = 1013
const key_shift_arrow_up = 1014
const key_shift_arrow_down = 1015
const key_shift_tab = 1016
const mouse_multi_click_ms = 500

enum EditorPromptKind {
	none
	command
	search
	save_name
}

@[inline]
fn ctrl_key(c u8) int {
	return int(c & 0x1f)
}

// Strip terminal control bytes from strings shown in the status/command line.
fn ui_sanitize_display(s string) string {
	if s.len == 0 {
		return ''
	}
	mut out := strings.new_builder(s.len)
	for i := 0; i < s.len; i++ {
		b := s[i]
		if b == 0x1b || b == 0x7f || (b < 0x20 && b != `\t`) {
			out.write_u8(`?`)
		} else {
			out.write_u8(b)
		}
	}
	return out.str()
}

fn is_unsigned_decimal_int_string(s string) bool {
	t := s.trim_space()
	if t.len == 0 {
		return false
	}
	for i := 0; i < t.len; i++ {
		if t[i] < `0` || t[i] > `9` {
			return false
		}
	}
	return true
}

struct Erow {
mut:
	chars  []u8
	render []u8
	// syntax highlight cache: populated on first render, invalidated on write / carry change.
	hl_owners []int
	hl_groups []string
	hl_cached bool
}

struct CursorPos {
mut:
	cy int
	cx int
}

enum EditorPaneSplit {
	root
	left
	right
	top
	bottom
}

struct EditorPane {
mut:
	buffer int
	split  EditorPaneSplit
}

struct GitGutterMark {
mut:
	line int
	mark string
}

struct PaneRect {
mut:
	row    int
	col    int
	width  int
	height int
}

struct ScreenCursor {
mut:
	row     int
	col     int
	visible bool = true
}

struct MouseTarget {
mut:
	pane      int
	local_row int
	local_col int
	rect      PaneRect
}

struct EditorConfig {
mut:
	cx                    int
	cy                    int
	rx                    int
	rowoff                int
	coloff                int
	screenrows            int
	screencols            int
	rows                  []Erow
	dirty                 int
	filename              string
	trailing_nl           bool
	statusmsg             string
	statusmsg_time        i64
	command_mode          bool
	command_buffer        string
	prompt_kind           EditorPromptKind
	prompt_prefix         string
	prompt_text           string
	prompt_cx             int
	submitted_command     string
	has_submitted_command bool
	find_saved_cx         int
	find_saved_cy         int
	find_saved_col        int
	find_saved_row        int
	find_last             int = -1
	find_direction        int = 1
	// Byte offset in command_buffer where the caret sits (prompt + cmd text); command_mode only.
	cmd_caret_bytes int
	// Sanitized command/status text trimmed by this many bytes so metadata fits on the right.
	cmd_line_left_skip int
	word_count         int
	words_dirty        bool = true
	quit_times_left    int
	// syntax highlighting (YAML; see syntax/)
	hl_syn        CompiledSyntax
	hl_cache_path string
	hl_disable    bool
	hl_source     string
	// Per-line region carry entering each row (multiline /* */, raw strings, …).
	hl_carry_enter      [][]bool
	hl_carry_lines      int
	hl_carry_rules      int
	hl_carry_valid      bool
	hl_carry_dirty_from int = -1
	hl_carry_dirty_last int
	// Local server or buffer word completion (Ctrl-N)
	lsp_off           bool
	lsp               []string
	complete_active   bool
	complete_matches  []string
	complete_idx      int
	complete_start_cx int
	selection_active  bool
	selecting         bool
	select_anchor     CursorPos
	select_cursor     CursorPos
	mouse_down_pos    CursorPos
	mouse_down_row    int
	mouse_down_col    int
	mouse_pending     bool
	last_click_pos    CursorPos
	last_click_ms     i64
	click_count       int
	git_marks         []GitGutterMark
	clipboard         string
	undo_stack        []EditorSnapshot
	redo_stack        []EditorSnapshot
	follow_cursor     bool = true
}

struct EditorSnapshot {
	text        string
	trailing_nl bool
	cx          int
	cy          int
	rowoff      int
	coloff      int
	dirty       int
}

fn editor_row_cx_to_rx(row Erow, cx int) int {
	mut rx := 0
	for i in 0 .. cx {
		if i >= row.chars.len {
			break
		}
		if row.chars[i] == `\t` {
			rx += (tab_stop - 1) - (rx % tab_stop)
		} else if row.chars[i] >= 0x80 && row.chars[i] < 0xc0 {
			continue
		}
		rx++
	}
	return rx
}

fn editor_row_rx_to_cx(row Erow, rx int) int {
	mut cur_rx := 0
	for cx in 0 .. row.chars.len {
		if row.chars[cx] >= 0x80 && row.chars[cx] < 0xc0 {
			continue
		}
		if row.chars[cx] == `\t` {
			cur_rx += (tab_stop - 1) - (cur_rx % tab_stop)
		}
		cur_rx++
		if cur_rx > rx {
			return cx
		}
	}
	return row.chars.len
}

fn editor_update_row(mut row Erow) {
	row.hl_cached = false
	if `\t` !in row.chars {
		row.render = row.chars.clone()
		return
	}
	mut renderer := []u8{cap: row.chars.len}
	for ch in row.chars {
		if ch == `\t` {
			renderer << ` `
			for renderer.len % tab_stop != 0 {
				renderer << ` `
			}
		} else {
			renderer << ch
		}
	}
	row.render = renderer
}

fn editor_hl_carry_invalidate(mut e EditorConfig) {
	e.hl_carry_valid = false
	e.hl_carry_dirty_from = -1
}

// After in-place edits on one row, recompute carry only from `row` downward (O(tail)).
fn editor_hl_carry_mark_dirty_tail(mut e EditorConfig, row int) {
	if e.hl_disable || e.hl_syn.rules.len == 0 {
		return
	}
	if !e.hl_carry_valid || e.hl_carry_lines != e.rows.len || e.hl_carry_rules != e.hl_syn.rules.len
		|| e.hl_carry_enter.len != e.rows.len {
		return
	}
	if e.rows.len == 0 {
		return
	}
	mut r := row
	if r < 0 {
		r = 0
	}
	if r >= e.rows.len {
		r = e.rows.len - 1
	}
	if e.hl_carry_dirty_from < 0 {
		e.hl_carry_dirty_from = r
		e.hl_carry_dirty_last = r
	} else {
		e.hl_carry_dirty_from = min(e.hl_carry_dirty_from, r)
		e.hl_carry_dirty_last = max(e.hl_carry_dirty_last, r)
	}
}

fn editor_insert_row(mut e EditorConfig, at int, s string) {
	if at < 0 || at > e.rows.len {
		return
	}
	mut row := Erow{
		chars:  s.bytes()
		render: []
	}
	editor_update_row(mut row)
	e.rows.insert(at, row)
	e.dirty++
	e.words_dirty = true
	editor_hl_carry_invalidate(mut e)
}

fn editor_del_row(mut e EditorConfig, at int) {
	if at < 0 || at >= e.rows.len {
		return
	}
	e.rows.delete(at)
	e.dirty++
	e.words_dirty = true
	editor_hl_carry_invalidate(mut e)
}

fn editor_row_insert_char(mut row Erow, at int, c u8) {
	mut idx := at
	if idx < 0 || idx > row.chars.len {
		idx = row.chars.len
	}
	row.chars.insert(idx, c)
	editor_update_row(mut row)
}

fn editor_row_append_string(mut row Erow, s []u8) {
	row.chars << s
	editor_update_row(mut row)
}

fn editor_row_del_char(mut row Erow, at int) {
	if at < 0 || at >= row.chars.len {
		return
	}
	row.chars.delete(at)
	editor_update_row(mut row)
}

fn editor_clamp_pos(e EditorConfig, pos CursorPos) CursorPos {
	mut cy := pos.cy
	if cy < 0 {
		cy = 0
	}
	if cy > e.rows.len {
		cy = e.rows.len
	}
	mut cx := pos.cx
	row_len := if cy < e.rows.len { e.rows[cy].chars.len } else { 0 }
	if cx < 0 {
		cx = 0
	}
	if cx > row_len {
		cx = row_len
	}
	return CursorPos{
		cy: cy
		cx: cx
	}
}

fn cursor_pos_less(a CursorPos, b CursorPos) bool {
	if a.cy != b.cy {
		return a.cy < b.cy
	}
	return a.cx < b.cx
}

fn editor_selection_bounds(e EditorConfig) (CursorPos, CursorPos, bool) {
	if !e.selection_active {
		return CursorPos{}, CursorPos{}, false
	}
	a := editor_clamp_pos(e, e.select_anchor)
	b := editor_clamp_pos(e, e.select_cursor)
	if a.cy == b.cy && a.cx == b.cx {
		return a, b, false
	}
	if cursor_pos_less(b, a) {
		return b, a, true
	}
	return a, b, true
}

fn cursor_pos_equal(a CursorPos, b CursorPos) bool {
	return a.cy == b.cy && a.cx == b.cx
}

fn editor_clear_selection(mut e EditorConfig) {
	e.selection_active = false
	e.selecting = false
	e.select_anchor = CursorPos{}
	e.select_cursor = CursorPos{}
	e.mouse_down_pos = CursorPos{}
	e.mouse_down_row = 0
	e.mouse_down_col = 0
	e.mouse_pending = false
}

fn editor_set_selection(mut e EditorConfig, start CursorPos, end CursorPos) {
	e.select_anchor = editor_clamp_pos(e, start)
	e.select_cursor = editor_clamp_pos(e, end)
	e.selection_active = true
	e.selecting = false
	e.mouse_pending = false
}

fn editor_set_cursor(mut e EditorConfig, pos CursorPos) {
	p := editor_clamp_pos(e, pos)
	e.cy = p.cy
	e.cx = p.cx
	e.follow_cursor = true
}

fn editor_snapshot(e EditorConfig) EditorSnapshot {
	return EditorSnapshot{
		text:        editor_rows_to_string(e)
		trailing_nl: e.trailing_nl
		cx:          e.cx
		cy:          e.cy
		rowoff:      e.rowoff
		coloff:      e.coloff
		dirty:       e.dirty
	}
}

fn editor_restore_snapshot(mut e EditorConfig, snap EditorSnapshot) {
	editor_complete_reset(mut e)
	editor_load_buffer_content(mut e, snap.text)
	e.trailing_nl = snap.trailing_nl
	e.cx = snap.cx
	e.cy = snap.cy
	e.rowoff = snap.rowoff
	e.coloff = snap.coloff
	e.dirty = snap.dirty
	e.follow_cursor = true
	editor_clear_selection(mut e)
}

fn editor_undo(mut e EditorConfig) {
	if e.undo_stack.len == 0 {
		editor_set_status_message(mut e, 'Nothing to undo')
		return
	}
	current := editor_snapshot(e)
	snap := e.undo_stack[e.undo_stack.len - 1]
	e.undo_stack.delete(e.undo_stack.len - 1)
	e.redo_stack << current
	editor_restore_snapshot(mut e, snap)
}

fn editor_redo(mut e EditorConfig) {
	if e.redo_stack.len == 0 {
		editor_set_status_message(mut e, 'Nothing to redo')
		return
	}
	current := editor_snapshot(e)
	snap := e.redo_stack[e.redo_stack.len - 1]
	e.redo_stack.delete(e.redo_stack.len - 1)
	e.undo_stack << current
	editor_restore_snapshot(mut e, snap)
}

fn editor_update_selection_cursor(mut e EditorConfig) {
	e.select_cursor = editor_clamp_pos(e, CursorPos{
		cy: e.cy
		cx: e.cx
	})
}

fn editor_begin_keyboard_selection(mut e EditorConfig) {
	if !e.selection_active {
		pos := editor_clamp_pos(e, CursorPos{
			cy: e.cy
			cx: e.cx
		})
		e.select_anchor = pos
		e.select_cursor = pos
		e.selection_active = true
	}
}

fn editor_delete_selection(mut e EditorConfig) bool {
	start, end, ok := editor_selection_bounds(e)
	if !ok {
		return false
	}
	editor_set_cursor(mut e, start)
	if start.cy >= e.rows.len {
		return false
	}
	if start.cy == end.cy {
		mut row := e.rows[start.cy]
		row.chars = row.chars[..start.cx].clone()
		row.chars << e.rows[start.cy].chars[end.cx..]
		editor_update_row(mut row)
		e.rows[start.cy] = row
		e.dirty++
		e.words_dirty = true
		editor_hl_carry_mark_dirty_tail(mut e, start.cy)
		return true
	}
	left := e.rows[start.cy].chars[..start.cx].clone()
	right := if end.cy < e.rows.len { e.rows[end.cy].chars[end.cx..].clone() } else { []u8{} }
	mut row := e.rows[start.cy]
	row.chars = left
	row.chars << right
	editor_update_row(mut row)
	e.rows[start.cy] = row
	for _ in start.cy + 1 .. end.cy + 1 {
		if start.cy + 1 < e.rows.len {
			e.rows.delete(start.cy + 1)
		}
	}
	e.dirty++
	e.words_dirty = true
	editor_hl_carry_invalidate(mut e)
	return true
}

fn editor_selection_text(e EditorConfig) string {
	start, end, ok := editor_selection_bounds(e)
	if !ok {
		if e.cy < e.rows.len {
			return e.rows[e.cy].chars.bytestr()
		}
		return ''
	}
	mut out := strings.new_builder(64)
	for row_idx in start.cy .. end.cy + 1 {
		if row_idx >= e.rows.len {
			break
		}
		row := e.rows[row_idx].chars.bytestr()
		mut left := 0
		mut right := row.len
		if row_idx == start.cy {
			left = start.cx
		}
		if row_idx == end.cy {
			right = end.cx
		}
		if right < left {
			right = left
		}
		out.write_string(row[left..right])
		if row_idx != end.cy {
			out.write_u8(`\n`)
		}
	}
	return out.str()
}

fn editor_copy_selection(mut e EditorConfig) bool {
	text := editor_selection_text(e)
	if text.len == 0 {
		editor_set_status_message(mut e, 'Nothing to copy')
		return false
	}
	e.clipboard = text
	if editor_write_system_clipboard(text) {
		editor_set_status_message(mut e, 'Copied')
	} else {
		editor_set_status_message(mut e, 'Copied to internal clipboard')
	}
	return true
}

fn editor_cut_selection(mut e EditorConfig) bool {
	if !editor_copy_selection(mut e) {
		return false
	}
	if e.selection_active {
		ok := editor_delete_selection(mut e)
		editor_clear_selection(mut e)
		return ok
	}
	if e.cy >= e.rows.len {
		return false
	}
	editor_del_row(mut e, e.cy)
	if e.cy >= e.rows.len && e.cy > 0 {
		e.cy--
	}
	e.cx = 0
	return true
}

fn editor_insert_char(mut e EditorConfig, c u8) {
	if editor_delete_selection(mut e) {
		editor_clear_selection(mut e)
	}
	mut added_row := false
	if e.cy == e.rows.len {
		editor_insert_row(mut e, e.rows.len, '')
		added_row = true
	}
	mut row := e.rows[e.cy]
	editor_row_insert_char(mut row, e.cx, c)
	e.rows[e.cy] = row
	e.cx++
	e.dirty++
	e.words_dirty = true
	if !added_row {
		editor_hl_carry_mark_dirty_tail(mut e, e.cy)
	}
}

fn editor_insert_newline(mut e EditorConfig) {
	if editor_delete_selection(mut e) {
		editor_clear_selection(mut e)
	}
	if e.cx == 0 {
		editor_insert_row(mut e, e.cy, '')
	} else {
		current := e.rows[e.cy]
		left := current.chars[..e.cx].bytestr()
		right := current.chars[e.cx..].bytestr()
		mut row := e.rows[e.cy]
		row.chars = left.bytes()
		editor_update_row(mut row)
		e.rows[e.cy] = row
		editor_insert_row(mut e, e.cy + 1, right)
	}
	e.cy++
	e.cx = 0
}

fn editor_del_char(mut e EditorConfig) {
	if editor_delete_selection(mut e) {
		editor_clear_selection(mut e)
		return
	}
	if e.cy == e.rows.len {
		return
	}
	if e.cx == 0 && e.cy == 0 {
		return
	}
	if e.cx > 0 {
		mut row := e.rows[e.cy]
		editor_row_del_char(mut row, e.cx - 1)
		e.rows[e.cy] = row
		e.cx--
	} else {
		prev_len := e.rows[e.cy - 1].chars.len
		mut prev_row := e.rows[e.cy - 1]
		current := e.rows[e.cy]
		editor_row_append_string(mut prev_row, current.chars)
		e.rows[e.cy - 1] = prev_row
		editor_del_row(mut e, e.cy)
		e.cy--
		e.cx = prev_len
		return
	}
	e.dirty++
	e.words_dirty = true
	editor_hl_carry_mark_dirty_tail(mut e, e.cy)
}

fn editor_rows_to_string(e EditorConfig) string {
	// Reserve one separator per row and space for the string terminator.
	mut capacity := e.rows.len + 1
	for row in e.rows {
		capacity += row.chars.len
	}
	mut sb := strings.new_builder(capacity)
	defer {
		// str() returns an independent copy. Release the scratch space under -gc none.
		unsafe { sb.free() }
	}
	for i, row in e.rows {
		sb << row.chars
		if i != e.rows.len - 1 {
			sb.write_u8(`\n`)
		}
	}
	if e.trailing_nl {
		sb.write_u8(`\n`)
	}
	return sb.str()
}

fn editor_load_buffer_content(mut e EditorConfig, content string) {
	lines := content.split_into_lines()
	e.rows = []Erow{cap: lines.len}
	for line in lines {
		mut row := Erow{
			chars:  line.bytes()
			render: []u8{}
		}
		editor_update_row(mut row)
		e.rows << row
	}
	e.trailing_nl = content.ends_with('\n')
	e.words_dirty = true
	editor_hl_carry_invalidate(mut e)
}

fn editor_open(mut e EditorConfig, filename string) ! {
	e.hl_cache_path = ''
	e.filename = filename
	content := os.read_file(filename)!
	editor_load_buffer_content(mut e, content)
	e.cx = 0
	e.cy = 0
	e.rx = 0
	e.rowoff = 0
	e.coloff = 0
	e.dirty = 0
	editor_refresh_git_marks(mut e)
}

fn editor_open_into_buffer(mut e EditorConfig, filename string) ! {
	e.hl_cache_path = ''
	content := os.read_file(filename)!
	editor_complete_reset(mut e)
	e.lsp = []string{}
	editor_load_buffer_content(mut e, content)
	e.filename = filename
	e.cx = 0
	e.cy = 0
	e.rx = 0
	e.rowoff = 0
	e.coloff = 0
	e.dirty = 0
	editor_refresh_git_marks(mut e)
}

fn editor_save_to_path(mut e EditorConfig, filename string) bool {
	data := editor_rows_to_string(e)
	tmp := filename + '.vro.tmp'
	os.write_file(tmp, data) or {
		editor_set_status_message(mut e, 'Cannot save! I/O error')
		return false
	}
	os.mv(tmp, filename) or {
		os.rm(tmp) or {}
		editor_set_status_message(mut e, 'Cannot save! I/O error')
		return false
	}
	e.filename = filename
	e.dirty = 0
	e.quit_times_left = quit_times
	editor_refresh_git_marks(mut e)
	editor_set_status_message(mut e, '${data.len} bytes written to disk')
	return true
}

fn editor_save(mut e EditorConfig) bool {
	mut filename := e.filename
	if filename == '' {
		editor_begin_prompt(mut e, .save_name, '> ', '')
		return false
	}

	return editor_save_to_path(mut e, filename)
}

fn parse_git_hunk_start(line string) int {
	plus := line.index('+') or { return 0 }
	mut end := plus + 1
	for end < line.len && line[end] >= `0` && line[end] <= `9` {
		end++
	}
	if end == plus + 1 {
		return 0
	}
	start := line[plus + 1..end].int()
	if start < 1 {
		return 1
	}
	return start
}

fn parse_git_diff_marks(diff string) []GitGutterMark {
	mut marks := []GitGutterMark{}
	mut new_line := 0
	mut pending_delete := 0
	for line in diff.split_into_lines() {
		if line.starts_with('@@ ') {
			if pending_delete > 0 {
				marks << GitGutterMark{
					line: pending_delete
					mark: '-'
				}
			}
			pending_delete = 0
			new_line = parse_git_hunk_start(line)
			continue
		}
		if new_line <= 0 {
			continue
		}
		if line.starts_with('+') && !line.starts_with('+++') {
			if pending_delete == new_line {
				marks << GitGutterMark{
					line: new_line
					mark: '~'
				}
				pending_delete = 0
			} else {
				if pending_delete > 0 {
					marks << GitGutterMark{
						line: pending_delete
						mark: '-'
					}
					pending_delete = 0
				}
				marks << GitGutterMark{
					line: new_line
					mark: '+'
				}
			}
			new_line++
		} else if line.starts_with('-') && !line.starts_with('---') {
			if pending_delete > 0 {
				marks << GitGutterMark{
					line: pending_delete
					mark: '-'
				}
			}
			pending_delete = new_line
		} else {
			if pending_delete > 0 {
				marks << GitGutterMark{
					line: pending_delete
					mark: '-'
				}
				pending_delete = 0
			}
			new_line++
		}
	}
	if pending_delete > 0 {
		marks << GitGutterMark{
			line: pending_delete
			mark: '-'
		}
	}
	return marks
}

fn git_mark_for_line(marks []GitGutterMark, line int) string {
	for mark in marks {
		if mark.line == line {
			return mark.mark
		}
	}
	return ''
}

fn editor_refresh_git_marks(mut e EditorConfig) {
	e.git_marks = []GitGutterMark{}
}

@[inline]
fn digit_count(n int) int {
	mut v := n
	if v < 1 {
		v = 1
	}
	mut digits := 1
	for v >= 10 {
		v /= 10
		digits++
	}
	return digits
}

fn editor_line_gutter_width(e EditorConfig) int {
	total_lines := if e.rows.len == 0 { 1 } else { e.rows.len }
	return digit_count(total_lines) + 2
}

@[inline]
fn editor_text_screencols(e EditorConfig) int {
	mut cols := e.screencols - editor_line_gutter_width(e)
	if cols < 1 {
		cols = 1
	}
	return cols
}

fn editor_append_line_gutter(e EditorConfig, mut ab strings.Builder, filerow int) {
	width := editor_line_gutter_width(e) - 2
	mut label := ''
	if filerow < e.rows.len {
		label = (filerow + 1).str()
	}
	for _ in label.len .. width {
		ab.write_u8(` `)
	}
	ab.write_string('\x1b[90m')
	ab.write_string(label)
	ab.write_string('\x1b[0m')
	mark := git_mark_for_line(e.git_marks, filerow + 1)
	if mark.len > 0 {
		match mark {
			'+' {
				ab.write_string('\x1b[42m \x1b[0m')
			}
			'~' {
				ab.write_string('\x1b[43m \x1b[0m')
			}
			'-' {
				ab.write_string('\x1b[41m \x1b[0m')
			}
			else {
				ab.write_u8(` `)
			}
		}
	} else {
		ab.write_u8(` `)
	}
	ab.write_u8(` `)
}

fn editor_find_literal(mut e EditorConfig, query string) bool {
	if query.len == 0 || e.rows.len == 0 {
		return false
	}
	mut current := e.cy
	for _ in 0 .. e.rows.len {
		row := e.rows[current]
		idx := row.render.bytestr().index(query) or { -1 }
		if idx != -1 {
			e.cy = current
			e.cx = editor_row_rx_to_cx(row, idx)
			e.rowoff = e.rows.len
			return true
		}
		current++
		if current >= e.rows.len {
			current = 0
		}
	}
	return false
}

fn editor_ensure_syntax(mut e EditorConfig) {
	if e.hl_disable {
		e.hl_source = 'disabled'
		return
	}
	if e.filename == e.hl_cache_path {
		return
	}
	e.hl_cache_path = e.filename
	editor_hl_carry_invalidate(mut e)
	if e.filename.len == 0 {
		e.hl_syn = CompiledSyntax{}
		e.hl_source = ''
		return
	}
	if s := load_syntax_for_path(e.filename) {
		e.hl_syn = s
		e.hl_source = s.source
	} else {
		e.hl_syn = CompiledSyntax{}
		e.hl_source = 'none'
	}
}

fn editor_ensure_hl_carry(mut e EditorConfig) {
	if e.hl_disable || e.hl_syn.rules.len == 0 {
		e.hl_carry_enter = [][]bool{}
		e.hl_carry_lines = e.rows.len
		e.hl_carry_rules = e.hl_syn.rules.len
		e.hl_carry_dirty_from = -1
		e.hl_carry_valid = true
		return
	}
	rl := e.hl_syn.rules.len

	if e.hl_carry_valid && e.hl_carry_dirty_from >= 0 && e.hl_carry_lines == e.rows.len
		&& e.hl_carry_rules == rl && e.hl_carry_enter.len == e.rows.len
		&& e.hl_carry_dirty_from < e.rows.len {
		for li in e.hl_carry_dirty_from .. e.rows.len {
			e.rows[li].hl_cached = false
			if li + 1 == e.rows.len {
				break
			}
			line := e.rows[li].render.bytestr()
			next := hl_carry_row(mut e.hl_syn, line, e.hl_carry_enter[li])
			// Several edits can arrive before a frame. Only reuse the untouched
			// suffix once its incoming multiline state matches the previous frame.
			if li >= e.hl_carry_dirty_last && next == e.hl_carry_enter[li + 1] {
				break
			}
			e.hl_carry_enter[li + 1] = next
		}
		e.hl_carry_dirty_from = -1
		return
	}

	if e.hl_carry_valid && e.hl_carry_dirty_from < 0 && e.hl_carry_lines == e.rows.len
		&& e.hl_carry_rules == rl {
		return
	}

	e.hl_carry_dirty_from = -1
	e.hl_carry_enter = [][]bool{cap: e.rows.len}
	for li in 0 .. e.rows.len {
		if li == 0 {
			e.hl_carry_enter << []bool{len: rl}
		} else {
			line := e.rows[li - 1].render.bytestr()
			e.hl_carry_enter << hl_carry_row(mut e.hl_syn, line, e.hl_carry_enter[li - 1])
		}
		e.rows[li].hl_cached = false
	}
	e.hl_carry_lines = e.rows.len
	e.hl_carry_rules = rl
	e.hl_carry_valid = true
}

fn editor_scroll(mut e EditorConfig) {
	e.rx = 0
	if e.cy < e.rows.len {
		e.rx = editor_row_cx_to_rx(e.rows[e.cy], e.cx)
	}
	if e.follow_cursor {
		if e.cy < e.rowoff {
			e.rowoff = e.cy
		}
		if e.cy >= e.rowoff + e.screenrows {
			e.rowoff = e.cy - e.screenrows + 1
		}
		if e.rx < e.coloff {
			e.coloff = e.rx
		}
		text_cols := editor_text_screencols(e)
		if e.rx >= e.coloff + text_cols {
			e.coloff = e.rx - text_cols + 1
		}
	}
}

fn editor_sel_rx_bounds(e EditorConfig, filerow int) (int, int, bool) {
	start, end, ok := editor_selection_bounds(e)
	if !ok || filerow < start.cy || filerow > end.cy || filerow >= e.rows.len {
		return 0, 0, false
	}
	row := e.rows[filerow]
	mut start_cx := 0
	mut end_cx := row.chars.len
	if filerow == start.cy {
		start_cx = start.cx
	}
	if filerow == end.cy {
		end_cx = end.cx
	}
	if start_cx == end_cx {
		return 0, 0, false
	}
	return editor_row_cx_to_rx(row, start_cx), editor_row_cx_to_rx(row, end_cx), true
}

fn draw_slice(mut e EditorConfig, mut ab strings.Builder, render string, filerow int, start int, len int, selected bool) {
	if len <= 0 {
		return
	}
	if selected {
		ab.write_string('\x1b[7m')
		ab.write_string(render[start..start + len])
		ab.write_string('\x1b[0m')
		return
	}
	if e.hl_syn.rules.len > 0 && !e.hl_disable {
		carry_in := if filerow < e.hl_carry_enter.len {
			e.hl_carry_enter[filerow]
		} else {
			[]bool{}
		}
		row := e.rows[filerow]
		if !row.hl_cached {
			owners, groups, _ := hl_fill_owners(mut e.hl_syn, render, carry_in)
			e.rows[filerow].hl_owners = owners
			e.rows[filerow].hl_groups = groups
			e.rows[filerow].hl_cached = true
		}
		owners := e.rows[filerow].hl_owners
		groups := e.rows[filerow].hl_groups
		hl_draw_line_slice_cached(owners, groups, render, start, len, mut ab)
	} else {
		ab.write_string(render[start..start + len])
	}
}

fn editor_draw_rows(mut e EditorConfig, mut ab strings.Builder) {
	editor_ensure_syntax(mut e)
	editor_ensure_hl_carry(mut e)
	for y in 0 .. e.screenrows {
		filerow := y + e.rowoff
		editor_append_line_gutter(e, mut ab, filerow)
		if filerow >= e.rows.len {
			// Keep empty rows visually blank like a plain editor.
		} else {
			render := e.rows[filerow].render.bytestr()
			mut len := render.len - e.coloff
			if len < 0 {
				len = 0
			}
			text_cols := editor_text_screencols(e)
			if len > text_cols {
				len = text_cols
			}
			if len > 0 {
				sel_start, sel_end, has_selection := editor_sel_rx_bounds(e, filerow)
				if !has_selection || sel_end <= e.coloff || sel_start >= e.coloff + len {
					coloff := e.coloff
					draw_slice(mut e, mut ab, render, filerow, coloff, len, false)
				} else {
					visible_start := e.coloff
					visible_end := e.coloff + len
					left_end := if sel_start > visible_start { sel_start } else { visible_start }
					right_start := if sel_end < visible_end { sel_end } else { visible_end }
					left_len := left_end - visible_start
					mid_len := right_start - left_end
					right_len := visible_end - right_start
					fr := filerow
					draw_slice(mut e, mut ab, render, fr, visible_start, left_len, false)
					draw_slice(mut e, mut ab, render, fr, left_end, mid_len, true)
					draw_slice(mut e, mut ab, render, fr, right_start, right_len, false)
				}
			}
		}
		ab.write_string('\x1b[K')
		ab.write_string('\r\n')
	}
}

fn editor_word_count_recompute(e EditorConfig) int {
	mut in_word := false
	mut words := 0
	for row in e.rows {
		for ch in row.chars {
			is_space := ch == ` ` || ch == `\t` || ch == `\n` || ch == `\r`
			if is_space {
				in_word = false
			} else if !in_word {
				in_word = true
				words++
			}
		}
		in_word = false
	}
	return words
}

fn editor_word_count_get(mut e EditorConfig) int {
	if e.words_dirty {
		e.word_count = editor_word_count_recompute(e)
		e.words_dirty = false
	}
	return e.word_count
}

fn editor_status_footer_parts(mut e EditorConfig) (string, string) {
	mut raw_left := ''
	if e.command_mode {
		raw_left = e.command_buffer
	} else if e.complete_active {
		raw_left = '${e.complete_idx + 1}/${e.complete_matches.len}  Up/Down select  Tab accept  Esc cancel'
	} else if time.now().unix() - e.statusmsg_time < 3 {
		raw_left = e.statusmsg
	}
	left_full := ui_sanitize_display(raw_left)

	filename := if e.filename == '' { '[No Name]' } else { e.filename }
	modified := if e.dirty > 0 { '*' } else { '' }
	total_lines := if e.rows.len == 0 { 1 } else { e.rows.len }
	wc := if e.command_mode {
		e.word_count
	} else {
		editor_word_count_get(mut e)
	}
	mut line_no := e.cy + 1
	if e.cy >= e.rows.len {
		line_no = total_lines
	}
	col_no := e.cx + 1
	right := if e.command_mode {
		ui_sanitize_display('${filename}${modified} ${wc}w L${line_no}/${total_lines} C${col_no}')
	} else {
		ui_sanitize_display('${filename}${modified} L${line_no}/${total_lines} C${col_no} ${wc}w')
	}
	if e.complete_active && !e.command_mode && left_full.len + right.len >= e.screencols {
		position := '${e.complete_idx + 1}/${e.complete_matches.len}'
		for hint in [left_full, '${position}  Tab accept  Esc cancel', position] {
			if hint.len <= e.screencols {
				return hint, ''
			}
		}
		return '', ''
	}
	return left_full, right
}

// One bottom line: reserve columns for dim metadata on the right; truncate command/status from the left.
fn editor_append_status_line(mut e EditorConfig, mut ab strings.Builder) {
	left_full, right := editor_status_footer_parts(mut e)

	mut max_left := e.screencols - right.len
	if max_left < 1 {
		max_left = 1
	}
	mut skip := 0
	mut visible := left_full
	if left_full.len > max_left {
		skip = left_full.len - max_left
		visible = left_full[skip..]
	}
	if e.command_mode {
		e.cmd_line_left_skip = skip
	} else {
		e.cmd_line_left_skip = 0
	}

	ab.write_string(visible)
	mut used := visible.len
	target := e.screencols - right.len
	for used < target {
		ab.write_u8(` `)
		used++
	}
	if right.len > 0 {
		ab.write_string('\x1b[90m')
		ab.write_string(right)
		ab.write_string('\x1b[0m')
	}
}

fn editor_footer_caret_column(mut e EditorConfig) int {
	if !e.command_mode {
		return 1
	}
	_, right := editor_status_footer_parts(mut e)
	mut max_left := e.screencols - right.len
	if max_left < 1 {
		max_left = 1
	}
	mut cx := e.cmd_caret_bytes - e.cmd_line_left_skip + 1
	if cx < 1 {
		cx = 1
	}
	if cx > max_left {
		cx = max_left
	}
	return cx
}

fn editor_draw_status_bar(mut e EditorConfig, mut ab strings.Builder) {
	editor_append_status_line(mut e, mut ab)
}

fn editor_draw_completions(e EditorConfig, mut ab strings.Builder, top int, left int) {
	if !e.complete_active || e.command_mode || e.screenrows < 2 || e.screencols < 4 {
		return
	}
	y := e.cy - e.rowoff
	if y < 0 || y >= e.screenrows { return }
	below := e.screenrows - y - 1
	count := min(6, min(e.complete_matches.len, max(y, below)))
	row := if below >= count { top + y + 1 } else { top + y - count }
	first := min(max(0, e.complete_idx - count / 2), e.complete_matches.len - count)
	mut width := 0
	for name in e.complete_matches[first..first + count] {
		width = max(width, name.len)
	}
	width = min(width, e.screencols - 3)
	x := editor_line_gutter_width(e) + e.rx - e.coloff - (e.cx - e.complete_start_cx)
	col := left + min(max(0, x - 2), e.screencols - width - 3)
	for i in first .. first + count {
		name := e.complete_matches[i]
		ab.write_string(term_move(row + i - first, col))
		ab.write_string(if i == e.complete_idx { '\x1b[7m> ' } else { '\x1b[40;37m  ' })
		ab.write_string(name[..min(name.len, width)])
		ab.write_string(' '.repeat(max(0, width - name.len) + 1))
		ab.write_string('\x1b[0m')
	}
}

fn editor_build_screen(mut e EditorConfig) string {
	editor_scroll(mut e)

	mut ab := strings.new_builder(4096)
	ab.write_string('\x1b[?25l')
	ab.write_string('\x1b[H')
	editor_draw_rows(mut e, mut ab)
	editor_draw_status_bar(mut e, mut ab)
	editor_draw_completions(e, mut ab, 1, 1)
	mut cursor_y := (e.cy - e.rowoff) + 1
	mut cursor_x := editor_line_gutter_width(e) + (e.rx - e.coloff) + 1
	mut cursor_visible := cursor_y >= 1 && cursor_y <= e.screenrows && cursor_x >= 1
		&& cursor_x <= e.screencols
	if e.command_mode {
		cursor_y = e.screenrows + 1
		cursor_x = editor_footer_caret_column(mut e)
		cursor_visible = true
	}
	if cursor_y < 1 {
		cursor_y = 1
	}
	if cursor_x < 1 {
		cursor_x = 1
	}
	if cursor_visible {
		ab.write_string('\x1b[${cursor_y};${cursor_x}H')
		ab.write_string('\x1b[?25h')
	}
	return ab.str()
}

fn term_move(row int, col int) string {
	return '\x1b[${row};${col}H'
}

fn editor_draw_at(mut e EditorConfig, mut ab strings.Builder, rect PaneRect) ScreenCursor {
	if rect.width < 1 || rect.height < 1 {
		return ScreenCursor{
			row: rect.row
			col: rect.col
		}
	}
	e.screencols = rect.width
	e.screenrows = rect.height - 1
	if e.screenrows < 1 {
		e.screenrows = 1
	}
	editor_scroll(mut e)
	editor_ensure_syntax(mut e)
	editor_ensure_hl_carry(mut e)
	for y in 0 .. e.screenrows {
		ab.write_string(term_move(rect.row + y, rect.col))
		filerow := y + e.rowoff
		editor_append_line_gutter(e, mut ab, filerow)
		mut used := editor_line_gutter_width(e)
		if filerow < e.rows.len {
			render := e.rows[filerow].render.bytestr()
			mut len := render.len - e.coloff
			if len < 0 {
				len = 0
			}
			text_cols := editor_text_screencols(e)
			if len > text_cols {
				len = text_cols
			}
			if len > 0 {
				sel_start, sel_end, has_selection := editor_sel_rx_bounds(e, filerow)
				if !has_selection || sel_end <= e.coloff || sel_start >= e.coloff + len {
					coloff := e.coloff
					draw_slice(mut e, mut ab, render, filerow, coloff, len, false)
				} else {
					visible_start := e.coloff
					visible_end := e.coloff + len
					left_end := if sel_start > visible_start { sel_start } else { visible_start }
					right_start := if sel_end < visible_end { sel_end } else { visible_end }
					left_len := left_end - visible_start
					mid_len := right_start - left_end
					right_len := visible_end - right_start
					fr := filerow
					draw_slice(mut e, mut ab, render, fr, visible_start, left_len, false)
					draw_slice(mut e, mut ab, render, fr, left_end, mid_len, true)
					draw_slice(mut e, mut ab, render, fr, right_start, right_len, false)
				}
				used += len
			}
		}
		for _ in used .. rect.width {
			ab.write_u8(` `)
		}
	}
	ab.write_string(term_move(rect.row + e.screenrows, rect.col))
	editor_draw_status_bar(mut e, mut ab)
	editor_draw_completions(e, mut ab, rect.row, rect.col)
	mut cursor_y := rect.row + (e.cy - e.rowoff)
	mut cursor_x := rect.col + editor_line_gutter_width(e) + (e.rx - e.coloff)
	mut cursor_visible := cursor_y >= rect.row && cursor_y < rect.row + e.screenrows
		&& cursor_x >= rect.col && cursor_x < rect.col + rect.width
	if e.command_mode {
		cursor_y = rect.row + e.screenrows
		cursor_x = rect.col + editor_footer_caret_column(mut e) - 1
		cursor_visible = true
	}
	if cursor_y < rect.row {
		cursor_y = rect.row
	}
	if cursor_y > rect.row + rect.height - 1 {
		cursor_y = rect.row + rect.height - 1
	}
	if cursor_x < rect.col {
		cursor_x = rect.col
	}
	if cursor_x > rect.col + rect.width - 1 {
		cursor_x = rect.col + rect.width - 1
	}
	return ScreenCursor{
		row:     cursor_y
		col:     cursor_x
		visible: cursor_visible
	}
}

fn editor_set_status_message(mut e EditorConfig, msg string) {
	e.statusmsg = ui_sanitize_display(msg)
	e.statusmsg_time = time.now().unix()
}

fn editor_move_cursor(mut e EditorConfig, key int) {
	match key {
		key_arrow_left {
			if e.cx != 0 {
				e.cx--
			} else if e.cy > 0 {
				e.cy--
				e.cx = e.rows[e.cy].chars.len
			}
		}
		key_arrow_right {
			if e.cy < e.rows.len {
				row_len := e.rows[e.cy].chars.len
				if e.cx < row_len {
					e.cx++
				} else if e.cx == row_len {
					e.cy++
					e.cx = 0
				}
			}
		}
		key_arrow_up {
			if e.cy != 0 {
				e.cy--
			}
		}
		key_arrow_down {
			if e.cy < e.rows.len {
				e.cy++
			}
		}
		else {}
	}

	row_len := if e.cy < e.rows.len { e.rows[e.cy].chars.len } else { 0 }
	if e.cx > row_len {
		e.cx = row_len
	}
}

fn editor_begin_prompt(mut e EditorConfig, kind EditorPromptKind, prefix string, text string) {
	e.command_mode = true
	e.prompt_kind = kind
	e.prompt_prefix = prefix
	e.prompt_text = text
	e.prompt_cx = text.len
	e.command_buffer = prefix + text
	e.cmd_caret_bytes = prefix.len + e.prompt_cx
}

fn editor_end_prompt(mut e EditorConfig) {
	e.command_mode = false
	e.command_buffer = ''
	e.prompt_kind = .none
	e.prompt_prefix = ''
	e.prompt_text = ''
	e.prompt_cx = 0
	e.cmd_caret_bytes = 0
}

fn editor_sync_prompt_display(mut e EditorConfig) {
	e.command_buffer = e.prompt_prefix + e.prompt_text
	e.cmd_caret_bytes = e.prompt_prefix.len + e.prompt_cx
}

fn editor_find_callback(mut e EditorConfig, query string, key int) {
	if key == int(`\r`) || key == int(`\n`) || key == int(`\x1b`) {
		e.find_last = -1
		e.find_direction = 1
		return
	} else if key == key_arrow_right || key == key_arrow_down {
		e.find_direction = 1
	} else if key == key_arrow_left || key == key_arrow_up {
		e.find_direction = -1
	} else {
		e.find_last = -1
		e.find_direction = 1
	}

	if e.find_last == -1 {
		e.find_direction = 1
	}
	mut current := e.find_last
	for _ in 0 .. e.rows.len {
		current += e.find_direction
		if current == -1 {
			current = e.rows.len - 1
		} else if current == e.rows.len {
			current = 0
		}

		row := e.rows[current]
		idx := row.render.bytestr().index(query) or { -1 }
		if idx != -1 {
			e.find_last = current
			e.cy = current
			e.cx = editor_row_rx_to_cx(row, idx)
			e.rowoff = e.rows.len
			break
		}
	}
}

fn editor_find(mut e EditorConfig) {
	e.find_saved_cx = e.cx
	e.find_saved_cy = e.cy
	e.find_saved_col = e.coloff
	e.find_saved_row = e.rowoff
	e.find_last = -1
	e.find_direction = 1
	editor_begin_prompt(mut e, .search, 'Search: ', '')
}

fn editor_command_bar(mut e EditorConfig) bool {
	editor_begin_prompt(mut e, .command, ': ', '')
	return true
}

fn editor_cancel_prompt(mut e EditorConfig) {
	if e.prompt_kind == .search {
		e.cx = e.find_saved_cx
		e.cy = e.find_saved_cy
		e.coloff = e.find_saved_col
		e.rowoff = e.find_saved_row
	}
	editor_end_prompt(mut e)
	editor_set_status_message(mut e, '')
}

fn editor_submit_prompt(mut e EditorConfig) bool {
	kind := e.prompt_kind
	input := e.prompt_text
	editor_end_prompt(mut e)
	match kind {
		.command {
			e.submitted_command = input
			e.has_submitted_command = true
			return true
		}
		.search {
			return true
		}
		.save_name {
			if input.len > 0 {
				editor_save_to_path(mut e, input)
			}
			return true
		}
		.none {
			return true
		}
	}
}

fn editor_prompt_insert(mut e EditorConfig, text string) {
	if text.len == 0 {
		return
	}
	e.prompt_text = e.prompt_text[..e.prompt_cx] + text + e.prompt_text[e.prompt_cx..]
	e.prompt_cx += text.len
	editor_sync_prompt_display(mut e)
	if e.prompt_kind == .search {
		editor_find_callback(mut e, e.prompt_text, 0)
	}
}

fn prompt_delete_word_backward(mut e EditorConfig) {
	start := word_start_before_cx(e.prompt_text, e.prompt_cx)
	if start == e.prompt_cx {
		return
	}
	e.prompt_text = e.prompt_text[..start] + e.prompt_text[e.prompt_cx..]
	e.prompt_cx = start
}

fn prompt_delete_word_forward(mut e EditorConfig) {
	end := word_end_after_cx(e.prompt_text, e.prompt_cx)
	if end == e.prompt_cx {
		return
	}
	e.prompt_text = e.prompt_text[..e.prompt_cx] + e.prompt_text[end..]
}

fn editor_prompt_key(mut e EditorConfig, key int) bool {
	match key {
		key_arrow_left {
			if e.prompt_kind == .search {
				editor_find_callback(mut e, e.prompt_text, key)
			} else if e.prompt_cx > 0 {
				e.prompt_cx--
			}
		}
		key_arrow_right {
			if e.prompt_kind == .search {
				editor_find_callback(mut e, e.prompt_text, key)
			} else if e.prompt_cx < e.prompt_text.len {
				e.prompt_cx++
			}
		}
		key_arrow_up, key_arrow_down {
			if e.prompt_kind == .search {
				editor_find_callback(mut e, e.prompt_text, key)
			}
		}
		key_home {
			e.prompt_cx = 0
		}
		key_end {
			e.prompt_cx = e.prompt_text.len
		}
		key_del {
			if e.prompt_cx < e.prompt_text.len {
				e.prompt_text = e.prompt_text[..e.prompt_cx] + e.prompt_text[e.prompt_cx + 1..]
				if e.prompt_kind == .search {
					editor_find_callback(mut e, e.prompt_text, key)
				}
			}
		}
		key_delete_word_backward, ctrl_key(`w`) {
			prompt_delete_word_backward(mut e)
			if e.prompt_kind == .search {
				editor_find_callback(mut e, e.prompt_text, key)
			}
		}
		key_delete_word_forward {
			prompt_delete_word_forward(mut e)
			if e.prompt_kind == .search {
				editor_find_callback(mut e, e.prompt_text, key)
			}
		}
		key_delete_line {
			if e.prompt_cx > 0 {
				e.prompt_text = e.prompt_text[e.prompt_cx..]
				e.prompt_cx = 0
				if e.prompt_kind == .search {
					editor_find_callback(mut e, e.prompt_text, key)
				}
			}
		}
		ctrl_key(`h`), int(`\x7f`) {
			if e.prompt_cx > 0 {
				e.prompt_text = e.prompt_text[..e.prompt_cx - 1] + e.prompt_text[e.prompt_cx..]
				e.prompt_cx--
				if e.prompt_kind == .search {
					editor_find_callback(mut e, e.prompt_text, key)
				}
			}
		}
		int(`\x1b`) {
			editor_cancel_prompt(mut e)
			return true
		}
		int(`\r`), int(`\n`) {
			if e.prompt_text.len != 0 || e.prompt_kind == .search || e.prompt_kind == .command {
				return editor_submit_prompt(mut e)
			}
		}
		else {}
	}

	editor_sync_prompt_display(mut e)
	return true
}

fn editor_run_command(mut e EditorConfig, input string) bool {
	cmdline := input.trim_space()
	if cmdline.len == 0 {
		return true
	}
	parts := cmdline.split(' ')
	cmd := parts[0].to_lower()
	args := if parts.len > 1 { cmdline[cmd.len + 1..].trim_space() } else { '' }

	match cmd {
		'q', 'quit', 'exit', 'x' {
			if e.dirty > 0 {
				msg := 'Unsaved changes. Use :q! (quit!) or Ctrl-Q to force.'
				editor_set_status_message(mut e, msg)
				return true
			}
			print('\x1b[2J')
			print('\x1b[H')
			return false
		}
		'q!', 'quit!', 'exit!', 'x!' {
			print('\x1b[2J')
			print('\x1b[H')
			return false
		}
		'wq' {
			saved := if args.len > 0 {
				editor_save_to_path(mut e, args)
			} else {
				editor_save(mut e)
			}
			if !saved {
				return true
			}
			if e.dirty > 0 {
				return true
			}
			print('\x1b[2J')
			print('\x1b[H')
			return false
		}
		'w', 'write', 'save' {
			if args.len > 0 {
				editor_save_to_path(mut e, args)
			} else {
				editor_save(mut e)
			}
		}
		'saveas' {
			if args.len == 0 {
				editor_set_status_message(mut e, 'Usage: saveas <path>')
				return true
			}
			editor_save_to_path(mut e, args)
		}
		'open', 'o', 'open!', 'o!' {
			if args.len == 0 {
				editor_set_status_message(mut e, 'Usage: open <path>')
				return true
			}
			if e.dirty > 0 && cmd != 'open!' && cmd != 'o!' {
				editor_set_status_message(mut e, 'Unsaved changes. Use open! to discard.')
				return true
			}
			editor_open_into_buffer(mut e, args) or {
				editor_set_status_message(mut e, 'Open failed: ${err.msg()}')
				return true
			}
			editor_set_status_message(mut e, 'Opened ${args}')
		}
		'find', '/' {
			if args.len == 0 {
				editor_find(mut e)
				return true
			}
			if editor_find_literal(mut e, args) {
				editor_set_status_message(mut e, 'Found "${args}"')
			} else {
				editor_set_status_message(mut e, 'No match for "${args}"')
			}
		}
		'goto', 'g' {
			if args.len == 0 {
				editor_set_status_message(mut e, 'Usage: goto <line>')
				return true
			}
			if !is_unsigned_decimal_int_string(args) {
				editor_set_status_message(mut e, 'goto expects a positive integer line number')
				return true
			}
			line := args.trim_space().int()
			if line <= 0 {
				editor_set_status_message(mut e, 'Invalid line number')
				return true
			}
			mut target := line - 1
			if target > e.rows.len {
				target = e.rows.len
			}
			e.cy = target
			if e.cy < e.rows.len && e.cx > e.rows[e.cy].chars.len {
				e.cx = e.rows[e.cy].chars.len
			}
			editor_set_status_message(mut e, 'Moved to line ${target + 1}')
		}
		'help' {
			msg := 'emmet lsp open/o right/left/top/bottom buffer/b bnext/bprev close git refresh write/save find goto/g syntax quit'
			editor_set_status_message(mut e, msg)
		}
		'syntax' {
			editor_ensure_syntax(mut e)
			if e.hl_disable {
				msg := 'Syntax highlighting disabled. Unset NO_COLOR, VRO_NO_HL, or use VRO_FORCE_COLOR=1.'
				editor_set_status_message(mut e, msg)
			} else if e.hl_syn.rules.len == 0 {
				editor_set_status_message(mut e, 'Syntax: none for ${e.filename}')
			} else {
				msg := 'Syntax: ${e.hl_syn.rules.len} rules from ${e.hl_source}'
				editor_set_status_message(mut e, msg)
			}
		}
		else {
			editor_set_status_message(mut e, 'Unknown command: ${cmd}')
		}
	}

	return true
}

fn editor_complete_reset(mut e EditorConfig) {
	e.complete_active = false
	e.complete_matches = []string{}
	e.complete_idx = 0
	e.complete_start_cx = 0
}

fn emmet_is_void(tag string) bool {
	t := tag.to_lower()
	return match t {
		'area', 'base', 'br', 'col', 'embed', 'hr', 'img', 'input', 'link', 'meta', 'param',
		'source', 'track', 'wbr' {
			true
		}
		else {
			false
		}
	}
}

@[inline]
fn is_word_byte(c u8) bool {
	return (c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`) || (c >= `0` && c <= `9`) || c == `_`
}

fn indent_inner_spaces(n int) string {
	if n <= 0 {
		return ''
	}
	mut b := strings.new_builder(n)
	for _ in 0 .. n {
		b.write_u8(` `)
	}
	return b.str()
}

fn editor_try_emmet_tab(mut e EditorConfig) bool {
	if e.selection_active || e.cy >= e.rows.len {
		return false
	}
	syntax := match os.file_ext(e.filename).to_lower() {
		'.html', '.htm' { 'html' }
		'.jsx', '.tsx' { 'jsx' }
		'.css', '.scss', '.less' { 'css' }
		'.sass' { 'sass' }
		'.styl', '.stylus' { 'stylus' }
		else { return false }
	}
	line := e.rows[e.cy].chars.bytestr()
	if editor_expand_emmet(mut e, line, syntax) {
		return true
	}
	if syntax != 'html' || e.cx != line.len {
		return false
	}
	mut start := e.cx
	for start > 0 && is_word_byte(line[start - 1]) {
		start--
	}
	if start == e.cx {
		return false
	}
	tag := line[start..e.cx]
	for i in 0 .. start {
		ch := line[i]
		if ch != ` ` && ch != `\t` {
			return false
		}
	}
	for i in 0 .. tag.len {
		c := tag[i]
		is_ok := (c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`)
			|| (c >= `0` && c <= `9`) || c == `-`
		if !is_ok {
			return false
		}
	}
	ltag := tag.to_lower()
	indent_prefix := line[..start]
	if emmet_is_void(ltag) {
		newline := '${indent_prefix}<${ltag}>'
		mut row := e.rows[e.cy]
		row.chars = newline.bytes()
		editor_update_row(mut row)
		e.rows[e.cy] = row
		e.cx = row.chars.len
		e.dirty++
		e.words_dirty = true
		editor_hl_carry_mark_dirty_tail(mut e, e.cy)
		editor_complete_reset(mut e)
		return true
	}
	line1 := '${indent_prefix}<${ltag}>'
	line2 := indent_prefix + indent_inner_spaces(tab_stop)
	line3 := '${indent_prefix}</${ltag}>'
	editor_del_row(mut e, e.cy)
	editor_insert_row(mut e, e.cy, line1)
	editor_insert_row(mut e, e.cy + 1, line2)
	editor_insert_row(mut e, e.cy + 2, line3)
	e.cy = e.cy + 1
	e.cx = e.rows[e.cy].chars.len
	e.words_dirty = true
	editor_hl_carry_mark_dirty_tail(mut e, e.cy - 2)
	editor_complete_reset(mut e)
	return true
}

fn word_bounds_before_cx(line string, cx int) (int, int) {
	mut end := cx
	if end > line.len {
		end = line.len
	}
	mut start := end
	for start > 0 && is_word_byte(line[start - 1]) {
		start--
	}
	return start, end
}

fn word_start_before_cx(line string, cx int) int {
	mut start := cx
	if start > line.len {
		start = line.len
	}
	for start > 0 && !is_word_byte(line[start - 1]) {
		start--
	}
	for start > 0 && is_word_byte(line[start - 1]) {
		start--
	}
	return start
}

fn word_end_after_cx(line string, cx int) int {
	mut end := cx
	if end < 0 {
		end = 0
	}
	if end > line.len {
		end = line.len
	}
	for end < line.len && !is_word_byte(line[end]) {
		end++
	}
	for end < line.len && is_word_byte(line[end]) {
		end++
	}
	return end
}

fn word_bounds_at_cx(line string, cx int) (int, int) {
	if line.len == 0 {
		return 0, 0
	}
	mut pos := cx
	if pos >= line.len {
		pos = line.len - 1
	}
	if pos < 0 {
		pos = 0
	}
	if !is_word_byte(line[pos]) {
		return pos, pos + 1
	}
	mut start := pos
	for start > 0 && is_word_byte(line[start - 1]) {
		start--
	}
	mut end := pos + 1
	for end < line.len && is_word_byte(line[end]) {
		end++
	}
	return start, end
}

fn is_sentence_end_byte(b u8) bool {
	return b == `.` || b == `!` || b == `?`
}

fn sentence_bounds_at_cx(line string, cx int) (int, int) {
	if line.len == 0 {
		return 0, 0
	}
	mut pos := cx
	if pos >= line.len {
		pos = line.len - 1
	}
	if pos < 0 {
		pos = 0
	}
	mut start := pos
	for start > 0 {
		prev := line[start - 1]
		if is_sentence_end_byte(prev) {
			break
		}
		start--
	}
	for start < line.len && (line[start] == ` ` || line[start] == `\t`) {
		start++
	}
	mut end := pos
	for end < line.len && !is_sentence_end_byte(line[end]) {
		end++
	}
	if end < line.len {
		end++
	}
	return start, end
}

fn editor_select_word_at(mut e EditorConfig, pos CursorPos) {
	if pos.cy >= e.rows.len {
		editor_clear_selection(mut e)
		return
	}
	line := e.rows[pos.cy].chars.bytestr()
	start, end := word_bounds_at_cx(line, pos.cx)
	editor_set_cursor(mut e, CursorPos{
		cy: pos.cy
		cx: end
	})
	editor_set_selection(mut e, CursorPos{
		cy: pos.cy
		cx: start
	}, CursorPos{
		cy: pos.cy
		cx: end
	})
}

fn editor_select_sentence_at(mut e EditorConfig, pos CursorPos) {
	if pos.cy >= e.rows.len {
		editor_clear_selection(mut e)
		return
	}
	line := e.rows[pos.cy].chars.bytestr()
	start, end := sentence_bounds_at_cx(line, pos.cx)
	editor_set_cursor(mut e, CursorPos{
		cy: pos.cy
		cx: end
	})
	editor_set_selection(mut e, CursorPos{
		cy: pos.cy
		cx: start
	}, CursorPos{
		cy: pos.cy
		cx: end
	})
}

fn editor_delete_word_backward(mut e EditorConfig) {
	if editor_delete_selection(mut e) {
		editor_clear_selection(mut e)
		return
	}
	if e.cy >= e.rows.len {
		editor_del_char(mut e)
		return
	}
	if e.cx == 0 {
		editor_del_char(mut e)
		return
	}
	line := e.rows[e.cy].chars.bytestr()
	start := word_start_before_cx(line, e.cx)
	if start == e.cx {
		return
	}
	mut row := e.rows[e.cy]
	row.chars = line[..start].bytes()
	row.chars << line[e.cx..].bytes()
	editor_update_row(mut row)
	e.rows[e.cy] = row
	e.cx = start
	e.dirty++
	e.words_dirty = true
	editor_hl_carry_mark_dirty_tail(mut e, e.cy)
}

fn editor_delete_word_forward(mut e EditorConfig) {
	if editor_delete_selection(mut e) {
		editor_clear_selection(mut e)
		return
	}
	if e.cy >= e.rows.len {
		return
	}
	line := e.rows[e.cy].chars.bytestr()
	end := word_end_after_cx(line, e.cx)
	if end == e.cx {
		if e.cx == line.len && e.cy + 1 < e.rows.len {
			editor_move_cursor(mut e, key_arrow_right)
			editor_del_char(mut e)
		}
		return
	}
	mut row := e.rows[e.cy]
	row.chars = line[..e.cx].bytes()
	row.chars << line[end..].bytes()
	editor_update_row(mut row)
	e.rows[e.cy] = row
	e.dirty++
	e.words_dirty = true
	editor_hl_carry_mark_dirty_tail(mut e, e.cy)
}

fn editor_delete_line_before_cursor(mut e EditorConfig) {
	if editor_delete_selection(mut e) {
		editor_clear_selection(mut e)
		return
	}
	if e.cy >= e.rows.len || e.cx == 0 {
		return
	}
	line := e.rows[e.cy].chars.bytestr()
	mut row := e.rows[e.cy]
	row.chars = line[e.cx..].bytes()
	editor_update_row(mut row)
	e.rows[e.cy] = row
	e.cx = 0
	e.dirty++
	e.words_dirty = true
	editor_hl_carry_mark_dirty_tail(mut e, e.cy)
}

fn editor_collect_buffer_words(e EditorConfig, prefix string) []string {
	mut seen := map[string]bool{}
	mut out := []string{}
	for row in e.rows {
		line := row.chars.bytestr()
		mut i := 0
		for i < line.len {
			if !is_word_byte(line[i]) {
				i++
				continue
			}
			mut j := i
			for j < line.len && is_word_byte(line[j]) {
				j++
			}
			w := line[i..j]
			if w.len > prefix.len && w.starts_with(prefix) && !seen[w] {
				seen[w] = true
				out << w
			}
			i = j
		}
	}
	out.sort()
	return out
}

fn editor_prepare_completion(mut e EditorConfig) {
	if e.cy >= e.rows.len {
		return
	}
	line := e.rows[e.cy].chars.bytestr()
	if e.complete_matches.len == 0 {
		start, end := word_bounds_before_cx(line, e.cx)
		if start == end {
			editor_set_status_message(mut e, 'No word at cursor')
			return
		}
		prefix := line[start..end]
		e.complete_start_cx = start
		e.complete_matches = editor_collect_buffer_words(e, prefix)
		if e.complete_matches.len == 0 {
			editor_set_status_message(mut e, 'No completions')
			e.complete_active = false
			return
		}
	}
	e.complete_idx = 0
	e.complete_active = true
	editor_set_status_message(mut e, '')
}

fn editor_accept_completion(mut e EditorConfig) {
	repl := e.complete_matches[e.complete_idx]
	start := e.complete_start_cx
	old_end := e.cx
	line := e.rows[e.cy].chars.bytestr()
	if old_end < start || old_end > line.len {
		editor_complete_reset(mut e)
		return
	}
	left := line[..start]
	right := line[old_end..]
	newl := left + repl + right
	mut row := e.rows[e.cy]
	row.chars = newl.bytes()
	editor_update_row(mut row)
	e.rows[e.cy] = row
	e.cx = start + repl.len
	e.dirty++
	e.words_dirty = true
	editor_hl_carry_mark_dirty_tail(mut e, e.cy)
	editor_complete_reset(mut e)
	editor_set_status_message(mut e, 'Completed ${repl}')
}

fn editor_mouse_pos(mut e EditorConfig, term_row int, term_col int) CursorPos {
	filerow := e.rowoff + term_row - 1
	if filerow < 0 {
		return CursorPos{}
	}
	if filerow >= e.rows.len {
		return CursorPos{
			cy: e.rows.len
			cx: 0
		}
	}
	mut rx := e.coloff + term_col - editor_line_gutter_width(e) - 1
	if rx < 0 {
		rx = 0
	}
	row := e.rows[filerow]
	return CursorPos{
		cy: filerow
		cx: editor_row_rx_to_cx(row, rx)
	}
}

fn editor_click_from_mouse(mut e EditorConfig, term_row int, term_col int) {
	if e.command_mode {
		return
	}
	if term_row < 1 || term_row > e.screenrows {
		return
	}
	editor_set_cursor(mut e, editor_mouse_pos(mut e, term_row, term_col))
	editor_clear_selection(mut e)
	editor_complete_reset(mut e)
}

fn editor_mouse_click_count(mut e EditorConfig, pos CursorPos, now_ms i64) int {
	if cursor_pos_equal(e.last_click_pos, pos) && now_ms - e.last_click_ms <= mouse_multi_click_ms {
		e.click_count++
	} else {
		e.click_count = 1
	}
	if e.click_count > 3 {
		e.click_count = 1
	}
	e.last_click_pos = pos
	e.last_click_ms = now_ms
	return e.click_count
}

fn editor_begin_mouse_selection_at(mut e EditorConfig, term_row int, term_col int, extend bool, now_ms i64) {
	if e.command_mode || term_row < 1 || term_row > e.screenrows {
		return
	}
	pos := editor_mouse_pos(mut e, term_row, term_col)
	clicks := editor_mouse_click_count(mut e, pos, now_ms)
	if clicks == 2 {
		editor_select_word_at(mut e, pos)
		editor_complete_reset(mut e)
		return
	}
	if clicks == 3 {
		editor_select_sentence_at(mut e, pos)
		editor_complete_reset(mut e)
		return
	}
	anchor := editor_clamp_pos(e, CursorPos{
		cy: e.cy
		cx: e.cx
	})
	editor_set_cursor(mut e, pos)
	if !extend {
		e.select_anchor = pos
	} else if !e.selection_active {
		e.select_anchor = anchor
	}
	e.select_cursor = pos
	e.mouse_down_pos = pos
	e.mouse_down_row = term_row
	e.mouse_down_col = term_col
	e.mouse_pending = true
	e.selection_active = true
	e.selecting = true
	editor_complete_reset(mut e)
}

fn editor_begin_mouse_selection(mut e EditorConfig, term_row int, term_col int, extend bool) {
	editor_begin_mouse_selection_at(mut e, term_row, term_col, extend, time.now().unix_milli())
}

fn editor_mouse_drag_far_enough(e EditorConfig, term_row int, term_col int) bool {
	dy := if term_row >= e.mouse_down_row {
		term_row - e.mouse_down_row
	} else {
		e.mouse_down_row - term_row
	}
	dx := if term_col >= e.mouse_down_col {
		term_col - e.mouse_down_col
	} else {
		e.mouse_down_col - term_col
	}
	return dy >= 1 || dx >= 1
}

fn editor_drag_mouse_selection(mut e EditorConfig, term_row int, term_col int, force bool) {
	if e.command_mode || !e.selecting {
		return
	}
	if e.mouse_pending && !force && !editor_mouse_drag_far_enough(e, term_row, term_col) {
		return
	}
	e.mouse_pending = false
	e.click_count = 0
	mut row := term_row
	if row < 1 {
		if e.rowoff > 0 {
			e.rowoff--
		}
		row = 1
	}
	if row > e.screenrows {
		if e.rowoff + e.screenrows < e.rows.len {
			e.rowoff++
		}
		row = e.screenrows
	}
	pos := editor_mouse_pos(mut e, row, term_col)
	editor_set_cursor(mut e, pos)
	editor_update_selection_cursor(mut e)
}

fn editor_end_mouse_selection(mut e EditorConfig) {
	if !e.selecting {
		return
	}
	if e.mouse_pending {
		editor_set_cursor(mut e, e.mouse_down_pos)
		editor_clear_selection(mut e)
		editor_complete_reset(mut e)
		return
	}
	e.selecting = false
	e.mouse_pending = false
	_, _, ok := editor_selection_bounds(e)
	if !ok {
		editor_clear_selection(mut e)
	}
}

fn sgr_scroll_direction(utf8 string) tui.Direction {
	if utf8.len < 6 || utf8[0] != 0x1b || utf8[1] != `[` || utf8[2] != `<` {
		return .unknown
	}
	mut semi := -1
	for i in 3 .. utf8.len {
		if utf8[i] == `;` {
			semi = i
			break
		}
	}
	if semi <= 3 {
		return .unknown
	}
	button := utf8[3..semi].int()
	if button < 64 || button > 95 {
		return .unknown
	}
	return match button & 3 {
		0 { .up }
		1 { .down }
		2 { .left }
		3 { .right }
		else { .unknown }
	}
}

fn editor_scroll_mouse(mut e EditorConfig, direction tui.Direction) {
	match direction {
		.down {
			if e.rowoff + e.screenrows < e.rows.len {
				e.rowoff++
				e.follow_cursor = false
			}
		}
		.up {
			if e.rowoff > 0 {
				e.rowoff--
				e.follow_cursor = false
			}
		}
		.left {
			if e.coloff > 0 {
				e.coloff--
				e.follow_cursor = false
			}
		}
		.right {
			e.coloff++
			e.follow_cursor = false
		}
		.unknown {}
	}
}

fn editor_insert_tab_or_spaces(mut e EditorConfig) {
	editor_complete_reset(mut e)
	if e.cy == e.rows.len {
		editor_insert_row(mut e, e.rows.len, '')
	}
	row := e.rows[e.cy]
	pos := editor_row_cx_to_rx(row, e.cx)
	mut n := tab_stop - (pos % tab_stop)
	if n == 0 {
		n = tab_stop
	}
	for _ in 0 .. n {
		editor_insert_char(mut e, ` `)
	}
}

// editor_dedent_line removes up to tab_stop leading spaces from the current line.
fn editor_dedent_line(mut e EditorConfig) {
	if e.cy >= e.rows.len {
		return
	}
	mut row := e.rows[e.cy]
	mut removed := 0
	for removed < tab_stop && removed < row.chars.len && row.chars[removed] == ` ` {
		removed++
	}
	if removed == 0 {
		return
	}
	// Delete leading spaces directly from the row.
	mut new_chars := []u8{cap: row.chars.len - removed}
	new_chars << row.chars[removed..]
	row.chars = new_chars
	editor_update_row(mut row)
	e.rows[e.cy] = row
	if e.cx > e.rows[e.cy].chars.len {
		e.cx = e.rows[e.cy].chars.len
	}
	e.dirty++
	editor_hl_carry_mark_dirty_tail(mut e, e.cy)
}

fn editor_handle_ctrl_q(mut e EditorConfig) bool {
	if e.dirty == 0 {
		return false
	}
	e.quit_times_left--
	if e.quit_times_left > 0 {
		press_word := if e.quit_times_left == 1 { 'press' } else { 'presses' }
		msg := 'Unsaved (${e.quit_times_left} more Ctrl-Q ${press_word} forces quit)'
		editor_set_status_message(mut e, msg)
		return true
	}
	return false
}

fn editor_write_system_clipboard(text string) bool {
	if os.getenv('VRO_NO_SYSTEM_CLIPBOARD') == '1' {
		return false
	}
	$if headless ? {
		return false
	} $else {
		mut cb := clipboard.new()
		defer {
			cb.destroy()
		}
		if !cb.is_available() {
			return false
		}
		return cb.copy(text)
	}
}

fn editor_read_system_clipboard() string {
	if os.getenv('VRO_NO_SYSTEM_CLIPBOARD') == '1' {
		return ''
	}
	$if headless ? {
		return ''
	} $else {
		mut cb := clipboard.new()
		defer {
			cb.destroy()
		}
		if !cb.is_available() {
			return ''
		}
		return cb.paste()
	}
}

fn editor_insert_text(mut e EditorConfig, text string) {
	for b in text.bytes() {
		if b == `\n` {
			editor_insert_newline(mut e)
		} else if b != `\r` {
			editor_insert_char(mut e, b)
		}
	}
}

fn editor_process_key(mut e EditorConfig, c int, text string) bool {
	if e.command_mode {
		if text.len > 0 {
			if tui_text_has_control_bytes(text) {
				return editor_process_local_termui_bytes(mut e, text)
			}
			if c != int(`\r`) && c != int(`\n`) && c != int(`\x1b`) && c != int(`\x7f`)
				&& c != int(`\t`) && c != ctrl_key(`h`) {
				editor_prompt_insert(mut e, text)
				return true
			}
		}
		return editor_prompt_key(mut e, c)
	}
	if e.complete_active {
		if c in [ctrl_key(`n`), key_arrow_down, key_arrow_up] {
			n := e.complete_matches.len
			e.complete_idx = (e.complete_idx + if c == key_arrow_up { n - 1 } else { 1 }) % n
			return true
		}
		if c !in [int(`\t`), int(`\r`), int(`\n`)] {
			editor_complete_reset(mut e)
			if c == int(`\x1b`) { return true }
		}
	}
	if c == ctrl_key(`q`) {
		return editor_handle_ctrl_q(mut e)
	}
	if c == ctrl_key(`z`) {
		editor_undo(mut e)
		return true
	}
	if c == ctrl_key(`y`) {
		editor_redo(mut e)
		return true
	}
	if c == ctrl_key(`c`) {
		editor_copy_selection(mut e)
		return true
	}
	if c == ctrl_key(`s`) {
		_ = editor_save(mut e)
		return true
	}
	if c == ctrl_key(`f`) {
		editor_find(mut e)
		return true
	}
	if c == ctrl_key(`e`) {
		return editor_command_bar(mut e)
	}
	// Navigation-only keys never change text; skip snapshot entirely.
	match c {
		key_arrow_up, key_arrow_down, key_arrow_left, key_arrow_right, key_shift_arrow_up,
		key_shift_arrow_down, key_shift_arrow_left, key_shift_arrow_right, key_home, key_end,
		key_page_up, key_page_down, ctrl_key(`l`), int(`\x1b`) {
			editor_complete_reset(mut e)
			e.follow_cursor = true
			match c {
				key_home {
					editor_clear_selection(mut e)
					e.cx = 0
				}
				key_end {
					editor_clear_selection(mut e)
					if e.cy < e.rows.len {
						e.cx = e.rows[e.cy].chars.len
					}
				}
				key_page_up, key_page_down {
					editor_clear_selection(mut e)
					if c == key_page_up {
						e.cy = e.rowoff
					} else {
						e.cy = e.rowoff + e.screenrows - 1
						if e.cy > e.rows.len {
							e.cy = e.rows.len
						}
					}
					for _ in 0 .. e.screenrows {
						editor_move_cursor(mut e, if c == key_page_up {
							key_arrow_up
						} else {
							key_arrow_down
						})
					}
				}
				key_arrow_up, key_arrow_down, key_arrow_left, key_arrow_right {
					editor_clear_selection(mut e)
					editor_move_cursor(mut e, c)
				}
				key_shift_arrow_up, key_shift_arrow_down, key_shift_arrow_left,
				key_shift_arrow_right {
					editor_begin_keyboard_selection(mut e)
					editor_move_cursor(mut e, match c {
						key_shift_arrow_up { key_arrow_up }
						key_shift_arrow_down { key_arrow_down }
						key_shift_arrow_left { key_arrow_left }
						else { key_arrow_right }
					})
					editor_update_selection_cursor(mut e)
				}
				else {}
			}

			return true
		}
		else {}
	}

	if c == ctrl_key(`n`) {
		e.follow_cursor = true
		editor_prepare_completion(mut e)
		if e.complete_matches.len != 1 { return true }
	}
	snap_before := editor_snapshot(e)
	dirty_before := e.dirty
	match c {
		ctrl_key(`x`) {
			editor_complete_reset(mut e)
			editor_cut_selection(mut e)
		}
		ctrl_key(`v`) {
			mut paste_text := editor_read_system_clipboard()
			if paste_text.len == 0 {
				paste_text = e.clipboard
			}
			if paste_text.len > 0 {
				editor_complete_reset(mut e)
				editor_insert_text(mut e, paste_text)
			}
		}
		int(`\r`), int(`\n`), int(`\t`), ctrl_key(`n`) {
			e.follow_cursor = true
			if e.complete_active {
				editor_accept_completion(mut e)
			} else if c != int(`\t`) {
				editor_insert_newline(mut e)
			} else if !editor_try_emmet_tab(mut e) {
				editor_insert_tab_or_spaces(mut e)
			}
		}
		key_shift_tab {
			e.follow_cursor = true
			editor_complete_reset(mut e)
			editor_dedent_line(mut e)
		}
		key_del, ctrl_key(`h`), int(`\x7f`) {
			e.follow_cursor = true
			editor_complete_reset(mut e)
			if c == key_del && !e.selection_active {
				editor_move_cursor(mut e, key_arrow_right)
			}
			if c == key_del || !editor_try_pair_backspace(mut e) {
				editor_del_char(mut e)
			}
		}
		key_delete_word_backward, ctrl_key(`w`) {
			e.follow_cursor = true
			editor_complete_reset(mut e)
			editor_delete_word_backward(mut e)
		}
		key_delete_word_forward {
			e.follow_cursor = true
			editor_complete_reset(mut e)
			editor_delete_word_forward(mut e)
		}
		key_delete_line {
			e.follow_cursor = true
			editor_complete_reset(mut e)
			editor_delete_line_before_cursor(mut e)
		}
		ctrl_key(`u`) {
			e.follow_cursor = true
			editor_complete_reset(mut e)
			editor_delete_line_before_cursor(mut e)
		}
		else {
			if text.len > 0 || (c >= 32 && c <= 126) {
				e.follow_cursor = true
				editor_complete_reset(mut e)
				typed := if text.len > 0 { text } else { u8(c).ascii_str() }
				if typed.len != 1 || !editor_try_pair(mut e, typed[0]) {
					editor_insert_text(mut e, typed)
				}
			}
		}
	}

	if e.dirty != dirty_before {
		e.undo_stack << snap_before
		if e.undo_stack.len > undo_stack_max {
			e.undo_stack.delete(0)
		}
		e.redo_stack = []EditorSnapshot{}
	}
	if e.dirty != dirty_before || e.dirty == 0 {
		e.quit_times_left = quit_times
	}
	return true
}

struct VroApp {
mut:
	lsp_session   ?LspSession
	lsp_request   ?LspRequest
	emmet_install ?&os.Process
	tui           &tui.Context = unsafe { nil }
	buffers       []EditorConfig
	panes         []EditorPane
	active_pane   int
	screenrows    int
	screencols    int
	needs_redraw  bool = true
	should_quit   bool
}

fn editor_new() EditorConfig {
	mut e := EditorConfig{
		quit_times_left: quit_times
		hl_disable:      os.getenv('VRO_NO_HL') == '1'
	}
	if os.getenv('VRO_FORCE_COLOR') != '1' && os.getenv('NO_COLOR').len > 0 {
		e.hl_disable = true
	}
	return e
}

fn vro_app_new() VroApp {
	mut app := VroApp{
		screenrows: 24
		screencols: 80
	}
	vro_app_ensure_default_buffer(mut app)
	return app
}

fn vro_app_ensure_default_buffer(mut app VroApp) {
	if app.buffers.len == 0 {
		app.buffers << editor_new()
	}
	if app.panes.len == 0 {
		app.panes << EditorPane{
			buffer: 0
			split:  .root
		}
		app.active_pane = 0
	}
}

fn app_active_buffer_index(app VroApp) int {
	if app.panes.len == 0 || app.active_pane < 0 || app.active_pane >= app.panes.len {
		return 0
	}
	idx := app.panes[app.active_pane].buffer
	if idx < 0 || idx >= app.buffers.len {
		return 0
	}
	return idx
}

fn app_active_editor(mut app VroApp) EditorConfig {
	vro_app_ensure_default_buffer(mut app)
	return app.buffers[app_active_buffer_index(app)]
}

fn app_set_status_message(mut app VroApp, msg string) {
	idx := app_active_buffer_index(app)
	editor_set_status_message(mut app.buffers[idx], msg)
}

fn app_open_file_as_buffer(mut app VroApp, path string) int {
	mut e := editor_new()
	editor_open(mut e, path) or {
		e.filename = path
		editor_set_status_message(mut e, 'New file: ${path}')
	}
	app.buffers << e
	return app.buffers.len - 1
}

fn vro_app_open_args(mut app VroApp, files []string) {
	app.buffers = []EditorConfig{}
	app.panes = []EditorPane{}
	app.active_pane = 0
	if files.len == 0 {
		vro_app_ensure_default_buffer(mut app)
		return
	}
	for path in files {
		app_open_file_as_buffer(mut app, path)
	}
	app.panes << EditorPane{
		buffer: 0
		split:  .root
	}
}

fn app_command_parts(input string) (string, string) {
	cmdline := input.trim_space()
	if cmdline.len == 0 {
		return '', ''
	}
	parts := cmdline.split(' ')
	cmd := parts[0].to_lower()
	args := if parts.len > 1 { cmdline[cmd.len + 1..].trim_space() } else { '' }
	return cmd, args
}

fn is_terminal_command_name(s string) bool {
	return s in ['sh', 'bash', 'zsh', 'fish', 'nu']
}

fn app_split_open(mut app VroApp, split EditorPaneSplit, path string) bool {
	if path.len == 0 {
		app_set_status_message(mut app, 'Usage: split <path>')
		return true
	}
	if is_terminal_command_name(path) {
		app_set_status_message(mut app, 'Terminal panes are not supported yet')
		return true
	}
	buf := app_open_file_as_buffer(mut app, path)
	app.panes.insert(app.active_pane + 1, EditorPane{
		buffer: buf
		split:  split
	})
	app.active_pane++
	app_set_status_message(mut app, 'Opened ${path}')
	return true
}

fn app_switch_buffer(mut app VroApp, target int) {
	if target < 0 || target >= app.buffers.len {
		app_set_status_message(mut app, 'Invalid buffer')
		return
	}
	app.panes[app.active_pane].buffer = target
	editor_set_status_message(mut app.buffers[target], 'Buffer ${target + 1}/${app.buffers.len}')
}

fn app_run_command(mut app VroApp, input string) bool {
	vro_app_ensure_default_buffer(mut app)
	cmd, args := app_command_parts(input)
	if cmd.len == 0 {
		return true
	}
	match cmd {
		'lsp' {
			app_configure_lsp(mut app, args)
			return true
		}
		'emmet' {
			msg := app_install_emmet(mut app, args) or { err.msg() }
			app_set_status_message(mut app, msg)
			return true
		}
		'left' {
			return app_split_open(mut app, .left, args)
		}
		'right' {
			return app_split_open(mut app, .right, args)
		}
		'top' {
			return app_split_open(mut app, .top, args)
		}
		'bottom' {
			return app_split_open(mut app, .bottom, args)
		}
		'buffer', 'b' {
			if args.len == 0 {
				app_set_status_message(mut app, 'Usage: buffer <n|path>')
				return true
			}
			if is_unsigned_decimal_int_string(args) {
				app_switch_buffer(mut app, args.int() - 1)
				return true
			}
			for i, b in app.buffers {
				if b.filename == args || os.base(b.filename) == args {
					app_switch_buffer(mut app, i)
					return true
				}
			}
			app_set_status_message(mut app, 'No buffer: ${args}')
			return true
		}
		'bnext', 'bn' {
			app_switch_buffer(mut app, (app_active_buffer_index(app) + 1) % app.buffers.len)
			return true
		}
		'bprev', 'bp' {
			cur := app_active_buffer_index(app)
			next := if cur == 0 { app.buffers.len - 1 } else { cur - 1 }
			app_switch_buffer(mut app, next)
			return true
		}
		'close' {
			if app.panes.len > 1 {
				app.panes.delete(app.active_pane)
				if app.active_pane >= app.panes.len {
					app.active_pane = app.panes.len - 1
				}
			} else {
				app_set_status_message(mut app, 'Cannot close last pane')
			}
			return true
		}
		'git' {
			if args == 'refresh' || args.len == 0 {
				app_set_status_message(mut app, 'Git gutter refresh is disabled')
			} else {
				app_set_status_message(mut app, 'Usage: git refresh')
			}
			return true
		}
		else {}
	}

	idx := app_active_buffer_index(app)
	return editor_run_command(mut app.buffers[idx], input)
}

fn app_consume_submitted_command(mut app VroApp) bool {
	idx := app_active_buffer_index(app)
	if !app.buffers[idx].has_submitted_command {
		return true
	}
	cmd := app.buffers[idx].submitted_command
	app.buffers[idx].submitted_command = ''
	app.buffers[idx].has_submitted_command = false
	return app_run_command(mut app, cmd)
}

fn editor_sync_terminal_size(mut e EditorConfig, width int, height int) {
	mut rows := height - 1
	if rows < 1 {
		rows = 1
	}
	mut cols := width
	if cols < 1 {
		cols = 1
	}
	e.screenrows = rows
	e.screencols = cols
}

fn app_sync_terminal_size(mut app VroApp, width int, height int) {
	app.screencols = if width < 1 { 1 } else { width }
	app.screenrows = if height < 1 { 1 } else { height }
	if app.panes.len <= 1 {
		idx := app_active_buffer_index(app)
		editor_sync_terminal_size(mut app.buffers[idx], width, height)
	}
}

fn app_layout_rects(app VroApp) []PaneRect {
	width := if app.screencols < 1 { 1 } else { app.screencols }
	height := if app.screenrows < 1 { 1 } else { app.screenrows }
	if app.panes.len <= 1 {
		return [
			PaneRect{
				row:    1
				col:    1
				width:  width
				height: height
			},
		]
	}
	if app.panes.len == 2 {
		second := app.panes[1].split
		match second {
			.right {
				left_w := width / 2
				right_w := width - left_w
				return [
					PaneRect{
						row:    1
						col:    1
						width:  left_w
						height: height
					},
					PaneRect{
						row:    1
						col:    left_w + 1
						width:  right_w
						height: height
					},
				]
			}
			.left {
				left_w := width / 2
				right_w := width - left_w
				return [
					PaneRect{
						row:    1
						col:    left_w + 1
						width:  right_w
						height: height
					},
					PaneRect{
						row:    1
						col:    1
						width:  left_w
						height: height
					},
				]
			}
			.top {
				top_h := height / 2
				bottom_h := height - top_h
				return [
					PaneRect{
						row:    top_h + 1
						col:    1
						width:  width
						height: bottom_h
					},
					PaneRect{
						row:    1
						col:    1
						width:  width
						height: top_h
					},
				]
			}
			else {
				top_h := height / 2
				bottom_h := height - top_h
				return [
					PaneRect{
						row:    1
						col:    1
						width:  width
						height: top_h
					},
					PaneRect{
						row:    top_h + 1
						col:    1
						width:  width
						height: bottom_h
					},
				]
			}
		}
	}
	mut rects := []PaneRect{}
	mut remaining := height
	for pi in 0 .. app.panes.len {
		mut pane_h := remaining / (app.panes.len - pi)
		if pane_h < 1 {
			pane_h = 1
		}
		rects << PaneRect{
			row:    height - remaining + 1
			col:    1
			width:  width
			height: pane_h
		}
		remaining -= pane_h
	}
	return rects
}

fn app_build_screen(mut app VroApp) string {
	vro_app_ensure_default_buffer(mut app)
	if app.panes.len <= 1 {
		idx := app_active_buffer_index(app)
		editor_sync_terminal_size(mut app.buffers[idx], app.screencols, app.screenrows)
		return editor_build_screen(mut app.buffers[idx])
	}
	mut ab := strings.new_builder(4096)
	ab.write_string('\x1b[?25l')
	ab.write_string('\x1b[H\x1b[J')
	rects := app_layout_rects(app)
	mut cursor := ScreenCursor{
		row:     1
		col:     1
		visible: false
	}
	for pi, pane in app.panes {
		idx := if pane.buffer >= 0 && pane.buffer < app.buffers.len { pane.buffer } else { 0 }
		if pi < rects.len {
			next_cursor := editor_draw_at(mut app.buffers[idx], mut ab, rects[pi])
			if pi == app.active_pane {
				cursor = next_cursor
			}
		}
	}
	if cursor.visible {
		ab.write_string(term_move(cursor.row, cursor.col))
		ab.write_string('\x1b[?25h')
	}
	return ab.str()
}

fn app_pane_at(app VroApp, row int, col int) (int, PaneRect) {
	rects := app_layout_rects(app)
	for i, rect in rects {
		if row >= rect.row && row < rect.row + rect.height && col >= rect.col
			&& col < rect.col + rect.width {
			return i, rect
		}
	}
	if app.active_pane >= 0 && app.active_pane < rects.len {
		return app.active_pane, rects[app.active_pane]
	}
	if rects.len > 0 {
		return 0, rects[0]
	}
	return 0, PaneRect{
		row:    1
		col:    1
		width:  app.screencols
		height: app.screenrows
	}
}

fn app_local_mouse(app VroApp, row int, col int) MouseTarget {
	pane, rect := app_pane_at(app, row, col)
	local_row := row - rect.row + 1
	local_col := col - rect.col + 1
	return MouseTarget{
		pane:      pane
		local_row: local_row
		local_col: local_col
		rect:      rect
	}
}

fn app_prepare_mouse_editor(mut app VroApp, pane int, rect PaneRect) int {
	if pane >= 0 && pane < app.panes.len {
		app.active_pane = pane
	}
	idx := app_active_buffer_index(app)
	app.buffers[idx].screencols = rect.width
	app.buffers[idx].screenrows = rect.height - 1
	if app.buffers[idx].screenrows < 1 {
		app.buffers[idx].screenrows = 1
	}
	return idx
}

fn app_mouse_down(mut app VroApp, row int, col int, extend bool) {
	target := app_local_mouse(app, row, col)
	idx := app_prepare_mouse_editor(mut app, target.pane, target.rect)
	local_row := target.local_row
	local_col := target.local_col
	editor_begin_mouse_selection(mut app.buffers[idx], local_row, local_col, extend)
}

fn app_mouse_drag(mut app VroApp, row int, col int) {
	target := app_local_mouse(app, row, col)
	idx := app_prepare_mouse_editor(mut app, target.pane, target.rect)
	local_row := target.local_row
	local_col := target.local_col
	editor_drag_mouse_selection(mut app.buffers[idx], local_row, local_col, false)
}

fn app_mouse_up(mut app VroApp, row int, col int) {
	target := app_local_mouse(app, row, col)
	idx := app_prepare_mouse_editor(mut app, target.pane, target.rect)
	local_row := target.local_row
	local_col := target.local_col
	editor_drag_mouse_selection(mut app.buffers[idx], local_row, local_col, false)
	editor_end_mouse_selection(mut app.buffers[idx])
}

fn app_mouse_scroll(mut app VroApp, row int, col int, dir tui.Direction) {
	target := app_local_mouse(app, row, col)
	idx := app_prepare_mouse_editor(mut app, target.pane, target.rect)
	editor_scroll_mouse(mut app.buffers[idx], dir)
}

fn app_process_key(mut app VroApp, key int, text string) bool {
	idx := app_active_buffer_index(app)
	if key == ctrl_key(`n`) && app_start_lsp(mut app, false) {
		return true
	}
	keep := editor_process_key(mut app.buffers[idx], key, text)
	if !keep {
		return false
	}
	return app_consume_submitted_command(mut app)
}

fn app_process_local_termui_bytes(mut app VroApp, text string) bool {
	idx := app_active_buffer_index(app)
	keep := editor_process_local_termui_bytes(mut app.buffers[idx], text)
	if !keep {
		return false
	}
	return app_consume_submitted_command(mut app)
}

fn tui_key_to_editor_key(ev &tui.Event) int {
	code_int := int(ev.code)
	if ev.modifiers.has(.shift) {
		match ev.code {
			.left {
				return key_shift_arrow_left
			}
			.right {
				return key_shift_arrow_right
			}
			.up {
				return key_shift_arrow_up
			}
			.down {
				return key_shift_arrow_down
			}
			.tab {
				return key_shift_tab
			}
			else {}
		}
	}
	if (ev.modifiers.has(.ctrl) || ev.modifiers.has(.alt)) && ev.code == .delete {
		return key_delete_word_forward
	}
	if (ev.modifiers.has(.ctrl) || ev.modifiers.has(.alt)) && ev.code == .backspace {
		return key_delete_word_backward
	}
	if ev.modifiers.has(.ctrl) && code_int >= int(tui.KeyCode.a) && code_int <= int(tui.KeyCode.z) {
		return ctrl_key(u8(code_int))
	}
	if ev.code == .null {
		if ev.utf8 in ['\x1b[27u', '\x1b[27;1u'] {
			return int(`\x1b`)
		}
		if ev.ascii == 127 || ev.ascii == 8 {
			return int(`\x7f`)
		}
	}
	return match ev.code {
		.enter {
			int(`\r`)
		}
		.escape {
			int(`\x1b`)
		}
		.tab {
			int(`\t`)
		}
		.backspace {
			int(`\x7f`)
		}
		.delete {
			key_del
		}
		.left {
			key_arrow_left
		}
		.right {
			key_arrow_right
		}
		.up {
			key_arrow_up
		}
		.down {
			key_arrow_down
		}
		.home {
			key_home
		}
		.end {
			key_end
		}
		.page_up {
			key_page_up
		}
		.page_down {
			key_page_down
		}
		else {
			int(ev.ascii)
		}
	}
}

fn tui_key_text(ev &tui.Event) string {
	if ev.modifiers.has(.ctrl) || ev.modifiers.has(.alt) {
		return ''
	}
	// Don't return raw escape sequences (kitty CSI u format) as insertable text.
	// When a terminal uses the kitty keyboard protocol, ev.utf8 may contain the
	// raw CSI u sequence instead of the actual character. Fall through to ev.ascii.
	if ev.utf8.len > 0 && ev.utf8[0] != 0x1b && ev.code != .enter && ev.code != .tab
		&& ev.code != .backspace && ev.code != .delete && ev.code != .escape {
		return ev.utf8
	}
	if ev.ascii >= 32 && ev.ascii <= 126 {
		return ev.ascii.ascii_str()
	}
	return ''
}

fn tui_text_has_control_bytes(text string) bool {
	for b in text.bytes() {
		if b < 32 || b == 127 {
			return true
		}
	}
	return false
}

fn tui_control_byte_to_editor_key(b u8) int {
	return match b {
		9 {
			int(`\t`)
		}
		10, 13 {
			int(`\r`)
		}
		27 {
			int(`\x1b`)
		}
		127 {
			int(`\x7f`)
		}
		1...8, 11...12, 14...26 {
			ctrl_key(96 | b)
		}
		else {
			0
		}
	}
}

fn tui_csi_sequence_to_editor_key(seq string) int {
	// Try exact match first for common sequences.
	match seq {
		'\x1b[27u', '\x1b[27;1u' { return int(`\x1b`) }
		// Kitty keyboard protocol CSI u sequences (fallback for terminals
		// where V's tui doesn't parse them and they reach the raw byte handler)
		'\x1b[9u', '\x1b[9;1u' { return int(`\t`) }
		'\x1b[13u', '\x1b[13;1u' { return int(`\r`) }
		'\x1b[127u', '\x1b[127;1u', '\x1b[8u', '\x1b[8;1u' { return int(`\x7f`) }
		'\x1b[A', '\x1bOA', '\x1b[1;A' { return key_arrow_up }
		'\x1b[B', '\x1bOB', '\x1b[1;B' { return key_arrow_down }
		'\x1b[C', '\x1bOC', '\x1b[1;C' { return key_arrow_right }
		'\x1b[D', '\x1bOD', '\x1b[1;D' { return key_arrow_left }
		'\x1b[H', '\x1bOH', '\x1b[1~', '\x1b[7~' { return key_home }
		'\x1b[F', '\x1bOF', '\x1b[4~', '\x1b[8~' { return key_end }
		'\x1b[3~' { return key_del }
		'\x1b[5~' { return key_page_up }
		'\x1b[6~' { return key_page_down }
		'\x1b[1;2A' { return key_shift_arrow_up }
		'\x1b[1;2B' { return key_shift_arrow_down }
		'\x1b[1;2C' { return key_shift_arrow_right }
		'\x1b[1;2D' { return key_shift_arrow_left }
		'\x1b[3;5~' { return key_delete_word_forward }
		'\x1b\x7f' { return key_delete_word_backward }
		else {}
	}

	// Try parsing as a kitty CSI u sequence with functional key codepoints.
	key := kitty_csi_u_to_editor_key(seq)
	if key != 0 {
		return key
	}
	return 0
}

// kitty_csi_u_to_editor_key parses CSI u sequences with kitty functional key
// codepoints (57344+) that V's tui doesn't recognise. Most functional keys
// (arrows, F1-F12, Home/End, PageUp/Down, Insert, Delete) use traditional CSI
// sequences even under the kitty protocol — only F13-F35, lock keys, and
// keypad keys use CSI u codepoints in the 57344+ range.
// See https://sw.kovidgoyal.net/kitty/keyboard-protocol/
fn kitty_csi_u_to_editor_key(seq string) int {
	if seq.len < 6 || seq[0] != 0x1b || seq[1] != `[` || seq[seq.len - 1] != `u` {
		return 0
	}
	body := seq[2..seq.len - 1]
	parts := body.split(';')
	if parts.len < 1 {
		return 0
	}
	codepoint := parts[0].split(':')[0].int()
	// F13-F35 (57376-57398) and other functional keys in the PUA range.
	// vro doesn't have key codes for these yet — return 0 to silently ignore.
	_ = codepoint
	return 0
}

fn tui_escape_sequence_end(text string, start int) int {
	if start + 1 >= text.len || text[start] != 0x1b {
		return start + 1
	}
	next := text[start + 1]
	if next == `[` {
		if start + 2 < text.len && text[start + 2] == `M` {
			// X10 mouse event: \x1b[M + 3 byte-sized data values
			mut end := start + 6
			if end > text.len {
				end = text.len
			}
			return end
		}
		mut i := start + 2
		for i < text.len {
			b := text[i]
			if (b >= `A` && b <= `Z`) || (b >= `a` && b <= `z`) || b == `~` {
				return i + 1
			}
			i++
		}
		return text.len
	}
	if next == `O` {
		if start + 2 < text.len {
			return start + 3
		}
		return text.len
	}
	if next == 0x7f {
		return start + 2
	}
	return start + 1
}

fn editor_process_local_termui_bytes(mut e EditorConfig, text string) bool {
	mut plain := []u8{}
	mut i := 0
	for i < text.len {
		b := text[i]
		if b == 0x1b {
			end := tui_escape_sequence_end(text, i)
			if end > i + 1 {
				seq := text[i..end]
				key := tui_csi_sequence_to_editor_key(seq)
				if key != 0 {
					if plain.len > 0 {
						if !editor_process_key(mut e, 0, plain.bytestr()) {
							return false
						}
						plain.clear()
					}
					if !editor_process_key(mut e, key, '') {
						return false
					}
				}
				i = end
				continue
			}
		}
		key := tui_control_byte_to_editor_key(b)
		if key == 0 {
			plain << b
			i++
			continue
		}
		if plain.len > 0 {
			if !editor_process_key(mut e, 0, plain.bytestr()) {
				return false
			}
			plain.clear()
		}
		if !editor_process_key(mut e, key, '') {
			return false
		}
		i++
	}
	if plain.len > 0 {
		return editor_process_key(mut e, 0, plain.bytestr())
	}
	return true
}

fn vro_event(ev &tui.Event, x voidptr) {
	mut app := unsafe { &VroApp(x) }
	// Never apply a reply after the user edits, moves, or switches panes.
	if app.lsp_request != none && ev.typ in [.key_down, .mouse_down, .mouse_drag, .mouse_up,
		.mouse_scroll] {
		app_poll_lsp(mut app, true)
	}
	match ev.typ {
		.key_down {
			mut keep_running := true
			// When V's tui has already parsed the key (ev.code != .null), use the
			// parsed event path. Only fall back to raw byte handling when the tui
			// could not identify the key. This is critical for terminals using the
			// Kitty keyboard protocol (e.g. Ghostty), where Enter is sent as
			// \x1b[13u and V's tui correctly sets ev.code = .enter, but ev.utf8
			// still contains the raw escape sequence with control bytes.
			if !ev.modifiers.has(.ctrl) && !ev.modifiers.has(.alt) && ev.code == .null
				&& tui_text_has_control_bytes(ev.utf8) {
				keep_running = app_process_local_termui_bytes(mut app, ev.utf8)
			} else {
				key := tui_key_to_editor_key(ev)
				text := tui_key_text(ev)
				keep_running = app_process_key(mut app, key, text)
				// term.ui can deliver Ctrl-N and subsequent typing in one read.
				if ev.utf8.len > 1 && ev.utf8[0] == ctrl_key(`n`) {
					if app.lsp_request != none {
						app_poll_lsp(mut app, true)
					}
					keep_running = app_process_local_termui_bytes(mut app, ev.utf8[1..])
				}
			}
			if !keep_running {
				app.should_quit = true
			}
			app.needs_redraw = true
		}
		.mouse_down {
			if ev.button == .left {
				app_mouse_down(mut app, ev.y, ev.x, ev.modifiers.has(.shift))
				app.needs_redraw = true
			}
		}
		.mouse_drag {
			if ev.button == .left {
				app_mouse_drag(mut app, ev.y, ev.x)
				app.needs_redraw = true
			}
		}
		.mouse_up {
			app_mouse_up(mut app, ev.y, ev.x)
			app.needs_redraw = true
		}
		.mouse_scroll {
			// TUI maps SGR buttons 64-95 to up/down only (never left/right),
			// so parse the raw escape sequence to get the actual direction.
			mut dir := sgr_scroll_direction(ev.utf8)
			if dir == .unknown {
				dir = ev.direction
			}
			app_mouse_scroll(mut app, ev.y, ev.x, dir)
			app.needs_redraw = true
		}
		.resized {
			app_sync_terminal_size(mut app, ev.width, ev.height)
			vro_apply_mouse_mode()
			app.needs_redraw = true
		}
		else {}
	}
}

fn vro_apply_mouse_mode() {
	if os.getenv('VRO_NO_MOUSE').len == 0 {
		print('\x1b[?1003l\x1b[?1000l\x1b[?1002h\x1b[?1006h')
		flush_stdout()
	} else {
		print('\x1b[?1003l\x1b[?1002l\x1b[?1000l\x1b[?1006l')
		flush_stdout()
	}
}

fn vro_init(_ voidptr) {
	// A cancelled helper can exit while the document pipe is being written.
	os.signal_ignore(.pipe)
	$if macos {
		// Older term.ui versions register Linux SIGTSTP (20) on macOS, where
		// it is SIGCHLD. Finishing a helper must not pause the terminal.
		os.signal_opt(unsafe { os.Signal(C.SIGCHLD) }, fn (_ os.Signal) {}) or {}
	}
	vro_apply_mouse_mode()
}

fn vro_cleanup(_ voidptr) {
	print('\x1b[?1003l\x1b[?1002l\x1b[?1000l\x1b[?1006l\x1b[?25h')
	flush_stdout()
}

fn vro_exit(x voidptr) {
	mut app := unsafe { &VroApp(x) }
	app.should_quit = true
	app_stop_lsp(mut app)
	vro_cleanup(x)
	exit(0)
}

fn vro_frame(x voidptr) {
	mut app := unsafe { &VroApp(x) }
	if session := app.lsp_session {
		idx := app_active_buffer_index(app)
		if idx != session.buffer || app.buffers[idx].filename != session.filename {
			app_stop_lsp(mut app)
		}
	}
	if app.lsp_request != none {
		app_poll_lsp(mut app, false)
	}
	if app.emmet_install != none {
		app_poll_emmet(mut app)
	}
	app_sync_terminal_size(mut app, app.tui.window_width, app.tui.window_height)
	if app.needs_redraw {
		app.tui.write(app_build_screen(mut app))
		app.tui.flush()
		app.needs_redraw = false
	}
	if app.should_quit {
		vro_exit(x)
	}
	$if macos || linux {
		// A negative descriptor is ignored until a language server is active.
		wake := if session := app.lsp_session { session.wake.read_fd } else { -1 }
		mut fds := [C.pollfd{ fd: 0, events: i16(C.POLLIN) },
			C.pollfd{ fd: wake, events: i16(C.POLLIN) }]!
		timeout := if app.emmet_install != none { 8 } else { 100 }
		if C.poll(&fds[0], 2, timeout) > 0 {
			if fds[0].revents & (C.POLLHUP | C.POLLERR | C.POLLNVAL) != 0 {
				vro_exit(x)
			}
			if fds[1].revents & C.POLLIN != 0 {
				mut signals := [64]u8{}
				C.read(wake, &signals[0], signals.len)
			}
		}
	}
}

fn print_vro_version() {
	println('vro ${vro_version}')
}

fn print_vro_help() {
	println('vro ${vro_version} - minimal terminal text editor')
	println('')
	println('Usage: vro [options] [file ...]')
	println('')
	println('Options:')
	println('  -h, -help, --help     Show this help and exit')
	println('  -version, --version   Print version and exit')
	println('')
	println('Keys:')
	println('  Ctrl-S  save       Ctrl-Q  quit (press three times if dirty)')
	println('  Ctrl-F  find       Ctrl-E  command bar (:w, :q, :open, ...)')
	println('  Ctrl-Z  undo       Ctrl-Y  redo')
	println('  Ctrl-C  copy       Ctrl-X  cut')
	println('  Ctrl-V  paste      Ctrl-N  complete from buffer or configured LSP')
	println('  Ctrl-E  lsp (show detected server), lsp auto, lsp off or lsp <server> [args]')
	println('  Ctrl-U  delete to line start')
	println('  Ctrl-W / Option-Delete  delete previous word')
	println('  Ctrl-Delete             delete next word')
	println('  Shift-arrows select when the terminal sends them')
	println('')
	println('Editing: Tab expands lone HTML tags or indents. V and VSH pair quotes and brackets.')
	println('Line numbers in the left gutter. Mouse: drag select, double-click word, triple-click sentence.')
	println('')
	println('Env:')
	println('  VRO_EMMET=/path/to/expand.js  override the adapter installed with Ctrl-E emmet')
	println('  VRO_NO_MOUSE=1              disable mouse')
	println('  VRO_NO_SYSTEM_CLIPBOARD=1   disable OS clipboard')
	println('  NO_COLOR / VRO_NO_HL=1      disable highlighting')
	println('  VRO_FORCE_COLOR=1             force color')
}

fn cli_early_exit(args []string) bool {
	if args.len < 2 {
		return false
	}
	match args[1] {
		'-version', '--version' {
			print_vro_version()
			return true
		}
		'-h', '-help', '--help' {
			print_vro_help()
			return true
		}
		else {}
	}

	return false
}

fn main() {
	args := os.args
	if cli_early_exit(args) {
		exit(0)
	}

	mut app := &VroApp{}
	vro_app_open_args(mut app, args[1..])

	// On Unix poll provides the wait, so disable term.ui's extra frame sleep.
	frame_rate := $if macos || linux { 1_000_000 } $else { 120 }
	app.tui = tui.init(
		user_data:            app
		init_fn:              vro_init
		cleanup_fn:           vro_cleanup
		event_fn:             vro_event
		frame_fn:             vro_frame
		window_title:         'vro'
		hide_cursor:          false
		capture_events:       true
		buffer_size:          tui_buffer_size
		frame_rate:           frame_rate
		// vro emits ANSI directly. Avoid term.ui's cursor-response probe, but
		// leave its non-terminal error intact for redirected input/output.
		skip_init_checks:     os.is_atty(0) != 0 && os.is_atty(1) != 0
		use_alternate_buffer: true
	)
	app.tui.run() or {
		eprintln(err.msg())
		exit(1)
	}
}
