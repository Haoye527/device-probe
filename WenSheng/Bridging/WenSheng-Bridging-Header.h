#ifndef WenSheng_Bridging_Header_h
#define WenSheng_Bridging_Header_h

#if __has_include("tinyasr.h") && __has_include("tinylid.h")
#include "tinyasr.h"
#include "tinylid.h"
#else
#include "tinyasr_stub.h"
#endif

#endif
