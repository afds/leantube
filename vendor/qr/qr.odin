/*
 * QR Code generator library (Odin)
 *
 * Ported from Project Nayuki's QR Code generator library (MIT License).
 * https://www.nayuki.io/page/qr-code-generator-library
 *
 * Copyright (c) Project Nayuki. (MIT License)
 *
 * Permission is hereby granted, free of charge, to any person obtaining a copy of
 * this software and associated documentation files (the "Software"), to deal in
 * the Software without restriction, including without limitation the rights to
 * use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of
 * the Software, and to permit persons to whom the Software is furnished to do so,
 * subject to the following conditions:
 * - The above copyright notice and this permission notice shall be included in
 *   all copies or substantial portions of the Software.
 * - The Software is provided "as is", without warranty of any kind, express or
 *   implied, including but not limited to the warranties of merchantability,
 *   fitness for a particular purpose and noninfringement. In no event shall the
 *   authors or copyright holders be liable for any claim, damages or other
 *   liability, whether in an action of contract, tort or otherwise, arising from,
 *   out of or in connection with the Software or the use or other dealings in the
 *   Software.
 */

package qr

import "base:intrinsics"
import "core:io"
import "core:slice"
import "core:strconv"

// The minimum and maximum version numbers supported in the QR Code Model 2 standard.
VERSION_MIN :: 1
VERSION_MAX :: 40

// The worst-case number of bytes needed to store one QR Code (version 40 = 3918 bytes).
BUFFER_LEN_MAX :: ((VERSION_MAX * 4 + 17) * (VERSION_MAX * 4 + 17) + 7) / 8 + 1

// Calculates the number of bytes needed to store any QR Code up to and including
// the given version number. Requires VERSION_MIN <= version <= VERSION_MAX.
buffer_len_for_version :: #force_inline proc "contextless" (version: int) -> int {
	size := version * 4 + 17
	return (size * size + 7) / 8 + 1
}

// The error correction level in a QR Code symbol, in ascending order of error protection.
Ecc :: enum u8 {
	Low      = 0, // Tolerates about  7% erroneous codewords
	Medium   = 1, // Tolerates about 15% erroneous codewords
	Quartile = 2, // Tolerates about 25% erroneous codewords
	High     = 3, // Tolerates about 30% erroneous codewords
}

// The mask pattern used in a QR Code symbol.
Mask :: enum i8 {
	Auto   = -1, // Automatically select an appropriate mask pattern
	Mask_0 = 0,
	Mask_1 = 1,
	Mask_2 = 2,
	Mask_3 = 3,
	Mask_4 = 4,
	Mask_5 = 5,
	Mask_6 = 6,
	Mask_7 = 7,
}

// Describes how a segment's data bits are interpreted.
Mode :: enum u8 {
	Numeric      = 0x1,
	Alphanumeric = 0x2,
	Byte         = 0x4,
	Kanji        = 0x8,
	Eci          = 0x7,
}

// A segment of character/binary/control data in a QR Code symbol.
Segment :: struct {
	// The mode indicator of this segment.
	mode:       Mode,

	// Length of unencoded data: characters for numeric/alphanumeric/kanji,
	// bytes for byte mode, and 0 for ECI mode.
	num_chars:  int,

	// Data bits packed in bitwise big endian. Can be nil/empty if bit_length is 0.
	data:       []u8,

	// Number of valid data bits used in data (0 <= bit_length <= 32767).
	bit_length: int,
}

@(private = "file")
MAX_GRID_SIZE :: VERSION_MAX * 4 + 17
@(private = "file")
MAX_PADDED_LINES :: ((MAX_GRID_SIZE + 7) / 8) * 8

// 192-bit row/column bitset (177 max modules + 14 bits padding for N3 finder scoring).
@(private = "file")
Bits :: [3]u64

@(private = "file")
REED_SOLOMON_DEGREE_MAX :: 30

@(private = "file")
PENALTY_N1 :: 3
@(private = "file")
PENALTY_N2 :: 3
@(private = "file")
PENALTY_N3 :: 40
@(private = "file")
PENALTY_N4 :: 10

// Cell bit flags for the unpacked working grid:
// bit 0: module color (0 = light, 1 = dark)
// bit 1: function module flag (0 = data/codeword, 1 = function)
@(private = "file")
CELL_FUNC_LIGHT :: u8(0b10)
@(private = "file")
CELL_FUNC_DARK :: u8(0b11)

// odinfmt: disable
@(private = "package", rodata)
ECC_CODEWORDS_PER_BLOCK := [Ecc][40]u8{
	// Version:   1,  2,  3,  4,  5,  6,  7,  8,  9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 36, 37, 38, 39, 40
	.Low      = { 7, 10, 15, 20, 26, 18, 20, 24, 30, 18, 20, 24, 26, 30, 22, 24, 28, 30, 28, 28, 28, 28, 30, 30, 26, 28, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30},
	.Medium   = {10, 16, 26, 18, 24, 16, 18, 22, 22, 26, 30, 22, 22, 24, 24, 28, 28, 26, 26, 26, 26, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28},
	.Quartile = {13, 22, 18, 26, 18, 24, 18, 22, 20, 24, 28, 26, 24, 20, 30, 24, 28, 28, 26, 30, 28, 30, 30, 30, 30, 28, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30},
	.High     = {17, 28, 22, 16, 22, 28, 26, 26, 24, 28, 24, 28, 22, 24, 24, 30, 28, 28, 26, 28, 30, 24, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30},
}

