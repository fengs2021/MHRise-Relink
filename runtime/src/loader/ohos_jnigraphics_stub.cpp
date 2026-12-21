// OHOS has no libjnigraphics/AImageDecoder. mod_ui.cpp's d2d image path uses the
// AImageDecoder API, so this file provides the symbols it references. Decoding is
// not available yet: createFromFd fails, and mod_ui falls back to "no image"
// instead of crashing. Replace with an OHOS image_source/pixelmap decoder when
// d2d images need to render on the HAP.
#include <android/imagedecoder.h>

#if defined(MHRISE_OHOS)
extern "C" {

int AImageDecoder_createFromFd(int /*fd*/, AImageDecoder **outDecoder) {
  if (outDecoder) *outDecoder = nullptr;
  return ANDROID_IMAGE_DECODER_ERROR;
}

void AImageDecoder_delete(AImageDecoder * /*decoder*/) {}

int AImageDecoder_setAndroidBitmapFormat(AImageDecoder * /*decoder*/, int32_t /*format*/) {
  return ANDROID_IMAGE_DECODER_ERROR;
}

int AImageDecoder_setUnpremultipliedRequired(AImageDecoder * /*decoder*/, bool /*required*/) {
  return ANDROID_IMAGE_DECODER_ERROR;
}

const AImageDecoderHeaderInfo *AImageDecoder_getHeaderInfo(const AImageDecoder * /*decoder*/) {
  return nullptr;
}

int32_t AImageDecoderHeaderInfo_getWidth(const AImageDecoderHeaderInfo * /*info*/) { return 0; }

int32_t AImageDecoderHeaderInfo_getHeight(const AImageDecoderHeaderInfo * /*info*/) { return 0; }

size_t AImageDecoder_getMinimumStride(AImageDecoder * /*decoder*/) { return 0; }

int AImageDecoder_decodeImage(AImageDecoder * /*decoder*/, void * /*pixels*/, size_t /*stride*/,
                              size_t /*size*/) {
  return ANDROID_IMAGE_DECODER_ERROR;
}

}  // extern "C"
#endif
