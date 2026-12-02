package render

import "core:strings"
import "core:unicode/utf8"

// Fixed-width bitmap font; glyph rows are u16 with bit 15 = leftmost pixel.
Font :: struct {
	cell_w: int,
	height: int,
	ascent: int,
	first:  rune,
	last:   rune,
	rows:   []u16,
}

text_width :: proc(font: ^Font, text: string) -> int {
	return utf8.rune_count_in_string(text) * font.cell_w
}

@(private)
glyph_rows :: proc(font: ^Font, r: rune) -> []u16 {
	c := r
	if c < font.first || c > font.last {
		c = '?'
	}
	i := int(c - font.first) * font.height
	return font.rows[i:i + font.height]
}

// Draw text with its top-left at logical (x, y), clipped to the logical rect clip.
// Returns the logical x after the last glyph. At scales other than 1 every glyph
// pixel is one logical pixel, magnified through the canvas.
draw_text :: proc(cv: Canvas, font: ^Font, x, y: int, text: string, color: u32, clip: Rect) -> int {
	if cv.scale120 != SCALE_1 {
		return draw_text_scaled(cv, font, x, y, text, color, clip)
	}
	dst := cv.img
	c := rect_intersect(canvas_rect(cv, clip), image_rect(dst))
	cx := x - cv.ox
	for r in text {
		if cx >= c.x + c.w {
			break
		}
		rows := glyph_rows(font, r)
		for row, ry in rows {
			py := y - cv.oy + ry
			if row == 0 || py < c.y || py >= c.y + c.h {
				continue
			}
			for bx in 0 ..< font.cell_w {
				if row & (0x8000 >> uint(bx)) == 0 {
					continue
				}
				px := cx + bx
				if px >= c.x && px < c.x + c.w {
					dst.pixels[py * dst.width + px] = color
				}
			}
		}
		cx += font.cell_w
	}
	return cx + cv.ox
}

@(private)
draw_text_scaled :: proc(cv: Canvas, font: ^Font, x, y: int, text: string, color: u32, clip: Rect) -> int {
	cx := x
	for r in text {
		if cx >= clip.x + clip.w {
			break
		}
		rows := glyph_rows(font, r)
		for row, ry in rows {
			py := y + ry
			if row == 0 || py < clip.y || py >= clip.y + clip.h {
				continue
			}
			for bx in 0 ..< font.cell_w {
				px := cx + bx
				if row & (0x8000 >> uint(bx)) != 0 && px >= clip.x && px < clip.x + clip.w {
					canvas_fill_rect(cv, {px, py, 1, 1}, color)
				}
			}
		}
		cx += font.cell_w
	}
	return cx
}

// Truncate text with "..." so it fits in max_w pixels (result in temp memory).
fit_text :: proc(font: ^Font, text: string, max_w: int) -> string {
	if text_width(font, text) <= max_w {
		return text
	}
	max_chars := max_w / font.cell_w - 3
	if max_chars <= 0 {
		return ""
	}
	n := 0
	for _, i in text {
		if n == max_chars {
			return strings.concatenate({text[:i], "..."}, context.temp_allocator)
		}
		n += 1
	}
	return text
}