@(private = "package", rodata)
NUM_ERROR_CORRECTION_BLOCKS := [Ecc][40]u8{
	// Version:  1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 36, 37, 38, 39, 40
	.Low      = {1, 1, 1, 1, 1, 2, 2, 2, 2,  4,  4,  4,  4,  4,  6,  6,  6,  6,  7,  8,  8,  9,  9, 10, 12, 12, 12, 13, 14, 15, 16, 17, 18, 19, 19, 20, 21, 22, 24, 25},
	.Medium   = {1, 1, 1, 2, 2, 4, 4, 4, 5,  5,  5,  8,  9,  9, 10, 10, 11, 13, 14, 16, 17, 17, 18, 20, 21, 23, 25, 26, 28, 29, 31, 33, 35, 37, 38, 40, 43, 45, 47, 49},
	.Quartile = {1, 1, 2, 2, 4, 4, 6, 6, 8,  8,  8, 10, 12, 16, 12, 17, 16, 18, 21, 20, 23, 23, 25, 27, 29, 34, 34, 35, 38, 40, 43, 45, 48, 51, 53, 56, 59, 62, 65, 68},
	.High     = {1, 1, 2, 4, 4, 4, 5, 6, 8,  8, 11, 11, 16, 16, 18, 16, 19, 21, 25, 25, 25, 34, 30, 32, 35, 37, 40, 42, 45, 48, 51, 54, 57, 60, 63, 66, 70, 74, 77, 81},
}
// odinfmt: enable

// Doubled antilog and log tables for GF(2^8 / 0x11D), plus periodic 12x6 mask patterns.
@(private = "file")
GF_EXP: [510]u8
@(private = "file")
GF_LOG: [256]u8
@(private = "file")
MASK_BITS: [8][12]Bits

@(init, private = "file")
init_tables :: proc "contextless" () {
	val := u16(1)
	for i in 0 ..< 255 {
		GF_EXP[i] = u8(val)
		GF_EXP[i + 255] = u8(val)
		GF_LOG[val] = u8(i)
		val = (val << 1) ~ (0x11D if (val & 0x80) != 0 else 0)
	}

	for y in 0 ..< 12 {
		for x in 0 ..< MAX_GRID_SIZE {
			w := x >> 6
			bit := u64(1) << uint(x & 63)
			if (x + y) % 2 == 0 {MASK_BITS[0][y][w] |= bit}
			if y % 2 == 0 {MASK_BITS[1][y][w] |= bit}
			if x % 3 == 0 {MASK_BITS[2][y][w] |= bit}
			if (x + y) % 3 == 0 {MASK_BITS[3][y][w] |= bit}
			if (x / 3 + y / 2) % 2 == 0 {MASK_BITS[4][y][w] |= bit}
			if (x * y) % 2 + (x * y) % 3 == 0 {MASK_BITS[5][y][w] |= bit}
			if ((x * y) % 2 + (x * y) % 3) % 2 == 0 {MASK_BITS[6][y][w] |= bit}
			if ((x + y) % 2 + (x * y) % 3) % 2 == 0 {MASK_BITS[7][y][w] |= bit}
		}
	}
}

/*---- High-level QR Code encoding procedures ----*/

// Encodes the given UTF-8 text string to a QR Code, returning true if successful.
// temp_buffer and qrcode must not overlap, and each must have length at least
// buffer_len_for_version(max_version).
encode_text :: proc(
	text: string,
	temp_buffer: []u8,
	qrcode: []u8,
	ecl: Ecc,
	min_version := VERSION_MIN,
	max_version := VERSION_MAX,
	mask: Mask = .Auto,
	boost_ecl := true,
) -> bool {
	if len(text) == 0 {
		return encode_segments(
			nil,
			ecl,
			temp_buffer,
			qrcode,
			min_version,
			max_version,
			mask,
			boost_ecl,
		)
	}
	buf_len := buffer_len_for_version(max_version)
	assert(len(temp_buffer) >= buf_len && len(qrcode) >= buf_len)

	seg: Segment
	if is_numeric(text) {
		seg_size, ok := calc_segment_buffer_size(.Numeric, len(text))
		if !ok || seg_size > buf_len {
			qrcode[0] = 0
			return false
		}
		seg = make_numeric(text, temp_buffer)
	} else if is_alphanumeric(text) {
		seg_size, ok := calc_segment_buffer_size(.Alphanumeric, len(text))
		if !ok || seg_size > buf_len {
			qrcode[0] = 0
			return false
		}
		seg = make_alphanumeric(text, temp_buffer)
	} else {
		return encode_binary(
			transmute([]u8)text,
			temp_buffer,
			qrcode,
			ecl,
			min_version,
			max_version,
			mask,
			boost_ecl,
		)
	}
	segs := [1]Segment{seg}
	return encode_segments(
		segs[:],
		ecl,
		temp_buffer,
		qrcode,
		min_version,
		max_version,
		mask,
		boost_ecl,
	)
}

// Encodes the given binary data to a QR Code in byte mode, returning true if successful.
// temp_buffer and qrcode must not overlap (data may overlap temp_buffer), and both
// temp_buffer and qrcode must have length at least buffer_len_for_version(max_version).
encode_binary :: proc(
	data: []u8,
	temp_buffer: []u8,
	qrcode: []u8,
	ecl: Ecc,
	min_version := VERSION_MIN,
	max_version := VERSION_MAX,
	mask: Mask = .Auto,
	boost_ecl := true,
) -> bool {
	bit_len, ok := calc_segment_bit_length(.Byte, len(data))
	if !ok {
		qrcode[0] = 0
		return false
	}
	segs := [1]Segment{{mode = .Byte, num_chars = len(data), data = data, bit_length = bit_len}}
	return encode_segments(
		segs[:],
		ecl,
		temp_buffer,
		qrcode,
		min_version,
		max_version,
		mask,
		boost_ecl,
	)
}

/*---- Low-level QR Code encoding procedures ----*/

