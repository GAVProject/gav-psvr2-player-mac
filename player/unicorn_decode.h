#ifndef UNICORN_DECODE_H
#define UNICORN_DECODE_H

#include <CoreVideo/CoreVideo.h>

typedef struct UVRDecoder UVRDecoder;

UVRDecoder *uvr_open(const char *path, int force);
void uvr_close(UVRDecoder *d);
int uvr_seek(UVRDecoder *d, double seconds);

CVPixelBufferRef uvr_next(
    UVRDecoder *d,
    double *pts
) CF_RETURNS_RETAINED;

#endif
