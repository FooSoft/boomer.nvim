#include <string>
#include <vector>

// Append a copy of every line that starts with '#'.
void expand(std::vector<std::string> &v) {
    for (auto it = v.begin(); it != v.end(); ++it) {
        if (it->starts_with("#")) {
            v.push_back(*it);
        }
    }
}
