#include <cstring>
#include <meta>
#include <print>
#include <string_view>

struct point {
  int x;
  int y;
};

consteval std::size_t count_members() {
  return std::meta::members_of(^^point, std::meta::access_context::unchecked())
      .size();
}

int main() {
  // ^^ reflect, members_of query, [: :] splice
  constexpr auto ms =
      std::define_static_array(std::meta::nonstatic_data_members_of(
          ^^point, std::meta::access_context::unchecked()));
  static_assert(ms.size() == 2);
  constexpr std::size_t nsm = ms.size();
  point p{3, 4};
  int sum = p.[:ms[0]:] + p.[:ms[1]:];
  constexpr std::size_t all = count_members();
  constexpr std::string_view n0 = std::meta::identifier_of(ms[0]);
  static_assert(n0 == "x");
  std::println("members_of={} nonstatic={} first={} sum={}", all, nsm, n0, sum);
  return (sum == 7 && n0 == "x" && all >= 2) ? 0 : 1;
}
