// asi_runtime.cpp: ASI / DLL mods for the recompiled game (macIV).
//
// macIV's installer (tools/asi/asi_prepare.py) rebases the player's mods,
// strips their static TLS directory and lifts them into the game binary
// with recomp_lift --module, next to GTAIV.exe. This file is copied into
// the Builder kit's src/ with the asi_config.inc the installer generated,
// and main.cpp calls GtaivAsiConfigure before RunProcess (after it has set
// GameConfig::read_redirect and thread_qos, which this chains). It
//   - checks that the prepared files in the game folder are the ones that
//     were lifted (size and SHA-256), then hands them to the runtime as
//     lifted DLLs (GameConfig::lifted_dlls), always read from there;
//   - gives modules with __declspec(thread) data a static TLS slot, which
//     the runtime only does itself for x64 guests;
//   - loads the mods (LoadLibraryA, as an ASI loader does) on the game's
//     main thread before the EXE's entry point runs;
//   - provides the Win32 functions the runtime lacks and mods need: fibers
//     (ScriptHook's scripts run as fibers) and profile (.ini) files
//     (trainers keep their settings in them).
// GTAIV_ASI=0 in the environment turns all of it off.

#if !defined(__aarch64__)
#error "asi_runtime.cpp: fibers are implemented for arm64 hosts only"
#endif

#include <CommonCrypto/CommonDigest.h>
#include <sys/mman.h>
#include <sys/stat.h>

#include <algorithm>
#include <atomic>
#include <cctype>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <exception>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

#include "runtime/runtime.h"
#include "runtime/log.h"
#include "runtime/watchdog.h"
#include "runtime/hle/hle.h"
#include "runtime/hle/kernel32_state.h"

namespace {

using recomp::gaddr;

// One prepared module (asi_config.inc).
struct AsiMod {
  const char* rel;     // guest path below the game folder, '\' separated
  uint32_t base;       // where it was rebased and lifted
  bool load;           // a mod: LoadLibrary it at start (else a dependency)
  uint32_t size;       // the prepared file
  const char* sha256;  // of the prepared file, lower case hex
  uint32_t tls_raw_start, tls_raw_end, tls_index_va, tls_zero_fill;
};

const AsiMod kMods[] = {
#include "asi_config.inc"
    {nullptr, 0, false, 0, nullptr, 0, 0, 0, 0},
};

constexpr uint32_t kTlsArraySlots = 64;  // runtime/process.cpp

bool (*g_next_qos)(gaddr, uint64_t, recomp::platform::ThreadQos*) = nullptr;
std::string (*g_next_redirect)(const std::string&) = nullptr;
std::vector<std::string> g_mod_guest_paths;  // lower case, backslashes
std::string g_game_dir;
std::atomic<bool> g_started{false};

std::string HostFile(const char* rel) {
  std::string p = g_game_dir + "/" + rel;
  for (char& ch : p)
    if (ch == '\\') ch = '/';
  return p;
}

// The runtime's module name for a guest path: its lower case file name.
std::string ModuleName(const char* rel) {
  std::string s = rel;
  size_t slash = s.find_last_of("\\/");
  if (slash != std::string::npos) s = s.substr(slash + 1);
  for (char& ch : s) ch = char(std::tolower(static_cast<unsigned char>(ch)));
  return s;
}

// True if the file at `path` is the prepared module `m`; else says why.
bool FileMatches(const std::string& path, const AsiMod& m, std::string* why) {
  FILE* f = std::fopen(path.c_str(), "rb");
  if (!f) {
    *why = "missing";
    return false;
  }
  CC_SHA256_CTX sha;
  CC_SHA256_Init(&sha);
  uint64_t size = 0;
  unsigned char buf[1 << 16];
  size_t n;
  while ((n = std::fread(buf, 1, sizeof buf, f)) > 0) {
    CC_SHA256_Update(&sha, buf, CC_LONG(n));
    size += n;
  }
  std::fclose(f);
  unsigned char digest[CC_SHA256_DIGEST_LENGTH];
  CC_SHA256_Final(digest, &sha);
  char hex[2 * CC_SHA256_DIGEST_LENGTH + 1];
  for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) std::snprintf(hex + 2 * i, 3, "%02x", digest[i]);
  if (size != m.size || std::strcmp(hex, m.sha256) != 0) {
    *why = "changed since the game was built";
    return false;
  }
  return true;
}

recomp::Module* FindModule(const char* rel) {
  const std::string name = ModuleName(rel);
  for (recomp::Module& m : recomp::g_proc->modules)
    if (m.name == name) return &m;
  return nullptr;
}

