#include "core.hpp"

#include <CoreFoundation/CoreFoundation.h>
#include <CommonCrypto/CommonCryptor.h>
#include <CommonCrypto/CommonDigest.h>
#include <CommonCrypto/CommonKeyDerivation.h>
#include <Security/Security.h>
#include <dirent.h>
#include <sqlite3.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <fstream>
#include <mutex>
#include <sstream>

#include "json.hpp"

namespace ub {

// ---------------------------------------------------------------- registry

static const ProviderInfo kInfo[kProviderCount] = {
    {"codex", "Codex", "hexagon", 0x49A3B0, false, nullptr},
    {"claude", "Claude", "asterisk", 0xCC7D5E, false, nullptr},
    {"deepseek", "DeepSeek", "fish", 0x4D6BFE, true, "platform.deepseek.com/api_keys"},
    {"cursor", "Cursor", "cursorarrow.rays", 0x8E8E8E, false, nullptr},
    {"muse", "Muse Code", "infinity", 0x0866FF, false, nullptr},
    {"openrouter", "OpenRouter", "arrow.triangle.branch", 0x6467F2, true, "openrouter.ai/settings/keys"},
    {"antigravity", "Antigravity", "sparkles", 0x4285F4, false, nullptr},
};
const ProviderInfo& info(PID p) { return kInfo[(int)p]; }

int64_t nowSec() { return (int64_t)time(nullptr); }

// ---------------------------------------------------------------- utilities

static std::string home() {
  const char* h = getenv("HOME");
  return h ? h : "";
}

static bool readFile(const std::string& path, std::string& out, size_t maxBytes = 8 << 20) {
  FILE* f = fopen(path.c_str(), "rb");
  if (!f) return false;
  struct stat st {};
  if (fstat(fileno(f), &st) != 0 || (size_t)st.st_size > maxBytes) { fclose(f); return false; }
  out.resize((size_t)st.st_size);
  size_t n = st.st_size ? fread(out.data(), 1, out.size(), f) : 0;
  fclose(f);
  out.resize(n);
  return true;
}

static int64_t mtimeOf(const std::string& path) {
  struct stat st {};
  return stat(path.c_str(), &st) == 0 ? (int64_t)st.st_mtimespec.tv_sec * 1000000000 + st.st_mtimespec.tv_nsec : -1;
}

static std::string b64urlDecode(std::string_view in) {
  static int8_t tbl[256];
  static bool init = false;
  if (!init) {
    memset(tbl, -1, sizeof tbl);
    const char* a = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";
    for (int i = 0; i < 62; ++i) tbl[(uint8_t)a[i]] = (int8_t)i;
    tbl['+'] = tbl['-'] = 62;
    tbl['/'] = tbl['_'] = 63;
    init = true;
  }
  std::string out;
  uint32_t buf = 0;
  int bits = 0;
  for (char c : in) {
    int8_t v = tbl[(uint8_t)c];
    if (v < 0) continue;
    buf = (buf << 6) | (uint32_t)v;
    bits += 6;
    if (bits >= 8) { bits -= 8; out += (char)((buf >> bits) & 0xFF); }
  }
  return out;
}

static std::string jwtPayload(const std::string& tok) {
  size_t a = tok.find('.');
  if (a == std::string::npos) return {};
  size_t b = tok.find('.', a + 1);
  if (b == std::string::npos) return {};
  return b64urlDecode(std::string_view(tok).substr(a + 1, b - a - 1));
}

static int64_t parseISO8601(const std::string& s) {
  int Y, M, D, h = 0, m = 0, sec = 0;
  if (sscanf(s.c_str(), "%d-%d-%dT%d:%d:%d", &Y, &M, &D, &h, &m, &sec) < 3) return 0;
  struct tm t {};
  t.tm_year = Y - 1900; t.tm_mon = M - 1; t.tm_mday = D;
  t.tm_hour = h; t.tm_min = m; t.tm_sec = sec;
  int64_t v = (int64_t)timegm(&t);
  size_t tpos = s.find('T');
  if (tpos != std::string::npos) {
    size_t z = s.find_first_of("Z+-", tpos);
    if (z != std::string::npos && s[z] != 'Z') {
      int oh = 0, om = 0;
      sscanf(s.c_str() + z + 1, "%d:%d", &oh, &om);
      int off = oh * 3600 + om * 60;
      v -= (s[z] == '+') ? off : -off;
    }
  }
  return v;
}

static bool finiteNum(json::V v, double& out) {
  if (!(v.isNum() || v.isStr())) return false;
  double x = v.num(NAN);
  if (!std::isfinite(x)) return false;
  out = x;
  return true;
}

// Accepts unix seconds, unix ms, or ISO-8601 strings.
static int64_t timeValue(json::V v) {
  if (v.isNum()) {
    double d = v.num();
    if (!std::isfinite(d)) return 0;
    return (int64_t)(d > 1e12 ? d / 1000 : d);
  }
  if (v.isStr()) {
    std::string s = v.str();
    if (!s.empty() && isdigit((unsigned char)s[0]) && s.find('-') == std::string::npos) {
      double d = atof(s.c_str());
      if (!std::isfinite(d)) return 0;
      return (int64_t)(d > 1e12 ? d / 1000 : d);
    }
    return parseISO8601(s);
  }
  return 0;
}

static std::string titleCase(std::string s) {
  bool up = true;
  for (char& c : s) {
    if (c == '_' || c == '-') { c = ' '; up = true; continue; }
    if (up) c = (char)toupper((unsigned char)c), up = false;
  }
  return s;
}

std::string fmtMoney(double v) {
  char b[48];
  snprintf(b, sizeof b, "$%.2f", v);
  return b;
}

std::string fmtDuration(int64_t s) {
  if (s < 60) return s <= 0 ? "now" : "<1m";
  int64_t d = s / 86400, h = (s % 86400) / 3600, m = (s % 3600) / 60;
  char b[48];
  if (d > 0) snprintf(b, sizeof b, "%lldd %lldh", (long long)d, (long long)h);
  else if (h > 0) snprintf(b, sizeof b, "%lldh %lldm", (long long)h, (long long)m);
  else snprintf(b, sizeof b, "%lldm", (long long)m);
  return b;
}

// ---------------------------------------------------------------- keychain

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static std::mutex gKeychainMu;
// Reads a generic password. status out: errSecSuccess, errSecItemNotFound,
// errSecInteractionNotAllowed (would prompt), errSecUserCanceled / errSecAuthFailed.
static std::string keychainRead(const char* service, const char* account, bool allowUI, OSStatus* status) {
  std::lock_guard<std::mutex> lock(gKeychainMu);
  // kSecUseAuthenticationUI alone does not suppress the legacy ACL password
  // prompt for login-keychain items read from a differently signed app.
  if (!allowUI) SecKeychainSetUserInteractionAllowed(false);
  CFMutableDictionaryRef q = CFDictionaryCreateMutable(nullptr, 0, &kCFTypeDictionaryKeyCallBacks,
                                                       &kCFTypeDictionaryValueCallBacks);
  CFStringRef svc = CFStringCreateWithCString(nullptr, service, kCFStringEncodingUTF8);
  CFDictionarySetValue(q, kSecClass, kSecClassGenericPassword);
  CFDictionarySetValue(q, kSecAttrService, svc);
  CFStringRef acc = nullptr;
  if (account) {
    acc = CFStringCreateWithCString(nullptr, account, kCFStringEncodingUTF8);
    CFDictionarySetValue(q, kSecAttrAccount, acc);
  }
  CFDictionarySetValue(q, kSecReturnData, kCFBooleanTrue);
  CFDictionarySetValue(q, kSecMatchLimit, kSecMatchLimitOne);
  if (!allowUI) CFDictionarySetValue(q, kSecUseAuthenticationUI, kSecUseAuthenticationUIFail);
  CFTypeRef res = nullptr;
  OSStatus st = SecItemCopyMatching(q, &res);
  if (!allowUI) SecKeychainSetUserInteractionAllowed(true);
  if (status) *status = st;
  std::string out;
  if (st == errSecSuccess && res && CFGetTypeID(res) == CFDataGetTypeID()) {
    CFDataRef d = (CFDataRef)res;
    out.assign((const char*)CFDataGetBytePtr(d), (size_t)CFDataGetLength(d));
  }
  if (res) CFRelease(res);
  CFRelease(svc);
  if (acc) CFRelease(acc);
  CFRelease(q);
  return out;
}
#pragma clang diagnostic pop

// ---------------------------------------------------------------- browser cookies

// Chrome-family cookies for a host, decrypted with the "Chrome Safe Storage"
// Keychain item. Muse's quota API only accepts the dev.meta.ai browser session;
// the CLI login response omits quotas while the 5-hour window is idle.

static std::mutex gChromeKeyMu;
static std::string gChromeKey;
static bool gChromeKeyLoaded = false;

// Electron/Chromium safe-storage key: PBKDF2-HMAC-SHA1 of the Keychain
// password, salt "saltysalt", 1003 rounds, AES-128 key.
static std::string deriveChromiumKey(const std::string& password) {
  unsigned char derived[kCCKeySizeAES128];
  if (CCKeyDerivationPBKDF(kCCPBKDF2, password.data(), password.size(), (const uint8_t*)"saltysalt", 9,
                           kCCPRFHmacAlgSHA1, 1003, derived, sizeof derived) != kCCSuccess)
    return {};
  return std::string((const char*)derived, sizeof derived);
}

static std::string chromeCookieKey(bool interactive, bool* needsUI) {
  std::lock_guard<std::mutex> l(gChromeKeyMu);
  if (!gChromeKeyLoaded) {
    OSStatus st = 0;
    gChromeKey = keychainRead("Chrome Safe Storage", "Chrome", interactive, &st);
    if (st == errSecInteractionNotAllowed) {
      if (needsUI) *needsUI = true;
      return {};
    }
    if (!gChromeKey.empty()) gChromeKey = deriveChromiumKey(gChromeKey);
    gChromeKeyLoaded = true;
  }
  return gChromeKey;
}

static bool cookieHostMatches(const std::string& cookieHost, const std::string& host) {
  if (cookieHost == host) return true;
  if (cookieHost.empty() || cookieHost[0] != '.') return false;
  std::string_view domain(cookieHost);
  domain.remove_prefix(1);
  if (host == domain) return true;
  return host.size() > cookieHost.size() &&
         host.compare(host.size() - cookieHost.size(), cookieHost.size(), cookieHost) == 0;
}

// Decrypts a Chromium/Electron safe-storage value ("v10"/"v11" prefix,
// AES-128-CBC, IV of spaces). Chrome 130+ also prefixes plaintext with
// SHA-256(host); pass an empty host for other Electron apps (Cursor).
static std::string decryptChromiumValue(const std::string& enc, const std::string& host,
                                        const std::string& key) {
  if (enc.size() < 3 + 16 || key.size() != kCCKeySizeAES128) return {};
  std::string_view data(enc);
  if (data.substr(0, 3) == "v10" || data.substr(0, 3) == "v11") data.remove_prefix(3);
  unsigned char iv[kCCBlockSizeAES128];
  memset(iv, ' ', sizeof iv);
  std::string out(data.size(), '\0');
  size_t outLen = 0;
  CCCryptorStatus st = CCCrypt(kCCDecrypt, kCCAlgorithmAES, kCCOptionPKCS7Padding, key.data(), key.size(),
                               iv, data.data(), data.size(), out.data(), out.size(), &outLen);
  if (st != kCCSuccess) return {};
  out.resize(outLen);
  // Chrome 130+ prefixes the plaintext with SHA-256(host_key).
  if (out.size() >= 32) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(host.data(), (CC_LONG)host.size(), digest);
    if (memcmp(out.data(), digest, sizeof digest) == 0) out.erase(0, sizeof digest);
  }
  return out;
}