// Encodes the given segments to a QR Code, returning true if successful.
// temp_buffer and qrcode must not overlap, and each must have length at least
// buffer_len_for_version(max_version). Segment data buffers may overlap temp_buffer.
encode_segments :: proc(
	segs: []Segment,
	ecl: Ecc,
	temp_buffer: []u8,
	qrcode: []u8,
	min_version := VERSION_MIN,
	max_version := VERSION_MAX,
	mask: Mask = .Auto,
	boost_ecl := true,
) -> bool {
	assert(VERSION_MIN <= min_version && min_version <= max_version && max_version <= VERSION_MAX)
	assert(int(mask) >= -1 && int(mask) <= 7)
	req_len := buffer_len_for_version(max_version)
	assert(len(temp_buffer) >= req_len && len(qrcode) >= req_len)

	if GF_EXP[0] == 0 {
		init_tables()
	}

	// Find the minimal version number to use
	version := min_version
	data_used_bits := 0
	for {
		data_capacity_bits := get_num_data_codewords(version, ecl) * 8
		used, ok := get_total_bits(segs, version)
		if ok && used <= data_capacity_bits {
			data_used_bits = used
			break
		}
		if version >= max_version {
			qrcode[0] = 0
			return false
		}
		version += 1
	}

	// Increase the error correction level while the data still fits in the current version
	actual_ecl := ecl
	if boost_ecl && actual_ecl < .High {
		for candidate in Ecc(u8(actual_ecl) + 1) ..= Ecc.High {
			if data_used_bits <= get_num_data_codewords(version, candidate) * 8 {
				actual_ecl = candidate
			}
		}
	}

	// Concatenate all segments to create the data bit string
	raw_codewords := get_num_raw_data_modules(version) / 8
	data_capacity_bits := get_num_data_codewords(version, actual_ecl) * 8
	slice.zero(qrcode[:data_capacity_bits / 8])
	bit_len := 0
	for seg in segs {
		append_bits_to_buffer(u32(seg.mode), 4, qrcode, &bit_len)
		append_bits_to_buffer(
			u32(seg.num_chars),
			num_char_count_bits(seg.mode, version),
			qrcode,
			&bit_len,
		)
		for j in 0 ..< seg.bit_length {
			if (seg.data[j >> 3] >> uint(7 - (j & 7))) & 1 != 0 {
				qrcode[bit_len >> 3] |= 1 << uint(7 - (bit_len & 7))
			}
			bit_len += 1
		}
	}
	assert(bit_len == data_used_bits && bit_len <= data_capacity_bits)

	// Add terminator and pad up to a byte boundary
	append_bits_to_buffer(0, min(data_capacity_bits - bit_len, 4), qrcode, &bit_len)
	append_bits_to_buffer(0, (8 - bit_len % 8) % 8, qrcode, &bit_len)
	assert(bit_len % 8 == 0)

	// Pad with alternating bytes until data capacity is reached
	for pad_byte: u8 = 0xEC; bit_len < data_capacity_bits; pad_byte ~= 0xEC ~ 0x11 {
		qrcode[bit_len >> 3] = pad_byte
		bit_len += 8
	}

	// Compute ECC and interleave into temp_buffer[:raw_codewords]
	add_ecc_and_interleave(qrcode, version, actual_ecl, temp_buffer)

	// Draw into a flat byte grid, then pack into [3]u64 row bitsets for word-parallel masking & scoring
	qrsize := version * 4 + 17
	grid_storage: [MAX_GRID_SIZE * MAX_GRID_SIZE]u8 = ---
	grid := grid_storage[:qrsize * qrsize]
	draw_function_modules_grid(version, qrsize, grid)
	draw_codewords_grid(temp_buffer[:raw_codewords], qrsize, grid)

	padded := ((qrsize + 7) / 8) * 8
	base_rows: [MAX_PADDED_LINES]Bits = ---
	data_mask: [MAX_PADDED_LINES]Bits = ---
	work_rows: [MAX_PADDED_LINES]Bits = ---
	work_cols: [MAX_PADDED_LINES]Bits = ---
	pack_grid_to_rows(grid, qrsize, padded, base_rows[:padded], data_mask[:padded])

	chosen_mask := mask
	if chosen_mask == .Auto {
		min_penalty := max(int)
		for i in 0 ..< 8 {
			msk := Mask(i)
			apply_mask_rows(
				base_rows[:padded],
				data_mask[:padded],
				work_rows[:padded],
				qrsize,
				padded,
				msk,
			)
			draw_format_bits_rows(actual_ecl, msk, qrsize, work_rows[:qrsize])
			penalty := get_penalty_score_rows(
				work_rows[:padded],
				work_cols[:padded],
				qrsize,
				padded,
			)
			if penalty < min_penalty {
				chosen_mask = msk
				min_penalty = penalty
			}
		}
	}
	assert(int(chosen_mask) >= 0 && int(chosen_mask) <= 7)
	apply_mask_rows(
		base_rows[:padded],
		data_mask[:padded],
		work_rows[:padded],
		qrsize,
		padded,
		chosen_mask,
	)
	draw_format_bits_rows(actual_ecl, chosen_mask, qrsize, work_rows[:qrsize])

	// Pack winning row bitsets into the compact bit-packed output buffer
	pack_rows_to_qrcode(work_rows[:qrsize], qrsize, qrcode)
	return true
}

/*---- Basic QR Code information ----*/

// Returns the side length of the given QR Code, in the range [21, 177].
get_size :: proc(qrcode: []u8) -> int {
	assert(len(qrcode) > 0)
	result := int(qrcode[0])
	assert((VERSION_MIN * 4 + 17) <= result && result <= (VERSION_MAX * 4 + 17))
	return result
}

// Returns the color of the module at (x, y): false for light, true for dark.
// Coordinates out of bounds return false (light).
get_module :: proc "contextless" (qrcode: []u8, x, y: int) -> bool {
	if len(qrcode) == 0 {
		return false
	}
	qrsize := int(qrcode[0])
	if x < 0 || x >= qrsize || y < 0 || y >= qrsize {
		return false
	}
	index := y * qrsize + x
	return ((qrcode[(index >> 3) + 1] >> uint(index & 7)) & 1) != 0
}

/*---- Rendering helpers (zero-heap) ----*/

// Returns the pixel width/height for write_gray / write_rgba with the given border and scale.
pixel_dimension :: #force_inline proc(qrcode: []u8, border := 4, scale := 1) -> int {
	assert(border >= 0 && scale >= 1)
	return (get_size(qrcode) + border * 2) * scale
}

