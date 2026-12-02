// Plain-C bridge over the C++ core for the Swift shell.
// Returned strings point at a static buffer and stay valid until the next bridge call that
// returns text. Single-threaded: every call comes from the main thread.
#pragma once

#ifdef __cplusplus
extern "C" {
#endif

void cp_playlist_add(const char* path);
int cp_playlist_contains(const char* path);  // 1 when already queued
int cp_playlist_count(void);
int cp_playlist_index(void);            // -1 when empty
const char* cp_playlist_current(void);  // "" when empty
int cp_playlist_select(int index);
int cp_playlist_next(void);
int cp_playlist_prev(void);
int cp_playlist_advance(void);

const char* cp_clock(double seconds);
const char* cp_basename(const char* path);
double cp_clamp(double position, double duration);

#ifdef __cplusplus
}
#endif