static std::string chromeCookiesInProfile(const std::string& dbPath, const std::string& host,
                                          bool interactive, bool* needsUI) {
  std::string key = chromeCookieKey(interactive, needsUI);
  if (key.empty()) return {};
  sqlite3* db = nullptr;
  std::string header;
  if (sqlite3_open_v2(dbPath.c_str(), &db, SQLITE_OPEN_READONLY, nullptr) != SQLITE_OK) {
    if (db) sqlite3_close(db);
    return {};
  }
  sqlite3_busy_timeout(db, 1000);
  sqlite3_stmt* stmt = nullptr;
  const char* sql = "SELECT host_key, name, value, encrypted_value, expires_utc FROM cookies";
  if (sqlite3_prepare_v2(db, sql, -1, &stmt, nullptr) == SQLITE_OK) {
    int64_t now = nowSec();
    while (sqlite3_step(stmt) == SQLITE_ROW) {
      std::string cookieHost = (const char*)sqlite3_column_text(stmt, 0);
      if (!cookieHostMatches(cookieHost, host)) continue;
      int64_t expires = sqlite3_column_int64(stmt, 4);
      if (expires > 0 && expires / 1000000 - 11644473600LL <= now) continue;
      std::string name = (const char*)sqlite3_column_text(stmt, 1);
      std::string value = (const char*)sqlite3_column_text(stmt, 2);
      const void* enc = sqlite3_column_blob(stmt, 3);
      int encLen = sqlite3_column_bytes(stmt, 3);
      if (encLen > 0) value = decryptChromiumValue(std::string((const char*)enc, (size_t)encLen), cookieHost, key);
      if (name.empty() || value.empty()) continue;
      if (!header.empty()) header += "; ";
      header += name + "=" + value;
    }
    sqlite3_finalize(stmt);
  }
  sqlite3_close(db);
  return header;
}

static std::string browserCookieHeader(const std::string& host, bool interactive, bool* needsUI) {
  std::string root = home() + "/Library/Application Support/Google/Chrome";
  DIR* dir = opendir(root.c_str());
  if (!dir) return {};
  std::vector<std::string> profiles, others;
  while (dirent* e = readdir(dir)) {
    std::string name = e->d_name;
    if (name == "." || name == "..") continue;
    std::string cookies = root + "/" + name + "/Cookies";
    if (access(cookies.c_str(), R_OK) != 0) continue;
    (name == "Default" ? profiles : others).push_back(cookies);
  }
  closedir(dir);
  profiles.insert(profiles.end(), others.begin(), others.end());
  for (const auto& db : profiles) {
    std::string header = chromeCookiesInProfile(db, host, interactive, needsUI);
    if (!header.empty()) return header;
  }
  return {};
}

static const char* kOwnService = "UsageBar API keys";

static std::mutex gKeyMu;
static std::string gKeyCache[kProviderCount];
static bool gKeyLoaded[kProviderCount];

// Returns the key; sets *needsUI when the item exists but reading it requires a prompt
// (happens after rebuilding the ad-hoc-signed binary).
static std::string apiKeyImpl(PID p, bool interactive, bool* needsUI) {
  std::lock_guard<std::mutex> l(gKeyMu);
  int i = (int)p;
  if (!gKeyLoaded[i]) {
    OSStatus st = 0;
    gKeyCache[i] = keychainRead(kOwnService, info(p).id, interactive, &st);
    if (st == errSecInteractionNotAllowed) { if (needsUI) *needsUI = true; return {}; }
    gKeyLoaded[i] = true;
  }
  return gKeyCache[i];
}
bool setApiKey(PID p, const std::string& key) {
  CFStringRef svc = CFStringCreateWithCString(nullptr, kOwnService, kCFStringEncodingUTF8);
  CFStringRef acc = CFStringCreateWithCString(nullptr, info(p).id, kCFStringEncodingUTF8);
  CFMutableDictionaryRef q = CFDictionaryCreateMutable(nullptr, 0, &kCFTypeDictionaryKeyCallBacks,
                                                       &kCFTypeDictionaryValueCallBacks);
  CFDictionarySetValue(q, kSecClass, kSecClassGenericPassword);
  CFDictionarySetValue(q, kSecAttrService, svc);
  CFDictionarySetValue(q, kSecAttrAccount, acc);
  SecItemDelete(q);
  OSStatus st = errSecSuccess;
  if (!key.empty()) {
    CFDataRef data = CFDataCreate(nullptr, (const UInt8*)key.data(), (CFIndex)key.size());
    CFDictionarySetValue(q, kSecValueData, data);
    st = SecItemAdd(q, nullptr);
    CFRelease(data);
  }
  CFRelease(q);
  CFRelease(svc);
  CFRelease(acc);
  std::lock_guard<std::mutex> l(gKeyMu);
  gKeyCache[(int)p] = (st == errSecSuccess) ? key : std::string();
  gKeyLoaded[(int)p] = true;
  return st == errSecSuccess;
}

