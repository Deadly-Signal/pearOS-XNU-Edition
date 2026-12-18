# SPDX-License-Identifier: MIT
"""Host tests for the QEMU scanout assertion, without requiring a VM."""
import importlib.util
from pathlib import Path
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/check-vga-scanout.py"
spec = importlib.util.spec_from_file_location("vga_scanout", SCRIPT)
scanout = importlib.util.module_from_spec(spec)
spec.loader.exec_module(scanout)


class ScanoutTest(unittest.TestCase):
    def setUp(self):
        self.font = [bytes(16) for _ in range(256)]
        self.font[ord("A")] = bytes([0, 0x18, 0x24, 0x42, 0x7E, 0x42] + [0] * 10)
        self.font[ord("B")] = bytes([0, 0x3E, 0x42, 0x3E, 0x42, 0x3E] + [0] * 10)

    def render(self, text, inverted=False):
        width, height = len(text) * 8, 16
        pixels = bytearray()
        for y in range(height):
            for char in text:
                for x in range(8):
                    bit = ((self.font[ord(char)][y] >> x) & 1) ^ inverted
                    pixels.extend([255 * bit] * 3)
        return width, height, bytes(pixels)

    def test_recognizes_glyphs_in_both_polarities(self):
        for inverted in (False, True):
            with self.subTest(inverted=inverted):
                rows = scanout.glyph_rows(*self.render(" AB ", inverted))
                self.assertTrue(scanout.contains_text(rows, self.font, "AB"))
                self.assertFalse(scanout.contains_text(rows, self.font, "BA"))

    def test_rejects_solid_bands_and_blank_screen(self):
        width, height = 32, 48
        pixels = (bytes([32, 32, 32]) * width * 16
                  + bytes([64, 128, 64]) * width * 16
                  + bytes([32, 64, 128]) * width * 16)
        rows = scanout.glyph_rows(width, height, pixels)
        self.assertFalse(scanout.contains_text(rows, self.font, "AB"))
        rows = scanout.glyph_rows(width, height, bytes(width * height * 3))
        self.assertFalse(scanout.contains_text(rows, self.font, "AB"))

    def test_ppm_and_font_parsing(self):
        width, height, pixels = self.render("AB")
        with tempfile.TemporaryDirectory() as tmp:
            ppm = Path(tmp) / "screen.ppm"
            ppm.write_bytes(f"P6\n# QEMU\n{width} {height}\n255\n".encode() + pixels)
            self.assertEqual(scanout.parse_ppm(ppm), (width, height, pixels))
            ppm.write_bytes(b"P6\n16 16\n255\n")
            with self.assertRaises(ValueError):
                scanout.parse_ppm(ppm)
            font = Path(tmp) / "iso_font.c"
            font.write_text("unsigned char iso_font[256 * 16] = {"
                            + ", ".join(f"0x{v:02x}" for row in self.font for v in row)
                            + "};", encoding="utf-8")
            self.assertEqual(scanout.load_font(font), self.font)

    def test_desktop_wallpaper_and_present_marker_are_separate_assertions(self):
        width, height = 1024, 768
        pixels = bytearray(width * height * 3)
        for index in range(48 * width * 3, (height - 96) * width * 3, 39):
            pixels[index:index + 3] = bytes((
                index & 0xff, (index >> 8) & 0xff, (index >> 16) & 0xff))
        marker_x, marker_y = width - 12, height - 12
        marker_offset = (marker_y * width + marker_x) * 3
        pixels[marker_offset:marker_offset + 3] = bytes((0, 255, 0))

        self.assertGreaterEqual(scanout.desktop_color_count(width, height, pixels), 256)
        self.assertTrue(scanout.desktop_marker_visible(width, height, pixels))

        pixels[marker_offset:marker_offset + 3] = bytes((0, 0, 0))
        self.assertFalse(scanout.desktop_marker_visible(width, height, pixels))
        self.assertLess(scanout.desktop_color_count(width, height,
                          bytearray(width * height * 3)), 256)


if __name__ == "__main__":
    unittest.main()