@(private = "file")
write_pixels :: proc(
	qrcode: []u8,
	dst: []$T,
	border, scale: int,
	fg, bg: T,
) -> (
	dim: int,
	ok: bool,
) {
	if border < 0 || scale < 1 {
		return 0, false
	}
	qrsize := get_size(qrcode)
	modules := qrsize + border * 2
	dim = modules * scale
	if len(dst) < dim * dim {
		return 0, false
	}

	#no_bounds_check for my in 0 ..< modules {
		row_start := my * scale * dim
		row := dst[row_start:row_start + dim]
		y := my - border
		if y < 0 || y >= qrsize {
			slice.fill(row, bg)
		} else {
			x_off := 0
			for mx in 0 ..< modules {
				val := fg if get_module(qrcode, mx - border, y) else bg
				for _ in 0 ..< scale {
					row[x_off] = val
					x_off += 1
				}
			}
		}
		for s in 1 ..< scale {
			dst_start := (my * scale + s) * dim
			copy(dst[dst_start:dst_start + dim], row)
		}
	}
	return dim, true
}

// Renders the QR Code into a 1-channel grayscale pixel buffer (row-major, dim * dim bytes).
// Plugs directly into core:image.Image (channels = 1, depth = 8) for PNG/JPEG/QOI/BMP saving.
write_gray :: proc(
	qrcode: []u8,
	dst: []u8,
	border := 4,
	scale := 1,
	fg: u8 = 0,
	bg: u8 = 255,
) -> (
	dim: int,
	ok: bool,
) {
	return write_pixels(qrcode, dst, border, scale, fg, bg)
}

// Renders the QR Code into an RGBA32 pixel buffer (row-major, dim * dim pixels).
// Plugs directly into sdl.CreateSurfaceFrom or core:image.Image (channels = 4, depth = 8).
write_rgba :: proc(
	qrcode: []u8,
	dst: [][4]u8,
	border := 4,
	scale := 1,
	fg: [4]u8 = {0, 0, 0, 255},
	bg: [4]u8 = {255, 255, 255, 255},
) -> (
	dim: int,
	ok: bool,
) {
	return write_pixels(qrcode, dst, border, scale, fg, bg)
}

// Writes a compact, run-length-merged SVG representation of the QR Code to w.
write_svg :: proc(
	w: io.Writer,
	qrcode: []u8,
	border := 4,
	fg := "#000000",
	bg := "#FFFFFF",
) -> io.Error {
	assert(border >= 0)
	qrsize := get_size(qrcode)
	view := qrsize + border * 2
	num_buf: [24]u8

	write_int :: #force_inline proc(w: io.Writer, buf: []u8, v: int) -> io.Error {
		_, err := io.write_string(w, strconv.write_int(buf, i64(v), 10))
		return err
	}

	io.write_string(
		w,
		`<svg xmlns="http://www.w3.org/2000/svg" version="1.1" viewBox="0 0 `,
	) or_return
	write_int(w, num_buf[:], view) or_return
	io.write_byte(w, ' ') or_return
	write_int(w, num_buf[:], view) or_return
	io.write_string(w, `" stroke="none"><rect width="100%" height="100%" fill="`) or_return
	io.write_string(w, bg) or_return
	io.write_string(w, `"/><path d="`) or_return

	first := true
	for y in 0 ..< qrsize {
		x := 0
		for x < qrsize {
			if !get_module(qrcode, x, y) {
				x += 1
				continue
			}
			run := 1
			for x + run < qrsize && get_module(qrcode, x + run, y) {
				run += 1
			}
			if !first {
				io.write_byte(w, ' ') or_return
			}
			first = false
			io.write_byte(w, 'M') or_return
			write_int(w, num_buf[:], x + border) or_return
			io.write_byte(w, ',') or_return
			write_int(w, num_buf[:], y + border) or_return
			io.write_byte(w, 'h') or_return
			write_int(w, num_buf[:], run) or_return
			io.write_string(w, "v1h-") or_return
			write_int(w, num_buf[:], run) or_return
			io.write_byte(w, 'z') or_return
			x += run
		}
	}

	io.write_string(w, `" fill="`) or_return
	io.write_string(w, fg) or_return
	io.write_string(w, `"/></svg>`) or_return
	return nil
}

/*---- Segment handling ----*/

// Tests whether the given string can be encoded as a segment in numeric mode.
is_numeric :: proc "contextless" (text: string) -> bool {
	for i in 0 ..< len(text) {
		if text[i] < '0' || text[i] > '9' {
			return false
		}
	}
	return true
}

// Tests whether the given string can be encoded as a segment in alphanumeric mode.
is_alphanumeric :: proc "contextless" (text: string) -> bool {
	for i in 0 ..< len(text) {
		if _, ok := alphanumeric_index(text[i]); !ok {
			return false
		}
	}
	return true
}

// Returns the number of bytes needed for the data buffer of a segment containing
// num_chars characters in the given mode. Returns (0, false) on overflow.
calc_segment_buffer_size :: proc "contextless" (
	mode: Mode,
	num_chars: int,
) -> (
	size: int,
	ok: bool,
) {
	bits := calc_segment_bit_length(mode, num_chars) or_return
	return (bits + 7) / 8, true
}

// Returns a segment representing the given binary data encoded in byte mode.
make_bytes :: proc(data: []u8, buf: []u8) -> Segment {
	bit_len, ok := calc_segment_bit_length(.Byte, len(data))
	assert(ok && len(buf) >= len(data))
	copy(buf[:len(data)], data)
	return Segment {
		mode = .Byte,
		num_chars = len(data),
		data = buf[:len(data)],
		bit_length = bit_len,
	}
}

// Returns a segment representing the given string of decimal digits encoded in numeric mode.
make_numeric :: proc(digits: string, buf: []u8) -> Segment {
	bit_len, ok := calc_segment_bit_length(.Numeric, len(digits))
	assert(ok)
	byte_len := (bit_len + 7) / 8
	assert(len(buf) >= byte_len)
	slice.zero(buf[:byte_len])

	result := Segment {
		mode      = .Numeric,
		num_chars = len(digits),
		data      = buf[:byte_len],
	}
	accum_data: u32 = 0
	accum_count := 0
	for i in 0 ..< len(digits) {
		c := digits[i]
		assert('0' <= c && c <= '9')
		accum_data = accum_data * 10 + u32(c - '0')
		accum_count += 1
		if accum_count == 3 {
			append_bits_to_buffer(accum_data, 10, buf, &result.bit_length)
			accum_data = 0
			accum_count = 0
		}
	}
	if accum_count > 0 {
		append_bits_to_buffer(accum_data, accum_count * 3 + 1, buf, &result.bit_length)
	}
	assert(result.bit_length == bit_len)
	return result
}