// ---------------------------------------------------------------- credential caches

struct ClaudeCred {
  std::string token, subType, tier;
  int64_t expiresAt = 0;  // seconds
};
static std::mutex gCredMu;
static ClaudeCred gClaude;
static int64_t gClaudeKeychainDeniedUntil = 0;
static std::string gMuseToken;
static int64_t gMuseKeychainDeniedUntil = 0;
static int64_t gCursorKeychainDeniedUntil = 0;

static bool parseClaudeCred(const std::string& raw, ClaudeCred& c) {
  json::Doc d(raw);
  auto o = d.root()["claudeAiOauth"];
  if (!o.isObj()) return false;
  c.token = o["accessToken"].str();
  double expMs = 0;
  c.expiresAt = finiteNum(o["expiresAt"], expMs) ? (int64_t)(expMs / 1000) : 0;
  c.subType = o["subscriptionType"].str();
  c.tier = o["rateLimitTier"].str();
  return !c.token.empty();
}

// Small mtime-keyed cache for ~/.claude.json account info (file can be large).
static std::string gClaudeEmail, gClaudeOrgType;
static int64_t gClaudeJsonMtime = -2;

static void loadClaudeAccount() {
  std::string path = home() + "/.claude.json";
  int64_t mt = mtimeOf(path);
  if (mt == gClaudeJsonMtime) return;
  gClaudeJsonMtime = mt;
  std::string raw;
  if (!readFile(path, raw, 32 << 20)) return;
  json::Doc d(raw);
  auto a = d.root()["oauthAccount"];
  gClaudeEmail = a["emailAddress"].str();
  gClaudeOrgType = a["organizationType"].str();
}

static std::string claudePlanName(const ClaudeCred& c) {
  std::string t = c.subType;
  if (t.empty()) {
    t = gClaudeOrgType;  // e.g. "claude_pro"
    if (t.rfind("claude_", 0) == 0) t = t.substr(7);
  }
  if (t.empty()) return {};
  std::string name = titleCase(t);
  if (c.tier.find("20x") != std::string::npos) name += " 20x";
  else if (c.tier.find("5x") != std::string::npos) name += " 5x";
  return name;
}

// ---------------------------------------------------------------- plan builders

static void auth(Request& r, const std::string& tok) { r.headers.push_back({"Authorization", "Bearer " + tok}); }

static Plan planClaude(bool interactive) {
  Plan p;
  std::lock_guard<std::mutex> l(gCredMu);
  loadClaudeAccount();
  int64_t now = nowSec();
  if (gClaude.token.empty() || gClaude.expiresAt <= now + 60) {
    ClaudeCred best;
    std::string raw;
    if (readFile(home() + "/.claude/.credentials.json", raw)) parseClaudeCred(raw, best);
    if (best.expiresAt <= now + 60 && (interactive || now >= gClaudeKeychainDeniedUntil)) {
      OSStatus st = 0;
      std::string kc = keychainRead("Claude Code-credentials", nullptr, interactive, &st);
      ClaudeCred k;
      if (!kc.empty() && parseClaudeCred(kc, k) && k.expiresAt > best.expiresAt) best = k;
      if (st == errSecInteractionNotAllowed) {
        if (best.token.empty()) p.error = "Keychain access needed — open the menu and click Refresh, then choose “Always Allow”.";
      } else if (st == errSecUserCanceled || st == errSecAuthFailed) {
        gClaudeKeychainDeniedUntil = now + 6 * 3600;
      }
    }
    gClaude = best;
  }
  p.seed.email = gClaudeEmail;
  p.seed.plan = claudePlanName(gClaude);
  if (gClaude.token.empty()) {
    if (p.error.empty()) p.error = "Not signed in. Run `claude` and log in.";
    p.authProblem = true;
    return p;
  }
  if (gClaude.expiresAt && gClaude.expiresAt <= now) {
    p.error = "Claude login expired. Run `claude` once to refresh it.";
    p.authProblem = true;
    gClaude = {};
    return p;
  }
  Request r;
  r.url = "https://api.anthropic.com/api/oauth/usage";
  auth(r, gClaude.token);
  r.headers.push_back({"anthropic-beta", "oauth-2025-04-20"});
  r.headers.push_back({"Accept", "application/json"});
  r.headers.push_back({"User-Agent", "claude-cli/2.1.0 (external, cli)"});
  p.reqs.push_back(std::move(r));
  return p;
}

static Plan planCodex() {
  Plan p;
  const char* ch = getenv("CODEX_HOME");
  std::string raw, path = (ch && *ch ? std::string(ch) : home() + "/.codex") + "/auth.json";
  if (!readFile(path, raw)) { p.error = "Not signed in. Run `codex` and log in."; p.authProblem = true; return p; }
  json::Doc d(raw);
  auto t = d.root()["tokens"];
  std::string tok = t["access_token"].str(), acct = t["account_id"].str();
  if (tok.empty()) {
    p.error = d.root()["OPENAI_API_KEY"].isStr() ? "Codex is using an API key; plan usage needs a ChatGPT login."
                                                 : "Not signed in. Run `codex` and log in.";
    p.authProblem = true;
    return p;
  }
  std::string idp = jwtPayload(t["id_token"].str());
  json::Doc id(idp);
  p.seed.email = id.root()["email"].str();
  std::string pt = id.root()["https://api.openai.com/auth"]["chatgpt_plan_type"].str();
  if (!pt.empty()) p.seed.plan = titleCase(pt);
  std::string ap = jwtPayload(tok);
  json::Doc at(ap);
  double expVal = 0;
  int64_t exp = finiteNum(at.root()["exp"], expVal) ? (int64_t)expVal : 0;
  if (exp && exp <= nowSec()) {
    p.error = "Codex login expired. Run `codex` once to refresh it.";
    p.authProblem = true;
    return p;
  }
  Request r;
  r.url = "https://chatgpt.com/backend-api/wham/usage";
  auth(r, tok);
  if (!acct.empty()) r.headers.push_back({"ChatGPT-Account-Id", acct});
  r.headers.push_back({"User-Agent", "codex-cli"});
  r.headers.push_back({"Accept", "application/json"});
  p.reqs.push_back(std::move(r));
  // Banked resets: the usage summary carries the count; fetch per-credit
  // expiries only when it reports any. Failure keeps the count.
  p.nextRequests = [tok, acct](const std::vector<Response>& rs) {
    std::vector<Request> out;
    if (rs.empty() || rs[0].status != 200) return out;
    json::Doc d(rs[0].body);
    double available = 0;
    if (!finiteNum(d.root()["rate_limit_reset_credits"]["available_count"], available) || available <= 0) return out;
    Request q;
    q.url = "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits";
    auth(q, tok);
    if (!acct.empty()) q.headers.push_back({"ChatGPT-Account-Id", acct});
    q.headers.push_back({"User-Agent", "codex-cli"});
    q.headers.push_back({"Accept", "application/json"});
    out.push_back(std::move(q));
    return out;
  };
  return p;
}

static Plan planKey(PID pid, bool interactive) {
  Plan p;
  bool needsUI = false;
  std::string key = apiKeyImpl(pid, interactive, &needsUI);
  if (needsUI) {
    p.error = "Keychain access needed — click Refresh, then choose “Always Allow”.";
    p.authProblem = true;
    return p;
  }
  if (key.empty()) {
    const char* env = getenv(pid == PID::DeepSeek ? "DEEPSEEK_API_KEY" : "OPENROUTER_API_KEY");
    if (env) key = env;
  }
  if (key.empty()) {
    p.error = std::string("No API key. Click “Set API Key…” below (") + info(pid).keyHelp + ").";
    p.authProblem = true;
    return p;
  }
  auto mk = [&](const char* url) {
    Request r;
    r.url = url;
    auth(r, key);
    r.headers.push_back({"Accept", "application/json"});
    return r;
  };
  if (pid == PID::DeepSeek) {
    p.reqs.push_back(mk("https://api.deepseek.com/user/balance"));
  } else {
    p.reqs.push_back(mk("https://openrouter.ai/api/v1/key"));
    p.reqs.push_back(mk("https://openrouter.ai/api/v1/credits"));
  }
  return p;
}

