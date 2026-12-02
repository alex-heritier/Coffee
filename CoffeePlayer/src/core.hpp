// CoffeePlayer's logic: playlist order and display formatting. No AppKit here.
#pragma once

#include <cstddef>
#include <string>
#include <vector>

namespace cp {

// "m:ss", clamped at zero.
std::string clock(double seconds);

// File name without directories.
std::string basename(const std::string& path);

// A seek target clamped to [0, duration].
double clampPosition(double position, double duration);

class Playlist {
 public:
  void add(std::string path);

  // True when a file with this exact path is already queued.
  bool contains(const std::string& path) const;

  std::size_t size() const { return files_.size(); }
  bool empty() const { return files_.empty(); }
  long index() const { return index_; }

  // Empty when the playlist has no selection.
  const std::string& current() const;

  // True when the index exists and was selected.
  bool select(long index);

  // Wrap around in both directions; false when the playlist is empty.
  bool next();
  bool previous();

  // Move to the following track without wrapping; false at the last track.
  bool advance();

 private:
  std::vector<std::string> files_;
  long index_ = -1;
};

}  // namespace cp
