# ChronionSkiaConfig.cmake
#
# Consumer package config for the Chronion Skia Release build.
#
#   find_package(ChronionSkia CONFIG REQUIRED)
#   target_link_libraries(my_target PRIVATE Chronion::Skia)
#
# Layout expected next to this file (relative to the package prefix):
#
#   <prefix>/lib/libskia.a   (Linux, macOS)  or  <prefix>/lib/skia.lib (Windows)
#   <prefix>/include/core/SkCanvas.h         (the upstream include/ tree)
#   <prefix>/lib/cmake/ChronionSkia/ChronionSkiaConfig.cmake
#
# Skia's headers include each other root-relatively
# (`#include "include/core/SkTypes.h"`), so the include root is the prefix
# itself; <prefix>/include is exported too so `#include "core/SkTypes.h"` also
# resolves. The config is relocatable: the prefix is derived from this file's
# location, so the staged tree can be moved or installed anywhere.
#
# The archive is complete -- zlib, libpng, libjpeg-turbo, libwebp, Wuffs,
# DNG SDK, PIEZ, Expat and FreeType objects are inside it -- so no codec
# libraries are needed at link time. What remains are the OS facilities Skia's
# ports use on each platform.

if(TARGET Chronion::Skia)
  return()
endif()

get_filename_component(_chronion_skia_cmake_dir "${CMAKE_CURRENT_LIST_DIR}" ABSOLUTE)
get_filename_component(_chronion_skia_prefix "${_chronion_skia_cmake_dir}/../../.." ABSOLUTE)

set(ChronionSkia_VERSION "143.0.7499.0")
set(ChronionSkia_PLATFORM "")
set(ChronionSkia_ARCHIVE "")

# Written by scripts/build_skia.sh; carries the exact Skia revision and the
# platform that produced this tree.
if(EXISTS "${_chronion_skia_cmake_dir}/ChronionSkiaVersion.cmake")
  include("${_chronion_skia_cmake_dir}/ChronionSkiaVersion.cmake")
endif()

set(ChronionSkia_LIBRARY "")
foreach(_chronion_skia_candidate
    "${_chronion_skia_prefix}/lib/skia.lib"
    "${_chronion_skia_prefix}/lib/libskia.a"
    "${_chronion_skia_prefix}/lib/skia.a")
  if(EXISTS "${_chronion_skia_candidate}")
    set(ChronionSkia_LIBRARY "${_chronion_skia_candidate}")
    break()
  endif()
endforeach()

if(NOT ChronionSkia_LIBRARY)
  set(ChronionSkia_FOUND FALSE)
  set(ChronionSkia_NOT_FOUND_MESSAGE
      "No Skia archive (libskia.a / skia.lib) under ${_chronion_skia_prefix}/lib; "
      "point ChronionSkia_DIR at a staged dist/skia tree.")
  return()
endif()

# Link-time OS facilities, mirroring what Skia's ports declare in BUILD.gn:
#   Linux:  libdl + pthread (and libm for the math helpers)
#   macOS:  ApplicationServices (CoreGraphics/CoreText/ImageIO) and OpenGL for
#           the CGL Ganesh interface, plus libobjc
#   Windows: GDI/USP10/OLE for the font manager and COM, OpenGL32 for WGL
if(CMAKE_SYSTEM_NAME STREQUAL "Windows")
  set(_chronion_skia_platform_libs
      Gdi32 Ole32 OleAut32 FontSub User32 Usp10 Opengl32)
elseif(CMAKE_SYSTEM_NAME STREQUAL "Darwin")
  set(_chronion_skia_platform_libs
      "-framework ApplicationServices" "-framework OpenGL" objc)
else()
  set(_chronion_skia_platform_libs dl m pthread)
endif()

add_library(Chronion::Skia STATIC IMPORTED)
set_target_properties(Chronion::Skia PROPERTIES
  IMPORTED_LOCATION "${ChronionSkia_LIBRARY}"
  INTERFACE_INCLUDE_DIRECTORIES
    "${_chronion_skia_prefix};${_chronion_skia_prefix}/include"
  INTERFACE_LINK_LIBRARIES "${_chronion_skia_platform_libs}"
)

set(ChronionSkia_LIBRARIES Chronion::Skia)
set(ChronionSkia_INCLUDE_DIR "${_chronion_skia_prefix}")
set(ChronionSkia_INCLUDE_DIRS "${_chronion_skia_prefix};${_chronion_skia_prefix}/include")
set(ChronionSkia_FOUND TRUE)