// Cursor keeps its login in the app's global-state database: a plain JWT in
// older versions, or Electron safe-storage ciphertext ("cursor-safe-storage:v1:"
// plus base64) from 3.27 on. Read-only; opening with immutable=1 when the WAL
// is empty avoids creating sidecar files in Cursor's directory.
static std::string cursorDbValue(sqlite3* db, const char* key) {
  sqlite3_stmt* stmt = nullptr;
  const char* sql = "SELECT value FROM ItemTable WHERE key = ? LIMIT 1";
  if (sqlite3_prepare_v2(db, sql, -1, &stmt, nullptr) != SQLITE_OK) return {};
  sqlite3_bind_text(stmt, 1, key, -1, SQLITE_TRANSIENT);
  std::string out;
  if (sqlite3_step(stmt) == SQLITE_ROW) {
    const void* blob = sqlite3_column_blob(stmt, 0);
    int n = sqlite3_column_bytes(stmt, 0);
    if (blob && n > 0) out.assign((const char*)blob, (size_t)n);
  }
  sqlite3_finalize(stmt);
  return out;
}

static std::string cursorAppToken(bool interactive, bool* needsUI, std::string& email) {
  std::string path = home() + "/Library/Application Support/Cursor/User/globalStorage/state.vscdb";
  struct stat st {};
  bool walEmpty = stat((path + "-wal").c_str(), &st) != 0 || st.st_size == 0;
  sqlite3* db = nullptr;
  auto openDb = [&](bool immutable) {
    if (db) { sqlite3_close(db); db = nullptr; }
    std::string uri = immutable ? "file:" + path + "?mode=ro&immutable=1" : "file:" + path + "?mode=ro";
    int flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI;
    return sqlite3_open_v2(uri.c_str(), &db, flags, nullptr) == SQLITE_OK;
  };
  bool opened = openDb(walEmpty);
  if (!opened && !walEmpty) opened = openDb(true);
  if (!opened) {
    if (db) sqlite3_close(db);
    return {};
  }
  sqlite3_busy_timeout(db, 1000);
  std::string tok = cursorDbValue(db, "cursorAuth/accessToken");
  email = cursorDbValue(db, "cursorAuth/cachedEmail");
  sqlite3_close(db);
  while (!tok.empty() && (tok.back() == '\n' || tok.back() == '\r' || tok.back() == ' ')) tok.pop_back();
  const std::string prefix = "cursor-safe-storage:v1:";
  if (tok.rfind(prefix, 0) != 0) return tok;
  std::string enc = b64urlDecode(std::string_view(tok).substr(prefix.size()));
  std::lock_guard<std::mutex> l(gCredMu);
  for (const char* account : {"Cursor Key", "Cursor"}) {
    int64_t now = nowSec();
    if (!interactive && now < gCursorKeychainDeniedUntil) break;
    OSStatus kst = 0;
    std::string pw = keychainRead("Cursor Safe Storage", account, interactive, &kst);
    if (pw.empty()) {
      if (kst == errSecInteractionNotAllowed) {
        if (needsUI) *needsUI = true;
        return {};
      }
      if (kst == errSecUserCanceled || kst == errSecAuthFailed) gCursorKeychainDeniedUntil = now + 6 * 3600;
      continue;
    }
    std::string plain = decryptChromiumValue(enc, "", deriveChromiumKey(pw));
    if (!plain.empty()) return plain;
  }
  return {};
}

static bool cursorJwtUser(const std::string& tok, int64_t& exp, std::string& userId) {
  std::string payload = jwtPayload(tok);
  if (payload.empty()) return false;
  json::Doc d(payload);
  double expVal = 0;
  if (!finiteNum(d.root()["exp"], expVal)) return false;
  exp = (int64_t)expVal;
  std::string sub = d.root()["sub"].str();
  size_t bar = sub.rfind('|');
  userId = bar == std::string::npos ? sub : sub.substr(bar + 1);
  if (userId.empty()) return false;
  for (char c : userId) {
    bool ok = isalnum((unsigned char)c) || c == '.' || c == '_' || c == '-';
    if (!ok) return false;
  }
  return exp > 0;
}

static Plan planCursor(bool interactive) {
  Plan p;
  bool needsUI = false;
  std::string email;
  std::string tok = cursorAppToken(interactive, &needsUI, email);
  std::string cookie;
  int64_t exp = 0;
  std::string uid;
  if (!tok.empty() && cursorJwtUser(tok, exp, uid) && exp > nowSec() + 60) {
    cookie = "WorkosCursorSessionToken=" + uid + "%3A%3A" + tok;
    p.seed.email = email;
  } else {
    // No usable app session (missing, expired, or sealed without Keychain
    // access): fall back to the cursor.com browser session in Chrome.
    bool cookieNeedsUI = false;
    cookie = browserCookieHeader("cursor.com", interactive, &cookieNeedsUI);
    if (needsUI || cookieNeedsUI) needsUI = true;
  }
  if (cookie.empty()) {
    p.error = needsUI ? "Keychain access needed: open the menu and click Refresh, then choose Always Allow."
                      : "Not signed in. Open Cursor and sign in, or sign in to cursor.com in Chrome.";
    p.authProblem = true;
    return p;
  }
  Request r;
  r.url = "https://cursor.com/api/usage-summary";
  r.headers.push_back({"Cookie", cookie});
  r.headers.push_back({"Accept", "application/json"});
  p.reqs.push_back(std::move(r));
  return p;
}