// Returns a segment representing the given text string encoded in alphanumeric mode.
make_alphanumeric :: proc(text: string, buf: []u8) -> Segment {
	bit_len, ok := calc_segment_bit_length(.Alphanumeric, len(text))
	assert(ok)
	byte_len := (bit_len + 7) / 8
	assert(len(buf) >= byte_len)
	slice.zero(buf[:byte_len])

	result := Segment {
		mode      = .Alphanumeric,
		num_chars = len(text),
		data      = buf[:byte_len],
	}
	accum_data: u32 = 0
	accum_count := 0
	for i in 0 ..< len(text) {
		idx, found := alphanumeric_index(text[i])
		assert(found)
		accum_data = accum_data * 45 + u32(idx)
		accum_count += 1
		if accum_count == 2 {
			append_bits_to_buffer(accum_data, 11, buf, &result.bit_length)
			accum_data = 0
			accum_count = 0
		}
	}
	if accum_count > 0 {
		append_bits_to_buffer(accum_data, 6, buf, &result.bit_length)
	}
	assert(result.bit_length == bit_len)
	return result
}

// Returns a segment representing an Extended Channel Interpretation (ECI) designator
// with the given assignment value in the range [0, 999999].
make_eci :: proc(assign_val: int, buf: []u8) -> Segment {
	result := Segment {
		mode = .Eci,
	}
	switch {
	case 0 <= assign_val && assign_val < (1 << 7):
		assert(len(buf) >= 1)
		buf[0] = 0
		append_bits_to_buffer(u32(assign_val), 8, buf, &result.bit_length)
		result.data = buf[:1]
	case assign_val >= 0 && assign_val < (1 << 14):
		assert(len(buf) >= 2)
		slice.zero(buf[:2])
		append_bits_to_buffer(2, 2, buf, &result.bit_length)
		append_bits_to_buffer(u32(assign_val), 14, buf, &result.bit_length)
		result.data = buf[:2]
	case assign_val >= 0 && assign_val < 1_000_000:
		assert(len(buf) >= 3)
		slice.zero(buf[:3])
		append_bits_to_buffer(6, 3, buf, &result.bit_length)
		append_bits_to_buffer(u32(assign_val >> 10), 11, buf, &result.bit_length)
		append_bits_to_buffer(u32(assign_val & 0x3FF), 10, buf, &result.bit_length)
		result.data = buf[:3]
	case:
		assert(false)
	}
	return result
}

/*---- Package-private helpers ----*/

@(private = "file")
alphanumeric_index :: proc "contextless" (c: u8) -> (int, bool) {
	switch c {
	case '0' ..= '9':
		return int(c - '0'), true
	case 'A' ..= 'Z':
		return int(c - 'A') + 10, true
	case ' ':
		return 36, true
	case '$':
		return 37, true
	case '%':
		return 38, true
	case '*':
		return 39, true
	case '+':
		return 40, true
	case '-':
		return 41, true
	case '.':
		return 42, true
	case '/':
		return 43, true
	case ':':
		return 44, true
	}
	return -1, false
}

@(private = "package")
append_bits_to_buffer :: proc(val: u32, num_bits: int, buffer: []u8, bit_len: ^int) {
	assert(0 <= num_bits && num_bits <= 16 && (val >> uint(num_bits)) == 0)
	for i := num_bits - 1; i >= 0; i -= 1 {
		buffer[bit_len^ >> 3] |= u8((val >> uint(i)) & 1) << uint(7 - (bit_len^ & 7))
		bit_len^ += 1
	}
}

@(private = "package")
add_ecc_and_interleave :: proc(data: []u8, version: int, ecl: Ecc, result: []u8) {
	assert(VERSION_MIN <= version && version <= VERSION_MAX)
	num_blocks := int(NUM_ERROR_CORRECTION_BLOCKS[ecl][version - 1])
	block_ecc_len := int(ECC_CODEWORDS_PER_BLOCK[ecl][version - 1])
	raw_codewords := get_num_raw_data_modules(version) / 8
	data_len := get_num_data_codewords(version, ecl)
	num_short_blocks := num_blocks - raw_codewords % num_blocks
	short_block_data_len := raw_codewords / num_blocks - block_ecc_len

	rsdiv: [REED_SOLOMON_DEGREE_MAX]u8
	reed_solomon_compute_divisor(block_ecc_len, rsdiv[:block_ecc_len])

	dat_offset := 0
	for i in 0 ..< num_blocks {
		dat_len := short_block_data_len + (0 if i < num_short_blocks else 1)
		dat := data[dat_offset:dat_offset + dat_len]
		ecc := data[data_len:data_len + block_ecc_len]
		reed_solomon_compute_remainder(dat, rsdiv[:block_ecc_len], ecc)
		k := i
		for j in 0 ..< dat_len {
			if j == short_block_data_len {
				k -= num_short_blocks
			}
			result[k] = dat[j]
			k += num_blocks
		}
		k = data_len + i
		for j in 0 ..< block_ecc_len {
			result[k] = ecc[j]
			k += num_blocks
		}
		dat_offset += dat_len
	}
}

@(private = "package")
get_num_data_codewords :: proc(version: int, ecl: Ecc) -> int {
	return(
		get_num_raw_data_modules(version) / 8 -
		int(ECC_CODEWORDS_PER_BLOCK[ecl][version - 1]) *
			int(NUM_ERROR_CORRECTION_BLOCKS[ecl][version - 1]) \
	)
}

@(private = "package")
get_num_raw_data_modules :: proc(ver: int) -> int {
	assert(VERSION_MIN <= ver && ver <= VERSION_MAX)
	result := (16 * ver + 128) * ver + 64
	if ver >= 2 {
		num_align := ver / 7 + 2
		result -= (25 * num_align - 10) * num_align - 55
		if ver >= 7 {
			result -= 36
		}
	}
	assert(208 <= result && result <= 29648)
	return result
}

