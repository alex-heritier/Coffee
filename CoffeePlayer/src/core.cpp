#include "core.hpp"

#include <cmath>

namespace cp {

std::string clock(double seconds) {
  long total = seconds > 0 ? (long)seconds : 0;
  return std::to_string(total / 60) + ":" + (total % 60 < 10 ? "0" : "") +
         std::to_string(total % 60);
}

std::string basename(const std::string& path) {
  std::size_t slash = path.find_last_of("/\\");
  return slash == std::string::npos ? path : path.substr(slash + 1);
}

double clampPosition(double position, double duration) {
  if (!(duration > 0) || std::isnan(position)) return 0;
  if (position < 0) return 0;
  return position > duration ? duration : position;
}

void Playlist::add(std::string path) {
  files_.push_back(std::move(path));
  if (index_ < 0) index_ = 0;
}

bool Playlist::contains(const std::string& path) const {
  for (const auto& file : files_) {
    if (file == path) return true;
  }
  return false;
}

const std::string& Playlist::current() const {
  static const std::string empty;
  if (index_ < 0 || (std::size_t)index_ >= files_.size()) return empty;
  return files_[(std::size_t)index_];
}

bool Playlist::select(long index) {
  if (index < 0 || (std::size_t)index >= files_.size()) return false;
  index_ = index;
  return true;
}

bool Playlist::next() {
  if (files_.empty()) return false;
  index_ = (index_ + 1) % (long)files_.size();
  return true;
}

bool Playlist::previous() {
  if (files_.empty()) return false;
  index_ = (index_ - 1 + (long)files_.size()) % (long)files_.size();
  return true;
}

bool Playlist::advance() {
  if (files_.empty() || index_ + 1 >= (long)files_.size()) return false;
  index_ += 1;
  return true;
}

}  // namespace cp
