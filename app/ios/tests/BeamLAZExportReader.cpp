// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

#include <laszip_api.h>
#include <cmath>
#include <cstdio>
#include <cstring>

// Independent of Beam's writer. The Swift fixture captures a 2 m wall from
// three camera centers. Every pixel has an analytical position and color.
static bool matchesPlane(laszip_POINTER reader, int step)
{
    laszip_header_struct *header = nullptr;
    laszip_point_struct *point = nullptr;
    const int side = 32 / step;
    const int count = 3 * side * side;
    if (laszip_get_header_pointer(reader, &header) || !header ||
        laszip_get_point_pointer(reader, &point) || !point ||
        header->number_of_point_records != static_cast<laszip_U32>(count) ||
        header->point_data_format != 2 || header->point_data_record_length != 26 ||
        header->x_scale_factor != .001 || header->y_scale_factor != .001 || header->z_scale_factor != .001 ||
        header->x_offset != 0 || header->y_offset != 0 || header->z_offset != 0)
        return false;

    constexpr double shift[] = {0, -.16, .16};
    for (int i = 0; i < count; ++i) {
        const int view = i / (side * side);
        const double x = (i % side * step - 16) / 12. + shift[view];
        const double y = (16 - i / side % side * step) / 12.;
        if (laszip_read_point(reader) || std::abs(x - point->X * .001) > .0005 ||
            std::abs(y - point->Y * .001) > .0005 || point->Z != -2000)
            return false;
        for (int c = 0; c < 3; ++c)
            if (point->rgb[c] != (80 + view * 10) * 257)
                return false;
    }
    std::printf("LAZ step %d: %d XYZ and RGB records matched the analytical plane\n", step, count);
    return true;
}

int main(int argc, char **argv)
{
    if (argc != 3 || (std::strcmp(argv[2], "1") && std::strcmp(argv[2], "2")))
        return 64;
    laszip_POINTER reader = nullptr;
    laszip_BOOL compressed = 0;
    if (laszip_create(&reader))
        return 1;
    bool success = false;
    if (!laszip_open_reader(reader, argv[1], &compressed)) {
        success = compressed && matchesPlane(reader, argv[2][0] - '0');
        if (laszip_close_reader(reader))
            success = false;
    }
    return laszip_destroy(reader) || !success;
}
