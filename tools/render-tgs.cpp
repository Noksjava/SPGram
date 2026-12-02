#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <string>
#include <vector>

#include <sys/resource.h>
#include <unistd.h>
#include <zlib.h>
#include "rlottie_capi.h"

extern "C" {
unsigned char *lottie_image_load(const char *, int *, int *, int *, int) { return nullptr; }
unsigned char *lottie_image_load_from_data(const char *, int, int *, int *, int *, int) { return nullptr; }
void lottie_image_free(unsigned char *) {}
}

static void be32(uint8_t *out, uint32_t value)
{
    for (int byte = 0; byte < 4; ++byte) out[byte] = value >> (24 - byte * 8);
}

static bool chunk(FILE *file, const char *type, const uint8_t *bytes, uint32_t length)
{
    uint8_t int_bytes[4];
    be32(int_bytes, length);
    const uLong type_crc = crc32(0, reinterpret_cast<const uint8_t *>(type), 4);
    const uLong crc = length ? crc32(type_crc, bytes, length) : type_crc;
    if (fwrite(int_bytes, 1, 4, file) != 4 || fwrite(type, 1, 4, file) != 4
        || (length && fwrite(bytes, 1, length, file) != length)) return false;
    be32(int_bytes, crc);
    return fwrite(int_bytes, 1, 4, file) == 4;
}

static bool write_frame(const std::string &path, const std::vector<uint32_t> &pixels,
                        size_t width, size_t height)
{
    const size_t stride = width * 4 + 1;
    std::vector<uint8_t> rgba(height * stride);
    for (size_t row = 0; row < height; ++row) {
        for (size_t col = 0; col < width; ++col) {
            const uint32_t argb = pixels[row * width + col];
            const uint32_t alpha = argb >> 24;
            uint8_t *dst = rgba.data() + row * stride + 1 + col * 4;
            for (int channel = 0; channel < 3 && alpha; ++channel) {
                const uint32_t premult = (argb >> (16 - channel * 8)) & 255;
                dst[channel] = std::min(255u, (premult * 255 + alpha / 2) / alpha);
            }
            dst[3] = alpha;
        }
    }
    uLongf packed_size = compressBound(rgba.size());
    std::vector<uint8_t> packed(packed_size);
    if (compress2(packed.data(), &packed_size, rgba.data(), rgba.size(), Z_BEST_SPEED) != Z_OK) return false;
    FILE *file = fopen(path.c_str(), "wb");
    if (!file) return false;
    const uint8_t signature[] = {137, 80, 78, 71, 13, 10, 26, 10};
    uint8_t header[13] = {0, 0, 0, 0, 0, 0, 0, 0, 8, 6, 0, 0, 0};
    be32(header, width);
    be32(header + 4, height);
    const bool ok = fwrite(signature, 1, sizeof(signature), file) == sizeof(signature)
        && chunk(file, "IHDR", header, sizeof(header))
        && chunk(file, "IDAT", packed.data(), packed_size)
        && chunk(file, "IEND", nullptr, 0);
    return fclose(file) == 0 && ok;
}

int main(int argc, char **argv)
{
    if (argc != 4 || (strcmp(argv[3], "preview") && strcmp(argv[3], "loop"))) return 1;
    const rlimit memory = {96 * 1024 * 1024, 96 * 1024 * 1024};
    if (setrlimit(RLIMIT_AS, &memory)) return 1;
    alarm(8);
    gzFile file = gzopen(argv[1], "rb");
    if (!file) return 1;
    if (gzdirect(file)) {
        gzclose(file);
        return 1;
    }
    constexpr int max_json = 2 * 1024 * 1024;
    std::vector<char> json(max_json + 1);
    const int size = gzread(file, json.data(), json.size());
    const int closed = gzclose(file);
    if (closed != Z_OK || size <= 0 || size > max_json || memchr(json.data(), 0, size)) return 1;
    const std::unique_ptr<Lottie_Animation, decltype(&lottie_animation_destroy)> animation(
        lottie_animation_from_data(json.data(), "", ""), lottie_animation_destroy);
    if (!animation) return 1;
    size_t width = 0, height = 0;
    lottie_animation_get_size(animation.get(), &width, &height);
    const size_t total = lottie_animation_get_totalframe(animation.get());
    const double fps = lottie_animation_get_framerate(animation.get());
    if (!width || !height || width > 4096 || height > 4096 || !total || total > 600
        || !std::isfinite(fps) || fps < 1 || fps > 120) return 1;
    const double scale = std::min(1.0, 128.0 / std::max(width, height));
    width = std::max(1.0, std::round(width * scale));
    height = std::max(1.0, std::round(height * scale));
    const double duration = total / fps;
    if (duration > 6) return 1;
    const size_t count = strcmp(argv[3], "preview") == 0 ? 1
        : std::min(total, static_cast<size_t>(std::min(24.0, std::ceil(duration * 15))));
    std::vector<uint32_t> pixels(width * height);
    for (size_t frame = 0; frame < count; ++frame) {
        std::fill(pixels.begin(), pixels.end(), 0);
        lottie_animation_render(animation.get(), frame * total / count, pixels.data(), width, height, width * 4);
        char suffix[16];
        snprintf(suffix, sizeof(suffix), "/f_%03u.png", static_cast<unsigned>(frame + 1));
        if (!write_frame(std::string(argv[2]) + suffix, pixels, width, height)) return 1;
    }
    printf("%zu %zu %.8f\n", width, height, duration / count);
}
