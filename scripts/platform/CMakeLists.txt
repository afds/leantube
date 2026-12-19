cmake_minimum_required(VERSION 3.16)
project(LeanTubePlatform C)

if(NOT ANDROID)
	# The app sets $ORIGIN/lib. Bundled libraries must not retain build-tree paths.
	set(CMAKE_SKIP_RPATH ON CACHE BOOL "" FORCE)
	set(SDL_X11 OFF CACHE BOOL "" FORCE)
	set(SDL_WAYLAND ON CACHE BOOL "" FORCE)
	set(SDL_KMSDRM OFF CACHE BOOL "" FORCE)
	set(SDL_OPENGL OFF CACHE BOOL "" FORCE)
endif()

# SDL provides windows, GLES2 rendering, input, and text entry.
# Platform media frameworks (webOS Starfish / Android Media3) own playback.
set(SDL_SHARED ON CACHE BOOL "" FORCE)
set(SDL_STATIC OFF CACHE BOOL "" FORCE)
set(SDL_INSTALL OFF CACHE BOOL "" FORCE)
set(SDL_TEST_LIBRARY OFF CACHE BOOL "" FORCE)
set(SDL_OPENGLES ON CACHE BOOL "" FORCE)
set(SDL_VULKAN OFF CACHE BOOL "" FORCE)
foreach(subsystem AUDIO CAMERA DIALOG GPU HAPTIC JOYSTICK SENSOR)
	set(SDL_${subsystem} OFF CACHE BOOL "" FORCE)
endforeach()
add_subdirectory("${SOURCE_ROOT}/SDL" SDL)

set(BUILD_SHARED_LIBS ON CACHE BOOL "" FORCE)
set(SDLTTF_VENDORED ON CACHE BOOL "" FORCE)
set(SDLTTF_HARFBUZZ ON CACHE BOOL "" FORCE)
set(SDLTTF_PLUTOSVG OFF CACHE BOOL "" FORCE)
set(SDLTTF_SAMPLES OFF CACHE BOOL "" FORCE)
set(SDLTTF_INSTALL OFF CACHE BOOL "" FORCE)
add_subdirectory("${SOURCE_ROOT}/SDL_ttf" SDL_ttf)

set(SDLIMAGE_VENDORED ON CACHE BOOL "" FORCE)
set(SDLIMAGE_WEBP_SHARED OFF CACHE BOOL "" FORCE)
set(SDLIMAGE_WEBP_SAVE OFF CACHE BOOL "" FORCE)
set(SDLIMAGE_INSTALL OFF CACHE BOOL "" FORCE)
set(SDLIMAGE_SAMPLES OFF CACHE BOOL "" FORCE)
set(SDLIMAGE_BACKEND_STB ON CACHE BOOL "" FORCE)
set(SDLIMAGE_JPG ON CACHE BOOL "" FORCE)
set(SDLIMAGE_JPG_SAVE OFF CACHE BOOL "" FORCE)
foreach(format ANI AVIF BMP GIF JXL LBM PCX PNG PNM QOI TGA TIF XCF XPM XV)
	set(SDLIMAGE_${format} OFF CACHE BOOL "" FORCE)
endforeach()
set(SDLIMAGE_SVG ON CACHE BOOL "" FORCE)
set(SDLIMAGE_WEBP ON CACHE BOOL "" FORCE)
foreach(tool ANIM_UTILS CWEBP DWEBP GIF2WEBP IMG2WEBP VWEBP WEBPINFO WEBPMUX EXTRAS WEBP_JS)
	set(WEBP_BUILD_${tool} OFF CACHE BOOL "" FORCE)
endforeach()
add_subdirectory("${SOURCE_ROOT}/SDL_image" SDL_image)

if(ANDROID)
	add_library(clay STATIC "${PROJECT_ROOT}/src/native/clay.c")
	target_include_directories(clay PRIVATE "${PROJECT_ROOT}/vendor/clay")
	set_target_properties(clay PROPERTIES POSITION_INDEPENDENT_CODE ON)
endif()

add_library(qjs STATIC
	"${SOURCE_ROOT}/quickjs/quickjs.c"
	"${SOURCE_ROOT}/quickjs/dtoa.c"
	"${SOURCE_ROOT}/quickjs/libregexp.c"
	"${SOURCE_ROOT}/quickjs/libunicode.c"
)
target_include_directories(qjs PRIVATE "${SOURCE_ROOT}/quickjs")
target_compile_definitions(qjs PRIVATE _GNU_SOURCE NDEBUG)
target_compile_options(qjs PRIVATE -Os -ffunction-sections -fdata-sections)
set_target_properties(qjs PROPERTIES C_STANDARD 11 POSITION_INDEPENDENT_CODE ON)
