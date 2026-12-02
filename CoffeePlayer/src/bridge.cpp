#include "bridge.h"

#include <string>

#include "core.hpp"

namespace {
cp::Playlist gPlaylist;
std::string gText;

const char* text(std::string value) {
  gText = std::move(value);
  return gText.c_str();
}
}  // namespace

extern "C" {

void cp_playlist_add(const char* path) {
  if (path && *path) gPlaylist.add(path);
}

int cp_playlist_contains(const char* path) {
  return (path && gPlaylist.contains(path)) ? 1 : 0;
}

int cp_playlist_count(void) { return (int)gPlaylist.size(); }

int cp_playlist_index(void) { return (int)gPlaylist.index(); }

const char* cp_playlist_current(void) { return text(gPlaylist.current()); }

int cp_playlist_select(int index) { return gPlaylist.select(index) ? 1 : 0; }

int cp_playlist_next(void) { return gPlaylist.next() ? 1 : 0; }

int cp_playlist_prev(void) { return gPlaylist.previous() ? 1 : 0; }

int cp_playlist_advance(void) { return gPlaylist.advance() ? 1 : 0; }

const char* cp_clock(double seconds) { return text(cp::clock(seconds)); }

const char* cp_basename(const char* path) { return text(cp::basename(path ? path : "")); }

double cp_clamp(double position, double duration) {
  return cp::clampPosition(position, duration);
}

}  // extern "C"