// Static TLS for 32-bit modules: what the runtime's InitTeb does for x64
// DLLs. A slot of every thread's TLS array, the index written where the
// module's code reads it; threads created later get their block from
// InitTeb, as tls_index is set.
void SetUpTls() {
  bool used[kTlsArraySlots] = {true};  // slot 0: the EXE
  for (const recomp::Module& m : recomp::g_proc->modules)
    if (m.tls_index >= 0 && m.tls_index < int(kTlsArraySlots)) used[m.tls_index] = true;
  for (const AsiMod* a = kMods; a->rel; a++) {
    if (a->tls_raw_end <= a->tls_raw_start) continue;
    recomp::Module* m = FindModule(a->rel);
    if (!m) {
      recomp::WarnF("ASI: %s is not mapped: no static TLS for it", a->rel);
      continue;
    }
    int slot = 1;
    while (slot < int(kTlsArraySlots) && used[slot]) slot++;
    if (slot == int(kTlsArraySlots)) recomp::FatalF("ASI: no free static TLS slot for %s", a->rel);
    used[slot] = true;
    m->img.tls = recomp::PeTls{a->tls_raw_start, a->tls_raw_end, a->tls_index_va, 0, a->tls_zero_fill};
    std::atomic_thread_fence(std::memory_order_seq_cst);
    m->tls_index = slot;
    recomp::Wr32(a->tls_index_va, uint32_t(slot));

    std::vector<gaddr> tebs;
    recomp::ForEachThread([&](recomp::Thread& t) {
      if (t.teb) tebs.push_back(t.teb);
    });
    const uint32_t raw = a->tls_raw_end - a->tls_raw_start;
    for (gaddr teb : tebs) {
      const uint32_t array = recomp::Rd32(teb + 0x2C);
      if (!array || recomp::Rd32(array + 4 * slot)) continue;
      const gaddr b = recomp::HeapAllocProcess(raw + a->tls_zero_fill + 16, true);
      std::memcpy(recomp::GPtr(b), recomp::GPtr(a->tls_raw_start), raw);
      recomp::Wr32(array + 4 * slot, uint32_t(b));
    }
  }
}

// What an ASI loader does: LoadLibrary every mod, in dependency order.
// Each is loaded twice, so a mod that frees itself stays mapped.
void LoadMods(recomp::Ctx& c) {
  const gaddr load = recomp::hle::ThunkFor("kernel32.dll", "LoadLibraryA");
  for (const AsiMod* a = kMods; a->rel; a++) {
    if (!a->load) continue;
    const std::string path = a->rel;
    const gaddr str = recomp::HeapAllocProcess(path.size() + 1, true);
    recomp::PutStr(str, path);
    uint32_t h = 0;
    try {
      h = uint32_t(recomp::CallGuest(c, load, {str}));
      if (h) recomp::CallGuest(c, load, {str});
    } catch (const recomp::GuestThreadExit& e) {
      recomp::WarnF("ASI: %s ended the main thread (%u) while loading: ignored", a->rel, e.code);
    }
    recomp::HeapFreeProcess(str);
    if (h)
      std::fprintf(stderr, "gtaiv: ASI: %s loaded at %08X\n", a->rel, h);
    else
      recomp::WarnF("ASI: %s failed to load (its DllMain returned FALSE?)", a->rel);
  }
}

// Runs once, on the game's main thread, before its entry point.
void Start(recomp::Ctx& c) {
  for (const AsiMod* a = kMods; a->rel; a++) {
    const recomp::Module* m = FindModule(a->rel);
    if (!m) {
      recomp::WarnF("ASI: %s was not mapped: mods not loaded", a->rel);
      return;
    }
    // A copy in the per-user overlay shadows the install's (HostPath).
    std::string why;
    if (m->host_path != HostFile(a->rel) && !FileMatches(m->host_path, *a, &why)) {
      recomp::WarnF("ASI: %s (%s) is %s: mods not loaded", a->rel, m->host_path.c_str(), why.c_str());
      return;
    }
  }
  SetUpTls();
  LoadMods(c);
}

// GameConfig::read_redirect: the lifted modules are always read from the
// game folder, as they were prepared and lifted. A copy in the runtime's
// mods folder (drive_c/mods) would be a different file, and the runtime
// resolves their paths at startup, before the game's memory exists, which
// the game's own redirect reads.
std::string Redirect(const std::string& guest_path) {
  std::string key = guest_path;
  for (char& ch : key) ch = ch == '/' ? '\\' : char(std::tolower(static_cast<unsigned char>(ch)));
  for (const std::string& p : g_mod_guest_paths)
    if (key == p) return {};
  return g_next_redirect ? g_next_redirect(guest_path) : std::string();
}

bool ThreadQos(gaddr entry, uint64_t param, recomp::platform::ThreadQos* out) {
  if (recomp::g_proc && entry == recomp::g_proc->img.entry && !g_started.exchange(true)) {
    if (recomp::Thread* t = recomp::CurrentThread()) Start(t->ctx);
  }
  return g_next_qos ? g_next_qos(entry, param, out) : false;
}

}  // namespace

