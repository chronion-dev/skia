# ChronionSkiaConfig.cmake
#
# Consumer package config for the Chronion Skia Release build.
#
#   find_package(ChronionSkia CONFIG REQUIRED)
#   target_link_libraries(my_target PRIVATE Chronion::Skia)
#
# Layout expected next to this file (relative to the package prefix):
#
#   <prefix>/lib/libskia.a
#   <prefix>/include/core/SkCanvas.h      (the upstream include/ tree)
#   <prefix>/lib/cmake/ChronionSkia/ChronionSkiaConfig.cmake
#
# Skia's headers include each other root-relatively
# (`#include "include/core/SkTypes.h"`), so the include root is the prefix
# itself; <prefix>/include is exported too so `#include "core/SkTypes.h"` also
# resolves. The config is relocatable: the prefix is derived from this file's
# location, so the staged tree can be moved or installed anywhere.

if(TARGET Chronion::Skia)
  return()
endif()

get_filename_component(_chronion_skia_cmake_dir "${CMAKE_CURRENT_LIST_DIR}" ABSOLUTE)
get_filename_component(_chronion_skia_prefix "${_chronion_skia_cmake_dir}/../../.." ABSOLUTE)

set(ChronionSkia_INCLUDE_DIR "${_chronion_skia_prefix}")
set(ChronionSkia_LIBRARY "${_chronion_skia_prefix}/lib/libskia.a")
set(ChronionSkia_VERSION "143.0.7499.0")

# Written by scripts/build_skia.sh; carries the exact Skia revision.
if(EXISTS "${_chronion_skia_cmake_dir}/ChronionSkiaVersion.cmake")
  include("${_chronion_skia_cmake_dir}/ChronionSkiaVersion.cmake")
endif()

if(NOT EXISTS "${ChronionSkia_LIBRARY}")
  set(ChronionSkia_FOUND FALSE)
  set(ChronionSkia_NOT_FOUND_MESSAGE
      "libskia.a not found at ${ChronionSkia_LIBRARY}; point ChronionSkia_DIR at a staged dist/skia tree.")
  return()
endif()

add_library(Chronion::Skia STATIC IMPORTED)
set_target_properties(Chronion::Skia PROPERTIES
  IMPORTED_LOCATION "${ChronionSkia_LIBRARY}"
  INTERFACE_INCLUDE_DIRECTORIES
    "${_chronion_skia_prefix};${_chronion_skia_prefix}/include"
  INTERFACE_LINK_LIBRARIES "dl;m;pthread"
)

# The archive is a complete static library: the bundled codecs and text stack
# are inside it, so no -lpng/-lfreetype/-licuuc are needed at link time.
set(ChronionSkia_LIBRARIES Chronion::Skia)
set(ChronionSkia_INCLUDE_DIRS "${_chronion_skia_prefix};${_chronion_skia_prefix}/include")
set(ChronionSkia_FOUND TRUE)