@(private = "package")
reed_solomon_compute_divisor :: proc(degree: int, result: []u8) {
	assert(1 <= degree && degree <= REED_SOLOMON_DEGREE_MAX && len(result) >= degree)
	slice.zero(result[:degree])
	result[degree - 1] = 1

	root: u8 = 1
	for _ in 0 ..< degree {
		for j in 0 ..< degree {
			result[j] = reed_solomon_multiply(result[j], root)
			if j + 1 < degree {
				result[j] ~= result[j + 1]
			}
		}
		root = reed_solomon_multiply(root, 0x02)
	}
}

@(private = "package")
reed_solomon_compute_remainder :: proc(data: []u8, generator: []u8, result: []u8) {
	degree := len(generator)
	assert(1 <= degree && degree <= REED_SOLOMON_DEGREE_MAX && len(result) >= degree)
	slice.zero(result[:degree])

	// Precompute log of generator coefficients (all QR generator coefficients are nonzero)
	gen_log: [REED_SOLOMON_DEGREE_MAX]u8 = ---
	#no_bounds_check for j in 0 ..< degree {
		gen_log[j] = GF_LOG[generator[j]]
	}

	#no_bounds_check for b in data {
		factor := b ~ result[0]
		for j in 0 ..< degree - 1 {
			result[j] = result[j + 1]
		}
		result[degree - 1] = 0
		if factor != 0 {
			log_f := int(GF_LOG[factor])
			for j in 0 ..< degree {
				result[j] ~= GF_EXP[int(gen_log[j]) + log_f]
			}
		}
	}
}

@(private = "package")
reed_solomon_multiply :: #force_inline proc "contextless" (x, y: u8) -> u8 {
	if x == 0 || y == 0 {
		return 0
	}
	return GF_EXP[int(GF_LOG[x]) + int(GF_LOG[y])]
}

/*---- Flat-grid drawing, masking, penalty scoring, and packing ----*/

// Draws all function modules (timing, finders, format placeholders, alignment, version)
// in one pass. Every function cell has bit 1 set (CELL_FUNC_LIGHT / CELL_FUNC_DARK),
// while codeword cells remain 0.
@(private = "file")
draw_function_modules_grid :: proc(version: int, qrsize: int, grid: []u8) {
	slice.zero(grid)

	// Reserve format info strips first (timing pattern dark modules at (6,8) and (8,6) take precedence)
	for i in 0 ..< 9 {
		grid[i * qrsize + 8] = CELL_FUNC_LIGHT
		grid[8 * qrsize + i] = CELL_FUNC_LIGHT
	}
	for i in 0 ..< 8 {
		grid[8 * qrsize + (qrsize - 8 + i)] = CELL_FUNC_LIGHT
		grid[(qrsize - 8 + i) * qrsize + 8] = CELL_FUNC_LIGHT
	}

	// Timing patterns
	for i in 0 ..< qrsize {
		cell := CELL_FUNC_DARK if (i & 1) == 0 else CELL_FUNC_LIGHT
		grid[i * qrsize + 6] = cell
		grid[6 * qrsize + i] = cell
	}

	// 3 finder patterns (with 1-module light separator)
	set_unbounded :: #force_inline proc(grid: []u8, qrsize, x, y: int, val: u8) {
		if 0 <= x && x < qrsize && 0 <= y && y < qrsize {
			grid[y * qrsize + x] = val
		}
	}
	for dy in -4 ..= 4 {
		for dx in -4 ..= 4 {
			dist := max(abs(dx), abs(dy))
			cell := CELL_FUNC_LIGHT if (dist == 2 || dist == 4) else CELL_FUNC_DARK
			set_unbounded(grid, qrsize, 3 + dx, 3 + dy, cell)
			set_unbounded(grid, qrsize, qrsize - 4 + dx, 3 + dy, cell)
			set_unbounded(grid, qrsize, 3 + dx, qrsize - 4 + dy, cell)
		}
	}

	// Alignment patterns
	align_pat_pos: [7]u8
	num_align := get_alignment_pattern_positions(version, &align_pat_pos)
	for i in 0 ..< num_align {
		for j in 0 ..< num_align {
			if (i == 0 && j == 0) ||
			   (i == 0 && j == num_align - 1) ||
			   (i == num_align - 1 && j == 0) {
				continue
			}
			cx := int(align_pat_pos[i])
			cy := int(align_pat_pos[j])
			for dy in -2 ..= 2 {
				for dx in -2 ..= 2 {
					cell := CELL_FUNC_LIGHT if max(abs(dx), abs(dy)) == 1 else CELL_FUNC_DARK
					grid[(cy + dy) * qrsize + (cx + dx)] = cell
				}
			}
		}
	}

	// Version blocks
	if version >= 7 {
		rem := version
		for _ in 0 ..< 12 {
			rem = (rem << 1) ~ ((rem >> 11) * 0x1F25)
		}
		bits := (version << 12) | rem
		assert(bits >> 18 == 0)
		for i in 0 ..< 6 {
			for j in 0 ..< 3 {
				k := qrsize - 11 + j
				cell := CELL_FUNC_LIGHT | u8(bits & 1)
				grid[i * qrsize + k] = cell
				grid[k * qrsize + i] = cell
				bits >>= 1
			}
		}
	}
}

@(private = "file")
draw_codewords_grid :: proc(data: []u8, qrsize: int, grid: []u8) {
	assert(len(grid) == qrsize * qrsize)
	i := 0
	total_bits := len(data) * 8
	#no_bounds_check for right := qrsize - 1; right >= 1; right -= 2 {
		if right == 6 {
			right = 5
		}
		upward := ((right + 1) & 2) == 0
		for vert in 0 ..< qrsize {
			y := qrsize - 1 - vert if upward else vert
			row := y * qrsize
			for j in 0 ..< 2 {
				x := right - j
				if grid[row + x] == 0 && i < total_bits {
					grid[row + x] = (data[i >> 3] >> uint(7 - (i & 7))) & 1
					i += 1
				}
			}
		}
	}
	assert(i == total_bits)
}