static Plan planMuse(bool interactive) {
  Plan p;
  const char* envPath = getenv("MUSE_AUTH_PATH");
  std::string raw, path = envPath ? envPath : home() + "/.config/muse/auth.json";
  bool loggedIn = false;
  std::string inlineTok;
  if (readFile(path, raw)) {
    json::Doc d(raw);
    auto m = d.root()["providers"]["meta"];
    loggedIn = m.isObj();
    p.seed.email = m["user_email"].str();
    inlineTok = m["access_token"].str();
  }
  {
    std::lock_guard<std::mutex> l(gCredMu);
    std::string tok = inlineTok.empty() ? gMuseToken : inlineTok;
    int64_t now = nowSec();
    if (tok.empty() && (interactive || now >= gMuseKeychainDeniedUntil)) {
      OSStatus st = 0;
      std::string kc = keychainRead("ai.meta.dev.credentials", "meta", interactive, &st);
      if (!kc.empty()) {
        json::Doc k(kc);
        tok = k.root()["access_token"].str();
        if (tok.empty() && kc.rfind("dca:", 0) == 0) tok = kc;  // raw token form
        gMuseToken = tok;
      } else if (st != errSecItemNotFound) {
        if (interactive && (st == errSecUserCanceled || st == errSecAuthFailed)) {
          gMuseKeychainDeniedUntil = now + 6 * 3600;
        }
        p.error = "Keychain access needed — open the menu and click Refresh, then choose “Always Allow”.";
        p.authProblem = true;
        return p;
      }
    }
    if (tok.rfind("dca:", 0) != 0) {
      p.error = loggedIn ? "Muse needs a device-code login. Run `muse login` again." : "Not signed in. Run `muse login`.";
      p.authProblem = true;
      return p;
    }
    Request r;
    r.method = "POST";
    r.url = "https://api.meta.ai/muse-code/key";
    r.body = "{}";
    auth(r, tok);
    r.headers.push_back({"x-api-version", "1.0.0"});
    r.headers.push_back({"Content-Type", "application/json"});
    r.headers.push_back({"Accept", "application/json"});
    p.reqs.push_back(std::move(r));
  }

  // The CLI login omits quotas while the 5h window is idle; the dev.meta.ai
  // browser session has the same subscription's 5h and weekly blocks.
  bool needsUI = false;
  std::string cookies = browserCookieHeader("dev.meta.ai", interactive, &needsUI);
  bool billingNeedsUI = false;
  std::string billingCookies = browserCookieHeader("billing.dev.meta.ai", interactive, &billingNeedsUI);
  if (needsUI || billingNeedsUI) {
    p.seed.warning = "Allow Chrome cookie access in Keychain to show the weekly block.";
  }
  if (!cookies.empty()) {
    Request teams;
    teams.url = "https://dev.meta.ai/api/portal/teams";
    teams.headers.push_back({"Cookie", cookies});
    teams.headers.push_back({"Accept", "application/json"});
    p.reqs.push_back(teams);
    p.nextRequests = [cookies, billingCookies](const std::vector<Response>& rs) {
      std::vector<Request> out;
      if (rs.size() < 2 || rs[1].status != 200) return out;
      bool subsActive = false;
      if (rs[0].status == 200) {
        json::Doc k(rs[0].body);
        subsActive = k.root()["is_subs_active"].boolean();
      }
      json::Doc d(rs[1].body);
      int n = 0;
      for (auto team : d.root()["teams"]) {
        if (n++ >= 10) break;
        std::string id = team["team_id"].str();
        double teamID = 0;
        if (id.empty() && finiteNum(team["team_id"], teamID) && teamID >= 0) {
          char b[32];
          snprintf(b, sizeof b, "%.0f", teamID);
          id = b;
        }
        if (id.empty()) continue;
        Request q;
        q.url = "https://dev.meta.ai/api/portal/teams/" + id + "/subscription-quota";
        q.headers.push_back({"Cookie", cookies});
        q.headers.push_back({"Accept", "application/json"});
        out.push_back(std::move(q));
        // Pay-as-you-go accounts have no quota; the billing page's
        // server-rendered HTML carries the outstanding balance instead.
        if (!subsActive && !billingCookies.empty()) {
          Request b;
          b.url = "https://billing.dev.meta.ai/payment_settings/?team_id=" + id +
                  "&parent_origin=https%3A%2F%2Fdev.meta.ai";
          b.headers.push_back({"Cookie", billingCookies});
          b.headers.push_back({"Accept", "text/html,application/xhtml+xml,*/*;q=0.8"});
          b.headers.push_back({"User-Agent",
                               "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
                               "(KHTML, like Gecko) Chrome/158.0.0.0 Safari/537.36"});
          // Meta's edge rejects the billing page without navigation fetch metadata.
          b.headers.push_back({"Sec-Fetch-Dest", "document"});
          b.headers.push_back({"Sec-Fetch-Mode", "navigate"});
          b.headers.push_back({"Sec-Fetch-Site", "none"});
          b.headers.push_back({"Sec-Fetch-User", "?1"});
          out.push_back(std::move(b));
        }
      }
      return out;
    };
  }
  return p;
}

Plan buildPlan(PID pid, bool interactive) {
  Plan p;
  switch (pid) {
    case PID::Claude: p = planClaude(interactive); break;
    case PID::Codex: p = planCodex(); break;
    case PID::DeepSeek:
    case PID::OpenRouter: p = planKey(pid, interactive); break;
    case PID::Cursor: p = planCursor(interactive); break;
    case PID::Muse: p = planMuse(interactive); break;
    case PID::Antigravity: break;  // usage comes from the local agy CLI
    default: p.error = "Unknown provider";
  }
  p.pid = pid;
  return p;
}

// ---------------------------------------------------------------- parsers

static std::string bodySnippet(const std::string& body) {
  std::string out;
  bool pendingSpace = false;
  for (unsigned char c : body) {
    if (out.size() >= 200) break;
    if (c == '\n' || c == '\r' || c == '\t' || c == ' ') { pendingSpace = !out.empty(); continue; }
    if (c < 0x20) continue;
    if (pendingSpace) { out += ' '; pendingSpace = false; }
    out += (char)c;
  }
  return out;
}

static std::string httpError(const Response& r, PID pid) {
  if (r.status == 0) return "Network error" + (r.netError.empty() ? std::string() : ": " + r.netError);
  if (r.status == 401 || r.status == 403) {
    switch (pid) {
      case PID::Claude: return "Claude rejected the login (HTTP " + std::to_string(r.status) + "). Run `claude` to refresh it.";
      case PID::Codex: return "Codex rejected the login. Run `codex` to refresh it.";
      case PID::Cursor: return "Cursor rejected the login. Open Cursor and sign in again.";
      case PID::Muse: return "Muse rejected the login. Run `muse login` again.";
      default: return "API key rejected (HTTP " + std::to_string(r.status) + ").";
    }
  }
  if (r.status == 429) return "Rate limited (HTTP 429). Will retry later.";
  std::string snippet = bodySnippet(r.body);
  return "HTTP " + std::to_string(r.status) + (snippet.empty() ? std::string() : ": " + snippet);
}

static void addWindow(Snapshot& s, std::string label, json::V w, const char* pctKey, const char* resetKey,
                      int64_t dur, bool inBar) {
  if (!w.isObj()) return;
  double pct = 0;
  if (!finiteNum(w[pctKey], pct)) return;
  Window x;
  x.label = std::move(label);
  x.usedPct = std::clamp(pct, 0.0, 100.0);
  x.resetAt = timeValue(w[resetKey]);
  x.durationSec = dur;
  x.inBar = inBar;
  s.windows.push_back(std::move(x));
}

static std::string windowLabel(int64_t dur) {
  if (dur <= 0) return "Usage";
  if (dur <= 6 * 3600) return "Session";
  if (dur >= 6 * 86400 && dur <= 8 * 86400) return "Weekly";
  if (dur >= 27 * 86400 && dur <= 32 * 86400) return "Monthly";
  if (dur % 86400 == 0) return std::to_string(dur / 86400) + "-day";
  return std::to_string(dur / 3600) + "h";
}

static void parseClaude(Snapshot& s, const json::V& r) {
  addWindow(s, "Session", r["five_hour"], "utilization", "resets_at", 5 * 3600, true);
  json::V wk = r["seven_day"];
  if (!wk["utilization"].isNum()) wk = r["seven_day_oauth_apps"];
  addWindow(s, "Weekly", wk, "utilization", "resets_at", 7 * 86400, true);
  addWindow(s, "Opus weekly", r["seven_day_opus"], "utilization", "resets_at", 7 * 86400, false);
  addWindow(s, "Sonnet weekly", r["seven_day_sonnet"], "utilization", "resets_at", 7 * 86400, false);
  json::V ex = r["extra_usage"];
  if (ex.isObj() && ex["is_enabled"].boolean()) {
    double used = 0, lim = 0;
    if (finiteNum(ex["used_credits"], used) && finiteNum(ex["monthly_limit"], lim)) {
      used /= 100.0;
      lim /= 100.0;
      s.notes.push_back("Extra usage: " + fmtMoney(used) + (lim > 0 ? " / " + fmtMoney(lim) : std::string()) +
                        " this month");
    }
  }
  if (s.windows.empty()) s.notes.push_back("No plan limits reported for this account.");
}