void GtaivAsiConfigure(recomp::GameConfig& game, const std::string& game_dir) {
  if (const char* e = std::getenv("GTAIV_ASI"); e && *e == '0') {
    std::fprintf(stderr, "gtaiv: ASI mods off (GTAIV_ASI=0)\n");
    return;
  }
  g_game_dir = game_dir;
  int n = 0;
  for (const AsiMod* a = kMods; a->rel; a++, n++) {
    std::string why;
    if (!FileMatches(HostFile(a->rel), *a, &why)) {
      recomp::WarnF("ASI: %s is %s: no mods this run (run macIV's installer again to rebuild "
                    "the game with the mods in the game folder)",
                    a->rel, why.c_str());
      return;
    }
  }
  if (!n) return;
  for (const AsiMod* a = kMods; a->rel; a++) {
    game.lifted_dlls.push_back({a->rel, a->base});
    std::string p = game.guest_dir + "\\" + a->rel;
    for (char& ch : p) ch = ch == '/' ? '\\' : char(std::tolower(static_cast<unsigned char>(ch)));
    g_mod_guest_paths.push_back(p);
  }
  g_next_redirect = game.read_redirect;
  game.read_redirect = Redirect;
  g_next_qos = game.thread_qos;
  game.thread_qos = ThreadQos;
  std::fprintf(stderr, "gtaiv: ASI: %d module(s) lifted into the game\n", n);
}

// ---------------------------------------------------------------------------
// Fibers. A fiber is guest state (integer registers, the TEB's SEH chain and
// stack bounds, its own guest stack) plus a host stack of its own, since
// lifted code nests host calls as the guest nests guest calls. Switching
// saves the host callee-saved registers on the current host stack and
// continues on the other one (asi_fiber_switch). x87 and SSE state are
// shared, as on Windows without FIBER_FLAG_FLOAT_SWITCH. A fiber stays on
// the host thread that first ran it.

extern "C" void asi_fiber_switch(void** save_sp, void* to_sp);
extern "C" void asi_fiber_entry();