@(private = "file")
bits_low :: #force_inline proc "contextless" (n: int) -> Bits {
	out: Bits
	for w in 0 ..< 3 {
		start := w * 64
		if n >= start + 64 {
			out[w] = max(u64)
		} else if n > start {
			out[w] = (u64(1) << uint(n - start)) - 1
		}
	}
	return out
}

@(private = "file")
bits_shr :: #force_inline proc "contextless" (b: Bits, k: uint) -> Bits {
	return {(b[0] >> k) | (b[1] << (64 - k)), (b[1] >> k) | (b[2] << (64 - k)), b[2] >> k}
}

@(private = "file")
bits_shl :: #force_inline proc "contextless" (b: Bits, k: uint) -> Bits {
	return {b[0] << k, (b[1] << k) | (b[0] >> (64 - k)), (b[2] << k) | (b[1] >> (64 - k))}
}

@(private = "file")
bits_popcnt :: #force_inline proc "contextless" (b: Bits) -> int {
	return int(
		intrinsics.count_ones(b[0]) + intrinsics.count_ones(b[1]) + intrinsics.count_ones(b[2]),
	)
}

// Packs the byte grid into [3]u64 row bitsets:
// base_rows[y] has bit x = 1 if module (x, y) is dark.
// data_mask[y] has bit x = 1 if module (x, y) is a non-function (maskable) module.
@(private = "file")
pack_grid_to_rows :: proc(grid: []u8, qrsize, padded: int, base_rows, data_mask: []Bits) {
	#no_bounds_check {
		for y in 0 ..< qrsize {
			row := grid[y * qrsize:]
			br: Bits
			dm: Bits
			for x in 0 ..< qrsize {
				cell := row[x]
				w := x >> 6
				bit := u64(1) << uint(x & 63)
				if (cell & 1) != 0 {
					br[w] |= bit
				}
				if (cell & 2) == 0 {
					dm[w] |= bit
				}
			}
			base_rows[y] = br
			data_mask[y] = dm
		}
		for y in qrsize ..< padded {
			base_rows[y] = {}
			data_mask[y] = {}
		}
	}
}

@(private = "file")
apply_mask_rows :: proc(base_rows, data_mask, out_rows: []Bits, qrsize, padded: int, mask: Mask) {
	table := &MASK_BITS[int(mask)]
	row_mod := 0
	#no_bounds_check {
		for y in 0 ..< qrsize {
			out_rows[y] = base_rows[y] ~ (table[row_mod] & data_mask[y])
			row_mod += 1
			if row_mod == 12 {
				row_mod = 0
			}
		}
		for y in qrsize ..< padded {
			out_rows[y] = {}
		}
	}
}

@(private = "file")
draw_format_bits_rows :: proc(ecl: Ecc, mask: Mask, qrsize: int, rows: []Bits) {
	assert(int(mask) >= 0 && int(mask) <= 7)
	@(static, rodata)
	ecc_bits := [Ecc]int {
		.Low      = 1,
		.Medium   = 0,
		.Quartile = 3,
		.High     = 2,
	}
	data := (ecc_bits[ecl] << 3) | int(mask)
	rem := data
	for _ in 0 ..< 10 {
		rem = (rem << 1) ~ ((rem >> 9) * 0x537)
	}
	bits := ((data << 10) | rem) ~ 0x5412
	assert(bits >> 15 == 0)

	set_bit :: #force_inline proc "contextless" (rows: []Bits, x, y: int, dark: bool) {
		w := x >> 6
		m := u64(1) << uint(x & 63)
		#no_bounds_check if dark {
			rows[y][w] |= m
		} else {
			rows[y][w] &= ~m
		}
	}

	#no_bounds_check {
		for i in 0 ..= 5 {
			set_bit(rows, 8, i, ((bits >> uint(i)) & 1) != 0)
		}
		set_bit(rows, 8, 7, ((bits >> 6) & 1) != 0)
		set_bit(rows, 8, 8, ((bits >> 7) & 1) != 0)
		set_bit(rows, 7, 8, ((bits >> 8) & 1) != 0)
		for i in 9 ..< 15 {
			set_bit(rows, 14 - i, 8, ((bits >> uint(i)) & 1) != 0)
		}

		for i in 0 ..< 8 {
			set_bit(rows, qrsize - 1 - i, 8, ((bits >> uint(i)) & 1) != 0)
		}
		for i in 8 ..< 15 {
			set_bit(rows, 8, qrsize - 15 + i, ((bits >> uint(i)) & 1) != 0)
		}
		set_bit(rows, 8, qrsize - 8, true)
	}
}

// Hacker's Delight 8x8 bit-matrix transpose: bit (8*r + c) moves to bit (8*c + r).
@(private = "file")
transpose8 :: #force_inline proc "contextless" (x: u64) -> u64 {
	v := x
	t := (v ~ (v >> 7)) & 0x00AA_00AA_00AA_00AA
	v = v ~ t ~ (t << 7)
	t = (v ~ (v >> 14)) & 0x0000_CCCC_0000_CCCC
	v = v ~ t ~ (t << 14)
	t = (v ~ (v >> 28)) & 0x0000_0000_F0F0_F0F0
	return v ~ t ~ (t << 28)
}

@(private = "file")
score_line_bits :: #force_inline proc "contextless" (
	line: Bits,
	valid_n1: Bits,
	valid_n3: Bits,
) -> int {
	// N1: runs of 5+ same-colored modules score L - 2 = (L - 4) + 2
	same := ~(line ~ bits_shr(line, 1)) & valid_n1
	windows := same & bits_shr(same, 1) & bits_shr(same, 2) & bits_shr(same, 3)
	run_starts := windows & ~bits_shl(windows, 1)
	n1 := bits_popcnt(windows) + 2 * bits_popcnt(run_starts)

	// N3: 1011101 core preceded or followed by 4 light modules (including quiet zone)
	padded := bits_shl(line, 10)
	light := ~padded
	core :=
		padded &
		bits_shr(light, 1) &
		bits_shr(padded, 2) &
		bits_shr(padded, 3) &
		bits_shr(padded, 4) &
		bits_shr(light, 5) &
		bits_shr(padded, 6)
	four_light := light & bits_shr(light, 1) & bits_shr(light, 2) & bits_shr(light, 3)
	// Must be bounded by at least 1 light module on the opposite side (true 1:1:3:1:1 runs)
	light_before := four_light & bits_shr(core, 4) & bits_shr(light, 11) & valid_n3
	light_after := light & bits_shr(core, 1) & bits_shr(four_light, 8) & valid_n3
	n3 := (bits_popcnt(light_before) + bits_popcnt(light_after)) * PENALTY_N3

	return n1 + n3
}