static void parseCodex(Snapshot& s, const json::V& r, const json::V& resetCredits) {
  std::string pt = r["plan_type"].str();
  if (!pt.empty()) s.plan = titleCase(pt);
  json::V rl = r["rate_limit"];
  int64_t now = nowSec();
  for (const char* k : {"primary_window", "secondary_window"}) {
    json::V w = rl[k];
    if (!w.isObj()) continue;
    double used = 0, duration = 0;
    if (!finiteNum(w["used_percent"], used)) continue;
    if (!finiteNum(w["limit_window_seconds"], duration) || duration < 0) duration = 0;
    Window x;
    x.durationSec = (int64_t)duration;
    x.label = windowLabel(x.durationSec);
    x.usedPct = std::clamp(used, 0.0, 100.0);
    x.resetAt = timeValue(w["reset_at"]);
    double after = 0;
    if (!x.resetAt && finiteNum(w["reset_after_seconds"], after) && after > 0) x.resetAt = now + (int64_t)after;
    s.windows.push_back(std::move(x));
  }
  std::stable_partition(s.windows.begin(), s.windows.end(), [](const Window& w) {
    return w.durationSec > 0 && w.durationSec <= 6 * 3600;
  });
  json::V cr = r["credits"];
  if (cr.isObj() && cr["has_credits"].boolean()) {
    if (cr["unlimited"].boolean()) s.notes.push_back("Credits: unlimited");
    else {
      double balance = 0;
      if (finiteNum(cr["balance"], balance)) {
        char b[64];
        snprintf(b, sizeof b, "Credits: %.0f", balance);
        s.notes.push_back(b);
      }
    }
  }
  // Stored resets: count from the usage summary; next expiry from the
  // optional inventory reply (available, unexpired entries only).
  int64_t count = -1;
  json::V rc = r["rate_limit_reset_credits"];
  if (rc.isObj()) {
    double c = -1;
    if (finiteNum(rc["available_count"], c) && c >= 0) count = (int64_t)c;
  }
  int64_t usable = 0, nextExpiry = 0;
  if (resetCredits.isObj()) {
    for (auto credit : resetCredits["credits"]) {
      if (credit["status"].str() != "available") continue;
      int64_t exp = timeValue(credit["expires_at"]);
      if (exp && exp <= now) continue;
      ++usable;
      if (exp && (!nextExpiry || exp < nextExpiry)) nextExpiry = exp;
    }
    if (count < 0) {
      double c = -1;
      if (finiteNum(resetCredits["available_count"], c) && c >= 0) count = (int64_t)c;
      if (count < 0) count = usable;
    }
  }
  if (count >= 0) {
    char b[96];
    if (nextExpiry > now)
      snprintf(b, sizeof b, "Stored resets: %lld · next expires in %s", (long long)count,
               fmtDuration(nextExpiry - now).c_str());
    else
      snprintf(b, sizeof b, "Stored resets: %lld", (long long)count);
    s.notes.push_back(b);
  }
}

static void parseDeepSeek(Snapshot& s, const json::V& r) {
  json::V pick;
  for (auto b : r["balance_infos"]) {
    if (!pick.ok()) pick = b;
    if (b["currency"].str() == "USD") { pick = b; break; }
  }
  double total = 0, paid = 0, granted = 0;
  if (!pick.ok() || !finiteNum(pick["total_balance"], total) || !finiteNum(pick["topped_up_balance"], paid) ||
      !finiteNum(pick["granted_balance"], granted)) {
    s.ok = false;
    s.error = "Unexpected balance response";
    return;
  }
  std::string cur = pick["currency"].str();
  auto money = [&](double v) {
    if (cur == "USD") return fmtMoney(v);
    char b[48];
    snprintf(b, sizeof b, cur == "CNY" ? "¥%.2f" : "%.2f", v);
    return std::string(b);
  };
  s.barText = money(total);
  s.notes.push_back("Balance: " + money(total) + " (Paid " + money(paid) + " · Granted " + money(granted) + ")");
  if (total <= 0) s.notes.push_back("Add credits at platform.deepseek.com");
  else if (!r["is_available"].boolean(true)) s.notes.push_back("Balance unavailable for API calls");
}

static void parseOpenRouter(Snapshot& s, const json::V& key, const json::V& credits) {
  json::V k = key["data"];
  if (k.isObj()) {
    bool keyValid = true;
    for (const char* f : {"limit", "limit_remaining", "usage", "usage_daily", "usage_weekly", "usage_monthly"}) {
      json::V v = k[f];
      double tmp = 0;
      if ((v.isNum() || v.isStr()) && !finiteNum(v, tmp)) keyValid = false;
    }
    if (!keyValid) {
      s.notes.push_back("Key limit unavailable (unexpected response).");
    } else {
      double lim = -1;
      if (finiteNum(k["limit"], lim) && lim > 0) {
        double rem = -1, usage = 0;
        bool hasRem = finiteNum(k["limit_remaining"], rem);
        bool hasUsage = finiteNum(k["usage"], usage);
        if ((hasRem && rem >= 0) || hasUsage) {
          double used = (hasRem && rem >= 0) ? lim - rem : usage;
          Window w;
          std::string rs = k["limit_reset"].str();
          w.label = "Key limit" + (rs.empty() ? std::string() : " (" + rs + ")");
          w.usedPct = std::clamp(used / lim * 100.0, 0.0, 100.0);
          // OpenRouter resets key limits at UTC boundaries (weekly = Monday 00:00 UTC).
          time_t now = (time_t)nowSec();
          struct tm t {};
          gmtime_r(&now, &t);
          t.tm_hour = t.tm_min = t.tm_sec = 0;
          int64_t midnight = (int64_t)timegm(&t);
          if (rs == "daily") { w.resetAt = midnight + 86400; w.durationSec = 86400; }
          else if (rs == "weekly") {
            int daysToMon = (8 - t.tm_wday) % 7;
            w.resetAt = midnight + (int64_t)(daysToMon ? daysToMon : 7) * 86400;
            w.durationSec = 7 * 86400;
          } else if (rs == "monthly") {
            struct tm m = t;
            m.tm_mday = 1;
            int64_t start = (int64_t)timegm(&m);
            m.tm_mon += 1;
            w.resetAt = (int64_t)timegm(&m);
            w.durationSec = w.resetAt - start;
          }
          s.windows.push_back(w);
          s.notes.push_back("Spending cap " + fmtMoney(lim) + ", " + fmtMoney(std::max(0.0, lim - used)) + " left");
        }
      }
      double daily = 0, weekly = 0, monthly = 0;
      if (finiteNum(k["usage_daily"], daily)) {
        if (!finiteNum(k["usage_weekly"], weekly)) weekly = 0;
        if (!finiteNum(k["usage_monthly"], monthly)) monthly = 0;
        s.notes.push_back("Key spend: today " + fmtMoney(daily) + " · week " + fmtMoney(weekly) + " · month " +
                          fmtMoney(monthly));
      }
      std::string label = k["label"].str();
      if (!label.empty() && label.rfind("sk-", 0) != 0) s.email = label;
    }
  }
  json::V c = credits["data"];
  if (c.isObj()) {
    double total = 0, usage = 0;
    if (finiteNum(c["total_credits"], total) && finiteNum(c["total_usage"], usage)) {
      double bal = std::max(0.0, total - usage);
      s.barText = fmtMoney(bal);
      s.notes.insert(s.notes.begin(), "Balance: " + fmtMoney(bal) + " (of " + fmtMoney(total) + " purchased)");
    } else {
      s.notes.push_back("Balance unavailable (unexpected response).");
    }
  }
}

static bool numField(json::V v, double& out) { return finiteNum(v, out) && out >= 0; }

static double centsRatio(json::V blk) {
  double u = -1, l = -1;
  return numField(blk["used"], u) && numField(blk["limit"], l) && l > 0 ? u / l * 100.0 : -1;
}

static void parseCursor(Snapshot& s, const json::V& r) {
  std::string mt = r["membershipType"].str();
  if (!mt.empty()) s.plan = titleCase(mt);
  int64_t start = timeValue(r["billingCycleStart"]), end = timeValue(r["billingCycleEnd"]);
  int64_t dur = (start && end > start) ? end - start : 0;
  std::string label = dur ? windowLabel(dur) : "Monthly";
  if (label == "Usage") label = "Monthly";
  json::V iu = r["individualUsage"], plan = iu["plan"];
  // Prefer Cursor's own percentages: the cents used/limit ratio is a
  // different scale (the included limit covers only part of the pool).
  double total = -1, autoP = -1, apiP = -1;
  bool hasT = numField(plan["totalPercentUsed"], total);
  bool hasA = numField(plan["autoPercentUsed"], autoP);
  bool hasP = numField(plan["apiPercentUsed"], apiP);
  double pct = -1;
  if (hasT) pct = total;
  else if (hasA && hasP) pct = (autoP + apiP) / 2;
  else if (hasA) pct = autoP;
  else if (hasP) pct = apiP;
  else pct = centsRatio(plan);
  if (pct < 0) pct = centsRatio(iu["overall"]);
  if (pct < 0) pct = centsRatio(r["teamUsage"]["pooled"]);
  if (pct >= 0) {
    Window w;
    w.label = label;
    w.usedPct = std::clamp(pct, 0.0, 100.0);
    w.resetAt = end;
    w.durationSec = dur;
    s.windows.push_back(w);
  } else {
    s.notes.push_back("No included usage reported for this account.");
  }
  auto extra = [&](const char* lbl, double v) {
    if (v < 0) return;
    Window w;
    w.label = lbl;
    w.usedPct = std::clamp(v, 0.0, 100.0);
    w.resetAt = end;
    w.durationSec = dur;
    w.inBar = false;
    s.windows.push_back(w);
  };
  extra("Auto", hasA ? autoP : -1);
  extra("API", hasP ? apiP : -1);
  json::V od = iu["onDemand"];
  double odUsed = 0, odLim = -1;
  bool hasUsed = numField(od["used"], odUsed);
  if (numField(od["limit"], odLim))
    s.notes.push_back("On-demand: " + fmtMoney((hasUsed ? odUsed : 0) / 100.0) + " of " + fmtMoney(odLim / 100.0));
  else if (hasUsed && odUsed > 0)
    s.notes.push_back("On-demand: " + fmtMoney(odUsed / 100.0) + " used");
}

