// Native KoreanPatch support for GTA IV 1.0.8.0 (macIV).
//
// Translates KoreanPatch.asi v0.11.3 hooks into native ARM64/C++ runtime
// hooks so Korean patches (both inside the game folder and in mods/) work
// without an x86 ASI loader or runtime x86 code patching.
//
// Activated automatically when KoreanPatch.ini, pc\textures\fonts_j.wtd, and
// common\data\fonts_j.dat are present via HostPath() (covering mods/, update/,
// and GameData/). Disable with GTAIV_KOREAN_PATCH=0.

#pragma once

#include <sys/stat.h>

#include <algorithm>
#include <array>
#include <cctype>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

#include "hook_util.h"
#include "option.h"
#include "runtime/hle/kernel32_state.h"
#include "runtime/lifted.h"
#include "runtime/log.h"
#include "runtime/runtime.h"

namespace recomp::gen {

void f_00873B40_lifted(Ctx& c);
void f_00873B70_lifted(Ctx& c);
void f_008A3730_lifted(Ctx& c);
void f_008AA2B0_lifted(Ctx& c);
void f_008A3620_lifted(Ctx& c);
void f_00873F20_lifted(Ctx& c);
void f_00874040_lifted(Ctx& c);
void f_00884110_lifted(Ctx& c);
void f_008843E0_lifted(Ctx& c);
void f_004B42C0_lifted(Ctx& c);

namespace korean_patch {

using namespace hook;

// Guest globals in GTA IV 1.0.8.0:
constexpr gaddr kKpRegion = 0x011FB728;          // char ('e', 'r', 'j', ...)
constexpr gaddr kKpJapaneseFlag = 0x011FB72B;    // uint8_t
constexpr gaddr kKpBatchCounts = 0x011EC920;     // uint32_t[4] per font slot
constexpr gaddr kKpFontTableBase = 0x011EC930;   // font[0] start (stride 0x258)
constexpr gaddr kKpFontTexOffset = 0x240;        // tex pointer inside font struct
constexpr gaddr kKpFontStride = 0x258;
constexpr gaddr kKpCharMap = 0x011ED290;         // uint16_t[(font*3+sub)*256 + ch]
constexpr gaddr kKpSlotFontOverride = 0x00F360E8;  // int32_t (-1 = TLS font slot)
constexpr gaddr kKpSlotTableBase = 0x011F5BCC;     // slot[0..1] font state (stride 0x48)
constexpr uint32_t kKpSlotStride = 0x48;
constexpr uint32_t kKpSlotFontOffset = 0x24;       // +0x24 = font, +0x25 = subfont
constexpr gaddr kKpRenderSubFont = 0x00F38139;   // uint8_t
constexpr gaddr kKpRenderFont = 0x00F3813D;      // uint8_t
constexpr gaddr kKpScriptNarrowBuf = 0x011FB738; // 2 x 0x800 buffers

constexpr gaddr kFnGetTexFromWtd = 0x00887220;   // thiscall(dst_slot, tex_name)
constexpr gaddr kFnFlushFontBatch = 0x00874180;  // cdecl(int slot)
constexpr gaddr kFnSetTexture = 0x0085CF60;      // cdecl(tex, 1)

constexpr float kGameGridCell = 41.0f / 2048.0f;  // 0.02001953125f
constexpr int kMaxAtlases = 8;
constexpr int kGlyphMapSize = 0x961;

struct Atlas {
  std::string name;
  uint32_t tex = 0;
  bool compact = false;
  bool has_prop = false;
  int cols = 0;
  float cell = 0.0f;
  float cell_v = 0.0f;
  int prop[96]{};
  uint16_t glyph_map[kGlyphMapSize]{};
};

struct WebEntry {
  uint64_t hash;
  uint32_t offset;
  uint32_t len;
};

struct State {
  bool enabled = false;
  bool korean_in_all_fonts = true;
  bool english_font_layout = true;
  bool script_text = true;

  // Map[engine_font 0..3][subfont 0..2] -> atlas index, or -1 if game default.
  int map[4][3]{};
  std::vector<Atlas> atlases;
  std::unordered_map<std::string, int> atlas_by_name;

  // KPW1 translated web strings table + guest-copied UTF-8 pool.
  std::vector<WebEntry> web_entries;
  gaddr web_pool_guest = 0;
  uint32_t web_pool_size = 0;

  // Scratch 0x258-byte guest font slot for loading extra textures (font4g, font4b).
  gaddr scratch_font_slot = 0;
  std::vector<gaddr> atlas_name_va;