// x0: where to store the current stack pointer, x1: the stack to continue
// on, as left by asi_fiber_switch or built by StartFrame.
asm(R"(
  .text
  .p2align 2
  .globl _asi_fiber_switch
  .private_extern _asi_fiber_switch
_asi_fiber_switch:
  sub sp, sp, #160
  stp x19, x20, [sp, #0]
  stp x21, x22, [sp, #16]
  stp x23, x24, [sp, #32]
  stp x25, x26, [sp, #48]
  stp x27, x28, [sp, #64]
  stp x29, x30, [sp, #80]
  stp d8, d9, [sp, #96]
  stp d10, d11, [sp, #112]
  stp d12, d13, [sp, #128]
  stp d14, d15, [sp, #144]
  mov x9, sp
  str x9, [x0]
  mov sp, x1
  ldp x19, x20, [sp, #0]
  ldp x21, x22, [sp, #16]
  ldp x23, x24, [sp, #32]
  ldp x25, x26, [sp, #48]
  ldp x27, x28, [sp, #64]
  ldp x29, x30, [sp, #80]
  ldp d8, d9, [sp, #96]
  ldp d10, d11, [sp, #112]
  ldp d12, d13, [sp, #128]
  ldp d14, d15, [sp, #144]
  add sp, sp, #160
  ret

  .p2align 2
  .globl _asi_fiber_entry
  .private_extern _asi_fiber_entry
_asi_fiber_entry:
  .cfi_startproc
  .cfi_undefined x30
  mov x0, x20
  blr x19
  brk #1
  .cfi_endproc
)");

namespace {

constexpr size_t kFiberHostStack = 256u << 20;  // as the runtime's threads
constexpr size_t kHostGuard = 0x4000;
constexpr uint32_t kErrorInvalidParameter = 87;
constexpr uint32_t kErrorNotEnoughMemory = 8;
constexpr uint32_t kErrorAlreadyFiber = 1280;
constexpr uint32_t kErrorAlreadyThread = 1281;

struct Fiber {
  uint32_t handle = 0;  // guest block; [0] is the fiber data (GetFiberData)
  gaddr start = 0;
  uint32_t param = 0;
  bool primary = false;  // ConvertThreadToFiber: the thread's own stacks
  bool started = false;
  bool running = false;
  recomp::Thread* owner = nullptr;
  // Guest state while switched out.
  uint32_t regs[8] = {};  // eax ecx edx ebx esp ebp esi edi
  uint32_t eflags = 0x202;
  uint32_t seh = 0xFFFFFFFF;
  gaddr stack_lo = 0, stack_hi = 0;
  int hle_depth = 0;
  const char* wd_name = nullptr;
  uint64_t wd_ret = 0;
  // CreateFiber's stacks.
  gaddr guest_stack = 0;
  void* host_stack = nullptr;
  void* host_sp = nullptr;
};

std::mutex g_fibers_mu;
std::map<uint32_t, std::unique_ptr<Fiber>> g_fibers;

thread_local Fiber* t_fiber = nullptr;    // running on this thread
thread_local Fiber* t_primary = nullptr;  // this thread's converted fiber
thread_local recomp::Ctx* t_ctx = nullptr;
thread_local std::exception_ptr t_pending;  // to rethrow on the primary

Fiber* FindFiber(uint32_t handle) {
  std::lock_guard<std::mutex> l(g_fibers_mu);
  auto it = g_fibers.find(handle);
  return it == g_fibers.end() ? nullptr : it->second.get();
}

Fiber* AddFiber(std::unique_ptr<Fiber> f) {
  Fiber* p = f.get();
  std::lock_guard<std::mutex> l(g_fibers_mu);
  g_fibers[p->handle] = std::move(f);
  return p;
}

void SaveGuest(recomp::Ctx& c, recomp::Thread* t, Fiber* f) {
  f->regs[0] = c.eax, f->regs[1] = c.ecx, f->regs[2] = c.edx, f->regs[3] = c.ebx;
  f->regs[4] = c.esp, f->regs[5] = c.ebp, f->regs[6] = c.esi, f->regs[7] = c.edi;
  f->eflags = c.eflags;
  f->seh = recomp::Rd32(t->teb);
  f->stack_lo = t->stack_lo;
  f->stack_hi = t->stack_hi;
  f->hle_depth = recomp::hle::t_hle_depth;
  f->wd_name = recomp::t_wd_hle_name;
  f->wd_ret = recomp::t_wd_hle_ret;
}

void RestoreGuest(recomp::Ctx& c, recomp::Thread* t, Fiber* f) {
  c.eax = f->regs[0], c.ecx = f->regs[1], c.edx = f->regs[2], c.ebx = f->regs[3];
  c.esp = f->regs[4], c.ebp = f->regs[5], c.esi = f->regs[6], c.edi = f->regs[7];
  c.eflags = f->eflags;
  recomp::Wr32(t->teb, f->seh);
  recomp::Wr32(t->teb + 4, uint32_t(f->stack_hi));
  recomp::Wr32(t->teb + 8, uint32_t(f->stack_lo));
  t->stack_lo = f->stack_lo;
  t->stack_hi = f->stack_hi;
  recomp::hle::t_hle_depth = f->hle_depth;
  recomp::t_wd_hle_name = f->wd_name;
  recomp::t_wd_hle_ret = f->wd_ret;
}

// Makes `to` this thread's current fiber (the TEB's FiberData too).
void Enter(recomp::Thread* t, Fiber* to) {
  t_fiber = to;
  to->running = true;
  recomp::Wr32(t->teb + 0x10, to->handle);
}

uint32_t ConvertCurrent(recomp::Ctx& c, uint32_t param) {
  recomp::Thread* t = recomp::CurrentThread();
  const gaddr block = recomp::HeapAllocProcess(0x20, true);
  if (!block) return 0;
  recomp::Wr32(block, param);
  auto f = std::make_unique<Fiber>();
  f->handle = uint32_t(block);
  f->param = param;
  f->primary = true;
  f->started = true;
  f->owner = t;
  Fiber* p = AddFiber(std::move(f));
  SaveGuest(c, t, p);
  t_primary = p;
  t_ctx = &c;
  Enter(t, p);
  return p->handle;
}

[[noreturn]] void SwitchAway(recomp::Thread* t, Fiber* to);

// A new fiber's first host frame: its start routine, then ExitThread.
void FiberMain(void* arg) {
  Fiber* self = static_cast<Fiber*>(arg);
  recomp::Thread* t = recomp::CurrentThread();
  recomp::Ctx& c = *t_ctx;
  try {
    c.esp = uint32_t(self->stack_hi - 16);
    c.ebp = 0;
    recomp::Wr32(t->teb, 0xFFFFFFFF);
    recomp::Wr32(t->teb + 4, uint32_t(self->stack_hi));
    recomp::Wr32(t->teb + 8, uint32_t(self->stack_lo));
    t->stack_lo = self->stack_lo;
    t->stack_hi = self->stack_hi;
    recomp::t_wd_hle_name = nullptr;
    const uint32_t r = uint32_t(recomp::CallGuest(c, self->start, {self->param}));
    // A fiber's start routine returning ends its thread.
    t_pending = std::make_exception_ptr(recomp::GuestThreadExit{r});
  } catch (const recomp::GuestThreadExit&) {
    t_pending = std::current_exception();
  } catch (const std::exception& e) {
    recomp::FatalF("ASI: unhandled exception in a fiber: %s", e.what());
  } catch (...) {
    recomp::FatalF("ASI: unhandled exception in a fiber");
  }
  // The thread ends: unwind it from its primary fiber.
  self->running = false;
  if (!t_primary || t_primary == self) recomp::FatalF("ASI: a fiber ended its thread with no primary fiber");
  SwitchAway(t, t_primary);
}

void StartFrame(Fiber* f) {
  const uintptr_t top = (uintptr_t(f->host_stack) + kFiberHostStack) & ~uintptr_t(15);
  auto* frame = reinterpret_cast<uint64_t*>(top - 160);
  std::memset(frame, 0, 160);
  frame[0] = reinterpret_cast<uint64_t>(&FiberMain);        // x19
  frame[1] = reinterpret_cast<uint64_t>(f);                 // x20
  frame[11] = reinterpret_cast<uint64_t>(&asi_fiber_entry);  // x30
  f->host_sp = frame;
}

// Continues `to`, never returning here (the current fiber is done).
void SwitchAway(recomp::Thread* t, Fiber* to) {
  Enter(t, to);
  if (!to->started) {
    to->started = true;
    StartFrame(to);
  }
  void* discard;
  asi_fiber_switch(&discard, to->host_sp);
  __builtin_trap();
}

void SwitchTo(recomp::Ctx& c, uint32_t handle) {
  recomp::Thread* t = recomp::CurrentThread();
  if (!t_fiber) ConvertCurrent(c, 0);  // Windows would crash; be kind
  Fiber* from = t_fiber;
  Fiber* to = FindFiber(handle);
  if (!to) {
    recomp::WarnF("ASI: SwitchToFiber(%08X): not a fiber", handle);
    return;
  }
  if (to == from) return;
  if (to->running || (to->owner && to->owner != t)) {
    recomp::WarnF("ASI: SwitchToFiber(%08X): the fiber belongs to another thread", handle);
    return;
  }
  to->owner = t;
  t_ctx = &c;
  SaveGuest(c, t, from);
  from->running = false;
  Enter(t, to);
  if (!to->started) {
    to->started = true;
    StartFrame(to);
  }
  asi_fiber_switch(&from->host_sp, to->host_sp);
  // Back on `from`, switched to by another fiber of this thread.
  RestoreGuest(c, t, from);
  if (t_pending) {
    std::exception_ptr e = std::move(t_pending);
    t_pending = nullptr;
    std::rethrow_exception(e);
  }
}

void FreeFiber(std::unique_ptr<Fiber> f) {
  if (f->host_stack) munmap(f->host_stack, kFiberHostStack);
  if (f->guest_stack) recomp::g_proc->vm.Release(f->guest_stack);
  recomp::HeapFreeProcess(f->handle);
}

uint32_t CreateFiberImpl(uint32_t stack_size, gaddr start, uint32_t param) {
  if (!start) {
    recomp::hle::SetLastError(kErrorInvalidParameter);
    return 0;
  }
  uint64_t size = std::max<uint64_t>(stack_size, 0x100000);
  size = (size + 0xFFFF) & ~uint64_t(0xFFFF);
  auto f = std::make_unique<Fiber>();
  f->start = start;
  f->param = param;
  f->guest_stack = recomp::g_proc->vm.Reserve(0, size);
  void* host = mmap(nullptr, kFiberHostStack, PROT_READ | PROT_WRITE,
                    MAP_PRIVATE | MAP_ANON | MAP_NORESERVE, -1, 0);
  const gaddr block = recomp::HeapAllocProcess(0x20, true);
  if (host != MAP_FAILED) f->host_stack = host;
  f->handle = uint32_t(block);
  if (!f->guest_stack || !f->host_stack || !block ||
      !recomp::g_proc->vm.Commit(f->guest_stack, size, recomp::Prot::RW)) {
    FreeFiber(std::move(f));
    recomp::hle::SetLastError(kErrorNotEnoughMemory);
    return 0;
  }
  mprotect(host, kHostGuard, PROT_NONE);
  f->stack_lo = f->guest_stack;
  f->stack_hi = f->guest_stack + size;
  recomp::Wr32(block, param);
  return AddFiber(std::move(f))->handle;
}

}  // namespace

namespace recomp::hle {

HLE("kernel32.dll", ConvertThreadToFiber, 1) {
  if (t_fiber) {
    SetLastError(kErrorAlreadyFiber);
    return 0;
  }
  const uint32_t h = ConvertCurrent(c, uint32_t(Arg(c, 0)));
  if (!h) SetLastError(kErrorNotEnoughMemory);
  return h;
}

HLE("kernel32.dll", ConvertThreadToFiberEx, 2) {
  if (t_fiber) {
    SetLastError(kErrorAlreadyFiber);
    return 0;
  }
  const uint32_t h = ConvertCurrent(c, uint32_t(Arg(c, 0)));
  if (!h) SetLastError(kErrorNotEnoughMemory);
  return h;
}

HLE("kernel32.dll", ConvertFiberToThread, 0) {
  Fiber* f = t_fiber;
  if (!f || f != t_primary) {
    SetLastError(kErrorAlreadyThread);
    return 0;
  }
  Wr32(CurrentThread()->teb + 0x10, 0);
  t_fiber = t_primary = nullptr;
  std::unique_ptr<Fiber> owned;
  {
    std::lock_guard<std::mutex> l(g_fibers_mu);
    auto it = g_fibers.find(f->handle);
    owned = std::move(it->second);
    g_fibers.erase(it);
  }
  FreeFiber(std::move(owned));
  return 1;
}

HLE("kernel32.dll", IsThreadAFiber, 0) { return t_fiber ? 1 : 0; }

HLE("kernel32.dll", CreateFiber, 3) {
  return CreateFiberImpl(uint32_t(Arg(c, 0)), Arg(c, 1), uint32_t(Arg(c, 2)));
}

// CreateFiberEx(commit, reserve, flags, start, param)
HLE("kernel32.dll", CreateFiberEx, 5) {
  const uint32_t size = std::max(uint32_t(Arg(c, 0)), uint32_t(Arg(c, 1)));
  return CreateFiberImpl(size, Arg(c, 3), uint32_t(Arg(c, 4)));
}

HLE("kernel32.dll", SwitchToFiber, 1) {
  SwitchTo(c, uint32_t(Arg(c, 0)));
  return c.eax;
}

HLE("kernel32.dll", DeleteFiber, 1) {
  const uint32_t h = uint32_t(Arg(c, 0));
  // Deleting the running fiber ends the thread.
  if (t_fiber && t_fiber->handle == h) throw GuestThreadExit{1};
  std::unique_ptr<Fiber> owned;
  {
    std::lock_guard<std::mutex> l(g_fibers_mu);
    auto it = g_fibers.find(h);
    if (it == g_fibers.end() || it->second->running) return 0;
    owned = std::move(it->second);
    g_fibers.erase(it);
  }
  if (owned.get() == t_primary) t_primary = nullptr;
  FreeFiber(std::move(owned));
  return 0;
}

// GetModuleHandleExW(flags, name or address, &module)
HLE("kernel32.dll", GetModuleHandleExW, 3) {
  constexpr uint32_t kFromAddress = 4;
  const uint32_t flags = uint32_t(Arg(c, 0));
  const gaddr name = Arg(c, 1), out = Arg(c, 2);
  if (!out) {
    SetLastError(kErrorInvalidParameter);
    return 0;
  }
  uint32_t h = 0;
  if (flags & kFromAddress) {
    if (const PeImage* img = ImageAt(name)) h = uint32_t(img->image_base);
  } else if (!name) {
    h = uint32_t(g_proc->img.image_base);
  } else {
    h = uint32_t(CallGuest(c, ThunkFor("kernel32.dll", "GetModuleHandleW"), {name}));
  }
  Wr32(out, h);
  if (!h) {
    SetLastError(126);  // ERROR_MOD_NOT_FOUND
    return 0;
  }
  return 1;
}

// FindFirstFileExA(name, info level, data, search op, filter, flags): the
// WIN32_FIND_DATAA of FindFirstFileA either way (FindExInfoBasic only
// leaves cAlternateFileName empty).
HLE("kernel32.dll", FindFirstFileExA, 6) {
  return CallGuest(c, ThunkFor("kernel32.dll", "FindFirstFileA"), {Arg(c, 0), Arg(c, 2)});
}

HLE("kernel32.dll", OutputDebugStringW, 1) {
  // UTF-16 to UTF-8, lossy (unpaired surrogates become U+FFFD).
  const auto w = GWStr(Arg(c, 0));
  std::string s;
  for (size_t i = 0; i < w.size(); i++) {
    uint32_t cp = uint16_t(w[i]);
    if (cp >= 0xD800 && cp < 0xDC00 && i + 1 < w.size() && uint16_t(w[i + 1]) >= 0xDC00 &&
        uint16_t(w[i + 1]) < 0xE000)
      cp = 0x10000 + ((cp - 0xD800) << 10) + (uint16_t(w[++i]) - 0xDC00);
    else if (cp >= 0xD800 && cp < 0xE000)
      cp = 0xFFFD;
    if (cp < 0x80) {
      s += char(cp);
    } else if (cp < 0x800) {
      s += char(0xC0 | (cp >> 6)), s += char(0x80 | (cp & 0x3F));
    } else if (cp < 0x10000) {
      s += char(0xE0 | (cp >> 12)), s += char(0x80 | ((cp >> 6) & 0x3F)), s += char(0x80 | (cp & 0x3F));
    } else {
      s += char(0xF0 | (cp >> 18)), s += char(0x80 | ((cp >> 12) & 0x3F));
      s += char(0x80 | ((cp >> 6) & 0x3F)), s += char(0x80 | (cp & 0x3F));
    }
  }
  std::fprintf(stderr, "[guest] %s", s.c_str());
  return 0;
}

// No console window: mods print through WriteConsole (stdout) regardless.
HLE("kernel32.dll", AllocConsole, 0) { return 1; }

HLE("kernel32.dll", ReadConsoleW, 5) {
  if (Arg(c, 3)) Wr32(Arg(c, 3), 0);
  SetLastError(6);  // ERROR_INVALID_HANDLE
  return 0;
}

// The W window functions, on the runtime's A ones (no text involved).
HLE("user32.dll", SetWindowLongW, 3) {
  return CallGuest(c, ThunkFor("user32.dll", "SetWindowLongA"), {Arg(c, 0), Arg(c, 1), Arg(c, 2)});
}

HLE("user32.dll", CallWindowProcW, 5) {
  return CallGuest(c, ThunkFor("user32.dll", "CallWindowProcA"),
                   {Arg(c, 0), Arg(c, 1), Arg(c, 2), Arg(c, 3), Arg(c, 4)});
}

// Profile (.ini) files. The runtime has no GetPrivateProfile*A or
// WritePrivateProfileStringA, and Trainer.asi reads and saves its
// settings in ./trainer.ini through them. As in Windows, section and key
// names match without regard to case, a line starting with ';' is a
// comment, and a value is trimmed of white space and of one pair of
// quotes. Writing keeps the file's other lines.
namespace {

using IniLines = std::vector<std::string>;

std::mutex g_ini_mu;
struct IniCacheEntry {
  long long mtime_ns = -1;
  long long size = -1;
  std::shared_ptr<const IniLines> lines;
};
std::map<std::string, IniCacheEntry> g_ini_cache;

std::string IniTrim(const std::string& s) {
  size_t b = s.find_first_not_of(" \t"), e = s.find_last_not_of(" \t");
  return b == std::string::npos ? std::string() : s.substr(b, e - b + 1);
}

std::string IniLower(std::string s) {
  for (char& ch : s) ch = char(std::tolower(static_cast<unsigned char>(ch)));
  return s;
}

enum class IniKind { Other, Section, Key };

IniKind IniParse(const std::string& line, std::string* name, std::string* value) {
  const std::string t = IniTrim(line);
  if (t.empty() || t[0] == ';') return IniKind::Other;
  if (t[0] == '[') {
    size_t e = t.find(']');
    if (e == std::string::npos) return IniKind::Other;
    *name = IniTrim(t.substr(1, e - 1));
    return IniKind::Section;
  }
  size_t eq = t.find('=');
  if (eq == std::string::npos) return IniKind::Other;
  *name = IniTrim(t.substr(0, eq));
  std::string v = IniTrim(t.substr(eq + 1));
  if (v.size() >= 2 && (v.front() == '"' || v.front() == '\'') && v.back() == v.front())
    v = v.substr(1, v.size() - 2);
  *value = v;
  return IniKind::Key;
}

// The file's lines (empty if it does not exist); g_ini_mu is held.
std::shared_ptr<const IniLines> IniLoad(const std::string& host) {
  struct stat st;
  if (stat(host.c_str(), &st) != 0) {
    g_ini_cache.erase(host);
    return std::make_shared<const IniLines>();
  }
  const long long ns = st.st_mtimespec.tv_sec * 1000000000LL + st.st_mtimespec.tv_nsec;
  IniCacheEntry& e = g_ini_cache[host];
  if (e.lines && e.mtime_ns == ns && e.size == st.st_size) return e.lines;
  auto lines = std::make_shared<IniLines>();
  if (FILE* f = std::fopen(host.c_str(), "rb")) {
    std::string data;
    char buf[65536];
    size_t n;
    while ((n = std::fread(buf, 1, sizeof buf, f)) > 0) data.append(buf, n);
    std::fclose(f);
    size_t pos = 0;
    while (pos < data.size()) {
      size_t nl = data.find('\n', pos);
      if (nl == std::string::npos) nl = data.size();
      size_t end = nl;
      if (end > pos && data[end - 1] == '\r') end--;
      lines->push_back(data.substr(pos, end - pos));
      pos = nl + 1;
    }
  }
  e.mtime_ns = ns;
  e.size = st.st_size;
  e.lines = lines;
  return e.lines;
}

// [begin, end) of the first section called `app`: its header line to the
// next header; false if there is none.
bool IniSection(const IniLines& lines, const std::string& app, size_t* begin, size_t* end) {
  const std::string want = IniLower(app);
  bool in = false;
  std::string name, value;
  for (size_t i = 0; i < lines.size(); i++) {
    if (IniParse(lines[i], &name, &value) != IniKind::Section) continue;
    if (in) {
      *end = i;
      return true;
    }
    if (IniLower(name) == want) {
      in = true;
      *begin = i;
    }
  }
  if (in) *end = lines.size();
  return in;
}

bool IniGet(const IniLines& lines, const std::string& app, const std::string& key,
            std::string* out) {
  size_t b, e;
  if (!IniSection(lines, app, &b, &e)) return false;
  const std::string want = IniLower(key);
  std::string name, value;
  for (size_t i = b + 1; i < e; i++)
    if (IniParse(lines[i], &name, &value) == IniKind::Key && IniLower(name) == want) {
      *out = value;
      return true;
    }
  return false;
}

// Writes `s` to a guest buffer of `size` bytes, truncated; `s` holds no
// terminator of its own. Returns the number of bytes copied.
uint32_t IniPut(gaddr buf, uint32_t size, const std::string& s) {
  const uint32_t n = uint32_t(std::min<size_t>(s.size(), size - 1));
  for (uint32_t i = 0; i < n; i++) Wr8(buf + i, uint8_t(s[i]));
  Wr8(buf + n, 0);
  return n;
}

}  // namespace

// GetPrivateProfileStringA(app, key, default, buffer, size, file): a null
// app lists the sections and a null key the keys of the section, as
// strings separated by NULs and ended by a second one.
HLE("kernel32.dll", GetPrivateProfileStringA, 6) {
  const gaddr app = Arg(c, 0), key = Arg(c, 1), def = Arg(c, 2), buf = Arg(c, 3);
  const uint32_t size = uint32_t(Arg(c, 4));
  const std::string file = GStr(Arg(c, 5));
  if (!buf || !size) return 0;
  std::lock_guard<std::mutex> l(g_ini_mu);
  const auto lines = IniLoad(HostPath(file));
  if (app && key) {
    std::string value;
    if (!IniGet(*lines, GStr(app), GStr(key), &value)) value = def ? GStr(def) : std::string();
    return IniPut(buf, size, value);
  }
  std::string list, name, value;
  if (!app) {
    std::vector<std::string> seen;
    for (const auto& ln : *lines)
      if (IniParse(ln, &name, &value) == IniKind::Section &&
          std::find(seen.begin(), seen.end(), IniLower(name)) == seen.end()) {
        seen.push_back(IniLower(name));
        list += name + '\0';
      }
  } else {
    size_t b, e;
    if (IniSection(*lines, GStr(app), &b, &e))
      for (size_t i = b + 1; i < e; i++)
        if (IniParse((*lines)[i], &name, &value) == IniKind::Key) list += name + '\0';
  }
  const std::string full = list.empty() ? std::string(2, '\0') : list + '\0';
  if (full.size() <= size) {
    for (uint32_t i = 0; i < full.size(); i++) Wr8(buf + i, uint8_t(full[i]));
    return uint32_t(list.size());
  }
  if (size < 2) {
    Wr8(buf, 0);
    return 0;
  }
  for (uint32_t i = 0; i < size - 2; i++) Wr8(buf + i, uint8_t(full[i]));
  Wr8(buf + size - 2, 0);
  Wr8(buf + size - 1, 0);
  return size - 2;
}

// GetPrivateProfileIntA(app, key, default, file): the value as C's atoi
// reads it ("163 //comment" is 163), the default if there is no value.
HLE("kernel32.dll", GetPrivateProfileIntA, 4) {
  const gaddr app = Arg(c, 0), key = Arg(c, 1);
  const uint32_t def = uint32_t(Arg(c, 2));
  if (!app || !key) return def;
  const std::string file = GStr(Arg(c, 3));
  std::lock_guard<std::mutex> l(g_ini_mu);
  const auto lines = IniLoad(HostPath(file));
  std::string value;
  if (!IniGet(*lines, GStr(app), GStr(key), &value) || value.empty()) return def;
  size_t i = 0;
  bool neg = false;
  if (value[i] == '-' || value[i] == '+') neg = value[i++] == '-';
  uint32_t n = 0;
  for (; i < value.size() && value[i] >= '0' && value[i] <= '9'; i++) n = n * 10 + uint32_t(value[i] - '0');
  return neg ? 0u - n : n;
}

// WritePrivateProfileStringA(app, key, value, file): a null value deletes
// the key, a null key the section; a null app only flushes (nothing here
// is cached).
HLE("kernel32.dll", WritePrivateProfileStringA, 4) {
  const gaddr app = Arg(c, 0), key = Arg(c, 1), val = Arg(c, 2);
  if (!app) return 1;
  const std::string file = GStr(Arg(c, 3)), section = GStr(app);
  const std::string host = HostPath(file, PathAccess::kUpdate);
  std::lock_guard<std::mutex> l(g_ini_mu);
  IniLines lines = *IniLoad(host);
  size_t b, e;
  const bool have = IniSection(lines, section, &b, &e);
  if (!key) {
    if (have) lines.erase(lines.begin() + b, lines.begin() + e);
  } else {
    const std::string k = GStr(key);
    std::string name, value;
    size_t at = std::string::npos, last = have ? b : 0;
    if (have)
      for (size_t i = b + 1; i < e; i++) {
        if (!IniTrim(lines[i]).empty()) last = i;
        if (at == std::string::npos && IniParse(lines[i], &name, &value) == IniKind::Key &&
            IniLower(name) == IniLower(k))
          at = i;
      }
    if (!val) {
      if (at != std::string::npos) lines.erase(lines.begin() + at);
    } else if (at != std::string::npos) {
      lines[at] = k + "=" + GStr(val);
    } else if (have) {
      lines.insert(lines.begin() + last + 1, k + "=" + GStr(val));
    } else {
      if (!lines.empty() && !IniTrim(lines.back()).empty()) lines.push_back("");
      lines.push_back("[" + section + "]");
      lines.push_back(k + "=" + GStr(val));
    }
  }
  std::string data;
  for (const auto& ln : lines) data += ln + "\r\n";
  const std::string tmp = host + ".tmp";
  FILE* f = std::fopen(tmp.c_str(), "wb");
  if (!f) {
    SetLastError(5);  // ERROR_ACCESS_DENIED
    return 0;
  }
  const bool ok = std::fwrite(data.data(), 1, data.size(), f) == data.size();
  const bool closed = std::fclose(f) == 0;
  if (!ok || !closed || std::rename(tmp.c_str(), host.c_str()) != 0) {
    std::remove(tmp.c_str());
    SetLastError(5);
    return 0;
  }
  g_ini_cache.erase(host);
  return 1;
}

// File APIs as the ANSI code page's: the runtime's file functions take
// Windows-1252 names.
HLE("kernel32.dll", AreFileApisANSI, 0) { return 1; }

}  // namespace recomp::hle
