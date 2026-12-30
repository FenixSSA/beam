/*
 * Copyright (c) 2026, Beam contributors
 * All rights reserved.
 *
 * Redistribution and use in source and binary forms, with or without
 * modification, are permitted provided that the following conditions are met:
 *  * Redistributions of source code must retain the above copyright notice,
 *    this list of conditions and the following disclaimer.
 *  * Redistributions in binary form must reproduce the above copyright notice,
 *    this list of conditions and the following disclaimer in the documentation
 *    and/or other materials provided with the distribution.
 *  * Neither the name of the copyright holder nor the names of its contributors
 *    may be used to endorse or promote products derived from this software without
 *    specific prior written permission.
 *
 * THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
 * AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
 * IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
 * ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE
 * LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR
 * CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
 * SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
 * INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
 * CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
 * ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
 * POSSIBILITY OF SUCH DAMAGE.
 */

#include "BeamLAZBridge.h"

#include <TargetConditionals.h>

#if (TARGET_OS_IPHONE && !TARGET_OS_SIMULATOR) || (TARGET_OS_OSX && defined(BEAM_MAC_LAZ_TEST))

#include <laszip_api.h>

#include <cstring>
#include <sys/stat.h>

namespace {
constexpr laszip_U16 headerSize = 227;
constexpr laszip_U16 pointSize = 26;

class CodecHandle
{
public:
    CodecHandle() = default;
    CodecHandle(const CodecHandle &) = delete;
    CodecHandle &operator=(const CodecHandle &) = delete;

    ~CodecHandle()
    {
        if (close_)
            close_(value);
        if (value)
            laszip_destroy(value);
    }

    bool openReader(const char *path)
    {
        laszip_BOOL compressed = 0;
        if (laszip_create(&value) || laszip_open_reader(value, path, &compressed))
            return false;
        close_ = laszip_close_reader;
        return !compressed;
    }

    bool openWriter(const char *path, const laszip_header_struct *header)
    {
        if (laszip_create(&value) || laszip_set_header(value, header) || laszip_open_writer(value, path, 1))
            return false;
        close_ = laszip_close_writer;
        return true;
    }

    bool close()
    {
        if (!close_)
            return true;
        auto closeCodec = close_;
        close_ = nullptr;
        return closeCodec(value) == 0;
    }

    laszip_POINTER value = nullptr;

private:
    laszip_I32 (*close_)(laszip_POINTER) = nullptr;
};

bool validInput(const char *path, const laszip_header_struct &header)
{
    if (header.version_major != 1 || header.version_minor != 2 || header.header_size != headerSize ||
        header.offset_to_point_data != headerSize || header.number_of_variable_length_records != 0 ||
        header.point_data_format != 2 || header.point_data_record_length != pointSize ||
        header.number_of_point_records == 0)
        return false;
    struct stat file{};
    const auto expected = headerSize + static_cast<laszip_I64>(header.number_of_point_records) * pointSize;
    return stat(path, &file) == 0 && S_ISREG(file.st_mode) && file.st_size == expected;
}
}

bool beamCompressLASFile(const char *input, const char *output, void *context,
                         bool (*shouldContinue)(void *))
{
    if (!input || !output || std::strcmp(input, output) == 0 || !shouldContinue || !shouldContinue(context))
        return false;
    try {
        CodecHandle source;
        laszip_header_struct *header = nullptr;
        laszip_point_struct *point = nullptr;
        if (!source.openReader(input) || laszip_get_header_pointer(source.value, &header) || !header ||
            !validInput(input, *header) || laszip_get_point_pointer(source.value, &point) || !point)
            return false;

        CodecHandle destination;
        if (!destination.openWriter(output, header))
            return false;

        for (laszip_U32 i = 0; i < header->number_of_point_records; ++i)
        {
            if ((i % 4096 == 0 && !shouldContinue(context)) || laszip_read_point(source.value) ||
                laszip_set_point(destination.value, point) || laszip_write_point(destination.value))
                return false;
        }
        return destination.close() && source.close() && shouldContinue(context);
    } catch (...) {
        return false;
    }
}

#else

bool beamCompressLASFile(const char *, const char *, void *, bool (*)(void *))
{
    return false;
}

#endif