static constexpr int64_t kMaxUnixSeconds = 64092211200LL;

static bool museWebQuota(Snapshot& s, const json::V& q, int64_t now) {
  if (!q.isObj()) return false;
  std::string tier = q["tier"].str();
  if (!s.plan.empty() && !tier.empty() && tier != s.plan) return false;
  double weeklyUsed = 0, weeklyLimit = 0;
  if (!finiteNum(q["weekly_weighted_used"], weeklyUsed) || !finiteNum(q["weekly_weighted_limit"], weeklyLimit) ||
      weeklyUsed < 0 || weeklyLimit <= 0)
    return false;
  int64_t weeklyReset = timeValue(q["weekly_resets_at"]);
  // A weekly block without a future reset is stale; show nothing rather than an old reading.
  if (weeklyReset <= now || weeklyReset > kMaxUnixSeconds) return false;
  double windowUsed = 0, windowLimit = 0, windowSecs = 0;
  json::V wu = q["window_weighted_used"];
  if ((wu.isNum() || wu.isStr()) && !finiteNum(wu, windowUsed)) return false;
  if (!finiteNum(q["window_weighted_limit"], windowLimit) || windowLimit <= 0) return false;
  if (!finiteNum(q["window_duration_secs"], windowSecs) || windowSecs < 60) return false;
  double windowPct = std::clamp(windowUsed / windowLimit * 100, 0.0, 100.0);
  json::V wr = q["window_resets_at"];
  bool hasWindowReset = wr.isNum() || wr.isStr();
  int64_t windowReset = hasWindowReset ? timeValue(wr) : 0;
  if (hasWindowReset && (windowReset <= 0 || windowReset > kMaxUnixSeconds)) return false;
  if (!hasWindowReset && windowPct > 0) return false;
  // An idle 5-hour window has no reset time; one whose reset has passed carries no usage.
  if (windowReset <= now) {
    windowReset = 0;
    windowPct = 0;
  }
  Window w;
  w.label = "5h";
  w.usedPct = windowPct;
  w.resetAt = windowReset;
  w.durationSec = (int64_t)windowSecs;
  s.windows.push_back(w);
  Window wk;
  wk.label = "Weekly";
  wk.usedPct = std::clamp(weeklyUsed / weeklyLimit * 100, 0.0, 100.0);
  wk.resetAt = weeklyReset;
  wk.durationSec = 7 * 86400;
  s.windows.push_back(wk);
  return true;
}

static bool museBillingBalance(const std::string& html, double* dollars) {
  const std::string key = "\"account_balance\":";
  size_t pos = html.find(key);
  if (pos == std::string::npos) return false;
  size_t start = pos + key.size();
  while (start < html.size() && isspace((unsigned char)html[start])) ++start;
  if (start >= html.size() || html[start] != '{') return false;
  int depth = 0;
  bool inStr = false, esc = false;
  size_t end = std::string::npos;
  for (size_t i = start; i < html.size(); ++i) {
    char c = html[i];
    if (inStr) {
      if (esc) esc = false;
      else if (c == '\\') esc = true;
      else if (c == '"') inStr = false;
    } else if (c == '"') {
      inStr = true;
    } else if (c == '{') {
      ++depth;
    } else if (c == '}' && --depth == 0) {
      end = i;
      break;
    }
  }
  if (end == std::string::npos) return false;
  json::Doc d(std::string_view(html).substr(start, end - start + 1));
  if (!d.ok()) return false;
  double cents = 0;
  if (!finiteNum(d.root()["amount_with_offset"], cents) || cents < 0) return false;
  *dollars = cents / 100.0;
  return true;
}

static void parseMuse(Snapshot& s, const json::V& r, const std::vector<Response>& rs, int64_t now) {
  if (r["require_payment"].boolean()) { s.ok = false; s.error = "Muse needs a payment method — finish billing at dev.meta.ai"; return; }
  std::string tier = r["subs_tier_name"].str();
  if (!tier.empty()) s.plan = tier;
  if (!r["is_subs_active"].boolean()) {
    s.notes.push_back("No active Muse Code subscription (pay-as-you-go).");
    bool hasBalance = false;
    for (size_t i = 2; i < rs.size(); ++i) {
      if (rs[i].status != 200) continue;
      double bal = 0;
      if (!museBillingBalance(rs[i].body, &bal)) continue;
      s.barText = fmtMoney(bal);
      s.notes.insert(s.notes.begin(), "Outstanding balance: " + fmtMoney(bal));
      hasBalance = true;
      break;
    }
    if (!hasBalance) {
      s.notes.push_back("Open dev.meta.ai/billing in Chrome to show your balance.");
    }
    return;
  }
  json::V u = r["subs_usage"];
  if (u.isObj()) {
    json::V win = u["window"], wk = u["weekly"];
    double mins = 300;
    if (!finiteNum(win["window_duration_mins"], mins) || mins <= 0) mins = 300;
    addWindow(s, "5h", win, "used_percent", "resets_at", (int64_t)mins * 60, true);
    addWindow(s, "Weekly", wk, "used_percent", "resets_at", 7 * 86400, true);
    return;
  }
  for (size_t i = 2; i < rs.size(); ++i) {
    if (rs[i].status != 200) continue;
    json::Doc d(rs[i].body);
    if (museWebQuota(s, d.root()["subscription_quota"], now)) return;
  }
  Window w;
  w.label = "5h";
  w.usedPct = 0;
  w.durationSec = 5 * 3600;
  s.windows.push_back(w);
  if (s.warning.empty()) {
    s.warning = "5h window idle. Weekly quota unavailable. Check your dev.meta.ai session in Chrome.";
  }
}

static void parseAntigravity(Snapshot& s, const Response& reply, const Response* creditsReply) {
  if (reply.status != 200) {
    s.error = reply.netError;
    return;
  }
  json::Doc doc(reply.body);
  auto root = doc.root();
  if (root["status"].str() != "SUCCESS" || root["command"]["name"].str() != "usage") {
    s.error = "Unexpected response from agy. Run `agy` to check your login.";
    return;
  }

  for (auto group : root["command"]["data"]["groups"]) {
    std::string name = group["name"].str();
    if (name.empty()) continue;
    if (name == "Gemini Models") name = "Gemini";
    if (name == "Claude and GPT models") name = "Claude / GPT";
    const auto groupStart = s.windows.size();
    for (auto bucket : group["buckets"]) {
      double remaining = 0;
      if (!finiteNum(bucket["remaining_fraction"], remaining)) continue;
      if (!(remaining >= 0 && remaining <= 1)) continue;
      auto window = bucket["window"].str();
      std::string label = bucket["name"].str();
      int64_t duration = 0;
      if (window == "weekly") {
        label = "Weekly";
        duration = 7 * 86400;
      } else if (window == "5h") {
        label = "5h";
        duration = 5 * 3600;
      }
      if (label.empty()) continue;
      s.windows.push_back({name + " · " + label, (1 - remaining) * 100,
                           timeValue(bucket["reset_time"]), duration});
    }
    std::stable_partition(s.windows.begin() + groupStart, s.windows.end(), [](const Window& w) {
      return w.durationSec == 5 * 3600;
    });
  }
  // AI credits come from a separate `agy -p /credits` reply; absence or
  // failure there leaves the quota snapshot untouched.
  if (creditsReply && creditsReply->status == 200) {
    json::Doc cdoc(creditsReply->body);
    auto croot = cdoc.root();
    if (croot["status"].str() == "SUCCESS" && croot["command"]["name"].str() == "credits") {
      json::V rem = croot["command"]["data"]["remaining_credits"];
      double v = -1;
      if (finiteNum(rem, v) && v >= 0) {
        char b[64];
        snprintf(b, sizeof b, "AI credits: %.0f", v);
        s.notes.push_back(b);
      }
    }
  }
  s.ok = s.hasData = !s.windows.empty();
  if (!s.ok) s.error = "No quota data returned by agy.";
}

