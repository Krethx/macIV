#!/usr/bin/env python3
"""Patch a Liberty Pro Max kit directory to include native KoreanPatch support."""

import argparse
import os
import shutil
import sys

MANIFEST_MARKER = "# macIV KoreanPatch support (tools/lang/korean_patch.inc)"

MANIFEST_BLOCK = """
# macIV KoreanPatch support (tools/lang/korean_patch.inc)
hook 008876B5 008876BA   # font4 loaded (non-streamed): also load font4g / font4b
hook 00887D29 00887D30   # font4 loaded (streamed/reloaded): also load font4g / font4b
replace 00873F20 Fonts_RenderGlyphWidth
replace 00874040 Fonts_LayoutGlyphWidth
replace 00884110 Fonts_SlotCharWidth
replace 008843E0 Fonts_GlyphDraw
hook 00884A0F 00884A14   # Fonts_GlyphDraw quad call: remap UV coords for compact atlases
hook 0088A1ED 0088A1F3   # Fonts_RenderBatch: keep bound shader texture synced
replace 00873B40 Text_AsciiToWide
replace 00873B70 Text_WideToAscii
replace 008A3730 Save_WideToAsciiN
replace 008AA2B0 Save_AsciiToWideN
replace 008A3620 Text_NarrowForScript
hook 004B41EA 004B41F0   # Web_PagePtr: swap translated KPW1 string before AsciiToWide
replace 004B42C0 Web_IsUtf16Text
hook 008A2043 008A2045   # MissionTitle: skip CJK fallback that forces font 2
hook 00482C75 00482C7C   # EnglishFontLayout (0): region check
hook 00482C7E 00482C85   # EnglishFontLayout (0): japanese flag check
hook 00AE743E 00AE7445   # EnglishFontLayout (1a): region check
hook 00AE7447 00AE744E   # EnglishFontLayout (1a): japanese flag check
hook 00AE7A32 00AE7A39   # EnglishFontLayout (1b): region check
hook 00AE7A3B 00AE7A42   # EnglishFontLayout (1b): japanese flag check
hook 00AE8C25 00AE8C2C   # EnglishFontLayout (1c): region check
hook 00AE8C2E 00AE8C35   # EnglishFontLayout (1c): japanese flag check
hook 00AE9040 00AE9047   # EnglishFontLayout (1d): region check
hook 00AE9049 00AE9050   # EnglishFontLayout (1d): japanese flag check
hook 00479F5C 00479F63   # EnglishFontLayout (2a): region check
hook 00479F70 00479F77   # EnglishFontLayout (2a): japanese flag check
hook 007C6ED4 007C6EDB   # EnglishFontLayout (2b): region check
hook 007C6EE8 007C6EEF   # EnglishFontLayout (2b): japanese flag check
hook 007C8D7A 007C8D81   # EnglishFontLayout (2c): region check
hook 007C8D88 007C8D8F   # EnglishFontLayout (2c): japanese flag check
hook 0048E033 0048E03A   # EnglishFontLayout (3): region check
hook 0048E043 0048E04A   # EnglishFontLayout (3): japanese flag check
hook 008A2E51 008A2E58   # EnglishFontLayout (4): region check
hook 008A2E5C 008A2E63   # EnglishFontLayout (4): japanese flag check
hook 00B81D35 00B81D3C   # EnglishFontLayout (5): region check
hook 00B81D3E 00B81D45   # EnglishFontLayout (5): japanese flag check
"""


def patch_community_fixes(path: str) -> None:
    with open(path, "r") as f:
        c = f.read()
    if '#include "korean_patch.inc"' in c:
        return
    marker = "namespace recomp::gen {"
    if marker not in c:
        sys.exit(f"{path}: unexpected layout (missing {marker!r})")
    c = c.replace(marker, '#include "korean_patch.inc"\n\n' + marker, 1)
    with open(path, "w") as f:
        f.write(c)


def patch_language(path: str) -> None:
    with open(path, "r") as f:
        c = f.read()
    if "KoreanPatchActive" in c:
        return

    decl_anchor = "void f_008A3880_lifted(Ctx& c);\n"
    if decl_anchor not in c:
        sys.exit(f"{path}: missing {decl_anchor!r}")
    c = c.replace(decl_anchor, decl_anchor + "bool KoreanPatchActive();\n", 1)

    gxt_old = "  f_008A3880_lifted(c);\n  if (!Russian()) return;\n"
    gxt_new = (
        "  f_008A3880_lifted(c);\n"
        "  if (!Russian()) {\n"
        "    if (KoreanPatchActive() && !Rd8(self + kTextJapanese)) {\n"
        "      const uint32_t lang = ask ? LookupAnswer() : Rd32(kLanguage);\n"
        "      if (lang == language::kAmerican || lang > 4) Wr8(self + kTextRegion, 'j');\n"
        "    }\n"
        "    return;\n"
        "  }\n"
    )
    if gxt_old not in c:
        sys.exit(f"{path}: missing f_008A3880 anchor")
    c = c.replace(gxt_old, gxt_new, 1)

    ctor_old = "void hook_008A3E02(Ctx& c) { Wr8(c.esi + kTextRegion, Russian() ? 'r' : 'e'); }"
    ctor_new = (
        "void hook_008A3E02(Ctx& c) {\n"
        "  Wr8(c.esi + kTextRegion, Russian() ? 'r' : KoreanPatchActive() ? 'j' : 'e');\n"
        "}"
    )
    if ctor_old not in c:
        sys.exit(f"{path}: missing hook_008A3E02 anchor")
    c = c.replace(ctor_old, ctor_new, 1)

    with open(path, "w") as f:
        f.write(c)


def patch_manifest(path: str) -> None:
    with open(path, "r") as f:
        c = f.read()
    if MANIFEST_MARKER in c:
        return
    if not c.endswith("\n"):
        c += "\n"
    c += MANIFEST_BLOCK
    with open(path, "w") as f:
        f.write(c)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--kit", required=True, help="Path to Liberty Pro Max kit directory")
    args = ap.parse_args()

    here = os.path.dirname(os.path.abspath(__file__))
    inc_src = os.path.join(here, "korean_patch.inc")
    if not os.path.isfile(inc_src):
        sys.exit(f"missing {inc_src}")

    src_dir = os.path.join(args.kit, "src")
    man_path = os.path.join(args.kit, "manifest", "gtaiv.manifest")
    shutil.copy2(inc_src, os.path.join(src_dir, "korean_patch.inc"))
    patch_community_fixes(os.path.join(src_dir, "community_fixes.cpp"))
    patch_language(os.path.join(src_dir, "language.cpp"))
    patch_manifest(man_path)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