@(private = "file")
get_penalty_score_rows :: proc(rows, cols: []Bits, qrsize, padded: int) -> int {
	// Transpose rows into cols in 8x8 bit blocks
	blocks := padded >> 3
	#no_bounds_check {
		for c in 0 ..< padded {
			cols[c] = {}
		}
		for br in 0 ..< blocks {
			r_base := br << 3
			out_word := br >> 3
			out_shift := uint((br & 7) << 3)
			for bc in 0 ..< blocks {
				word := bc >> 3
				shift := uint((bc & 7) << 3)
				blk :=
					(((rows[r_base + 0][word] >> shift) & 0xFF) << 0) |
					(((rows[r_base + 1][word] >> shift) & 0xFF) << 8) |
					(((rows[r_base + 2][word] >> shift) & 0xFF) << 16) |
					(((rows[r_base + 3][word] >> shift) & 0xFF) << 24) |
					(((rows[r_base + 4][word] >> shift) & 0xFF) << 32) |
					(((rows[r_base + 5][word] >> shift) & 0xFF) << 40) |
					(((rows[r_base + 6][word] >> shift) & 0xFF) << 48) |
					(((rows[r_base + 7][word] >> shift) & 0xFF) << 56)
				blk = transpose8(blk)
				c_base := bc << 3
				for c in 0 ..< 8 {
					cols[c_base + c][out_word] |= ((blk >> uint(c << 3)) & 0xFF) << out_shift
				}
			}
		}
	}

	valid_n1 := bits_low(qrsize - 1)
	valid_n3 := bits_low(qrsize + 4)
	result := 0
	dark := 0
	n2 := 0

	#no_bounds_check {
		for y in 0 ..< qrsize {
			r := rows[y]
			result += score_line_bits(r, valid_n1, valid_n3)
			dark += bits_popcnt(r)
			if y > 0 {
				r0 := rows[y - 1]
				same_v := ~(r0 ~ r)
				same_h := ~(r0 ~ bits_shr(r0, 1))
				n2 += bits_popcnt(same_v & bits_shr(same_v, 1) & same_h & valid_n1)
			}
		}
		for x in 0 ..< qrsize {
			result += score_line_bits(cols[x], valid_n1, valid_n3)
		}
	}

	result += n2 * PENALTY_N2
	total := qrsize * qrsize
	k := (abs(dark * 20 - total * 10) + total - 1) / total - 1
	assert(0 <= k && k <= 9)
	result += k * PENALTY_N4
	return result
}

@(private = "file")
pack_rows_to_qrcode :: proc(rows: []Bits, qrsize: int, qrcode: []u8) {
	total := qrsize * qrsize
	byte_len := (total + 7) / 8
	assert(len(qrcode) >= byte_len + 1)
	qrcode[0] = u8(qrsize)
	out := qrcode[1:byte_len + 1]
	slice.zero(out)

	bit_idx := 0
	#no_bounds_check for y in 0 ..< qrsize {
		r := rows[y]
		for x in 0 ..< qrsize {
			if ((r[x >> 6] >> uint(x & 63)) & 1) != 0 {
				out[bit_idx >> 3] |= 1 << uint(bit_idx & 7)
			}
			bit_idx += 1
		}
	}
}

@(private = "package")
get_alignment_pattern_positions :: proc "contextless" (version: int, result: ^[7]u8) -> int {
	if version == 1 {
		return 0
	}
	num_align := version / 7 + 2
	step := (version * 8 + num_align * 3 + 5) / (num_align * 4 - 4) * 2
	pos := version * 4 + 10
	for i := num_align - 1; i >= 1; i -= 1 {
		result[i] = u8(pos)
		pos -= step
	}
	result[0] = 6
	return num_align
}

@(private = "package")
calc_segment_bit_length :: proc "contextless" (
	mode: Mode,
	num_chars: int,
) -> (
	bits: int,
	ok: bool,
) {
	if num_chars < 0 || num_chars > int(max(i16)) {
		return 0, false
	}
	result := num_chars
	switch mode {
	case .Numeric:
		result = (result * 10 + 2) / 3
	case .Alphanumeric:
		result = (result * 11 + 1) / 2
	case .Byte:
		result *= 8
	case .Kanji:
		result *= 13
	case .Eci:
		if num_chars != 0 {
			return 0, false
		}
		result = 3 * 8
	}
	if result > int(max(i16)) {
		return 0, false
	}
	return result, true
}

@(private = "package")
get_total_bits :: proc(segs: []Segment, version: int) -> (total: int, ok: bool) {
	result := 0
	for seg in segs {
		assert(0 <= seg.num_chars && seg.num_chars <= int(max(i16)))
		assert(0 <= seg.bit_length && seg.bit_length <= int(max(i16)))
		ccbits := num_char_count_bits(seg.mode, version)
		if seg.num_chars >= (1 << uint(ccbits)) {
			return 0, false
		}
		result += 4 + ccbits + seg.bit_length
		if result > int(max(i16)) {
			return 0, false
		}
	}
	return result, true
}

@(private = "file")
num_char_count_bits :: proc(mode: Mode, version: int) -> int {
	assert(VERSION_MIN <= version && version <= VERSION_MAX)
	i := (version + 7) / 17
	@(static, rodata)
	table := #sparse[Mode][3]int {
		.Numeric      = {10, 12, 14},
		.Alphanumeric = {9, 11, 13},
		.Byte         = {8, 16, 16},
		.Kanji        = {8, 10, 12},
		.Eci          = {0, 0, 0},
	}
	return table[mode][i]
}