Plan followUp(const Plan& plan, const std::vector<Response>& rs) {
  Plan next;
  next.pid = plan.pid;
  if (plan.nextRequests) next.reqs = plan.nextRequests(rs);
  return next;
}

Snapshot parse(const Plan& plan, const std::vector<Response>& rs, int64_t now) {
  Snapshot s = plan.seed;
  s.updatedAt = now;
  if (!plan.error.empty()) { s.error = plan.error; return s; }
  if (plan.pid == PID::Antigravity) {
    if (rs.empty()) { s.error = "No response from agy."; return s; }
    parseAntigravity(s, rs.front(), rs.size() > 1 ? &rs[1] : nullptr);
    return s;
  }
  // Optional secondary requests (OpenRouter credits, Codex reset inventory) may fail without failing the fetch.
  const Response& r0 = rs.at(0);
  if (r0.status != 200) { s.error = httpError(r0, plan.pid); return s; }
  json::Doc d0(r0.body);
  if (!d0.ok()) { s.error = "Unexpected response from server"; return s; }
  s.ok = true;
  s.hasData = true;
  std::string empty = "{}";
  json::Doc none(empty);
  auto second = [&](json::Doc& holder) -> json::V {
    return (rs.size() > 1 && rs[1].status == 200 && holder.ok()) ? holder.root() : none.root();
  };
  switch (plan.pid) {
    case PID::Claude: parseClaude(s, d0.root()); break;
    case PID::Codex: {
      json::Doc d1(rs.size() > 1 ? std::string_view(rs[1].body) : std::string_view());
      parseCodex(s, d0.root(), second(d1));
      break;
    }
    case PID::DeepSeek: parseDeepSeek(s, d0.root()); break;
    case PID::Muse: parseMuse(s, d0.root(), rs, now); break;
    case PID::OpenRouter: {
      json::Doc d1(rs.size() > 1 ? std::string_view(rs[1].body) : std::string_view());
      parseOpenRouter(s, d0.root(), second(d1));
      if (rs.size() > 1 && rs[1].status != 200) s.notes.push_back("Balance unavailable for this key (needs account access).");
      break;
    }
    case PID::Cursor: parseCursor(s, d0.root()); break;
    default: break;
  }
  return s;
}

// ---------------------------------------------------------------- pace + learning

struct Learn {
  double sumW = 0, sumS = 0, lastS = -1, lastW = -1;
  int64_t lastReset = 0;
};
static std::mutex gLearnMu;
static Learn gLearn[kProviderCount];
static bool gLearnLoaded = false;

static std::string learnPath() { return home() + "/Library/Application Support/UsageBar/learn.txt"; }

static void loadLearn() {
  if (gLearnLoaded) return;
  gLearnLoaded = true;
  std::ifstream f(learnPath());
  std::string id;
  Learn l;
  while (f >> id >> l.sumW >> l.sumS >> l.lastS >> l.lastW >> l.lastReset)
    for (int i = 0; i < kProviderCount; ++i)
      if (id == kInfo[i].id) gLearn[i] = l;
}

static void saveLearn() {
  std::string dir = home() + "/Library/Application Support/UsageBar";
  mkdir(dir.c_str(), 0700);
  std::string tmp = learnPath() + ".tmp";
  {
    std::ofstream f(tmp);
    for (int i = 0; i < kProviderCount; ++i) {
      const Learn& l = gLearn[i];
      f << kInfo[i].id << ' ' << l.sumW << ' ' << l.sumS << ' ' << l.lastS << ' ' << l.lastW << ' ' << l.lastReset
        << '\n';
    }
  }
  rename(tmp.c_str(), learnPath().c_str());
}

static const Window* findWin(const Snapshot& s, bool session) {
  for (auto& w : s.windows) {
    if (!w.inBar || w.usedPct < 0) continue;
    if (session && w.durationSec > 0 && w.durationSec <= 6 * 3600) return &w;
    if (!session && w.durationSec >= 6 * 86400 && w.durationSec <= 8 * 86400) return &w;
  }
  return nullptr;
}

void learnSample(PID p, const Snapshot& s) {
  if (p == PID::Antigravity) return;  // each model group has independent quotas
  const Window* se = findWin(s, true);
  const Window* wk = findWin(s, false);
  if (!se || !wk) return;
  std::lock_guard<std::mutex> lk(gLearnMu);
  loadLearn();
  Learn& l = gLearn[(int)p];
  bool sameSession = l.lastS >= 0 && se->resetAt && std::llabs(se->resetAt - l.lastReset) < 120;
  bool changed = false;
  if (sameSession) {
    double dS = se->usedPct - l.lastS, dW = wk->usedPct - l.lastW;
    if (dS > 0 && dW >= 0 && dW < 50) {
      l.sumS += dS;
      l.sumW += dW;
      if (l.sumS > 400) { l.sumS *= 0.5; l.sumW *= 0.5; }  // exponential forgetting
      changed = true;
    }
  }
  if (l.lastS != se->usedPct || l.lastW != wk->usedPct || l.lastReset != se->resetAt) changed = true;
  l.lastS = se->usedPct;
  l.lastW = wk->usedPct;
  l.lastReset = se->resetAt;
  if (changed) saveLearn();
}

double weeklyPerSession(PID p) {
  std::lock_guard<std::mutex> lk(gLearnMu);
  loadLearn();
  const Learn& l = gLearn[(int)p];
  if (l.sumS < 10 || l.sumW <= 0) return -1;
  return l.sumW / l.sumS * 100.0;  // weekly % burned by one full session
}

std::string paceLine(PID p, const Snapshot& s, const Window& w, int64_t now) {
  if (w.usedPct < 0 || !w.resetAt || w.durationSec < 86400) return {};
  int64_t left = w.resetAt - now;
  if (left <= 0) return {};
  int64_t elapsed = std::clamp<int64_t>(w.durationSec - left, 0, w.durationSec);
  double expected = (double)elapsed / (double)w.durationSec * 100.0;
  double delta = w.usedPct - expected;
  std::vector<std::string> parts;
  char b[96];
  int dv = (int)std::lround(std::fabs(delta));
  if (dv == 0) parts.push_back("On pace");
  else {
    snprintf(b, sizeof b, "%d%% in %s", dv, delta < 0 ? "reserve" : "deficit");
    parts.push_back(b);
  }
  if (w.usedPct <= 0 || elapsed <= 0) parts.push_back("Lasts until reset");
  else {
    double rate = w.usedPct / (double)elapsed;
    double eta = (100.0 - w.usedPct) / rate;
    if (eta >= (double)left) parts.push_back("Lasts until reset");
    else parts.push_back("Runs out in " + fmtDuration((int64_t)eta));
  }
  const Window* wk = findWin(s, false);
  if (p != PID::Antigravity && wk == &w && findWin(s, true)) {
    double per = weeklyPerSession(p);
    if (per > 0) {
      snprintf(b, sizeof b, "Est. %.1f session quotas left", std::max(0.0, 100.0 - w.usedPct) / per);
      parts.push_back(b);
    }
    int64_t windows = (left + 5 * 3600 - 1) / (5 * 3600);
    snprintf(b, sizeof b, "%lld window%s until reset", (long long)windows, windows == 1 ? "" : "s");
    parts.push_back(b);
  }
  std::string out;
  for (size_t i = 0; i < parts.size(); ++i) out += (i ? " · " : "") + parts[i];
  return out;
}

}  // namespace ub