  std::mutex runtime_mu;
};

struct DrawCtx {
  bool active = false;
  int atlas_idx = -1;
};

inline thread_local DrawCtx t_draw;

inline bool FileExistsHost(const std::string& rel, std::string* out_host = nullptr) {
  const std::string host = HostPath(Game().guest_dir + "\\" + rel);
  struct stat st;
  if (stat(host.c_str(), &st) == 0 && S_ISREG(st.st_mode)) {
    if (out_host) *out_host = host;
    return true;
  }
  return false;
}

inline uint32_t KpGuestCopy(const void* data, size_t size) {
  static std::mutex mu;
  static uint32_t block = 0, used = 0, end = 0;
  std::lock_guard<std::mutex> l(mu);
  const uint32_t need = uint32_t((size + 3) & ~size_t(3));
  if (!block || need > end - used) {
    const uint32_t room = std::max<uint32_t>(0x10000, (need + 0xFFFF) & ~0xFFFFu);
    const uint64_t b = g_proc->vm.Reserve(0, room);
    if (!b || !g_proc->vm.Commit(b, room, Prot::RW)) return 0;
    block = used = uint32_t(b);
    end = block + room;
  }
  const uint32_t va = used;
  std::memcpy(GPtr(va), data, size);
  used += need;
  return va;
}

inline std::string TrimStr(const std::string& s) {
  size_t a = 0;
  while (a < s.size() && std::isspace(static_cast<unsigned char>(s[a]))) ++a;
  size_t b = s.size();
  while (b > a && std::isspace(static_cast<unsigned char>(s[b - 1]))) --b;
  return s.substr(a, b - a);
}

inline std::string LowerStr(std::string s) {
  for (char& ch : s) ch = static_cast<char>(std::tolower(static_cast<unsigned char>(ch)));
  return s;
}

inline int EnsureAtlas(State& st, const std::string& raw_name) {
  const std::string key = LowerStr(TrimStr(raw_name));
  if (key.empty()) return -1;
  auto it = st.atlas_by_name.find(key);
  if (it != st.atlas_by_name.end()) return it->second;
  if (static_cast<int>(st.atlases.size()) >= kMaxAtlases) return -1;
  Atlas a;
  a.name = TrimStr(raw_name);
  std::fill(std::begin(a.glyph_map), std::end(a.glyph_map), uint16_t(0xFFFF));
  for (uint16_t i = 0; i < 0x60; ++i) a.glyph_map[i] = i;
  const int idx = static_cast<int>(st.atlases.size());
  st.atlases.push_back(std::move(a));
  st.atlas_by_name[key] = idx;
  return idx;
}

inline void ParseIni(State& st, const std::string& host_path) {
  for (int f = 0; f < 4; ++f)
    for (int s = 0; s < 3; ++s) st.map[f][s] = -1;

  // Ensure font4 is always atlas index 0 when referenced or by default.
  EnsureAtlas(st, "font4");

  std::ifstream in(host_path);
  std::string line, section;
  while (std::getline(in, line)) {
    if (!line.empty() && line.back() == '\r') line.pop_back();
    const size_t semi = line.find(';');
    if (semi != std::string::npos) line.resize(semi);
    line = TrimStr(line);
    if (line.empty()) continue;
    if (line.front() == '[' && line.back() == ']') {
      section = LowerStr(TrimStr(line.substr(1, line.size() - 2)));
      continue;
    }
    const size_t eq = line.find('=');
    if (eq == std::string::npos) continue;
    const std::string k = LowerStr(TrimStr(line.substr(0, eq)));
    const std::string v = TrimStr(line.substr(eq + 1));

    if (section == "fonts") {
      if (k == "koreaninallfonts") st.korean_in_all_fonts = (std::atoi(v.c_str()) != 0);
      else if (k == "englishfontlayout") st.english_font_layout = (std::atoi(v.c_str()) != 0);
    } else if (section == "text") {
      if (k == "scripttext") st.script_text = (std::atoi(v.c_str()) != 0);
    } else if (section == "map") {
      const size_t dot = k.find('.');
      if (dot != std::string::npos) {
        const int f = std::atoi(k.substr(0, dot).c_str());
        const int s = std::atoi(k.substr(dot + 1).c_str());
        if (f >= 0 && f < 4 && s >= 0 && s < 3) st.map[f][s] = EnsureAtlas(st, v);
      }
    } else if (!section.empty()) {
      const int idx = EnsureAtlas(st, section);
      if (idx < 0) continue;
      Atlas& a = st.atlases[idx];
      if (k == "prop") {
        a.has_prop = true;
        const char* p = v.c_str();
        for (int i = 0; i < 96 && *p; ++i) {
          char* next = nullptr;
          long val = std::strtol(p, &next, 10);
          if (next == p) break;
          a.prop[i] = static_cast<int>(val);
          p = next;
        }
      } else if (k == "cols") {
        a.cols = std::atoi(v.c_str());
      } else if (k == "cell") {
        a.cell = std::strtof(v.c_str(), nullptr);
      } else if (k == "cellv") {
        a.cell_v = std::strtof(v.c_str(), nullptr);
      } else if (k == "glyphs") {
        const char* p = v.c_str();
        uint16_t cell = 0x60;
        while (*p) {
          char* next = nullptr;
          unsigned long gid = std::strtoul(p, &next, 16);
          if (next == p) break;
          if (gid < static_cast<unsigned long>(kGlyphMapSize)) a.glyph_map[gid] = cell;
          ++cell;
          p = next;
        }
        if (a.cols > 0 && a.cell > 0.0f && a.cell_v > 0.0f) a.compact = true;
      }
    }
  }
}

inline void LoadWebTable(State& st, const std::string& ini_rel_dir) {
  std::string web_host;
  if (!FileExistsHost(ini_rel_dir + "KoreanPatch_web.dat", &web_host) &&
      !FileExistsHost("plugins\\KoreanPatch_web.dat", &web_host) &&
      !FileExistsHost("scripts\\KoreanPatch_web.dat", &web_host) &&
      !FileExistsHost("KoreanPatch_web.dat", &web_host)) {
    return;
  }
  std::ifstream in(web_host, std::ios::binary | std::ios::ate);
  if (!in) return;
  const size_t sz = static_cast<size_t>(in.tellg());
  in.seekg(0);
  if (sz < 8) return;
  std::vector<uint8_t> buf(sz);
  if (!in.read(reinterpret_cast<char*>(buf.data()), sz)) return;
  if (std::memcmp(buf.data(), "KPW1", 4) != 0) return;

  uint32_t count = 0;
  std::memcpy(&count, buf.data() + 4, 4);
  const size_t table_bytes = size_t(count) * 16u;
  if (8u + table_bytes > sz) return;

  const size_t pool_off = 8u + table_bytes;
  const uint32_t pool_len = static_cast<uint32_t>(sz - pool_off);
  const gaddr guest_pool = KpGuestCopy(buf.data() + pool_off, pool_len);
  if (!guest_pool) return;

  st.web_entries.resize(count);
  for (uint32_t i = 0; i < count; ++i) {
    const uint8_t* p = buf.data() + 8 + size_t(i) * 16;
    WebEntry& e = st.web_entries[i];
    std::memcpy(&e.hash, p, 8);
    std::memcpy(&e.offset, p + 8, 4);
    std::memcpy(&e.len, p + 12, 4);
  }
  st.web_pool_guest = guest_pool;
  st.web_pool_size = pool_len;
}

inline State& GetState() {
  static State st;
  static std::once_flag once;
  std::call_once(once, []() {
    if (!OptionOn("GTAIV_KOREAN_PATCH", true)) return;
    std::string ini_host, ini_dir;
    if (FileExistsHost("plugins\\KoreanPatch.ini", &ini_host)) {
      ini_dir = "plugins\\";
    } else if (FileExistsHost("scripts\\KoreanPatch.ini", &ini_host)) {
      ini_dir = "scripts\\";
    } else if (FileExistsHost("KoreanPatch.ini", &ini_host)) {
      ini_dir = "";
    } else {
      return;
    }
    if (!FileExistsHost("pc\\textures\\fonts_j.wtd") ||
        !FileExistsHost("common\\data\\fonts_j.dat")) {
      WarnF("gtaiv: KoreanPatch.ini found, but fonts_j.wtd or fonts_j.dat is missing\n");
      return;
    }
    ParseIni(st, ini_host);
    LoadWebTable(st, ini_dir);
    st.enabled = true;
    WarnF("gtaiv: KoreanPatch active (%zu atlases, %zu web entries, all_fonts=%d, eng_layout=%d, script=%d)\n",
          st.atlases.size(), st.web_entries.size(), st.korean_in_all_fonts ? 1 : 0,
          st.english_font_layout ? 1 : 0, st.script_text ? 1 : 0);
  });
  return st;
}

inline bool Enabled() { return GetState().enabled; }
inline bool EnglishLayoutEnabled() {
  const State& st = GetState();
  return st.enabled && st.english_font_layout;
}

// Custom 2-byte UTF-8 codec used by KoreanPatch (codes 0x00A0..0x0980):
//   b0 = 0xC0 | (w >> 6)   (range 0xC2..0xE6)
//   b1 = 0x80 | (w & 0x3F) (range 0x80..0xBF)
inline bool IsKpUtf8Pair(uint8_t b0, uint8_t b1, uint16_t* out_w) {
  if (static_cast<uint8_t>(b0 + 0x3E) > 0x24) return false;
  if (static_cast<uint8_t>(b1 - 0x80) > 0x3F) return false;
  const uint16_t w = static_cast<uint16_t>(((b0 & 0x3F) << 6) | (b1 & 0x3F));
  if (static_cast<uint32_t>(w - 0xA0u) > 0x08E0u) return false;
  *out_w = w;
  return true;
}

inline bool IsKpCode(uint16_t w) { return static_cast<uint32_t>(w - 0xA0u) <= 0x08E0u; }

inline void AsciiToWideUnbounded(gaddr src_va, gaddr dst_va) {
  if (!src_va) return;
  const uint8_t* src = static_cast<const uint8_t*>(GPtr(src_va));
  // Skip orphan continuation bytes if truncated at start.
  while (*src >= 0x80 && *src <= 0xBF) ++src;
  size_t out = 0;
  while (uint8_t b0 = *src) {
    uint16_t w = b0;
    if (static_cast<uint8_t>(b0 + 0x3E) <= 0x24) {
      const uint8_t b1 = src[1];
      if (IsKpUtf8Pair(b0, b1, &w)) {
        Wr16(dst_va + out * 2, w);
        ++out;
        src += 2;
        continue;
      }
      if (b1 == '\0' || b1 == '.') {
        ++src;
        continue;
      }
    }
    Wr16(dst_va + out * 2, w);
    ++out;
    ++src;
  }
  Wr16(dst_va + out * 2, 0);
}

inline void AsciiToWideBounded(gaddr dst_va, gaddr src_va, int max_wchars) {
  if (max_wchars <= 0) return;
  if (!src_va) {
    for (int i = 0; i < max_wchars; ++i) Wr16(dst_va + i * 2, 0);
    return;
  }
  const uint8_t* src = static_cast<const uint8_t*>(GPtr(src_va));
  while (*src >= 0x80 && *src <= 0xBF) ++src;
  int out = 0;
  const int limit = max_wchars - 1;
  while (out < limit) {
    const uint8_t b0 = *src;
    if (!b0) break;
    uint16_t w = b0;
    if (static_cast<uint8_t>(b0 + 0x3E) <= 0x24) {
      const uint8_t b1 = src[1];
      if (IsKpUtf8Pair(b0, b1, &w)) {
        Wr16(dst_va + out * 2, w);
        ++out;
        src += 2;
        continue;
      }
      if (b1 == '\0' || b1 == '.') {
        ++src;
        continue;
      }
    }
    Wr16(dst_va + out * 2, w);
    ++out;
    ++src;
  }
  Wr16(dst_va + out * 2, 0);
}

inline void WideToAsciiUnbounded(gaddr src_va, gaddr dst_va) {
  if (!src_va) return;
  size_t si = 0, di = 0;
  while (const uint16_t w = Rd16(src_va + si * 2)) {
    ++si;
    if (IsKpCode(w)) {
      Wr8(dst_va + di++, static_cast<uint8_t>(0xC0u | (w >> 6)));
      Wr8(dst_va + di++, static_cast<uint8_t>(0x80u | (w & 0x3Fu)));
    } else {
      Wr8(dst_va + di++, static_cast<uint8_t>(w & 0xFFu));
    }
  }
  Wr8(dst_va + di, 0);
}

inline void WideToAsciiBounded(gaddr dst_va, gaddr src_va, int max_bytes) {
  if (max_bytes <= 0) return;
  if (!src_va) {
    Wr8(dst_va, 0);
    return;
  }
  int di = 0;
  const int limit = max_bytes - 1;
  for (size_t si = 0;; ++si) {
    const uint16_t w = Rd16(src_va + si * 2);
    if (!w) break;
    if (IsKpCode(w)) {
      if (di + 2 > limit) break;
      Wr8(dst_va + di++, static_cast<uint8_t>(0xC0u | (w >> 6)));
      Wr8(dst_va + di++, static_cast<uint8_t>(0x80u | (w & 0x3Fu)));
    } else {
      if (di + 1 > limit) break;
      Wr8(dst_va + di++, static_cast<uint8_t>(w & 0xFFu));
    }
  }
  Wr8(dst_va + di, 0);
}

inline int MapAtlas(const State& st, uint8_t font, uint8_t sub, uint32_t glyph_code) {
  if (!st.enabled || !st.korean_in_all_fonts) return -1;
  if (font >= 4 || sub >= 3) return -1;
  const int atlas_idx = st.map[font][sub];
  if (atlas_idx < 0 || atlas_idx >= static_cast<int>(st.atlases.size())) return -1;
  if (glyph_code >= static_cast<uint32_t>(kGlyphMapSize)) return -1;
  return atlas_idx;
}

inline void LoadKoreanAtlases(Ctx& c) {
  State& st = GetState();
  if (!st.enabled || st.atlases.empty()) return;
  std::lock_guard<std::mutex> l(st.runtime_mu);
  st.atlases[0].tex = Rd32(kKpFontTableBase + 2 * kKpFontStride + kKpFontTexOffset);
  if (st.atlases.size() > 1) {
    if (!st.scratch_font_slot) {
      uint8_t zeros[kKpFontStride]{};
      st.scratch_font_slot = KpGuestCopy(zeros, sizeof(zeros));
      st.atlas_name_va.assign(st.atlases.size(), 0);
      for (size_t i = 1; i < st.atlases.size(); ++i) {
        st.atlas_name_va[i] = KpGuestCopy(st.atlases[i].name.c_str(), st.atlases[i].name.size() + 1);
      }
    }
    KeepRegs kr(c);
    for (size_t i = 1; i < st.atlases.size(); ++i) {
      if (!st.atlas_name_va[i] || !st.scratch_font_slot) continue;
      c.ecx = st.scratch_font_slot;
      CallGuest(c, kFnGetTexFromWtd, {st.atlas_name_va[i]});
      st.atlases[i].tex = Rd32(st.scratch_font_slot + kKpFontTexOffset);
    }
  }
  WarnF("gtaiv: KoreanPatch textures: font4=%08X%s%s\n", st.atlases[0].tex,
        st.atlases.size() > 1 ? " font4g loaded" : "",
        st.atlases.size() > 2 ? " font4b loaded" : "");
}

// Switch slot 2's active texture cleanly by flushing pending slot-2 quads first.
inline void SwitchSlot2Tex(Ctx& c, uint32_t tex) {
  const gaddr slot2_tex_va = kKpFontTableBase + 2 * kKpFontStride + kKpFontTexOffset;
  if (!tex || Rd32(slot2_tex_va) == tex) return;
  KeepRegs kr(c);
  if (Rd32(kKpBatchCounts + 2 * 4) > 0) CallGuest(c, kFnFlushFontBatch, {2});
  Wr32(slot2_tex_va, tex);
  CallGuest(c, kFnSetTexture, {tex, 1});
}

inline uint32_t GetFontSlot(const Ctx& c) {
  const uint32_t ovr = Rd32(kKpSlotFontOverride);
  if (ovr != 0xFFFFFFFFu) return ovr;
  const uint32_t tls_arr = Rd32(c.fs_base + 0x2Cu);
  const uint32_t tls_idx = Rd32(0x01744224);
  const uint32_t tls_blk = Rd32(tls_arr + tls_idx * 4u);
  return (Rd32(tls_blk + 0x74) >> 2) & 1u;
}

template <typename LiftedFn>
inline void CallWithMappedWidth(Ctx& c, LiftedFn lifted, gaddr font_va, gaddr sub_va,
                                uint32_t glyph_code) {
  const State& st = GetState();
  const uint8_t orig_font = Rd8(font_va);
  const uint8_t orig_sub = Rd8(sub_va);
  const int atlas_idx =
      (t_draw.active && glyph_code < static_cast<uint32_t>(kGlyphMapSize))
          ? t_draw.atlas_idx
          : MapAtlas(st, orig_font, orig_sub, glyph_code);
  if (atlas_idx < 0) return lifted(c);

  const Atlas& a = st.atlases[atlas_idx];
  const Atlas& base = st.atlases[0];
  bool restore_width = false;
  gaddr width_va = 0;
  uint8_t orig_width = 0;
  if (glyph_code < 0x60 && atlas_idx > 0 && a.has_prop && base.has_prop) {
    const uint16_t mapped = Rd16(kKpCharMap + ((6u * 0x100u) + glyph_code) * 2u);
    if (mapped < 0x240) {
      width_va = kKpFontTableBase + 2 * kKpFontStride + mapped;
      orig_width = Rd8(width_va);
      const int adjusted = int(orig_width) + base.prop[glyph_code] - a.prop[glyph_code];
      Wr8(width_va, static_cast<uint8_t>(std::clamp(adjusted, 0, 255)));
      restore_width = true;
    }
  }

  Wr8(font_va, 2);
  Wr8(sub_va, 0);
  lifted(c);
  Wr8(font_va, orig_font);
  Wr8(sub_va, orig_sub);
  if (restore_width) Wr8(width_va, orig_width);
}

inline void CmpRegionNotJ(Ctx& c) {
  if (EnglishLayoutEnabled()) CmpFlags<1>(c, 1, 0);  // ZF=0: pretend region != 'j'
  else CmpFlags<1>(c, Rd8(kKpRegion), 0x6A);
}

inline void CmpJapFlagZero(Ctx& c) {
  if (EnglishLayoutEnabled()) CmpFlags<1>(c, 0, 0);  // ZF=1: pretend japanese flag == 0
  else CmpFlags<1>(c, Rd8(kKpJapaneseFlag), 0);
}

}  // namespace korean_patch

bool KoreanPatchActive() { return korean_patch::Enabled(); }

// Font atlas hooks: load font4g/font4b right after game loads font4.
void hook_008876B5(Ctx& c) {
  if (korean_patch::Enabled() && (Rd8(korean_patch::kKpRegion) == 'j' || Rd8(korean_patch::kKpJapaneseFlag))) {
    korean_patch::LoadKoreanAtlases(c);
  }
  hook::Push(c, 0x00D87840);
}

void hook_00887D29(Ctx& c) {
  if (korean_patch::Enabled() && (Rd8(korean_patch::kKpRegion) == 'j' || Rd8(korean_patch::kKpJapaneseFlag))) {
    korean_patch::LoadKoreanAtlases(c);
  }
  hook::CmpFlags<4>(c, Rd32(0x0112D788), 2);
}

// Glyphs: width calculations (render width, draw layout width, and slot string-measure width).
void f_00873F20(Ctx& c) {
  korean_patch::CallWithMappedWidth(c, f_00873F20_lifted, korean_patch::kKpRenderFont,
                                    korean_patch::kKpRenderSubFont, Rd32(c.esp + 4) & 0xFFFFu);
}

void f_00874040(Ctx& c) {
  korean_patch::CallWithMappedWidth(c, f_00874040_lifted, korean_patch::kKpRenderFont,
                                    korean_patch::kKpRenderSubFont, Rd32(c.esp + 4) & 0xFFFFu);
}

void f_00884110(Ctx& c) {
  const uint32_t slot = korean_patch::GetFontSlot(c);
  if (slot >= 2) return f_00884110_lifted(c);
  const gaddr font_va =
      korean_patch::kKpSlotTableBase + slot * korean_patch::kKpSlotStride +
      korean_patch::kKpSlotFontOffset;
  korean_patch::CallWithMappedWidth(c, f_00884110_lifted, font_va, font_va + 1,
                                    Rd32(c.esp + 4) & 0xFFFFu);
}

// Fonts_glyph_draw (float x, float y, uint32_t glyph, uint8_t flag).
void f_008843E0(Ctx& c) {
  const auto& st = korean_patch::GetState();
  const uint32_t glyph = Rd32(c.esp + 0x0C) & 0xFFFFu;
  const uint8_t orig_font = Rd8(korean_patch::kKpRenderFont);
  const uint8_t orig_sub = Rd8(korean_patch::kKpRenderSubFont);
  const int atlas_idx = korean_patch::MapAtlas(st, orig_font, orig_sub, glyph);
  if (atlas_idx < 0) {
    if (st.enabled && orig_font == 2 && !st.atlases.empty() && st.atlases[0].tex) {
      korean_patch::SwitchSlot2Tex(c, st.atlases[0].tex);
    }
    return f_008843E0_lifted(c);
  }

  const uint32_t tex = st.atlases[atlas_idx].tex;
  if (tex) korean_patch::SwitchSlot2Tex(c, tex);

  const korean_patch::DrawCtx prev = korean_patch::t_draw;
  korean_patch::t_draw = {true, atlas_idx};
  Wr8(korean_patch::kKpRenderFont, 2);
  Wr8(korean_patch::kKpRenderSubFont, 0);
  f_008843E0_lifted(c);
  Wr8(korean_patch::kKpRenderFont, orig_font);
  Wr8(korean_patch::kKpRenderSubFont, orig_sub);
  korean_patch::t_draw = prev;
}

// Before call 0x00884300 inside Fonts_glyph_draw: remap UV quad when drawing from a compact atlas.
// Args on stack at 0x00884A0F: [esp+0]=screen_rect, [esp+4]=uv_quad, [esp+8]=color, [esp+12]=flag.
void hook_00884A0F(Ctx& c) {
  const auto& d = korean_patch::t_draw;
  const auto& st = korean_patch::GetState();
  if (d.active && d.atlas_idx >= 0 && d.atlas_idx < static_cast<int>(st.atlases.size())) {
    const auto& atlas = st.atlases[d.atlas_idx];
    if (atlas.compact) {
      const uint32_t uv_va = Rd32(c.esp + 4);
      const float u0 = hook::RdF32(uv_va);
      const float v0 = hook::RdF32(uv_va + 4);
      const float u1 = hook::RdF32(uv_va + 8);
      const float v1 = hook::RdF32(uv_va + 12);
      const int ecol = static_cast<int>(u0 / korean_patch::kGameGridCell + 0.5f);
      const int erow = static_cast<int>(v1 / korean_patch::kGameGridCell);
      if (ecol >= 0 && ecol <= 48 && erow >= 0 && erow <= 48) {
        const int eidx = erow * 49 + ecol;
        const uint16_t mapped = atlas.glyph_map[eidx];
        if (mapped != 0xFFFF) {
          const int ccol = mapped % atlas.cols;
          const int crow = mapped / atlas.cols;
          const float sx = atlas.cell / korean_patch::kGameGridCell;
          const float sy = atlas.cell_v / korean_patch::kGameGridCell;
          const float base_u = ecol * korean_patch::kGameGridCell;
          const float base_v = erow * korean_patch::kGameGridCell;
          const float orig_u_off = ccol * atlas.cell;
          const float orig_v_off = crow * atlas.cell_v;
          hook::WrF32(uv_va + 0, orig_u_off + (u0 - base_u) * sx);
          hook::WrF32(uv_va + 4, orig_v_off + (v0 - base_v) * sy);
          hook::WrF32(uv_va + 8, orig_u_off + (u1 - base_u) * sx);
          hook::WrF32(uv_va + 12, orig_v_off + (v1 - base_v) * sy);
        } else if (st.atlases[0].tex) {
          // Missing from compact atlas: draw this single glyph from base font4.
          korean_patch::SwitchSlot2Tex(c, st.atlases[0].tex);
        }
      }
    }
  }
  CallGuest(c, 0x00884300, {Rd32(c.esp), Rd32(c.esp + 4), Rd32(c.esp + 8), Rd32(c.esp + 12)});
}

// Fonts_render_batch: ensure bound shader texture matches current font slot before rendering.
void hook_0088A1ED(Ctx& c) {
  const uint8_t rf = Rd8(korean_patch::kKpRenderFont);
  const auto& st = korean_patch::GetState();
  if (st.enabled && rf < 4) {
    if (rf == 2 && !st.atlases.empty() && st.atlases[0].tex) {
      korean_patch::SwitchSlot2Tex(c, st.atlases[0].tex);
    }
    const uint32_t tex = Rd32(korean_patch::kKpFontTableBase + rf * korean_patch::kKpFontStride +
                              korean_patch::kKpFontTexOffset);
    if (tex) {
      hook::KeepRegs kr(c);
      CallGuest(c, korean_patch::kFnSetTexture, {tex, 1});
    }
  }
  c.ecx = (c.ecx & ~0xFFu) | rf;
}

// Text codecs: 2-byte UTF-8 <-> UTF-16 for Hangul & compatibility glyphs (0x00A0..0x0980).
void f_00873B40(Ctx& c) {
  if (!korean_patch::Enabled()) return f_00873B40_lifted(c);
  korean_patch::AsciiToWideUnbounded(Rd32(c.esp + 4), Rd32(c.esp + 8));
  c.esp += 4;
}

void f_00873B70(Ctx& c) {
  if (!korean_patch::Enabled()) return f_00873B70_lifted(c);
  korean_patch::WideToAsciiUnbounded(Rd32(c.esp + 4), Rd32(c.esp + 8));
  c.esp += 4;
}

void f_008A3730(Ctx& c) {
  if (!korean_patch::Enabled()) return f_008A3730_lifted(c);
  korean_patch::WideToAsciiBounded(Rd32(c.esp + 4), Rd32(c.esp + 8), static_cast<int>(Rd32(c.esp + 12)));
  c.esp += 4;
}

void f_008AA2B0(Ctx& c) {
  if (!korean_patch::Enabled()) return f_008AA2B0_lifted(c);
  korean_patch::AsciiToWideBounded(Rd32(c.esp + 4), Rd32(c.esp + 8), static_cast<int>(Rd32(c.esp + 12)));
  c.esp += 4;
}

// Script text narrowing (CText::NarrowForScript: dst TLS 2 KiB buffer).
void f_008A3620(Ctx& c) {
  const auto& st = korean_patch::GetState();
  if (!st.enabled || !st.script_text) return f_008A3620_lifted(c);

  const uint32_t src_arg = Rd32(c.esp + 4);
  const uint8_t char_off = Rd8(c.esp + 8);
  const bool raw = Rd8(c.esp + 12) != 0;

  const uint32_t tls_arr = Rd32(c.fs_base + 0x2Cu);
  const uint32_t tls_idx = Rd32(0x01744224);
  const uint32_t tls_blk = Rd32(tls_arr + tls_idx * 4u);
  const uint32_t slot = (Rd32(tls_blk + 0x74) >> 2) & 1u;
  const gaddr dst_va = korean_patch::kKpScriptNarrowBuf + slot * 0x800u;

  gaddr src_va = src_arg;
  if (char_off > 0 && src_va) src_va += uint32_t(char_off) * 2u;

  size_t out = 0;
  if (src_va) {
    for (size_t i = 0; out < 0x7FE; ++i) {
      const uint16_t w = Rd16(src_va + i * 2);
      if (!w) break;
      if (raw) {
        Wr8(dst_va + out++, static_cast<uint8_t>(w & 0xFFu));
      } else if (korean_patch::IsKpCode(w)) {
        Wr8(dst_va + out++, static_cast<uint8_t>(0xC0u | (w >> 6)));
        Wr8(dst_va + out++, static_cast<uint8_t>(0x80u | (w & 0x3Fu)));
      } else if (w < 0xFF) {
        Wr8(dst_va + out++, static_cast<uint8_t>(w & 0xFFu));
      } else if (w == 0x807Eu) {
        Wr8(dst_va + out++, '~');
      } else if (w == 0x8061u) {
        Wr8(dst_va + out++, 'a');
      } else if (w == 0x8031u) {
        Wr8(dst_va + out++, '1');
      } else {
        Wr8(dst_va + out++, '?');
      }
    }
  }
  Wr8(dst_va + out, 0);
  c.eax = dst_va;
  c.esp += 4;
}

// In-game web browser: page text lookup from KoreanPatch_web.dat (KPW1).
void hook_004B41EA(Ctx& c) {
  c.ebp = Rd32(c.esi + 0xD8);
  const auto& st = korean_patch::GetState();
  if (!st.enabled || st.web_entries.empty() || !st.web_pool_guest || !c.ebp) return;

  // Hash the 8-bit page text string with FNV-1a64 (1 byte per character).
  uint64_t h = 0xCBF29CE484222325ULL;
  for (size_t i = 0;; ++i) {
    const uint8_t b0 = Rd8(c.ebp + i);
    if (!b0) break;
    h ^= b0;
    h *= 0x100000001B3ULL;
  }
  auto it = std::lower_bound(st.web_entries.begin(), st.web_entries.end(), h,
                             [](const korean_patch::WebEntry& e, uint64_t key) { return e.hash < key; });
  if (it != st.web_entries.end() && it->hash == h && it->offset < st.web_pool_size) {
    c.ebp = st.web_pool_guest + it->offset;
  }
}

// Web wide/8-bit text detector (custom regcall: eax=ptr, ecx=len -> al=is_wide).
void f_004B42C0(Ctx& c) {
  if (!korean_patch::Enabled()) return f_004B42C0_lifted(c);
  const gaddr ptr = c.eax;
  const int32_t len = static_cast<int32_t>(c.ecx);
  if (len <= 0 || !ptr) {
    c.eax = 0;
    c.esp += 4;
    return;
  }
  const uint8_t* p = static_cast<const uint8_t*>(GPtr(ptr));
  if (p[0] == 0) {
    c.eax = 0;
    c.esp += 4;
    return;
  }
  if (len >= 2 && (len & 1) == 0) {
    bool wide = false;
    for (int i = 0; i + 1 < len; i += 2) {
      const uint16_t w = uint16_t(p[i]) | (uint16_t(p[i + 1]) << 8);
      if (p[i + 1] == 0 || korean_patch::IsKpCode(w)) {
        wide = true;
      } else if (p[i + 1] >= 0x20) {
        wide = false;
        break;
      }
    }
    c.eax = wide ? 1 : 0;
    c.esp += 4;
    return;
  }
  f_004B42C0_lifted(c);
}

// Mission title: skip CJK fallback that forces font 2 when KoreanInAllFonts is on.
void hook_008A2043(Ctx& c) {
  if (korean_patch::Enabled() && korean_patch::GetState().korean_in_all_fonts) {
    hook::TestFlags8(c, 0);  // ZF=1 -> always take je 0x8A209E
  } else {
    hook::TestFlags8(c, static_cast<uint8_t>(c.eax & 0xFFu));
  }
}

// EnglishFontLayout hooks: keep western menu/HUD fonts instead of CJK font 2 / 7.
void hook_00482C75(Ctx& c) { korean_patch::CmpRegionNotJ(c); }
void hook_00482C7E(Ctx& c) { korean_patch::CmpJapFlagZero(c); }

void hook_00AE743E(Ctx& c) { korean_patch::CmpRegionNotJ(c); }
void hook_00AE7447(Ctx& c) { korean_patch::CmpJapFlagZero(c); }
void hook_00AE7A32(Ctx& c) { korean_patch::CmpRegionNotJ(c); }
void hook_00AE7A3B(Ctx& c) { korean_patch::CmpJapFlagZero(c); }
void hook_00AE8C25(Ctx& c) { korean_patch::CmpRegionNotJ(c); }
void hook_00AE8C2E(Ctx& c) { korean_patch::CmpJapFlagZero(c); }
void hook_00AE9040(Ctx& c) { korean_patch::CmpRegionNotJ(c); }
void hook_00AE9049(Ctx& c) { korean_patch::CmpJapFlagZero(c); }

void hook_00479F5C(Ctx& c) { korean_patch::CmpRegionNotJ(c); }
void hook_00479F70(Ctx& c) { korean_patch::CmpJapFlagZero(c); }

void hook_007C6ED4(Ctx& c) { korean_patch::CmpRegionNotJ(c); }
void hook_007C6EE8(Ctx& c) { korean_patch::CmpJapFlagZero(c); }

void hook_007C8D7A(Ctx& c) { korean_patch::CmpRegionNotJ(c); }
void hook_007C8D88(Ctx& c) { korean_patch::CmpJapFlagZero(c); }

void hook_0048E033(Ctx& c) { korean_patch::CmpRegionNotJ(c); }
void hook_0048E043(Ctx& c) { korean_patch::CmpJapFlagZero(c); }

void hook_008A2E51(Ctx& c) { korean_patch::CmpRegionNotJ(c); }
void hook_008A2E5C(Ctx& c) { korean_patch::CmpJapFlagZero(c); }

void hook_00B81D35(Ctx& c) { korean_patch::CmpRegionNotJ(c); }
void hook_00B81D3E(Ctx& c) { korean_patch::CmpJapFlagZero(c); }

}  // namespace recomp::gen
